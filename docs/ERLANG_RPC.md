# Erlang/OTP RPC Layer (`workerd_rpc`)

`workerd_rpc` (`rpc/`) is a pure Erlang/OTP 27–29 application (zero Hex / `rebar3` dependencies) that acts as the fault-tolerant control-plane and data-plane RPC hub for `workerd-operator`.

---

## 1. OTP Supervision Tree & Architecture

```mermaid
flowchart TD
    APP["workerd_rpc_app"] --> SUP["workerd_rpc_sup (rest_for_one)"]
    SUP --> PG["pg scope: workerd_rpc_pg"]
    SUP --> REG["workerd_rpc_registry<br/>(ETS routes, bindings, KV, queue, pubsub<br/>+ distributed cluster sync & DNS discovery)"]
    SUP --> TAIL["workerd_rpc_tail<br/>(pg fan-out + 200-event ETS ring buffer)"]
    SUP --> TCP["workerd_rpc_tcp<br/>(:9090 {packet, 4} JSON-RPC)"]
    SUP --> HTTP["workerd_rpc_http<br/>(:8081 HTTP/1.1 + SSE bridge)"]

    TCP --> DISP["workerd_rpc_dispatch"]
    HTTP --> DISP
    DISP --> BIND["workerd_rpc_bindings<br/>(spawn_monitor + timeout_ms)"]
    BIND --> P1["workerd_rpc_provider_echo"]
    BIND --> P2["workerd_rpc_provider_kv"]
    BIND --> P3["workerd_rpc_provider_pubsub"]
    BIND --> P4["workerd_rpc_provider_redis (RESP2 TCP + memory://)"]
    BIND --> P5["workerd_rpc_provider_http (RPC + raw HTTP)"]
```

### Supervision Strategy (`rest_for_one`)
`workerd_rpc_sup` uses `rest_for_one` over:
1. `pg` (dedicated scope `workerd_rpc_pg`) — distributed process groups for cluster replication, pub/sub, and live log tail fan-out.
2. `workerd_rpc_registry` — owns the ETS tables (`workerd_rpc_routes`, `workerd_rpc_bindings`, `workerd_rpc_kv`, `workerd_rpc_queues`, `workerd_rpc_pubsub`) with `{read_concurrency, true}` so lookups are lock-free while mutations replicate across peers.
3. `workerd_rpc_tail` — owns the per-worker ordered ETS ring buffer (`workerd_rpc_tail_events`, default last 200 events) and fans out live `TraceItem` events across all local and remote `pg` subscribers.
4. `workerd_rpc_tcp` — `{packet, 4}` TCP acceptor on `:9090` (16 MiB max frame enforced by `{packet_size, 16777216}`).
5. `workerd_rpc_http` — pure-Erlang HTTP/1.1 + Server-Sent Events server on `:8081` supporting persistent connections, `Content-Length`, `Transfer-Encoding: chunked`, `Expect: 100-continue`, and live SSE streaming with 15s keepalive heartbeats.

---

## 2. Wire Protocols & Supported Endpoints

### 2.1 TCP JSON-RPC (`:9090`) & HTTP `POST /rpc/v1/call`
- Framing: 4-byte unsigned big-endian length prefix (`{packet, 4}`), UTF-8 JSON body via OTP 27+ built-in `json` module.
- Envelope: `{"id": "...", "method": "...", "auth_token"?: "...", "params": {...}}` -> `{"id": "...", "ok": true, "result": ...}` or `{"id": "...", "ok": false, "error": {"code": "...", "message": "..."}}`.
- Supported methods (including compatibility aliases):
  - System / Cluster: `system.ping` (`ping`), `system.status` (`cluster.info`)
  - Custom Bindings: `binding.register` (`binding.upsert`), `binding.unregister` (`binding.delete`), `binding.list`, `binding.invoke`
  - Worker Routes: `route.upsert` (`worker.upsert`), `route.delete` (`worker.delete`), `route.resolve` (`worker.get`), `route.list` (`worker.list`)
  - Tail Logs: `tail.publish`, `tail.history`
  - Direct KV: `kv.get`, `kv.put`, `kv.delete`, `kv.incr`, `kv.list`

### 2.2 HTTP/1.1 + SSE Bridge (`:8081`)
- `GET /healthz` — always unauthenticated for Kubernetes liveness/readiness probes.
- `GET /rpc/v1/cluster` — cluster topology, connected Erlang peers, BEAM process count, route/binding/subscriber metrics.
- `POST /rpc/v1/call` — generic JSON-RPC call over HTTP.
- `POST /rpc/v1/binding/invoke` — custom binding invocation from `workerd` `wrapped` Proxy shims (falls back to `X-Worker-Name`, `X-Binding-Type`, `X-Binding-Name` headers if omitted from body).
- Tail endpoints:
  - `POST /rpc/v1/tail` and `POST /rpc/v1/tail/:worker`
  - `GET /rpc/v1/tail/history/:worker?limit=50`
  - `GET /rpc/v1/tail/stream/:worker` and `GET /rpc/v1/tail/:worker/stream` (`text/event-stream`, `event: tail\ndata: <JSON>\n\n`, `: keepalive\n\n` every 15s)
- KV endpoints (`workerd` `kvNamespace` compatible):
  - `GET/PUT/DELETE /rpc/v1/kv/:ns/values/:key` & `GET /rpc/v1/kv/:ns/keys?prefix=&limit=&cursor=`
  - `GET/PUT/DELETE /rpc/v1/kv/:key` & `GET /rpc/v1/kv` (namespace from `X-KV-Namespace` or `X-Workerd-Binding-Namespace`)
  - Direct `workerd` `ExternalServer` root paths (`GET/PUT/DELETE /<key>`, `GET /?prefix=&limit=&cursor=`) when `X-KV-Namespace` or `X-Workerd-Binding-Namespace` is present
  - Supports `?expiration_ttl=<secs>` and `?expiration=<epoch_secs>`
- Queue endpoints (`workerd` `queue` compatible):
  - `POST /rpc/v1/queue/message`, `POST /rpc/v1/queue/batch` (with `X-Queue-Name`, `X-Msg-Fmt`, `X-Msg-Delay-Secs`)
  - `POST /rpc/v1/queue/:queue/messages` and `GET /rpc/v1/queue/:queue/messages?limit=100`
  - Direct `workerd` `ExternalServer` root paths `POST /message` and `POST /batch` when `X-Queue-Name` is present

---

## 3. Custom Binding Providers (`workerd_rpc_binding` Behaviour)

Every custom binding invocation executes inside an isolated `spawn_monitor` process with strict `timeout_ms` enforcement (`workerd_rpc_bindings:invoke/1`). A crashing or hanging backend returns `provider_error` / `provider_timeout` without affecting the RPC hub or sibling Workers.

Namespace resolution order matches Kubernetes operator semantics:
1. Worker's own namespace (`{Namespace, BindingType}`)
2. Cluster-wide system namespace (`{<<"workerd-system">>, BindingType}`)
3. Default namespace (`{<<"default">>, BindingType}`)
4. Built-in fallback registry (`{<<"*">>, BindingType}`)

### Built-in Providers
| `binding_type` | `provider.kind` | Key Methods | Backing |
| --- | --- | --- | --- |
| `custom_echo` | `echo` | `ping`, `echo`, `add`, `info` | Local BEAM diagnostics |
| `custom_kv` | `kv` | `get`, `put`, `delete`, `incr`, `list` | ETS with TTL + cluster replication |
| `custom_pubsub` | `pubsub` | `publish`, `history`, `topics` | Distributed `pg` + ETS history |
| `custom_redis` | `redis` | `get`, `set`, `del`, `incr`, `expire`, `cmd` | Pure-Erlang RESP2 TCP client over `gen_tcp` (supports `redis://:pass@host:port/db` & `memory://` ETS fallback) |
| `custom_http` | `http_service` | RPC mode (any method) or raw HTTP (`get`, `post`, `put`, `delete`, `patch`, `head`, `request`) | OTP `inets`/`httpc` with header & Bearer secret merging |

Custom Erlang modules implementing `-behaviour(workerd_rpc_binding)` (`-callback invoke(Method, Args, Config, Meta)`) can also be referenced directly by module name in `provider.kind`.

---

## 4. Distributed Erlang Clustering & Peer Discovery

When started as a distributed Erlang node (`RPC_NODE_NAME` or `POD_IP` + `RPC_ENABLE_DIST=true`):
- **Static peer list**: `RPC_PEERS=workerd_rpc@pod-0,workerd_rpc@pod-1`
- **Kubernetes headless service DNS discovery**: `RPC_HEADLESS_SERVICE=workerd-rpc-headless.workerd-system.svc.cluster.local` + `RPC_NODE_PREFIX=workerd_rpc` (periodic `inet_res:lookup(..., in, a)` + `net_adm:ping/1`).
- **State replication**:
  - Live writes (`route_upsert`, `route_delete`, `binding_register`, `binding_unregister`, `kv_put`, `kv_delete`, `pubsub_publish`) broadcast asynchronously to all remote `workerd_rpc_registry` members in `pg`.
  - On `{nodeup, PeerNode}`, anti-entropy snapshot sync pulls peer routes, bindings, and KV entries and merges via Last-Write-Wins (`updated_at`).
  - Tail log streaming (`workerd_rpc_tail`) uses distributed `pg` groups (`{tail, Worker}`), so a `wrangler tail` or Web UI SSE connection on Node A receives live Worker trace events ingested on Node B automatically.

---

## 5. Configuration Reference

| Env Var | App Env Key | Default | Description |
| --- | --- | --- | --- |
| `RPC_TCP_PORT` | `tcp_port` | `9090` | TCP `{packet, 4}` JSON-RPC listen port (`0` = ephemeral) |
| `RPC_HTTP_PORT` | `http_port` | `8081` | HTTP/1.1 + SSE bridge listen port (`0` = ephemeral) |
| `RPC_AUTH_TOKEN` | `auth_token` | `<<>>` | Optional shared secret checked via `X-Workerd-Operator-Token`, `Authorization: Bearer`, or JSON `auth_token` |
| `RPC_TAIL_RING_SIZE` | `tail_ring_size` | `200` | Max tail events buffered per worker |
| `RPC_SSE_KEEPALIVE_MS` | `sse_keepalive_ms` | `15000` | SSE `: keepalive` comment interval |
| `RPC_PEERS` | `peers` | `[]` | Comma-separated Erlang node names to ping |
| `RPC_HEADLESS_SERVICE` / `ERLANG_PEER_DNS` | `headless_service` | `undefined` | K8s headless service DNS name for A-record + PTR peer discovery |
| `RPC_NODE_NAME` / `ERLANG_NODE_NAME` | — | unset | Distributed Erlang node name (enables `-name` + dist port `9100`) |
| `RPC_COOKIE` / `ERLANG_COOKIE` | — | `workerd_rpc_cluster_cookie` | Distributed Erlang cluster cookie |
| `RPC_NODE_PREFIX` | `node_prefix` | `"workerd_rpc"` | Node short-name prefix used with DNS discovery |
| `RPC_DISCOVERY_INTERVAL_MS` | `discovery_interval_ms` | `15000` | Peer discovery polling interval |

---

## 6. Building, Running, and Testing

```bash
# Build (compiles all 15 OTP modules with -Wall -Werror)
make -C rpc build

# Run full test suite (unit + integration + 2-node distributed cluster EUnit suites)
make -C rpc test

# Run locally
RPC_TCP_PORT=9090 RPC_HTTP_PORT=8081 ./rpc/scripts/start.sh
```

---

## 7. Verified Erlang/OTP 27–29 Learnings & Gotchas

1. **OTP 29 deprecates legacy `catch Expr` syntax**: Compiling with `-Wall -Werror` on OTP 29 fails on old-style `catch gen_tcp:close(Sock)`. Always use structured `try ... catch _:_ -> ok end` expressions for forward compatibility across OTP 27–29+.
2. **Custom `-behaviour(...)` compilation order with `erlc`**: When compiling without `rebar3`, `erlc` requires `-pa ebin` and the behaviour module (`workerd_rpc_binding.beam`) compiled before implementing provider modules; otherwise `-Wall -Werror` rejects `behaviour workerd_rpc_binding undefined`.
3. **`application:set_env/3` before `application:load/1`**: Setting application env keys in tests before `workerd_rpc.app` has been loaded causes `application:ensure_all_started(workerd_rpc)` to overwrite those keys with defaults from `.app`'s `{env, [...]}`. Always call `_ = application:load(workerd_rpc)` first (or pass `[{persistent, true}]`).
4. **OTP `peer` module (`peer:call/4` vs `erpc:call/4`)**: In OTP 27–29, `peer:start_link(#{name => ..., args => ...})` connects the peer via standard Erlang distribution (`nodes()`). Calling `peer:call/4` without configuring an alternative `connection` channel raises `error:noconnection` — use `erpc:call(PeerNode, M, F, A)` over standard distribution instead.
5. **OTP 27+ built-in `json` module**: `json:encode/1` returns an `iolist` (wrap with `iolist_to_binary/1` when sending over raw sockets or measuring `Content-Length`) and encodes Erlang maps with binary keys cleanly while rejecting arbitrary tuples/atoms unless sanitized (handled centrally in `workerd_rpc_config:json_encode/1`).
6. **Makefile `-eval` shell quoting**: Inside single-quoted shell strings in Makefiles, trailing `\` characters are passed literally to `erl -eval`, causing an `erl_parse` syntax error. Keep `-eval` expressions single-line inside single quotes.
7. **Kubernetes StatefulSet DNS peer discovery must be async and PTR-only for FQDN nodes (verified live on 2-replica AKS)**: Calling `net_adm:ping/1` synchronously inside `workerd_rpc_registry`'s `handle_info(discover_peers, ...)` OR emitting both FQDN and IP node names when PTR resolves causes repeated ~7s `net_adm:ping('workerd_rpc@10.244.x.x')` failures (`Cannot get connection id`) that stall `gen_server:call` invocations past `timeout_ms`. Running peer discovery asynchronously in a monitored background process (`spawn_monitor`) and emitting only the resolved FQDN node name (falling back to IP only when PTR fails or the local node itself uses an IP host) keeps `workerd_rpc_registry` lock-free and eliminates spurious connection errors.
