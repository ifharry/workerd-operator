# `workerd-api`: Wrangler v4 API Server, Web UI API & Edge Gateway

`api/` implements the Go HTTP/WebSocket control-plane and edge-gateway binary (`workerd-api`, entrypoint `./cmd/api`, Go 1.27+).

---

## 1. Architecture & Package Layout

```text
api/
├── cmd/api/main.go               # Binary entrypoint, env config, store init, graceful SIGTERM shutdown
└── internal/
    ├── config/config.go          # Environment variables & public URL helpers (docs/PROTOCOL.md §1)
    ├── model/types.go            # Shared domain models (Worker, Binding, Module, Version, Deployment, CustomBinding, Route)
    ├── rpcclient/client.go       # Erlang/OTP TCP {packet,4} JSON-RPC (:9090) & HTTP SSE (:8081) client
    ├── store/
    │   ├── store.go              # Pluggable Store interface, keep_bindings/inherit merge, SafeModuleKey, TailHub
    │   ├── memory.go             # Thread-safe in-memory backend (standalone dev & tests) with optional RPC sync
    │   └── k8s.go                # Kubernetes dynamic client (Worker & CustomBinding CRDs) + ConfigMap bundles + Secret secrets
    ├── wrangler/
    │   ├── router.go             # /client/v4/* router, auth middleware, Cloudflare v4 envelope & numeric error codes
    │   ├── multipart.go          # Multipart form-data upload parser (metadata, MIME types, unsafe.bindings, unsafe.metadata)
    │   ├── handlers.go           # Auth, accounts, memberships, dual deploy paths, versions, deployments, secrets, delete, tails
    │   └── tail_ws.go            # Custom RFC 6455 WebSocket handler tolerating unmasked MASK=0 frames (trace-v1)
    ├── uiapi/router.go           # /api/v1/* REST + SSE endpoints, CORS headers, Static UI SPA file server
    ├── gateway/gateway.go        # Edge HTTP Gateway (/w/:worker/* and <worker>.<PUBLIC_DOMAIN>) via ReverseProxy
    └── server/server.go          # Top-level dispatcher combining Host Gateway, Probes, Tail WS, Wrangler API, UI API, Path Gateway, Static UI
```

---

## 2. Routing Precedence

Incoming requests on `:8787` (`API_PORT`) are dispatched in strict order:

1. **Host-Based Edge Gateway**: If `PUBLIC_DOMAIN` (or `WORKERD_DOMAIN`) is set and `Host` matches `<worker>.<PUBLIC_DOMAIN>`, proxies directly to the Worker's upstream `workerd` endpoint.
2. **Probes**: `/healthz`, `/readyz` -> `200 {"ok": true, "backend": "..."}`.
3. **Tail WebSocket**: `/ws/tail/:id` (and `/client/v4/tails/:id`) -> RFC 6455 `trace-v1` WebSocket stream.
4. **Wrangler v4 API**: `/client/v4/*` -> Cloudflare v4 compatible API.
5. **Web UI API**: `/api/v1/*` -> REST & SSE endpoints for `ui/` (with CORS headers for Vite dev).
6. **Path-Based Edge Gateway**: `/w/:worker/*` -> strips `/w/:worker` prefix and proxies to the Worker's upstream `workerd` endpoint.
7. **Static Web UI**: `/` -> serves `UI_DIST_DIR` with SPA `index.html` fallback.

---

## 3. Wrangler v4 Compatibility & Verified Learnings

All endpoints were empirically verified against the real **`wrangler@4.171.1`** binary (`whoami`, `whoami --json`, 1st & 2nd `deploy` for ES Modules, `deploy` for Service Workers, `secret put/list/delete/bulk`, `deployments list`, `versions list`, `tail --format pretty` with live SSE->WS event delivery, and `delete`):

1. **Envelope & Numeric Error Codes**: Every `/client/v4/*` response uses `{success, errors, messages, result, result_info?}`. Numeric codes drive Wrangler control flow:
   - `10007` (`404`): Worker/script/subdomain not found — signals first-deploy Path A (`PUT /scripts/:w`) vs re-deploy Path B (`POST /versions -> POST /deployments -> PATCH /script-settings`).
   - `1000` (`401`): Invalid user token on `GET /user/tokens/verify`.
   - `10006` (`404`): R2 bucket missing (`GET /accounts/:a/r2/buckets/:b` returns `200` so `provisionBindings` passes).
   - `10021` (`400`): Script validation/upload parse errors.
2. **`/accounts` + `/memberships` Intersection**: Both return matching `account.id` and `account.name` records with `result_info`, ensuring `wrangler whoami` and automatic account discovery resolve cleanly.
3. **Dual Upload Paths & Secret Preservation**:
   - Path A (`PUT /accounts/:a/workers/scripts/:w`) and Path B (`POST /accounts/:a/workers/scripts/:w/versions`) share the exact same multipart parser (`internal/wrangler/multipart.go`).
   - `keep_bindings` (`["secret_text", "secret_key"]`) and `type: "inherit"` bindings are applied via `store.MergeBindings`, preserving secrets uploaded via `wrangler secret put` across re-deploys while never exposing secret plaintext in GET responses.
   - `ServiceMetadataRes` always returns `last_deployed_from: "wrangler"` to suppress interactive overwrite prompts.
4. **Custom Bindings & Operator Hints Pass-Through**:
   - `[[unsafe.bindings]]` entries (any custom `type` + arbitrary nested fields) are stored verbatim in `Binding.Type` and `Binding.Config`, and mapped into `Worker.spec.bindings[].config` on the CRD.
   - `[[services]]` preserves `service`, `environment`, `entrypoint`, and `props`.
   - `[unsafe.metadata]` top-level keys (such as `x_workerd_operator = { replicas = 2, image = "..." }`) are preserved in `Worker.UnsafeMetadata` and automatically drive `spec.replicas` / `spec.image`.
5. **Real Cluster URL Output**: `GET /accounts/:a/workers/workers/:w` returns our cluster URL in `subdomain.url` (`http(s)://<worker>.<PUBLIC_DOMAIN>` when wildcard domain is configured, or `<PUBLIC_BASE_URL>/w/<worker>` otherwise), so `wrangler deploy` prints the real reachable cluster URL.
6. **RFC 6455 Unmasked Client Frame Quirk (`wrangler tail`)**:
   - On WebSocket open, Wrangler sends `{"debug":false}` with **`mask: false` (`MASK=0`)**, which standard Go WebSocket libraries reject with protocol error `1002`.
   - `internal/wrangler/tail_ws.go` implements a zero-dependency RFC 6455 handler that negotiates `Sec-WebSocket-Protocol: trace-v1`, accepts both `MASK=0` and `MASK=1` client frames, answers Wrangler's 10s Ping frames with Pong, and streams `TailEventMessage` JSON frames subscribed from Erlang RPC SSE (`GET /rpc/v1/tail/stream/:worker`) and the local `TailHub`.
   - Note: `wrangler tail --format json` deliberately suppresses connection banners until an event arrives, whereas `--format pretty` immediately prints `Connected to <worker>, waiting for logs...`.
7. **Kubernetes Bundle & Secrets Storage (`BACKEND_MODE=k8s`)**:
   - Worker code bundles are stored in ConfigMap `worker-bundle-<name>` with `workerd.io/module-files` (sanitizing `/` -> `__` via `SafeModuleKey`) and `workerd.io/module-types` annotations, separating text (`data`) from binary (`binaryData` for `wasm`/`data`).
   - Worker secrets are stored exclusively in Kubernetes Secret `worker-secrets-<name>`.
   - Version and deployment history is stored in `Worker` CR annotations (capped to the latest 20 entries) so `wrangler deployments list` and `wrangler versions list` survive API pod restarts.

---

## 4. Running & Testing Locally

```bash
# Run all unit & integration tests with race detector
cd api && go test -race -v ./...

# Build binary
cd api && go build -o ../bin/workerd-api ./cmd/api

# Run standalone in memory mode
BACKEND_MODE=memory API_PORT=8787 API_TOKEN=dev-token ./bin/workerd-api

# Point Wrangler CLI at local workerd-api
export CLOUDFLARE_API_BASE_URL="http://127.0.0.1:8787/client/v4"
export CLOUDFLARE_API_TOKEN="dev-token"
export CLOUDFLARE_ACCOUNT_ID="default"
export WRANGLER_SEND_METRICS=false
export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1
wrangler whoami
wrangler deploy
```
