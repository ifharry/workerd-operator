# Engineering Learnings & Verified Gotchas

A living log of empirically verified discoveries, protocol quirks, and architectural findings gathered while building `workerd-operator`.

---

## 1. Local Toolchain & Build Environment
- **Go `1.27.4`** (`linux/amd64`), **Erlang/OTP `29`** (`erl`/`erlc`/`escript`, no `rebar3`), **Docker `29.7.2`**, **Node `v24.22.3` / npm `11.19.1`**, **kubectl `v1.37.2`**, **Helm `v4.3.3`**, **Kustomize `v5.8.3`**.
- **OTP 27+ built-in `json` module**: Because `rebar3` is not installed locally and OTP 27+ ships `json:encode/1` and `json:decode/1` in stdlib, building `rpc/` with pure OTP stdlib (`gen_tcp`, `inets`/`httpc`, `ets`, `pg`, `json`, `supervisor`, `gen_server`) + `erlc`/`Makefile` eliminates Hex dependency friction and works identically on OTP 27, 28, and 29.
- **No external `capnp` compiler needed**: `cloudflare/workerd` embeds `/workerd/workerd.capnp` and `/capnp/c++.capnp` directly inside the `workerd` binary (`src/workerd/server/schema-file.c++`) and parses text `.capnp` files natively at startup.

---

## 2. Wrangler v4 Reverse-Engineering Gotchas (`wrangler@4.171.1`)
1. **Plain `http://` and `ws://` work natively**: `CLOUDFLARE_API_BASE_URL=http://<host>/client/v4` (no trailing slash) works out of the box via `undici.fetch`, and `wrangler tail` connects cleanly to `ws://` URLs via Node `ws`.
2. **Account IDs do NOT require 32-char hex**: `CLOUDFLARE_ACCOUNT_ID` is validated only against `/^[A-Za-z0-9_-]+$/`, so readable IDs like `default` or `local-dev` work cleanly.
3. **`/accounts` + `/memberships` intersection**: `fetchAllAccounts()` fetches `/accounts?page=1` and `/memberships?page=1` in parallel and **intersects** them by `account.id`. Returning `[]` from `/memberships` causes `wrangler whoami` and account discovery to report **0 accounts**.
4. **Two distinct deploy upload paths**:
   - First deploy (or Service Worker): `GET /accounts/:a/workers/services/:w` returns `404` with numeric `errors[0].code == 10007` -> Wrangler uses `PUT /accounts/:a/workers/scripts/:w?excludeScript=true&bindings_inherit=strict`.
   - Second+ deploy of an existing ES-module Worker: Wrangler switches to `POST .../versions` -> `POST .../deployments` -> `PATCH .../script-settings`.
   - Always return `last_deployed_from: "wrangler"` in `ServiceMetadataRes` so Wrangler does not prompt about overwriting Dashboard/API changes.
5. **Custom cluster URL printed by `wrangler deploy`**: Returning our real cluster URL in `GET /accounts/:a/workers/workers/:w` (`subdomain.url`) makes Wrangler print the actual reachable Kubernetes URL instead of `*.workers.dev`.
6. **Numeric error codes drive control flow**: Wrangler inspects `errors[0].code` (not just HTTP status) — notably `10007` (worker/subdomain not found), `1000` (non-user token), `10006` (R2 bucket missing), and `10021` (script startup/validation error).
7. **`wrangler delete` requires KV namespaces endpoint**: Even if KV isn't used, `wrangler delete` calls `GET /accounts/:a/storage/kv/namespaces` and fails if it does not return `200 []` (or `403`).
8. **`wrangler tail` RFC 6455 unmasked-frame quirk**: On WebSocket `open`, Wrangler sends `{"debug":false}` with **`mask: false`** (`MASK=0`). Standard strict RFC 6455 libraries (including Go's `gorilla/websocket` and `coder/websocket`) reject unmasked client frames with protocol error `1002`. Our Go tail WebSocket handler MUST tolerate `MASK=0` on incoming client frames while replying to Wrangler's 10s Ping frames.
9. **Custom bindings pass-through without patching Wrangler**:
   - `[[unsafe.bindings]]` validates only `name` and `type` and forwards **arbitrary custom `type` names and nested fields verbatim** into `metadata.bindings[]`. Setting `WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1` silences the non-blocking warning.
   - `[unsafe.metadata]` merges arbitrary top-level keys (such as `x_workerd_operator = { replicas = 2 }`) directly onto the upload `metadata` JSON.

---

## 3. `cloudflare/workerd` Runtime Gotchas (`v1.20261207.1`)
1. **Distroless glibc image only (never Alpine/musl)**: Official image `docker.io/cloudflare/workerd:1.20261207.1` (~63 MB, multi-arch `amd64`/`arm64`) is built on `gcr.io/distroless/cc-debian13:nonroot` (UID/GID `65532`, read-only rootfs). It requires glibc 2.35+ and `libgcc_s.so.1` (for `backtrace()`).
2. **Wrapped binding naming & isolation rules**:
   - Extension module names in `Config.extensions` **MUST** be valid non-`file:` URLs (e.g., `"workerd-operator:rpc-binding"`), or Workers using `new_module_registry` reject them.
   - Wrapped binding extension modules **MUST** have `internal = true`, which also guarantees capability security (user Worker code cannot import the module or access `erlang-rpc` directly).
3. **KV & Queue `ExternalServer` header injection**: `ServiceDesignator.props` is only delivered to target Workers (`ctx.props`), NOT to `ExternalServer` HTTP backends. Therefore, for `kvNamespace` and `queue` bindings backed by Erlang RPC, generate a per-binding `ExternalServer` entry with `HttpOptions.injectRequestHeaders` carrying `X-KV-Namespace` / `X-Queue-Name` and `X-Workerd-Operator-Token`.
4. **Dedicated Health Socket (`:8081`)**: Outside `--cluster-addr` mode, `workerd` does not expose a built-in `/ready` endpoint. Adding an internal `operator-health` Worker bound to socket `*:8081` ensures Kubernetes `readinessProbe` and `livenessProbe` never interfere with user Worker HTTP routes on `*:8080`.
5. **Graceful Kubernetes pod draining**: Setting `shutdownDelayMs = 5000` (or `WORKERD_SHUTDOWN_DELAY_MS`) keeps serving traffic briefly after `SIGTERM` while kube-proxy removes the pod endpoint, then drains in-flight requests cleanly before exiting.
6. **Structured JSON logging & Tail Workers**: Setting `logging = (structuredLogging = true)` emits atomic newline-delimited JSON to `stdout` for both `console.*` and KJ runtime errors. Attaching `tails = ["operator-tail"]` captures full `TraceItem` batches (request metadata, logs, exceptions, outcome) and forwards them over HTTP to Erlang RPC `POST /rpc/v1/tail` for real-time `wrangler tail` and Web UI streaming.
7. **Secrets hygiene**: Because generated `config.capnp` embeds `secret_text` values and `X-Workerd-Operator-Token`, store the rendered `config.capnp` in a Kubernetes `Secret` (never a `ConfigMap`).
8. **Cap'n Proto `embed` paths MUST be relative** (verified live in `docker.io/cloudflare/workerd:1.20261207.1`): `embed "modules/index.js"` resolves relative to `config.capnp`, whereas a leading `/` (`embed "/etc/workerd/..."`) searches Cap'n Proto import roots and fails with `Couldn't read file for embed`.
9. **Read-only rootfs volume projection**: Mounting `config.capnp` + `extensions/` (from Secret) and `modules/` (from ConfigMap) via a single read-only Kubernetes `ProjectedVolume` at `/etc/workerd` avoids read-only mount-point conflicts under `readOnlyRootFilesystem: true` while keeping secrets strictly in the `Secret`.

---

## 4. Erlang/OTP 27–29 RPC Layer Gotchas
1. **OTP 29 deprecates legacy `catch Expr`**: Under `erlc -Wall -Werror`, use `try ... catch Class:Reason -> ... end` everywhere.
2. **Behaviour compilation order**: Compile custom `-behaviour` modules (`workerd_rpc_binding.erl`) first and pass `-pa ebin` when compiling modules that implement them.
3. **EUnit app env isolation**: Call `application:load/1` before `application:set_env/3` in test fixtures so settings persist across app restarts.
4. **2-node distributed cluster testing**: Use `peer:start_link/1` + `erpc:call/4` over standard Erlang distribution for reliable multi-node replication and `pg` fan-out tests.

---

## 5. Wrangler API Server & Web UI Integration Gotchas
1. **Zero-dependency RFC 6455 tail WebSocket**: Implementing the WebSocket upgrade and frame codec directly in `api/internal/wrangler/tail_ws.go` cleanly handles Wrangler's unmasked (`MASK=0`) `{"debug":false}` initial frame and 10s Ping/Pong frames without fighting strict third-party WS libraries.
2. **`wrangler tail` output modes**: `--format pretty` immediately prints the connected banner (`Connected to <worker>, waiting for logs...`), whereas `--format json` stays completely silent until the first `TailEventMessage` JSON frame arrives.
3. **Kubernetes `ConfigMap` module keys**: Worker module paths containing slashes (e.g., `chunks/util.js`) are not valid K8s `ConfigMap` keys; both `api/` and `operator/` normalize keys via `SafeModuleKey` and record the original path map in `workerd.io/module-files` annotations.

---

## 6. Docker & Compose Integration Gotchas
1. **`cloudflare/workerd` image `ENTRYPOINT` in Docker Compose**: The official `docker.io/cloudflare/workerd` image sets `ENTRYPOINT ["/usr/local/bin/workerd", "serve", "/app", "--socket-addr=http=*:8787"]`. In Kubernetes, container `command:` overrides `ENTRYPOINT`, whereas in Docker Compose `command:` appends to it — use `entrypoint:` in `docker-compose.yml`.
2. **Erlang `.app.src` module expansion without `make`**: `erlang:28-slim` does not ship GNU `make`; when compiling `rpc/` directly via `erlc` in `Dockerfile.rpc`, expand the `%%MODULES%%` template placeholder in `workerd_rpc.app.src` into `ebin/workerd_rpc.app` explicitly.

---

## 7. Live AKS Multi-Pod Verification & `wrangler login` Learnings
1. **Azure Subscription RG Policy (`require-env-on-rg`)**: Our Azure subscription enforces an `env` tag on Resource Groups in addition to our mandatory swarm tags (`project=workerd-operator owner=harry ephemeral=true managed-by=swarm env=test`).
2. **Erlang Peer Discovery Must Be Asynchronous & PTR-Only**: In Kubernetes StatefulSets with headless Services, calling `net_adm:ping/1` synchronously inside `workerd_rpc_registry`'s `gen_server` loop on both PTR FQDN and raw Pod IP caused periodic 5–7s `gen_server` stalls (`Cannot get connection id`) when pinging non-matching IP node names. Moving peer discovery to an async `spawn_monitor` process and emitting ONLY the PTR FQDN when reverse DNS succeeds eliminated all stalls (verified 30/30 HTTP 200 across 2 discovery cycles on live AKS).
3. **`wrangler login` OAuth 2.0 + PKCE Custom Host Support**: `wrangler@4.171.1` natively supports custom plain-`http://` OAuth endpoints via `WRANGLER_AUTH_URL`, `WRANGLER_TOKEN_URL`, and `WRANGLER_REVOKE_URL` (default callback `http://localhost:8976/oauth/callback`, S256 PKCE, default client IDs `54d11594-84e4-41aa-b438-e81b8fa78ee7` and `4b2ea6cc-9421-4761-874b-ce550e0e3def`).
4. **Native `workerd` Queue `SendMetadata` Response**: `cloudflare/workerd:1.20261207.1` parses the HTTP 200 JSON from `POST /message` and `POST /batch` into `SendMetadata` and requires `metadata.metrics` (`{"ok":true,"metadata":{"metrics":{"backlogCount":N,"backlogBytes":B,"oldestMessageTimestamp":0}}}`) or throws `TypeError: Cannot initialize SendMetadata with required members`.

---

## 8. Live 3-POP Multi-Cluster Federation Verification Learnings
1. **3-POP Split-Vote Livelock on Sequential Peer Election**: In a 3-POP cluster (`pop-iad` prio 100, `pop-lhr` prio 90, `pop-nrt` prio 80), iterating election HTTP calls sequentially over alphabetically sorted peers caused both survivors to block on dead `pop-iad` for ~2.5s before contacting each other, expire their leases in exact lockstep, self-vote in the same term, and livelock indefinitely. Fixing `workerd_rpc_leader.erl` (`4a0ebb5`) to (a) fan out election & heartbeat calls in parallel, (b) apply randomized lease-expiry jitter and short split-vote retry backoff (`150..750ms`), and (c) allow an unelected candidate to yield its same-term self-vote to a strictly higher-priority peer resolved 3-POP crash failover cleanly in 11s (`pop-iad` -> `pop-lhr` on crash, clean rejoin on restart).
2. **End-to-End 3-POP Live Verification (`4a0ebb5`)**: Verified across 6 live Docker containers (`make multi-pop-up`):
   - **Tokenless `wrangler@4.171.1` OAuth 2.0 + PKCE**: `wrangler login` -> `whoami` -> `deploy` -> `logout` with zero `CLOUDFLARE_API_TOKEN`, plus automatic Worker version replication across `pop-iad`, `pop-lhr`, and `pop-nrt`.
   - **HLC + LWW CRDT KV & Tombstones**: `PUT` on `pop-iad`, `PUT` update on `pop-lhr`, and `DELETE` tombstone on `pop-nrt` converged identically across all 3 POPs with matching HLC `{ wall_ms, logical, pop_id }`.
   - **Pluggable Storage Backends**: Verified live R2 filesystem backing bucket attachment (`/data/r2/e2e-bucket/hello.txt` on disk) and live D1 SQL queries (`CREATE TABLE`/`INSERT`/`SELECT`).
   - **UI Envelope Unwrapping**: `/api/v1/storage/backends` nests backend maps under `backends` (or `storage_backends`), so the Web UI client unwraps `raw.backends ?? raw.storage_backends ?? raw` to display live Erlang RPC backend settings verbatim.

---

## 9. Phase 5 Live East+West Anycast, Kumo UI & Dual-Region Azure AKS Learnings
1. **Azure CLI Rejects `--attach-acr` Combined with `--no-wait` Under Managed Identity**: `az aks create --attach-acr <acr> --no-wait` fails immediately when default managed identity is enabled (`When --attach-acr and --enable-managed-identity are both specified, --no-wait is not allowed`). Fixed in `scripts/azure-east-west-up.sh` by launching the two `az aks create --attach-acr` commands concurrently as background shell jobs (`&` + `wait`) while Docker builds/pushes run in parallel, and defaulting `NODE_VM_SIZE=Standard_D2s_v3`.
2. **Dual-Region Transcontinental AKS E2E (`eastus2` ↔ `westus2`, `c86e796`)**: Verified on two brand-new ephemeral AKS clusters (`rg-workerd-ew-test-9ac5`): real Azure transcontinental RTT **67–68 ms**, `kv_lag_ms: 0`, `version_lag_ms: 0`, `version_parity: true`, `pop-us-east` elected Global Leader, `wrangler deploy` on East Coast spawning live `cloudflare/workerd` pods on **both** East and West Coast AKS clusters within 3s, HLC CRDT KV replication East→West with identical HLC timestamps, and verified `0` remaining tagged Azure resources post-teardown.
3. **Live-Only UI & API Integration Catches (No `?demo=1`)**: Testing the live 9-container East+West stack against real API responses surfaced 4 issues hidden by mock/demo fixtures:
   - Nested `storage_backends` objects (`{ backend, data_dir, sqlite3_available }`) in `/api/v1/clusters` caused React #31 crashes until normalized to strings in `ui/src/api/client.ts` (`03c3340`).
   - `/api/v1/storage/backends`, `/api/v1/resources/{kv,r2,d1}`, and `/api/v1/health` (`wrangler.api_base_url`) needed direct Erlang RPC discovery and `X-Forwarded-Host`/`PUBLIC_BASE_URL` preference so behind `anycast-router` the UI displays `http://localhost:8787/client/v4` and live Redis/Filesystem/SQLite resources (`dc1637d`).
