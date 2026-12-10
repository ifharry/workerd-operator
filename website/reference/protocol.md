# Erlang RPC Wire Protocol

The Erlang/OTP RPC hub (`workerd-rpc`) exposes **two transports** routed to the same internal dispatcher:
- **TCP `:9090`** (`{packet, 4}` length-prefixed JSON-RPC) for low-latency control-plane connections from `workerd-operator` and `workerd-api`.
- **HTTP/1.1 `:8081`** for `cloudflare/workerd` `ExternalServer` calls, SSE live log streaming, and WAN Multi-POP federation.

---

## 1. TCP `{packet, 4}` JSON-RPC (`:9090`)

Every message is framed with a **4-byte unsigned big-endian integer (`uint32`)** length prefix followed by UTF-8 JSON bytes (maximum frame size: `16 MiB`).

### Request Frame

```json
{
  "id": "req-001",
  "method": "binding.register",
  "auth_token": "workerd-dev-rpc-token",
  "params": {
    "binding_type": "billing_rpc",
    "namespace": "workerd-system",
    "provider": {
      "kind": "http_service",
      "endpoint": "http://billing-svc.default.svc:8080/invoke",
      "timeout_ms": 5000
    },
    "methods": ["charge", "getBalance"]
  }
}
```

### Response Frames

::: code-group
```json [Success]
{
  "id": "req-001",
  "ok": true,
  "result": {
    "registered": true,
    "binding_type": "billing_rpc",
    "namespace": "workerd-system"
  }
}
```

```json [Error]
{
  "id": "req-001",
  "ok": false,
  "error": {
    "code": "binding_not_found",
    "message": "Unknown custom binding type: foo"
  }
}
```
:::

---

## 2. Core RPC Method Reference

All methods below work identically over TCP `:9090` and `POST :8081/rpc/v1/call`:

| Category | Methods |
| --- | --- |
| **System** | `system.ping`, `system.status`, `storage.backends` |
| **Custom Bindings** | `binding.register`, `binding.unregister`, `binding.list`, `binding.invoke` |
| **26 Native Bindings** | `binding.catalog` / `native_binding.catalog`, `binding.native_call` / `native_binding.invoke` |
| **Routes & Domains** | `route.upsert`, `route.delete`, `route.resolve`, `route.list`, `domain.upsert`, `domain.delete`, `domain.list`, `route.pattern_upsert`, `route.pattern_delete`, `route.pattern_list`, `route.match` |
| **Isolate Scaling & Metrics** | `scaling.set_policy`, `scaling.get_policy`, `scaling.status`, `scaling.record_request`, `scaling.record_event`, `metrics.report`, `metrics.get` |
| **Tail Logs** | `tail.publish`, `tail.history` |
| **Stateful Bindings** | `kv.*`, `do.*`, `r2.configure_bucket`, `r2.get_backing`, `r2.*`, `d1.*`, `queue.*`, `analytics.*`, `ratelimit.check`, `hyperdrive.*`, `cron.upsert`, `cron.delete`, `cron.list`, `cron.trigger` |
| **Multi-POP & Leader** | `pop.status`, `pop.configure`, `pop.lag_matrix`, `leader.step_down`, `version.publish`, `version.list_replicated` |

---

## 3. HTTP/1.1 & SSE Bridge (`:8081`)

Authentication header (when `RPC_AUTH_TOKEN` is set): `X-Workerd-Operator-Token: <token>`.
Federation endpoints require `X-Workerd-Federation-Token: <token>` when `FEDERATION_TOKEN` is set.

### Core & Binding Endpoints

| Method & Path | Purpose |
| --- | --- |
| `GET /healthz` | Liveness/readiness probe (`{ ok, node, otp_release }`) |
| `GET /rpc/v1/cluster` | Distributed Erlang node peers, routes, and storage summary |
| `POST /rpc/v1/call` | Generic JSON-RPC over HTTP |
| `POST /rpc/v1/binding/invoke` | Custom binding invocation from `workerd` wrapped shim |
| `GET /rpc/v1/bindings/catalog` | All 26 official bindings with live Helm toggle and downstream status |
| `POST /rpc/v1/native/:key/:op` | Modular native binding plugin dispatch (`403 binding_disabled`, `412 downstream_not_configured`) |
| `GET /rpc/v1/storage/backends` | Active storage backends for KV, R2, D1, DO, and Queues |
| `GET /rpc/v1/route/match?host=...&path=...` | 4-tier Cloudflare route matching |
| `GET/PUT /rpc/v1/scaling/:worker` | Read or update Worker isolate scaling policy & status |
| `GET/POST /rpc/v1/metrics/:worker` | Query or report Worker request/latency/concurrency metrics |

### Stateful Data-Plane Endpoints (Called by `workerd` Shims)

| Binding | HTTP Routes |
| --- | --- |
| **KV** | `GET/PUT/DELETE /rpc/v1/kv/:ns/values/:key`, `GET /rpc/v1/kv/:ns/keys` (and root `/:key` with `X-KV-Namespace`) |
| **Durable Objects** | `POST /rpc/v1/do/:ns/:id/storage/{get,put,delete,list,transaction,alarm}`, `/lock`, `/fetch` |
| **R2** | `GET/POST /rpc/v1/r2/buckets`, `GET/POST /rpc/v1/r2/:bucket/backing`, `GET/HEAD/PUT/DELETE /rpc/v1/r2/:bucket/objects/*`, `/multipart/*` |
| **D1** | `GET/POST /rpc/v1/d1/databases`, `POST /rpc/v1/d1/:db/{query,batch,exec}` |
| **Queues** | `POST /message`, `POST /batch`, `POST /rpc/v1/queue/{message,batch}`, `GET /rpc/v1/queue/:q/{messages,stats,consumers}` |
| **Analytics** | `POST /rpc/v1/analytics/:dataset/write`, `GET /rpc/v1/analytics/:dataset/query` |
| **Rate Limiting** | `POST /rpc/v1/ratelimit/:ns/check` |
| **Hyperdrive** | `GET /rpc/v1/hyperdrive`, `GET/PUT/DELETE /rpc/v1/hyperdrive/:id` |
| **Assets** | `PUT/GET/HEAD /rpc/v1/assets/:worker/*` |
| **Cron Triggers** | `GET /rpc/v1/cron`, `POST/DELETE /rpc/v1/cron/:worker`, `POST /rpc/v1/cron/:worker/trigger` |

### Live Tail & SSE Streaming

| Method & Path | Format |
| --- | --- |
| `POST /rpc/v1/tail` | Ingests `TraceItem` batch from `workerd` `operator-tail` (`{ worker, namespace, events }`) |
| `GET /rpc/v1/tail/history/:worker?limit=50` | Returns up to 200 recent events from the per-worker ETS ring buffer |
| `GET /rpc/v1/tail/stream/:worker` | `text/event-stream` emitting `event: tail\ndata: <TraceItem JSON>\n\n` with `: keepalive` every 15s |

### Multi-POP Federation Endpoints

| Method & Path | Purpose |
| --- | --- |
| `GET /rpc/v1/federation/status` | POP identity, local & global leader, term, peers, versions, KV stats |
| `GET /rpc/v1/pop/lag` & `GET /rpc/v1/federation/lag` | Live inter-region RTT, KV lag, version lag, and HLC drift |
| `POST /rpc/v1/federation/heartbeat` | Global Leader lease renewal |
| `POST /rpc/v1/federation/election` | Global Leader vote request |
| `POST /rpc/v1/federation/kv/{replicate,sync}` | Eager delta push and anti-entropy digest sync for HLC CRDT KV |
| `POST /rpc/v1/federation/versions/{replicate,sync}` | Worker version replication and digest reconciliation |
| `POST /rpc/v1/federation/routing/{replicate,sync}` | Custom domain and wildcard route CRDT sync |

---

## 4. Writing a Native Binding Plugin

Each native binding in `workerd-rpc` lives in its own auto-discovered module `rpc/src/bindings/workerd_binding_<key>.erl` implementing `-behaviour(workerd_native_binding)`:

- Required callbacks: `info/0` (returns `key`, `name`, `wrangler_types`, `category`, `description`, `toml_block`, `docs_url`, `default_enabled`, `methods`) and `handle_rpc/3`.
- Optional callbacks: `init/1`, `handle_http/5`, `stats/0`.
- On the Go side, a matching file at `operator/pkg/capnpgen/binding_<key>.go` calls `RegisterNativeBinding(...)` from `func init()`.
