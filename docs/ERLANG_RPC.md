# Erlang/OTP RPC Layer (`workerd_rpc`)

`workerd_rpc` (`rpc/`) is a pure Erlang/OTP 27–29 application (30 core modules + auto-discovered `src/bindings/workerd_binding_*.erl` plugins, zero Hex / `rebar3` dependencies, compiles with `erlc -Wall -Werror`) that serves as the fault-tolerant control-plane and data-plane RPC hub for `workerd-operator`.

---

## 1. OTP Supervision Tree & Architecture

```mermaid
flowchart TD
    APP["workerd_rpc_app"] --> SUP["workerd_rpc_sup (rest_for_one)"]
    SUP --> PG["pg scope: workerd_rpc_pg"]
    SUP --> REG["workerd_rpc_registry<br/>(ETS routes, bindings, HLC CRDT KV, assets)"]
    SUP --> TAIL["workerd_rpc_tail<br/>(pg fan-out + 200-event ring buffer)"]
    SUP --> LDR["workerd_rpc_leader<br/>(Intra-POP Erlang + Inter-POP Global Leader)"]
    SUP --> FED["workerd_rpc_federation<br/>(WAN peer mesh, Version store, HLC KV sync)"]
    SUP --> NAT["Native Binding Backends<br/>(DO, R2, D1 SQL, Queue Consumer,<br/>Analytics, RateLimit, Hyperdrive, Cron)"]
    SUP --> PLUG["workerd_native_bindings<br/>(26-Binding Catalog, Feature Gating,<br/>Auto-Discovered workerd_binding_* Plugins)"]
    SUP --> AUTO["workerd_rpc_autoscaler<br/>(Isolate Concurrency Scaling &amp;<br/>Live p50/p95/p99 Worker Metrics)"]
    SUP --> TCP["workerd_rpc_tcp (:9090 {packet, 4})"]
    SUP --> HTTP["workerd_rpc_http (:8081 HTTP/1.1 + SSE)"]
```

### Supervision Strategy (`rest_for_one`)
`workerd_rpc_sup` supervises 17 permanent workers in strict dependency order:
1. `pg` (dedicated scope `workerd_rpc_pg`)
2. `workerd_rpc_registry` (ETS routes, custom domains, wildcard custom routes, custom bindings, HLC + tombstone KV, static assets, pubsub/queue history)
3. `workerd_rpc_tail` (distributed `pg` fan-out + 200-event per-worker ring buffer)
4. `workerd_rpc_leader` (Tier-1 intra-POP Erlang leader election + Tier-2 inter-POP Global Leader election)
5. `workerd_rpc_federation` (WAN HTTP federation peer table, WorkerVersion replication, custom domain/route CRDT sync, periodic HLC anti-entropy)
6. Native Cloudflare binding services: `workerd_rpc_do`, `workerd_rpc_r2`, `workerd_rpc_d1`, `workerd_rpc_queue`, `workerd_rpc_analytics`, `workerd_rpc_ratelimit`, `workerd_rpc_hyperdrive`, `workerd_rpc_cron`
7. Phase 6 platform services: `workerd_native_bindings` (26-binding plugin registry & Helm feature gating) and `workerd_rpc_autoscaler` (per-worker isolate concurrency autoscaling & latency percentiles)
8. Dual transport servers: `workerd_rpc_tcp` (`:9090`, `{packet, 4}`, 16 MiB max frame) and `workerd_rpc_http` (`:8081`, HTTP/1.1 keep-alive, chunked transfer encoding, `HEAD`, `100-continue`, SSE streaming).

---

## 2. Native Cloudflare Binding Backends (Phase 4)

| Binding | Erlang Module | Capabilities | HTTP (`:8081`) / TCP (`:9090`) |
| --- | --- | --- | --- |
| **KV Namespace** | `workerd_rpc_registry` + `workerd_rpc_hlc` | HLC + LWW CRDT, 24h delete tombstones, TTL expiry, prefix/limit/cursor pagination | `GET/PUT/DELETE /rpc/v1/kv/:ns/values/:key`, `/keys`, direct `X-KV-Namespace` root paths, `kv.*` |
| **Durable Objects** | `workerd_rpc_do` | Storage (`get`/`put`/`delete`/`list` single & batch), atomic `transaction`, leader-only periodic `alarm` dispatch (`scheduled_ms`/`scheduled_time_ms`/`scheduledTime`), single-owner distributed lock (`409` on conflict), any-method HTTP `fetch` proxy | `/rpc/v1/do/:ns/:id/storage/{get,put,delete,list,transaction,alarm}`, `/lock`, `/fetch`, `do.*` |
| **R2 Object Storage** | `workerd_rpc_r2` + `workerd_rpc_s3` | Pluggable `s3` (pure-Erlang AWS SigV4 for S3/MinIO/GCS/R2), `filesystem` (PVC), or `memory` (dev); per-bucket backing mapping (`r2.configure_bucket` / `POST /rpc/v1/r2/:bucket/backing`) & `R2_REQUIRE_BACKING_BUCKET=true` enforcement; buckets CRUD, `GET`/`HEAD`/`PUT`/`DELETE`, MD5 ETag (`ETag` + `X-R2-ETag`), `X-R2-Custom-Metadata` JSON + `X-R2-Meta-*`, `Cache-Control`, `delimiter` listing, multipart uploads | `/rpc/v1/r2/buckets`, `/rpc/v1/r2/:bucket/{backing,objects/*,multipart/*}`, `r2.*` |
| **D1 SQL Database** | `workerd_rpc_d1` | Pluggable `sqlite` (`.sqlite` files under `D1_DATA_DIR` when `sqlite3` is installed) with zero-dep pure-Erlang ETS SQL engine (`CREATE/DROP TABLE`, `INSERT [OR REPLACE]`, `SELECT` `WHERE`/`AND`/`OR`/`LIKE`/`ORDER BY`/`LIMIT`/`OFFSET`/`COUNT(*)`, `UPDATE`, `DELETE`, `?`/`?N` params, `batch`, `exec`) | `/rpc/v1/d1/databases`, `/rpc/v1/d1/:db/{query,batch,exec}`, `d1.*` |
| **Queues (Producer + Consumer)** | `workerd_rpc_queue` | Pluggable `ets`/`redis` backend; honors `X-Msg-Delay-Secs`, returns native `cloudflare/workerd` `SendMetadata` (`metadata.metrics.backlogCount`/`backlogBytes`/`oldestMessageTimestamp`) + leader-only consumer batch dispatcher (`POST /__workerd_queue`) with retries & DLQ | `/message`, `/batch`, `/rpc/v1/queue/{message,batch}`, `/rpc/v1/queue/:q/{messages,stats,consumers}`, `queue.*` |
| **Analytics Engine** | `workerd_rpc_analytics` | Time-series `writeDataPoint({ blobs, doubles, indexes })` + indexed query | `/rpc/v1/analytics/:dataset/{write,query}`, `analytics.*` |
| **Rate Limiting** | `workerd_rpc_ratelimit` | Exact sliding-window `check(ns, key, limit, period)` returning `{ success, remaining, reset_at_ms }` | `POST /rpc/v1/ratelimit/:ns/check`, `ratelimit.check` |
| **Hyperdrive** | `workerd_rpc_hyperdrive` | Connection config store with URI parsing (`scheme`, `user`, `password`, `host`, `port`, `database`) | `GET /rpc/v1/hyperdrive`, `GET/PUT/DELETE /rpc/v1/hyperdrive/:id`, `hyperdrive.*` |
| **Static Assets** | `workerd_rpc_registry` | Per-worker static asset storage with `Content-Type` preservation, `HEAD` support, and `/` → `index.html` fallback | `PUT/GET/HEAD /rpc/v1/assets/:worker/*` |
| **Cron Triggers** | `workerd_rpc_cron` | Standard 5-field cron matcher (`*`, `*/N`, `A-B`, lists), leader-only minute scheduler + manual trigger dispatching `POST /__workerd_cron` | `GET /rpc/v1/cron`, `POST/DELETE /rpc/v1/cron/:worker`, `/trigger`, `cron.*` |
| **Custom Bindings** | `workerd_rpc_bindings` + `workerd_rpc_provider_*` | Fault-isolated `spawn_monitor` + `timeout_ms` behaviour (`echo`, `kv`, `pubsub`, `redis` RESP2 TCP + `memory://`, `http_service`, or any custom Erlang module) | `POST /rpc/v1/binding/invoke`, `binding.*` |

---

## 2.5 Phase 6 Core Extensions: 26-Binding Plugin Framework, Custom Routing & Isolate Autoscaling

### Native Binding Plugin Framework & Feature Gating (`workerd_native_binding` + `workerd_native_bindings`)
- **Behaviour (`rpc/src/workerd_native_binding.erl`)**: Defines required callbacks `info/0` and `handle_rpc/3`, plus optional callbacks `init/1`, `handle_http/5`, and `stats/0` matching [PROTOCOL.md §13.1](./PROTOCOL.md#131-erlang-native-binding-behaviour-rpcsrcworkerd_native_bindingerl).
- **Auto-Discovery & 26-Binding Catalog (`rpc/src/workerd_native_bindings.erl`)**:
  - `rpc/Makefile` compiles both `src/*.erl` and `src/bindings/*.erl` into `ebin/` automatically (compiling `workerd_rpc_binding.erl` and `workerd_native_binding.erl` first).
  - Scans `ebin/` (and loaded modules) for any `workerd_binding_*` module exporting `info/0` and `handle_rpc/3`, runs optional `init/1` inside the long-lived `workerd_native_bindings` process (plugins creating ETS tables in `init/1` should use `public` access), and runs `handle_rpc/3` / `handle_http/5` in fault-isolated `spawn_monitor` workers with timeouts.
  - Always exposes the full **26 official Cloudflare bindings** inventory via TCP `binding.catalog` / `native_binding.catalog` and HTTP `GET /rpc/v1/bindings/catalog` (with `enabled`, `category`, `implemented`, `wrangler_type`, `wrangler_types`, `description`, `usage_count`, `helm_flag`, `resource_count`, `docs_url`).
  - Evaluates live feature gating per binding: `BINDING_<KEY_UPPER>_ENABLED` > `BINDINGS_CONFIG_JSON` > default `true`. Disabled bindings are rejected with HTTP `403` / JSON-RPC error `binding_disabled` on `POST /rpc/v1/native/:key/:op`, `Method /rpc/v1/native/:key/*`, and TCP `binding.native_call` / `native_binding.invoke`.

### Custom Domains, Custom Routes & Cloudflare Precedence (`workerd_rpc_registry` + `workerd_rpc_federation`)
- **Storage & Multi-POP Replication**:
  - `custom_domains`: `{hostname, worker, namespace, zone_name, tls_secret, status, created_at}` via TCP `domain.upsert` (conflict-checked unless `override_existing_dns: true`), `domain.delete`, `domain.list`, and HTTP `/rpc/v1/domains`.
  - `custom_routes`: `{id, pattern, worker, namespace, zone_name, priority, created_at}` via TCP `route.pattern_upsert` (`route_pattern.upsert`), `route.pattern_delete` (`route_pattern.delete`), `route.pattern_list` (`route_pattern.list`), and HTTP `/rpc/v1/route-patterns`.
  - Both replicate across intra-POP Erlang nodes and across federated POPs using HLC LWW CRDT + tombstones (`/rpc/v1/federation/routing/{replicate,sync}`).
- **Exact 4-Tier Cloudflare Route Matching (`route.match` / `GET /rpc/v1/route/match?host=...&path=...`)**:
  1. Exact Custom Domain (`hostname == host`)
  2. Priority-sorted wildcard Custom Route (`priority` ascending, then exact host > wildcard host > longer literal prefix)
  3. Worker Subdomain (`<worker>.<domain>`)
  4. Path Prefix (`/w/<worker>/*` with `stripped_path`)

### Isolate Concurrency Scaling & Live Worker Metrics (`workerd_rpc_autoscaler`)
- Per-worker policy (`min_isolates`, `max_isolates`, `max_requests_per_isolate`, `scale_up_threshold_pct`, `scale_down_cooldown_seconds`, `target_concurrency`) managed via TCP `scaling.set_policy`, `scaling.get_policy`, `scaling.status`, `scaling.record_request`, `scaling.record_event`, `metrics.report`, `metrics.get` and HTTP `GET/PUT /rpc/v1/scaling/:worker`, `POST /rpc/v1/scaling/:worker/record`, `GET/POST /rpc/v1/metrics/:worker`.
- Computes `desired_isolates` from `in_flight` concurrency against `effective_max_req_per_isolate` with immediate scale-from-zero wake-up, threshold-triggered scale-up, cooldown-protected scale-down, bounded 50-entry `scale_events[]`, 1024-sample rolling `p50_ms`/`p95_ms`/`p99_ms` latency percentiles, error rate, and 1-minute metric buckets.

---

## 3. Two-Tier Automated Leader Election & Multi-POP Federation

### 3.1 Tier 1 — Intra-POP Leader Election (`workerd_rpc_leader`)
- Monitors all Erlang StatefulSet pods in the POP via `pg:monitor(workerd_rpc_pg, pop_leaders)` + `net_kernel:monitor_nodes(true)`.
- Deterministically elects the lowest-lexicographic active node with monotonic `local_term` and sub-second automatic failover when the leader node crashes or disconnects.
- Caches `is_local_leader()` in `persistent_term` so leader-only subsystems (Cron scheduler, DO alarm dispatcher, Queue consumer worker, outbound WAN federation sync, and inter-POP Global Leader election) never double-execute across multi-replica StatefulSet pods.

### 3.2 Tier 2 — Inter-POP Global Leader Election (`workerd_rpc_leader`)
- Runs across federated Kubernetes clusters over authenticated HTTP (`/rpc/v1/federation/heartbeat` and `/rpc/v1/federation/election` using `X-Workerd-Federation-Token`).
- Uses `(term, priority, pop_id)` ranking with periodic lease heartbeats (`FEDERATION_SYNC_INTERVAL_MS`, default 5s) and lease expiry (`FEDERATION_LEASE_TTL_MS`, default 15s).
- Supports automatic failover on Global Leader POP outage (including clean 2-POP failover when the sole peer is unreachable after lease expiry) as well as graceful manual step-down via `leader.step_down`.

### 3.3 Multi-POP Federation Mesh (`workerd_rpc_federation`)
- **Eventually-Consistent Global KV (HLC + LWW CRDT + Tombstones)**:
  - Every `kv_put`/`kv_delete`/`kv_incr` ticks a Hybrid Logical Clock (`workerd_rpc_hlc`, total order `{wall_ms, logical, pop_id}`).
  - Deletions write 24-hour tombstones so deletes propagate reliably and never resurrect stale values from partitioned POPs.
  - Eager async push (`/rpc/v1/federation/kv/replicate`) + periodic anti-entropy digest reconciliation (`/rpc/v1/federation/kv/sync` & `/digest`) guarantee deterministic convergence after network partitions.
- **Shared Worker Version Replication**:
  - `version.publish` stores immutable `WorkerVersion` envelopes stamped with HLC, pushes immediately to all peer POPs (`/rpc/v1/federation/versions/replicate`), and reconciles missed versions via digest anti-entropy (`/rpc/v1/federation/versions/sync`).
  - Peer POPs' Go Operators poll `version.list_replicated` to reconcile local `Worker` CRDs and `workerd` pods.

### 3.4 Real Inter-Region Latency & Replication Lag Tracking (Phase 5)
- **Live HTTP RTT & HLC Clock Drift**: Every outbound federation probe (`heartbeat`, `election`, `kv/replicate`, `kv/sync`, `versions/replicate`, `versions/sync`) measures live RTT with `erlang:monotonic_time(millisecond)` (plus optional `SIMULATED_WAN_RTT_MS` for local East↔West testing) and computes `hlc_drift_ms` from each peer's reported `server_time_ms` against the local midpoint wall clock.
- **Per-Peer KV CRDT & Worker Version Lag**: Tracks each peer's last-acknowledged KV digest and Worker version digests (serialized via `workerd_rpc_federation`) to compute live:
  - `kv_pending_keys`, `kv_lag_ms`, `last_kv_sync_ms`
  - `missing_versions`, `version_lag_ms`, `version_parity`, `last_version_sync_ms`, `last_sync_ms`
- **API Endpoints**:
  - HTTP `GET /rpc/v1/pop/lag` (and federation-authenticated `GET /rpc/v1/federation/lag`)
  - TCP JSON-RPC `pop.lag_matrix` returning `{ pop_id, pop_name, region, coast, role, anycast_ips, single_domain, is_global_leader, global_leader_pop, global_term, measured_at_ms, kv_keys, replicated_versions, active_workers, storage_backends, peers: [{ pop_id, region, url, status, rtt_ms, kv_lag_ms, kv_pending_keys, hlc_drift_ms, version_lag_ms, version_parity, missing_versions, last_sync_ms }] }`
  - HTTP `GET /rpc/v1/pop/status` & TCP `pop.status` also embed `role`, `pop_name`, `coast`, `anycast_ips`, `single_domain`, and per-peer lag fields (`rtt_ms`, `kv_lag_ms`, `version_lag_ms`, `hlc_drift_ms`, `version_parity`, `missing_versions`, `kv_pending_keys`, `last_sync_ms`).

---

## 4. Configuration Reference

| Env Var | App Env Key | Default | Description |
| --- | --- | --- | --- |
| `RPC_TCP_PORT` | `tcp_port` | `9090` | TCP `{packet, 4}` JSON-RPC listen port (`0` = ephemeral) |
| `RPC_HTTP_PORT` | `http_port` | `8081` | HTTP/1.1 + SSE bridge listen port (`0` = ephemeral) |
| `RPC_AUTH_TOKEN` | `auth_token` | `<<>>` | Optional control-plane token (`X-Workerd-Operator-Token` / `Bearer` / JSON `auth_token`) |
| `RPC_NODE_NAME` / `ERLANG_NODE_NAME` | — | unset | Distributed Erlang node name (enables `-name` + dist port `9100`) |
| `RPC_COOKIE` / `ERLANG_COOKIE` | — | `workerd_rpc_cluster_cookie` | Distributed Erlang cluster cookie |
| `RPC_HEADLESS_SERVICE` / `ERLANG_PEER_DNS` | `headless_service` | `undefined` | K8s headless service DNS name for async A+PTR peer discovery |
| `POP_ID` | `pop_id` | `"pop-local"` | Unique POP identifier |
| `POP_NAME` | `pop_name` | `POP_ID` | Human-friendly POP name (e.g. `"US East (Virginia)"`, `"US West (Oregon)"`) |
| `POP_REGION` | `pop_region` | `"local"` | POP region label (e.g. `"us-east-1"`, `"us-west-2"`) |
| `POP_COAST` | `pop_coast` | `""` | Coast/geo grouping (`"east"` \| `"west"` \| `""`) |
| `POP_ROLE` | `pop_role` | `"edge"` | Anycast ingress role (`"primary_ingress"` \| `"edge"`) |
| `POP_PRIORITY` | `pop_priority` | `100` | Global Leader election priority (higher preferred) |
| `POP_PUBLIC_URL` | `pop_public_url` | `""` | POP public ingress base URL |
| `ANYCAST_IPS` / `ANYCAST_VIPS` | `anycast_ips` | `[]` | Comma-separated Anycast VIPs (e.g. `"198.51.100.10,203.0.113.10"`) |
| `ANYCAST_DOMAIN` | `anycast_domain` | `""` | Single global Anycast domain (e.g. `"edge.workerd.local"`) |
| `PUBLIC_DOMAIN` | `public_domain` | `ANYCAST_DOMAIN` | Primary wildcard domain used for `<worker>.<domain>` subdomain matching |
| `BINDINGS_CONFIG_JSON` | `bindings_config` | `{}` | JSON map of per-binding Helm config & enabled flags (`{"ai":{"enabled":true}}`) |
| `BINDING_<KEY_UPPER>_ENABLED` | — | `true` | Highest-precedence per-binding toggle (`true` \| `false`) for any of the 26 bindings |
| `SIMULATED_WAN_RTT_MS` | `simulated_wan_rtt_ms` | `0` | Optional simulated WAN RTT (ms) for local multi-POP East↔West testing |
| `FEDERATION_ENABLED` | `federation_enabled` | auto | Enable Multi-POP federation (`true` automatically if peers configured) |
| `FEDERATION_TOKEN` / `FEDERATION_SECRET` | `federation_token` | `<<>>` | Shared secret checked via `X-Workerd-Federation-Token` |
| `FEDERATION_PEERS` | `federation_peers` | `[]` | JSON array or comma-separated `id@region=http://host:8081` peer list |
| `FEDERATION_SYNC_INTERVAL_MS` / `_SEC` | `federation_sync_interval_ms` | `5000` | Heartbeat & anti-entropy sync interval |
| `FEDERATION_LEASE_TTL_MS` / `_SEC` | `federation_lease_ttl_ms` | `15000` | Global Leader lease TTL |
| `KV_BACKEND` / `KV_REDIS_URL` | `kv_backend` / `kv_redis_url` | `"ets"` / `""` | KV storage backend (`ets` \| `redis` via pure-Erlang RESP2 with HLC CRDT preserved) |
| `R2_BACKEND` / `R2_REQUIRE_BACKING_BUCKET` | `r2_backend` / `r2_require_backing_bucket` | `"memory"` / `false` | R2 default backend (`s3` \| `filesystem` \| `memory`) & unconfigured bucket guard |
| `R2_DATA_DIR` / `R2_S3_*` | `r2_data_dir` / `r2_s3_*` | `"/data/r2"` | R2 PVC path or default S3 endpoint/region/bucket/credentials |
| `D1_BACKEND` / `D1_DATA_DIR` | `d1_backend` / `d1_data_dir` | `"memory"` / `"/data/d1"` | D1 backend (`sqlite` \| `memory`) |
| `DO_BACKEND` / `DO_DATA_DIR` | `do_backend` / `do_data_dir` | `"ets"` / `"/data/do"` | Durable Objects storage backend (`ets` \| `redis` \| `filesystem`) |
| `QUEUE_BACKEND` | `queue_backend` | `"ets"` | Queue persistence backend (`ets` \| `redis`) |

---

## 5. Building, Running, and Testing

```bash
# Build all core + src/bindings/*.erl OTP modules (-Wall -Werror)
make -C rpc build

# Run full test suite (EUnit suites: unit, integration, native bindings + capnpgen parity,
# storage backends, Phase 6 plugin/routing/autoscaler, 2-node cluster replication,
# intra-POP failover, 2/3-POP federation & East/West lag matrix)
make -C rpc test

# Run locally
RPC_TCP_PORT=9090 RPC_HTTP_PORT=8081 ./rpc/scripts/start.sh
```

---

## 6. Verified Erlang/OTP 27–29 Learnings & Gotchas

1. **OTP 29 deprecates legacy `catch Expr` syntax**: Compiling with `-Wall -Werror` on OTP 29 fails on old-style `catch gen_tcp:close(Sock)`. Always use structured `try ... catch _:_ -> ok end`.
2. **Custom `-behaviour(...)` compilation order with `erlc`**: Compile `workerd_rpc_binding.beam` and `workerd_native_binding.beam` first and pass `-pa ebin` when compiling provider and `src/bindings/*.erl` plugin modules.
3. **Plugin ETS ownership in `workerd_native_binding:init/1`**: `init/1` runs directly in the long-lived `workerd_native_bindings` gen_server process so ETS tables survive for the app's lifetime; plugins should create tables as `public` so fault-isolated `handle_rpc/3` / `handle_http/5` worker processes can read and write them concurrently.
3. **`application:set_env/3` before `application:load/1`**: Always call `_ = application:load(workerd_rpc)` before setting test env overrides so `.app` defaults don't overwrite them.
4. **OTP `peer` module (`peer:call/4` vs `erpc:call/4`)**: Standard distributed `peer:start_link` connects via Erlang distribution (`nodes()`); use `erpc:call(PeerNode, M, F, A)`. Pass `"-connect_all", "false"` when testing WAN-only multi-POP federation between independent BEAM nodes so `pg` does not accidentally bridge them!
5. **Kubernetes StatefulSet DNS peer discovery must be async and PTR-only for FQDN nodes (verified live on 2-replica AKS)**: Calling `net_adm:ping/1` synchronously inside `workerd_rpc_registry` or emitting IP node names alongside resolved PTR FQDNs causes ~7s stalls (`Cannot get connection id`). Spawning a monitored async discovery process and emitting only the PTR FQDN when resolved keeps the registry non-blocking and error-free.
6. **OTP 27+ built-in `json` module**: `json:encode/1` returns an `iolist` (wrap with `iolist_to_binary/1` for sockets and `Content-Length`) and requires binary map keys (sanitized centrally in `workerd_rpc_config:json_encode/1`).
