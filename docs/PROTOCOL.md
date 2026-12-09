# Wire Protocols & Shared Contracts (`workerd-operator`)

This document is the **authoritative interface specification** shared across `rpc/` (Erlang/OTP), `operator/` (Go), `api/` (Go), `ui/` (React/TS), and `deploy/` (K8s/Helm). All components MUST conform to these exact field names, endpoints, headers, and CRD schemas.

---

## 1. Environment Variables & Ports Matrix

| Component | Port(s) | Key Environment Variables |
| --- | --- | --- |
| **`workerd-rpc` (Erlang)** | `9090` (TCP JSON-RPC)<br>`8081` (HTTP/1.1 bridge) | `RPC_TCP_PORT=9090`<br>`RPC_HTTP_PORT=8081`<br>`RPC_AUTH_TOKEN=<shared-secret>` (optional; if set, checked via `X-Workerd-Operator-Token` or RPC `auth_token`) |
| **`workerd-operator` (Go)** | `8082` (Health/Metrics) | `OPERATOR_NAMESPACE=workerd-system`<br>`WORKERS_NAMESPACE=default` (empty = watch all namespaces)<br>`WORKERD_IMAGE=docker.io/cloudflare/workerd:1.20261207.1`<br>`RPC_TCP_ADDR=workerd-rpc.workerd-system.svc.cluster.local:9090`<br>`RPC_HTTP_ADDR=workerd-rpc.workerd-system.svc.cluster.local:8081`<br>`RPC_AUTH_TOKEN=<shared-secret>`<br>`PUBLIC_BASE_URL=http://localhost:8787`<br>`PUBLIC_DOMAIN=` (optional wildcard domain, e.g. `workers.example.com`) |
| **`workerd-api` (Go)** | `8787` (HTTP/WS) | `API_PORT=8787`<br>`API_TOKEN=<wrangler-bearer-token>` (default `dev-token` in dev)<br>`ACCOUNT_ID=default`<br>`ACCOUNT_NAME=workerd-operator`<br>`SUBDOMAIN=workerd-local`<br>`PUBLIC_BASE_URL=http://localhost:8787`<br>`PUBLIC_DOMAIN=` (optional wildcard domain)<br>`BACKEND_MODE=k8s` (`k8s` \| `memory`)<br>`WORKERS_NAMESPACE=default`<br>`OPERATOR_NAMESPACE=workerd-system`<br>`RPC_TCP_ADDR=workerd-rpc.workerd-system.svc.cluster.local:9090`<br>`RPC_HTTP_URL=http://workerd-rpc.workerd-system.svc.cluster.local:8081`<br>`RPC_AUTH_TOKEN=<shared-secret>`<br>`UI_DIST_DIR=/app/ui/dist` |
| **`workerd` Pod** | `8080` (Worker HTTP)<br>`8081` (Operator Health) | `WORKERD_SHUTDOWN_DELAY_MS=5000` |

---

## 2. Erlang RPC Protocol (`workerd_rpc`)

The Erlang/OTP RPC layer exposes **two transports** routed to the same internal dispatcher:

### 2.1 Transport A: Length-Prefixed TCP JSON-RPC (`:9090`)

Used by **Go Operator** (`operator/`) and **Go API** (`api/`) for persistent, low-latency control-plane RPC.

- **Framing:** `{packet, 4}` — 4-byte unsigned big-endian integer (`uint32`) payload length, followed by UTF-8 JSON bytes. Max frame size: `16 MiB`.
- **Request frame:**
  ```json
  {
    "id": "req-001",
    "method": "binding.register",
    "auth_token": "optional-shared-token",
    "params": { ... }
  }
  ```
- **Success response frame:**
  ```json
  {
    "id": "req-001",
    "ok": true,
    "result": { ... }
  }
  ```
- **Error response frame:**
  ```json
  {
    "id": "req-001",
    "ok": false,
    "error": {
      "code": "binding_not_found",
      "message": "Unknown custom binding type: foo"
    }
  }
  ```

### 2.2 RPC Methods (Shared across TCP `:9090` and `POST :8081/rpc/v1/call`)

| Method | Caller | `params` | `result` |
| --- | --- | --- | --- |
| `system.ping` | Any | `{}` | `{ "pong": true, "node": "workerd_rpc@...", "otp_release": "29", "uptime_ms": 12345 }` |
| `system.status` | API / UI | `{}` | `{ "node": "...", "otp_release": "29", "uptime_ms": 12345, "processes": 84, "registered_bindings": 4, "active_routes": 2, "tail_subscribers": 1 }` |
| `binding.register` | Operator | `{ "binding_type": "custom_redis", "namespace": "default", "provider": { "kind": "redis", "endpoint": "redis://...", "headers": {}, "secret": "", "timeout_ms": 5000, "default_config": {} }, "methods": ["get","set","del","incr"], "description": "..." }` | `{ "registered": true, "binding_type": "custom_redis", "namespace": "default" }` |
| `binding.unregister` | Operator | `{ "binding_type": "custom_redis", "namespace": "default" }` | `{ "unregistered": true }` |
| `binding.list` | API / UI | `{ "namespace": "" }` (empty = all) | `{ "bindings": [ { "binding_type": "...", "namespace": "...", "provider_kind": "...", "endpoint": "...", "methods": [...], "description": "...", "builtin": false } ] }` |
| `binding.invoke` | workerd / API / UI | `{ "worker": "my-worker", "namespace": "default", "binding_type": "custom_echo", "binding_name": "ECHO", "config": {}, "method": "echo", "args": ["hello"] }` | Arbitrary JSON value returned by provider (wrapped in `{ "ok": true, "result": <value> }`) |
| `route.upsert` | Operator | `{ "worker": "my-worker", "namespace": "default", "account_id": "default", "service_url": "http://worker-my-worker.default.svc.cluster.local:8080", "public_url": "http://.../w/my-worker", "version_id": "uuid", "ready": true }` | `{ "upserted": true }` |
| `route.delete` | Operator | `{ "worker": "my-worker", "namespace": "default" }` | `{ "deleted": true }` |
| `route.resolve` | API Gateway | `{ "worker": "my-worker" }` | `{ "found": true, "route": { "worker": "...", "namespace": "...", "service_url": "...", "public_url": "...", "version_id": "...", "ready": true } }` |
| `route.list` | API / UI | `{}` | `{ "routes": [ ... ] }` |
| `tail.publish` | workerd Tail Worker | `{ "worker": "my-worker", "namespace": "default", "events": [ <TraceItem>, ... ] }` | `{ "accepted": 1, "subscribers": 2 }` |
| `tail.history` | API / UI | `{ "worker": "my-worker", "limit": 50 }` | `{ "events": [ <TraceItem>, ... ] }` |

### 2.3 Transport B: HTTP/1.1 Bridge (`:8081`)

Used by `workerd` `ExternalServer` services, SSE tail consumers, and HTTP health checks.
Auth header (when `RPC_AUTH_TOKEN` is configured): `X-Workerd-Operator-Token: <token>`.

| Method & Path | Purpose | Request / Headers | Response |
| --- | --- | --- | --- |
| `GET /healthz` | Pod liveness/readiness | — | `200 { "ok": true, "node": "...", "otp_release": "..." }` |
| `POST /rpc/v1/call` | Generic RPC over HTTP | `{ "id": "...", "method": "...", "params": { ... } }` | `200 { "id": "...", "ok": true, "result": ... }` |
| `POST /rpc/v1/binding/invoke` | Custom binding call from `workerd` wrapped shim | Headers: `X-Worker-Name`, `X-Binding-Type`, `X-Binding-Name`<br>Body: `{ "worker", "namespace", "binding_type", "binding_name", "config", "method", "args" }` | `200 { "ok": true, "result": <any> }`<br>or `200 { "ok": false, "error": { "code": "...", "message": "..." } }` |
| `POST /rpc/v1/tail` | `workerd` `operator-tail` batch ingestion | `{ "worker": "demo", "namespace": "default", "events": [ <TraceItem> ] }` | `200 { "ok": true, "accepted": N }` |
| `GET /rpc/v1/tail/history/:worker?limit=50` | Recent tail events (ring buffer) | — | `200 { "ok": true, "events": [ <TraceItem> ] }` |
| `GET /rpc/v1/tail/stream/:worker` | Server-Sent Events (SSE) live tail stream | — | `200 text/event-stream`<br>`event: tail\ndata: <TraceItem JSON>\n\n`<br>(heartbeat comment `: keepalive\n\n` every 15s) |
| `GET /rpc/v1/kv/:key` | Native `workerd` `kvNamespace.get()` | Header: `X-KV-Namespace: <ns>` | `200` raw bytes (or `404` if missing) |
| `PUT /rpc/v1/kv/:key` | Native `workerd` `kvNamespace.put()` | Header: `X-KV-Namespace: <ns>`, query `?expiration_ttl=<secs>` | `200 {}` |
| `DELETE /rpc/v1/kv/:key` | Native `workerd` `kvNamespace.delete()` | Header: `X-KV-Namespace: <ns>` | `200 {}` |
| `GET /rpc/v1/kv` (or `GET /rpc/v1/kv/`) | Native `workerd` `kvNamespace.list()` | Header: `X-KV-Namespace: <ns>`, query `?prefix=&limit=&cursor=` | `200 { "keys": [{ "name": "..." }], "list_complete": true }` |
| `POST /rpc/v1/queue/message` | Native `workerd` `queue.send()` | Header: `X-Queue-Name: <q>`, `X-Msg-Fmt` | `200 { "ok": true }` |
| `POST /rpc/v1/queue/batch` | Native `workerd` `queue.sendBatch()` | Header: `X-Queue-Name: <q>` | `200 { "ok": true }` |

### 2.4 Built-In Erlang Custom Binding Providers

The Erlang RPC layer ships with these built-in providers (available immediately even before any external services are deployed, and configurable via `CustomBinding` CRs):

1. **`echo`** (`binding_type: "custom_echo"` or `provider.kind: "echo"`):
   - `ping()` -> `{ "pong": true, "node": "...", "timestamp_ms": ... }`
   - `echo(...args)` -> `{ "args": args, "worker": worker, "binding": binding_name, "config": config }`
   - `add(a, b)` -> `a + b`
   - `info()` -> `{ "worker": ..., "binding_name": ..., "binding_type": ..., "config": ..., "otp_release": ... }`
2. **`kv`** (`binding_type: "custom_kv"` or `provider.kind: "kv"`):
   - ETS-backed key-value store scoped by `namespace` + `config.prefix` (or `binding_name`):
   - `get(key)` -> value or `null`
   - `put(key, value, opts?)` -> `true` (supports `opts.ttl` in seconds)
   - `delete(key)` -> `true`
   - `incr(key, delta?)` -> new integer value
   - `list(prefix?)` -> array of keys
3. **`pubsub`** (`binding_type: "custom_pubsub"` or `provider.kind: "pubsub"`):
   - Erlang `pg` + ETS history pub/sub:
   - `publish(topic, payload)` -> `{ "published": true, "topic": topic, "seq": N }`
   - `history(topic, limit?)` -> array of `{ "seq", "timestamp_ms", "worker", "payload" }`
   - `topics()` -> array of active topic names
4. **`redis`** (`binding_type: "custom_redis"` or `provider.kind: "redis"`):
   - Real Redis RESP2 client over Erlang `gen_tcp` to `endpoint` (`redis://host:port` or `host:port`), with optional in-memory ETS fallback if `config.mode == "memory"` or `endpoint == "memory://"`.
   - Methods: `get(key)`, `set(key, value, ttlSec?)`, `del(key)`, `incr(key)`, `expire(key, ttlSec)`, `cmd(command, ...args)`.
5. **`http_service`** (`binding_type: "custom_http"` or `provider.kind: "http_service"`):
   - Generic webhook / microservice binding provider!
   - If `config.mode == "raw"` (or method is `get`/`post`/`put`/`delete`/`request`): sends HTTP request to `endpoint + path` with merged headers/auth and returns `{ status, headers, body }`.
   - Default RPC mode: sends `POST <endpoint>` with JSON `{ worker, namespace, binding_type, binding_name, config, method, args }` and unwraps `{ ok, result, error }` (or returns parsed JSON directly if `ok` field is absent).

---

## 3. Kubernetes CRD Schemas (`workerd.io/v1alpha1`)

### 3.1 `Worker` (`workers.workerd.io`, shortName `wk`, Namespaced)

```yaml
apiVersion: workerd.io/v1alpha1
kind: Worker
metadata:
  name: hello-worker
  namespace: default
  labels:
    workerd.io/account-id: default
    workerd.io/script-name: hello-worker
spec:
  accountId: default
  scriptName: hello-worker
  format: esm                       # "esm" | "sw"
  mainModule: index.js
  compatibilityDate: "2026-10-01"
  compatibilityFlags:
    - nodejs_compat
  replicas: 1
  image: ""                         # Optional; defaults to operator WORKERD_IMAGE
  subdomainEnabled: true
  tailEnabled: true
  activeVersionId: "a7c0659e-b091-48be-9f92-e6431e4ba565"
  bundleRef:
    configMapName: worker-bundle-hello-worker
    etag: "sha256-..."
  # Alternative to bundleRef for direct `kubectl apply`:
  inlineModules:
    - name: index.js
      type: esm                     # "esm" | "cjs" | "text" | "data" | "wasm" | "json"
      content: |
        export default {
          async fetch(request, env) {
            return new Response("hello");
          }
        }
  secretsRef:
    secretName: worker-secrets-hello-worker
  bindings:
    - name: APP_ENV
      type: plain_text
      text: production
    - name: CONFIG
      type: json
      json: '{"featureX":true}'
    - name: API_KEY
      type: secret_text             # Value loaded from secretsRef Secret[API_KEY]
    - name: MY_KV
      type: kv_namespace
      namespaceId: kv-default
    - name: OTHER_WORKER
      type: service
      service: other-worker
      entrypoint: default
    - name: ECHO
      type: custom_echo             # Matches CustomBinding.spec.bindingType or built-in type
      config:                       # Arbitrary JSON object from [[unsafe.bindings]]
        greeting: "hi from k8s"
  annotations:
    workers/last_deployed_from: wrangler
  resources:
    requests:
      cpu: 50m
      memory: 64Mi
    limits:
      cpu: 500m
      memory: 256Mi
status:
  phase: Ready                      # "Pending" | "Deploying" | "Ready" | "Failed"
  readyReplicas: 1
  desiredReplicas: 1
  observedGeneration: 1
  activeVersionId: "a7c0659e-b091-48be-9f92-e6431e4ba565"
  serviceName: worker-hello-worker
  serviceURL: "http://worker-hello-worker.default.svc.cluster.local:8080"
  publicURL: "http://localhost:8787/w/hello-worker"
  configHash: "sha256-..."
  message: "Deployment ready"
```

### 3.2 `CustomBinding` (`custombindings.workerd.io`, shortName `cb`, Namespaced)

```yaml
apiVersion: workerd.io/v1alpha1
kind: CustomBinding
metadata:
  name: custom-echo
  namespace: workerd-system
spec:
  bindingType: custom_echo          # Matches `type` in wrangler.toml [[unsafe.bindings]]
  description: "Built-in Erlang echo & diagnostic binding"
  provider:
    kind: echo                      # "echo" | "kv" | "pubsub" | "redis" | "http_service"
    endpoint: ""                    # Required for "redis" and "http_service"
    headers: {}                     # Optional HTTP headers for "http_service"
    secretRef:
      name: ""                      # Optional K8s Secret name
      key: ""                       # Optional key inside Secret
    timeoutMs: 5000
    defaultConfig: {}               # Merged under per-worker binding config
  methods:
    - ping
    - echo
    - add
    - info
  clientShim: ""                    # Optional custom ES module JS for workerd wrapped binding
status:
  registered: true
  phase: Ready                      # "Pending" | "Ready" | "Error"
  message: "Synced to Erlang RPC"
```

### 3.3 `WorkerdCluster` (`workerdclusters.workerd.io`, shortName `wc`, Namespaced)

```yaml
apiVersion: workerd.io/v1alpha1
kind: WorkerdCluster
metadata:
  name: default
  namespace: workerd-system
spec:
  defaultImage: "docker.io/cloudflare/workerd:1.20261207.1"
  rpcTcpAddress: "workerd-rpc.workerd-system.svc.cluster.local:9090"
  rpcHttpAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081"
  publicBaseURL: "http://localhost:8787"
  publicDomain: ""
  shutdownDelayMs: 5000
status:
  phase: Ready
  workerCount: 2
  customBindingCount: 3
```

---

## 4. `workerd` Cap'n Proto Config Generation Contract (`operator/`)

The Go operator generates `/etc/workerd/config.capnp` directly (no `capnp` binary needed) using verified `workerd` `v1.20261207.1` syntax ([WORKERD_SPEC.md](./WORKERD_SPEC.md)):

1. **Extension modules (`Config.extensions`)**:
   - Module name MUST be a valid non-`file:` URL scheme (e.g. `"workerd-operator:rpc-binding"`, or `"workerd-operator:binding-<type>"`) with **`internal = true`**.
   - Built-in `"workerd-operator:rpc-binding"` shim exports `default function(innerEnv)` returning a JS `Proxy` that invokes `innerEnv.rpc.fetch("http://erlang-rpc.internal/rpc/v1/binding/invoke", ...)` and unwraps `{ ok, result, error }`.
2. **Standard binding translation**:
   - `plain_text` -> `( name = "K", text = "..." )`
   - `secret_text` -> `( name = "K", text = "<resolved from Secret>" )` (stored inside rendered config `Secret`, NOT ConfigMap!)
   - `json` -> `( name = "K", json = "<escaped JSON>" )`
   - `service` -> adds `ExternalServer` service `"svc-<target>"` pointing to `worker-<target>.<ns>.svc.cluster.local:8080`, binds `( name = "K", service = "svc-<target>" )`
   - `kv_namespace` -> adds `ExternalServer` service `"kv-<idx>"` pointing to Erlang RPC `:8081` with `injectRequestHeaders = [(name = "X-KV-Namespace", value = "<id>"), (name = "X-Workerd-Operator-Token", value = "<token>")]` and wraps/routes to `/rpc/v1/kv` (Note: `workerd` `kvNamespace` sends `GET /<key>`, so Erlang HTTP bridge accepts BOTH `/rpc/v1/kv/<key>` AND `/<key>` when `X-KV-Namespace` header is present!)
   - `queue` -> adds `ExternalServer` service `"queue-<idx>"` pointing to Erlang RPC `:8081` with `injectRequestHeaders = [(name = "X-Queue-Name", value = "<queue>"), (name = "X-Workerd-Operator-Token", value = "<token>")]` (Erlang HTTP bridge accepts `/message` and `/batch` when `X-Queue-Name` header is present!)
   - **Any custom binding** (any `type` not in the built-in standard set above, or matching a `CustomBinding` CR) -> `( name = "K", wrapped = ( moduleName = "workerd-operator:rpc-binding" [or custom shim], innerBindings = [( name = "rpc", service = "erlang-rpc" ), ( name = "meta", json = "<escaped JSON {worker,namespace,bindingType,bindingName,config}>" )] ) )`!
3. **Health & Tail Services**:
   - `"operator-health"` on socket `*:8081` responds `200 application/json` `{"ok":true,"worker":"<name>","version":"<vid>"}` for K8s probes.
   - `"operator-tail"` attached via `tails = ["operator-tail"]` forwards `TraceItem` arrays to `POST http://erlang-rpc.internal/rpc/v1/tail` with `{ worker, namespace, events }`.
4. **Bundle Storage Convention (between `api/` and `operator/`)**:
   - Bundle `ConfigMap` name: `worker-bundle-<scriptName>` (or `worker-bundle-<scriptName>-<shortVer>`).
   - Annotation `workerd.io/module-types`: JSON map `{ "<moduleName>": "esm" | "cjs" | "text" | "data" | "wasm" | "json" }`.
   - Text modules (`esm`, `cjs`, `text`, `json`) are stored in `ConfigMap.data["<safeKey>"]` with manifest `workerd.io/module-files` mapping `<safeKey> -> <originalModuleName>` (handling slashes like `chunks/util.js` -> `chunks__util.js` safely for K8s ConfigMap key validation!).
   - Binary modules (`wasm`, `data`) are stored in `ConfigMap.binaryData["<safeKey>"]`.
   - Operator mounts the bundle at `/etc/workerd/modules/<safeKey>` and references `embed "/etc/workerd/modules/<safeKey>"` with `( name = "<originalModuleName>", ... )` in `config.capnp`!
   - Secrets are stored in Kubernetes `Secret` `worker-secrets-<scriptName>` with raw string keys matching secret names.

---

## 5. Wrangler v4 API Contract (`api/` -> `/client/v4/*`)

Full verified details are in [WRANGLER_API_SPEC.md](./WRANGLER_API_SPEC.md). Critical non-negotiable rules:

1. **Envelope**: Always `{ "success": bool, "errors": [{ "code": int, "message": string }], "messages": [], "result": <any>, "result_info"?: {...} }`.
2. **Error Code `10007`**: Return HTTP `404` with `errors: [{ "code": 10007, "message": "workers.api.error.script_not_found" }]` when a Worker does not exist on `GET .../services/:name`, `GET .../secrets`, `GET .../deployments`, `GET .../settings`.
3. **Account Intersection**: `GET /memberships` MUST return records whose `account.id` matches `GET /accounts`.
4. **Dual Deploy Path**:
   - 1st deploy / Service Worker: `PUT /accounts/:a/workers/scripts/:w`
   - 2nd+ ESM deploy: `POST /accounts/:a/workers/scripts/:w/versions` + `POST .../deployments` + `PATCH .../script-settings`
   - Always set `last_deployed_from: "wrangler"` in `ServiceMetadataRes`.
   - Preserve existing `secret_text` bindings when `keep_bindings` includes `"secret_text"`.
   - Return real cluster URL in `GET /accounts/:a/workers/workers/:w` (`subdomain.url`).
5. **Delete Prerequisites**: `GET /accounts/:a/storage/kv/namespaces` MUST return `200 []` (or list) alongside `references`, `tails/by-consumer/:w`, and `durable_objects/namespaces`.
6. **Tail WebSocket Quirk**: `WS /client/v4/tails/:tid` MUST negotiate `Sec-WebSocket-Protocol: trace-v1`, **accept unmasked client frames (`MASK=0`)**, reply to RFC 6455 Ping frames, and forward `TraceItem` JSON frames received from Erlang RPC (`GET /rpc/v1/tail/stream/:worker`).
7. **Custom Bindings**: Pass through any non-standard binding object from `metadata.bindings[]` (originating from `[[unsafe.bindings]]`) directly into `Worker.spec.bindings[]` with `type: binding.type` and all remaining keys placed in `config`. Parse optional `metadata.x_workerd_operator` (from `[unsafe.metadata]`) for `replicas`, `image`, etc.

---

## 6. Web UI REST & SSE Contract (`api/` -> `/api/v1/*`)

All responses use JSON (except SSE stream). Auth is optional on `/api/v1/*` if accessed locally, or accepts `Authorization: Bearer <API_TOKEN>` when configured.

| Method & Path | Description | Response JSON |
| --- | --- | --- |
| `GET /api/v1/health` | API + K8s + Erlang RPC health | `{ "status": "ok", "backend": "k8s", "rpc": { "connected": true, "node": "...", "otp_release": "29" }, "wrangler": { "api_base_url": "...", "account_id": "default", "subdomain": "..." } }` |
| `GET /api/v1/workers` | List all Workers | `{ "workers": [ { "name", "namespace", "format", "main_module", "compatibility_date", "phase", "replicas", "ready_replicas", "active_version_id", "service_url", "public_url", "bindings": [...], "secret_names": [...], "updated_at" } ] }` |
| `GET /api/v1/workers/:name` | Full Worker details | `{ "worker": { ...above, "modules": [{ "name", "type", "content" }], "versions": [...], "deployments": [...] } }` |
| `POST /api/v1/workers` | Create or update Worker from UI | Body: `{ "name", "code", "main_module"?, "compatibility_date"?, "bindings"?: [...], "replicas"?: 1 }`<br>Resp: `200 { "worker": ... }` |
| `DELETE /api/v1/workers/:name` | Delete Worker | `200 { "deleted": true }` |
| `POST /api/v1/workers/:name/invoke` | Proxy a test HTTP request to Worker | Body: `{ "method": "GET", "path": "/", "headers": {}, "body": "" }`<br>Resp: `200 { "status": 200, "headers": {}, "body": "...", "duration_ms": 12 }` |
| `GET /api/v1/workers/:name/secrets` | List secret names | `200 { "secrets": ["API_KEY"] }` |
| `PUT /api/v1/workers/:name/secrets/:key` | Upsert secret | Body: `{ "value": "..." }` -> `200 { "ok": true }` |
| `DELETE /api/v1/workers/:name/secrets/:key` | Delete secret | `200 { "deleted": true }` |
| `GET /api/v1/workers/:name/logs` | Recent tail events | `200 { "events": [ <TraceItem> ] }` |
| `GET /api/v1/workers/:name/logs/stream` | SSE live tail events | `text/event-stream` (`event: tail\ndata: <TraceItem>\n\n`) |
| `GET /api/v1/bindings` | List Custom Bindings (CRDs + Erlang built-ins) | `200 { "bindings": [ { "name", "namespace", "binding_type", "description", "provider_kind", "endpoint", "methods": [...], "registered": true, "builtin": bool } ] }` |
| `POST /api/v1/bindings` | Create `CustomBinding` CR | Body: `{ "name", "binding_type", "description", "provider_kind", "endpoint", "headers"?, "default_config"?, "methods"?: [...], "client_shim"? }`<br>Resp: `201 { "binding": ... }` |
| `DELETE /api/v1/bindings/:name` | Delete `CustomBinding` CR | `200 { "deleted": true }` |
| `POST /api/v1/bindings/:type/test` | Invoke Custom Binding via Erlang RPC | Body: `{ "method": "echo", "args": ["hello"], "config": {} }`<br>Resp: `200 { "ok": true, "result": ..., "duration_ms": 3 }` |
| `GET /api/v1/rpc/status` | Erlang RPC cluster telemetry | `200 { "connected": true, "status": { ...system.status }, "routes": [...] }` |

---

## 7. Complete Native Cloudflare Bindings Contract (Phase 4)

Every native Cloudflare Workers binding type is supported end-to-end across `wrangler.toml` -> `api/` -> `Worker` CRD -> `operator/` (`capnpgen`) -> `workerd` -> `rpc/` (Erlang/OTP):

### 7.1 Native Bindings Matrix

| Binding Type (`metadata.bindings[].type`) | `Worker.spec.bindings[]` Fields | `workerd` `config.capnp` Mapping | Erlang RPC Backend Endpoint(s) |
| --- | --- | --- | --- |
| `plain_text` | `name`, `text` | `( name = "K", text = "..." )` | In-isolate |
| `secret_text` | `name` (value in `secretsRef` Secret) | `( name = "K", text = "<secret>" )` (stored in `workerd-cfg-*` Secret) | In-isolate |
| `json` | `name`, `json` | `( name = "K", json = "..." )` | In-isolate |
| `data` / `data_blob` | `name`, `data` (base64) or `part` | `( name = "K", data = 0x"..." )` / `embed` | In-isolate |
| `text_blob` | `name`, `text` or `part` | `( name = "K", text = "..." )` / `embed` | In-isolate |
| `wasm_module` | `name`, `data` (base64) or `part` | `( name = "K", wasmModule = embed "..." )` (SW) or ESM `modules[].wasm` | In-isolate |
| `crypto_key` | `name`, `cryptoKey: { format, keyData, algorithm, extractable, usages }` | `( name = "K", cryptoKey = ( ... ) )` | In-isolate |
| `service` | `name`, `service`, `entrypoint?`, `props?` | `ExternalServer` to `worker-<service>.<ns>.svc.cluster.local:8080` with `injectRequestHeaders` (`X-Workerd-Entrypoint`, `X-Workerd-Props` base64 JSON) + `( name = "K", service = "svc-..." )` | Direct K8s Service HTTP |
| `kv_namespace` | `name`, `namespaceId` | Native `kvNamespace = "kv-<idx>"` (`ExternalServer` -> Erlang RPC with `X-KV-Namespace` + `X-Workerd-Binding-Namespace`) | `GET/PUT/DELETE /rpc/v1/kv/:ns/values/:key`, `GET /rpc/v1/kv/:ns/keys` (and root paths with header) |
| `durable_object_namespace` | `name`, `className`, `scriptName?`, `uniqueKey?`, `enableSql?` | Native `durableObjectNamespace = ( className = "..." )` + `durableObjectNamespaces = [...]` + `durableObjectStorage = (inMemory = void)` **OR** when `config.backend == "rpc"` (or cross-worker DO), internal wrapped shim `"workerd-operator:do-binding"` (`idFromName`, `idFromString`, `newUniqueId`, `get(id).fetch()`) backed by Erlang DO coordinator (`workerd_rpc_do`) for cluster-wide locks, persistent state, & alarms! | `POST /rpc/v1/do/:ns/:id/storage/{get,put,delete,list,alarm}` + `POST /rpc/v1/do/:ns/:id/lock` + `POST /rpc/v1/do/:ns/:id/fetch` |
| `r2_bucket` | `name`, `bucketName`, `jurisdiction?` | Internal wrapped shim `"workerd-operator:r2-binding"` implementing Cloudflare `R2Bucket` API (`get`, `head`, `put`, `delete`, `list`, `createMultipartUpload`) -> Erlang RPC (`workerd_rpc_r2`) backed by ETS/disk (or S3-compatible endpoint if configured)! | `GET/HEAD/PUT/DELETE /rpc/v1/r2/:bucket/objects/:key`, `GET /rpc/v1/r2/:bucket/objects?prefix=&cursor=&limit=` |
| `d1` | `name`, `databaseId`, `databaseName?` | Internal wrapped shim `"workerd-operator:d1-binding"` implementing Cloudflare `D1Database` API (`prepare(sql).bind(...).first()/all()/run()/raw()`, `batch([...])`, `exec(sql)`) -> Erlang RPC (`workerd_rpc_d1`) SQL engine! | `POST /rpc/v1/d1/:db/query`, `POST /rpc/v1/d1/:db/batch`, `POST /rpc/v1/d1/:db/exec` |
| `queue` | `name`, `queueName`, `deliveryDelay?` | Native `queue = "queue-<idx>"` (`ExternalServer` -> Erlang RPC with `X-Queue-Name`) for producers; consumer workers declared in `Worker.spec.queues.consumers[]` receive batch dispatches from Erlang `workerd_rpc_queue` (`POST http://worker-<name>:8080/__workerd_queue` with `X-Workerd-Queue-Batch: true`, wrapped in an internal queue-adapter shim calling `export default.queue(batch, env, ctx)`!). | `POST /rpc/v1/queue/:queue/messages`, `POST /rpc/v1/queue/message`, `POST /rpc/v1/queue/batch`, `GET /rpc/v1/queue/:queue/stats` |
| `analytics_engine` | `name`, `dataset` | Internal wrapped shim `"workerd-operator:analytics-binding"` implementing `writeDataPoint({ blobs, doubles, indexes })` -> Erlang RPC (`workerd_rpc_analytics`) time-series ETS store + query endpoint! | `POST /rpc/v1/analytics/:dataset/write`, `GET /rpc/v1/analytics/:dataset/query?limit=&index=` |
| `hyperdrive` | `name`, `id`, `config: { connectionString, database, user, password, host, port, scheme }` | Native `hyperdrive = ( designator = "hd-<idx>", database = "...", user = "...", password = "...", scheme = "..." )` OR wrapped shim `"workerd-operator:hyperdrive-binding"` exposing `{ connectionString, host, port, user, password, database }`! | `GET /rpc/v1/hyperdrive/:id` (or in-isolate config) |
| `ratelimit` | `name`, `namespaceId`, `simple: { limit, period }` | Internal wrapped shim `"workerd-operator:ratelimit-binding"` implementing `async limit({ key }) -> { success: boolean }` -> Erlang RPC (`workerd_rpc_ratelimit`) sliding/fixed-window counter! | `POST /rpc/v1/ratelimit/:ns/check` (`{ key, limit, period }`) -> `{ ok: true, result: { success: bool, remaining: int, reset_at_ms: int } }` |
| `assets` | `name`, `directory` / `assetConfigMap` | Internal wrapped shim `"workerd-operator:assets-binding"` (or `workerd` `DiskDirectory` service) exposing `fetch(request)` serving static assets mounted at `/etc/workerd/assets/` (or from Erlang RPC asset store)! | Local disk / `GET /rpc/v1/assets/:worker/*` |
| `triggers.crons` | `Worker.spec.crons: ["*/5 * * * *"]` | Erlang RPC `workerd_rpc_cron` scheduler (leader-only!) ticks every minute, matches standard 5-field cron expressions, and dispatches `POST http://worker-<name>:8080/__workerd_cron` with `{ cron, scheduledTime }` to trigger the Worker's `scheduled(controller, env, ctx)` handler! | TCP/HTTP `cron.upsert` / `cron.list` / `cron.trigger` |
| Custom (`[[unsafe.bindings]]` / `CustomBinding`) | `name`, `type`, `config` | `wrapped` binding `"workerd-operator:rpc-binding"` (or CRD `clientShim`) -> `POST /rpc/v1/binding/invoke` | `POST /rpc/v1/binding/invoke` |

### 7.2 Wrangler Provisioning / Metadata Endpoints Needed for Native Bindings (`api/`)
To ensure `wrangler deploy` succeeds seamlessly when users configure D1, R2, KV, Queues, Durable Objects, Hyperdrive, Analytics Engine, Rate Limits, Assets, or Crons in `wrangler.toml`:
- `GET /accounts/:a/d1/database` & `GET /accounts/:a/d1/database/:id` -> returns D1 database metadata `{ uuid, name, version: "production" }`.
- `GET /accounts/:a/r2/buckets` & `GET/PUT /accounts/:a/r2/buckets/:bucket` -> returns `{ name, creation_date }`.
- `GET/POST /accounts/:a/storage/kv/namespaces` -> lists/creates KV namespaces `{ id, title }`.
- `GET/POST /accounts/:a/queues` & `GET /accounts/:a/queues/:id` & `POST /accounts/:a/queues/:id/consumers` -> manages queues & consumers.
- `PUT/GET /accounts/:a/workers/scripts/:w/schedules` -> stores/lists `[triggers] crons` and syncs to `Worker.spec.crons` + Erlang RPC `cron.upsert`.
- `POST /accounts/:a/workers/scripts/:w/assets-upload-session` & `POST /accounts/:a/workers/assets/upload` -> accepts static asset uploads for `[assets]`.

### 7.3 Pluggable Storage Backends Contract (`WorkerdCluster.spec.storage`)

All stateful bindings support operator-configurable storage backends:

| Service | Env Vars (`workerd-rpc`) | Supported Backends | Notes |
| --- | --- | --- | --- |
| **KV** | `KV_BACKEND=ets\|redis`, `KV_REDIS_URL` | `ets` (default), `redis` | Both preserve full HLC + LWW CRDT + tombstone multi-POP replication. |
| **R2** | `R2_BACKEND=s3\|filesystem\|memory`, `R2_REQUIRE_BACKING_BUCKET=true\|false`, `R2_DATA_DIR=/data/r2`, `R2_S3_ENDPOINT`, `R2_S3_REGION`, `R2_S3_BUCKET`, `R2_S3_ACCESS_KEY_ID`, `R2_S3_SECRET_ACCESS_KEY` | `s3` (AWS SigV4 for S3/MinIO/GCS/R2), `filesystem` (PVC), `memory` (dev only) | When `R2_REQUIRE_BACKING_BUCKET=true` and no default/per-bucket backing is attached, ops return error `"R2 bucket '<name>' has no backing bucket configured; attach an S3/MinIO/filesystem backing bucket via WorkerdCluster CRD, Helm, or the Web UI"`. |
| **D1** | `D1_BACKEND=sqlite\|memory`, `D1_DATA_DIR=/data/d1` | `sqlite` (`.sqlite` files on PVC), `memory` (ETS SQL fallback) | Falls back cleanly to ETS SQL if `sqlite3` CLI is unavailable. |
| **Durable Objects** | `DO_BACKEND=ets\|redis\|filesystem`, `DO_DATA_DIR=/data/do` | `ets`, `redis`, `filesystem` | Cluster-wide locks, storage, and alarms. |
| **Queues** | `QUEUE_BACKEND=ets\|redis` | `ets`, `redis` | Leader-only consumer batch dispatch + DLQ. |

**RPC & REST Endpoints:**
- **TCP RPC (`rpc/`):** `r2.configure_bucket` (`{ bucket, provider: "s3"|"filesystem"|"memory", endpoint?, region?, backing_bucket?, prefix?, access_key_id?, secret_access_key?, path? }`), `r2.get_backing` (`{ bucket }`), `storage.backends` (also included in `system.status` / `pop.status`).
- **HTTP Bridge (`rpc/` `:8081`):** `POST/GET /rpc/v1/r2/:bucket/backing`, `GET /rpc/v1/storage/backends`.
- **Web UI API (`api/` `:8787`):** `GET /api/v1/storage/backends`, `GET/POST /api/v1/resources/r2/:bucket/backing`.

---

## 8. `wrangler login` OAuth 2.0 + PKCE Contract (`api/`)

Implemented in `api/` on the same HTTP server (`:8787`), wired directly to the unified internal Auth store (Section 9):

| Method & Path | Purpose | Wire Format |
| --- | --- | --- |
| `GET /oauth2/auth` | Authorization + Login/Consent UI | Query: `response_type=code`, `client_id`, `redirect_uri`, `scope`, `state`, `code_challenge`, `code_challenge_method=S256`.<br>• If user has no active session cookie, renders login form (local username/password + configured OIDC/Okta & SAML SSO buttons) preserving OAuth params.<br>• Once authenticated, renders clean Consent page ("Authorize Wrangler CLI" + requested scopes + Approve/Deny buttons).<br>• Also supports `POST /oauth2/auth` form submission (`action=approve\|deny`, `csrf_token`).<br>• On approve: redirects `302` to `${redirect_uri}?code=<single-use-code>&state=<state>`.<br>• On deny: redirects `302` to `${redirect_uri}?error=access_denied&state=<state>`. |
| `POST /oauth2/token` | Code & Refresh Token Exchange | `application/x-www-form-urlencoded`:<br>• `grant_type=authorization_code`: validates `code` (TTL 5m, single-use), `redirect_uri`, `client_id`, and PKCE S256 (`base64url_nopad(sha256(code_verifier)) == code_challenge`).<br>• `grant_type=refresh_token`: validates active `refresh_token`, rotates/issues new `access_token`.<br>• Returns `200`: `{ "access_token": "wkd_oa_...", "token_type": "Bearer", "expires_in": 3600, "refresh_token": "wkd_rt_...", "scope": "..." }`. |
| `POST /oauth2/revoke` | Token Revocation (`wrangler logout`) | `application/x-www-form-urlencoded`: `client_id`, `token_type_hint`, `token`. Revokes refresh + linked access tokens. Returns `200 {}`. |

- Accepted `client_id` values: `"54d11594-84e4-41aa-b438-e81b8fa78ee7"` (Wrangler prod), `"4b2ea6cc-9421-4761-874b-ce550e0e3def"` (Wrangler staging), plus any custom `OAUTH_ALLOWED_CLIENT_IDS`.
- Allowed `redirect_uri` prefixes: `http://localhost:`, `http://127.0.0.1:`, `http://[::1]:` (callback port `8976` or custom `--callback-port`).
- Tokens issued by `/oauth2/token` are accepted as `Authorization: Bearer <access_token>` on ALL `/client/v4/*` and `/api/v1/*` endpoints, and `GET /client/v4/user` returns the authenticated user's real `id` and `email`!

---

## 9. Web UI Internal Auth, OIDC/Okta & SAML 2.0 Contract (`api/` + `ui/`)

### 9.1 Auth Modes & Roles
- **Roles:** `admin` (full control including users, auth config, POPs, bindings, workers), `developer` (deploy/manage workers, secrets, bindings), `viewer` (read-only dashboard, logs, status).
- **Backward-compatible dev mode (`AUTH_ENABLED=false` default for local unit tests, `AUTH_ENABLED=true` optional/configurable, plus `API_TOKEN` static admin token always honored on `/client/v4/*` and `/api/v1/*` for CI/automation):**
  - Default bootstrap admin configured via `AUTH_ADMIN_USER` (default `admin`), `AUTH_ADMIN_EMAIL` (default `admin@workerd.local`), `AUTH_ADMIN_PASSWORD` (default `admin` in dev; auto-generated or from K8s Secret in prod).
  - Passwords hashed using **scrypt** or **PBKDF2-SHA256** (Go `crypto` stdlib/x/crypto, per-user random salt, constant-time compare).
  - Sessions stored server-side (in-memory or K8s Secret / Erlang RPC) and delivered via `HttpOnly; SameSite=Lax; Path=/` cookie `workerd_session` (plus `Secure` when HTTPS).
- **OIDC / OAuth2 Provider (Okta, Keycloak, Auth0, Google, Entra ID):**
  - Configured via env vars (`OIDC_ENABLED=true`, `OIDC_NAME=Okta`, `OIDC_ISSUER_URL`, `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET`, `OIDC_REDIRECT_URL`, `OIDC_SCOPES="openid profile email groups"`, `OIDC_GROUPS_CLAIM=groups`, `OIDC_ADMIN_GROUPS="workerd-admins"`, `OIDC_DEV_GROUPS="workerd-devs"`).
  - Supports `.well-known/openid-configuration` discovery, PKCE S256, `state` + `nonce` CSRF validation, ID token / UserInfo email+name+groups extraction, and automatic role mapping.
- **SAML 2.0 Service Provider (Okta, Microsoft Entra ID, generic SAML 2.0 IdP):**
  - Configured via env vars (`SAML_ENABLED=true`, `SAML_NAME="Okta SAML"`, `SAML_ENTITY_ID`, `SAML_ACS_URL`, `SAML_IDP_SSO_URL`, `SAML_IDP_CERT_PEM` or `SAML_IDP_METADATA_URL`, `SAML_GROUPS_ATTR=groups`, `SAML_ADMIN_GROUPS="workerd-admins"`).
  - Serves valid SAML 2.0 SP Metadata XML at `GET /auth/saml/metadata`.
  - `GET /auth/saml/login` generates signed/deflated `AuthnRequest` (`HTTP-Redirect` binding) with `RelayState` (preserving return URL or `/oauth2/auth` flow).
  - `POST /auth/saml/acs` parses base64 `SAMLResponse`, validates **XML Digital Signature (RSA-SHA256/SHA1) against the configured IdP X.509 certificate**, checks `NotBefore`/`NotOnOrAfter`/`InResponseTo`/`Audience`, extracts `NameID` (email) + `AttributeStatement` (`email`, `name`, `groups`), maps role, issues session cookie, and redirects to `RelayState` (or `/`).

### 9.2 Auth REST Endpoints

| Method & Path | Auth Required | Request / Response |
| --- | --- | --- |
| `GET /api/v1/auth/providers` | Public | `{ "auth_enabled": bool, "local": true, "oidc": { "enabled": bool, "name": "Okta", "login_url": "/auth/oidc/login" }, "saml": { "enabled": bool, "name": "Okta SAML", "login_url": "/auth/saml/login", "metadata_url": "/auth/saml/metadata" }, "wrangler_oauth": { "auth_url": "...", "token_url": "...", "revoke_url": "..." } }` |
| `GET /api/v1/auth/me` | Optional | If authenticated: `200 { "authenticated": true, "auth_enabled": bool, "user": { "id", "username", "email", "display_name", "role", "provider", "groups": [...] } }`<br>If unauthenticated (when `auth_enabled: true`): `200 { "authenticated": false, "auth_enabled": true, "user": null }` |
| `POST /api/v1/auth/login` | Public | Body: `{ "username": "admin", "password": "..." }` -> sets `workerd_session` cookie + returns `200 { "user": {...} }` (`401` on invalid credentials) |
| `POST /api/v1/auth/logout` | Session | Clears `workerd_session` cookie & invalidates session -> `200 { "ok": true }` |
| `GET /api/v1/auth/users` | `admin` | `{ "users": [ { "id", "username", "email", "display_name", "role", "provider", "created_at" } ] }` |
| `POST /api/v1/auth/users` | `admin` | Body: `{ "username", "email", "display_name", "password", "role" }` -> `201 { "user": {...} }` |
| `PATCH /api/v1/auth/users/:id` | `admin` | Body: `{ "role"?, "display_name"?, "password"? }` -> `200 { "user": {...} }` |
| `DELETE /api/v1/auth/users/:id` | `admin` | `200 { "deleted": true }` |
| `GET /api/v1/auth/tokens` | Authenticated | `{ "tokens": [ { "id", "name", "prefix", "role", "created_at", "expires_at", "last_used_at" } ] }` |
| `POST /api/v1/auth/tokens` | Authenticated | Body: `{ "name": "ci-deploy", "expires_in_days"?: 90 }` -> `201 { "token": { ...metadata }, "secret": "wkd_pat_..." }` (plaintext returned once!) |
| `DELETE /api/v1/auth/tokens/:id` | Authenticated | `200 { "deleted": true }` |
| `GET /auth/oidc/login` | Public | Query: `?next=/` -> `302` redirect to OIDC IdP authorization endpoint with PKCE + state + nonce |
| `GET /auth/oidc/callback` | Public | Exchanges code -> verifies ID token/UserInfo -> sets `workerd_session` -> `302` to `next` |
| `GET /auth/saml/metadata` | Public | `200 application/samlmetadata+xml` (SAML 2.0 SP EntityDescriptor) |
| `GET /auth/saml/login` | Public | Query: `?next=/` -> `302` redirect to IdP SSO URL with `SAMLRequest` + `RelayState` |
| `POST /auth/saml/acs` | Public | `application/x-www-form-urlencoded` (`SAMLResponse`, `RelayState`) -> verifies X.509 XML signature -> sets `workerd_session` -> `302` |

---

## 10. POP Architecture, Automated Leader Election & Multi-Cluster Federation (Phase 4)

Each Kubernetes cluster running `workerd-operator` acts as a **Point of Presence (POP)**. Multiple POPs federate over WAN-friendly authenticated HTTP/JSON (`/rpc/v1/federation/*`) to share Worker deployments and eventually-consistent KV state while running automatic leader election at both the intra-POP and inter-POP levels!

### 10.1 `WorkerdCluster` CRD Extensions (`spec.pop` & `spec.federation`)

```yaml
apiVersion: workerd.io/v1alpha1
kind: WorkerdCluster
metadata:
  name: default
  namespace: workerd-system
spec:
  defaultImage: "docker.io/cloudflare/workerd:1.20261207.1"
  rpcTcpAddress: "workerd-rpc.workerd-system.svc.cluster.local:9090"
  rpcHttpAddress: "workerd-rpc.workerd-system.svc.cluster.local:8081"
  publicBaseURL: "https://pop-east.example.com"
  pop:
    id: "pop-east"                  # Unique POP identifier (env: POP_ID)
    region: "us-east"               # Region label (env: POP_REGION)
    priority: 100                   # Higher priority preferred for Global Leader tie-breaking (env: POP_PRIORITY)
    publicURL: "https://pop-east.example.com"
  federation:
    enabled: true                   # env: FEDERATION_ENABLED
    sharedSecretRef:
      name: workerd-federation-secret
      key: token                    # env: FEDERATION_TOKEN (header: X-Workerd-Federation-Token)
    syncIntervalSeconds: 5          # env: FEDERATION_SYNC_INTERVAL_SEC
    leaseDurationSeconds: 15        # env: FEDERATION_LEASE_TTL_SEC
    peers:
      - id: "pop-west"
        region: "us-west"
        endpoint: "https://pop-west-rpc.example.com:8081"  # Peer's Erlang RPC HTTP bridge (or API /rpc/v1/federation proxy)
        priority: 90
status:
  phase: Ready
  popId: "pop-east"
  region: "us-east"
  localLeader: "workerd_rpc@workerd-rpc-0..."
  globalLeaderPop: "pop-east"
  globalLeaderTerm: 4
  isGlobalLeader: true
  connectedPeers: 1
  replicatedVersions: 3
```

### 10.2 Automated Two-Tier Leader Election

1. **Tier 1 — Intra-POP Leader Election (within each K8s cluster):**
   - **Go Operator:** Standard Kubernetes `controller-runtime` Lease leader election (`--leader-elect=true`, Lease `workerd-operator-leader` in `workerd-system`) so multiple operator replicas fail over cleanly.
   - **Erlang RPC (`workerd_rpc_leader`):** Deterministic Raft/Bully-style leader election across all connected Erlang StatefulSet pods in the POP (monitored via `net_kernel:monitor_nodes(true)` + `pg` group `{workerd_rpc_pg, pop_leaders}`).
     - Elects the lowest-lexicographic active node (or highest configured node priority) with a monotonic `local_term`; automatic sub-second failover on `nodedown`.
     - Only the local POP leader runs cron triggers (`workerd_rpc_cron`), initiates outbound federation syncs, and participates in inter-POP Global Leader election!
2. **Tier 2 — Inter-POP Global Leader Election (across federated Kubernetes clusters):**
   - Runs across POPs over `/rpc/v1/federation/heartbeat` & `/rpc/v1/federation/election` (using `X-Workerd-Federation-Token`).
   - State tracked per POP: `{ global_leader_pop, term, priority, lease_expires_at_ms, last_heartbeat_ms }`.
   - **Election & Failover rules:**
     - While the current Global Leader sends periodic heartbeats (`POST /rpc/v1/federation/heartbeat` every `syncIntervalSeconds`, default `5s`), followers renew `lease_expires_at_ms = now + leaseDurationSeconds` (default `15s`).
     - If a POP's lease expires (no heartbeat from Global Leader within `leaseDurationSeconds`, e.g., leader POP dies or partitions), the POP increments `term = term + 1` and broadcasts `POST /rpc/v1/federation/election` (`{ candidate_pop, term, priority, region, endpoint }`) to all configured peers.
     - Peers vote `granted: true` if `req.term > current_term` OR (`req.term == current_term` and higher `priority`, tie-broken by lexicographically smaller `pop_id`).
     - Upon receiving majority votes (including self: `votes >= floor(total_pops / 2) + 1`, or immediately if `total_pops == 1`), the candidate becomes Global Leader and immediately broadcasts a heartbeat!
     - Manual step-down / failover test supported via `POST /api/v1/pop/failover` (calls RPC `leader.step_down`, triggering immediate re-election to the next healthy POP!).

### 10.3 Shared Worker Version Replication Across POPs

When a developer deploys a Worker (`wrangler deploy` or Web UI) to **ANY** POP:
1. `api/` saves the Worker bundle + metadata locally AND publishes the immutable `WorkerVersion` envelope to Erlang RPC (`version.publish`):
   ```json
   {
     "script_name": "hello-worker",
     "namespace": "default",
     "account_id": "default",
     "version_id": "uuid-v4",
     "format": "esm",
     "main_module": "index.js",
     "compatibility_date": "2026-10-01",
     "compatibility_flags": ["nodejs_compat"],
     "modules": [{ "name": "index.js", "type": "esm", "content_b64": "..." }],
     "bindings": [ ... ],
     "replicas": 1,
     "crons": [],
     "origin_pop": "pop-east",
     "hlc": { "wall_ms": 1765220000000, "logical": 0, "pop_id": "pop-east" },
     "deleted": false
   }
   ```
2. Erlang RPC (`workerd_rpc_federation`) stores the version in ETS and pushes it immediately to all peer POPs via `POST <peer>/rpc/v1/federation/versions/replicate` (and reconciles any missed versions via periodic digest anti-entropy `POST <peer>/rpc/v1/federation/versions/sync`).
3. On each peer POP, its local **Go Operator** polls/subscribes via TCP RPC (`version.list_replicated`) and automatically reconciles any newer replicated `WorkerVersion` (comparing `hlc` / `version_id`) into a local `ConfigMap` + `Worker` CR, spawning local `workerd` pods in that POP! Deletions replicate as tombstones (`deleted: true` with newer `hlc`).

### 10.4 Eventually-Consistent KV Across POPs (HLC + LWW CRDT + Tombstones)

- Every KV mutation (`put` or `delete`) in `workerd_rpc_registry` is stamped with a **Hybrid Logical Clock (HLC)**:
  `hlc = { wall_ms: integer, logical: integer, pop_id: binary }`.
- **Conflict Resolution (LWW CRDT):** Total order `(wall_ms, logical, pop_id)` — strictly deterministic, commutative, associative, and idempotent across all POPs!
- **Deletions:** Stored as **tombstones** (`{ deleted: true, hlc, expires_at_ms: now + 86400_000 }`) so deletes propagate cleanly and never resurrect stale values from lagging POPs.
- **Replication:**
  - **Eager push:** Mutations asynchronously push batched deltas to peers via `POST <peer>/rpc/v1/federation/kv/replicate`.
  - **Anti-entropy pull/push:** Every `syncIntervalSeconds`, the local POP leader exchanges per-namespace Merkle/version digests via `POST <peer>/rpc/v1/federation/kv/sync` so partitioned POPs converge automatically upon reconnection!

### 10.5 Federation HTTP Endpoints (`rpc/` `:8081` & proxied by `api/` `:8787`)

Header required when `FEDERATION_TOKEN` is configured: `X-Workerd-Federation-Token: <token>`.

| Method & Path | Purpose |
| --- | --- |
| `GET /rpc/v1/federation/status` | Full POP identity, local & global leader status, term, peers health/latency, replicated version count, KV CRDT stats |
| `POST /rpc/v1/federation/heartbeat` | Global Leader lease renewal (`{ leader_pop, term, priority, region, lease_ttl_ms, timestamp_ms }`) |
| `POST /rpc/v1/federation/election` | Global Leader vote request (`{ candidate_pop, term, priority, region }`) -> `{ term, vote_granted, voter_pop }` |
| `POST /rpc/v1/federation/kv/replicate` | Eager push of HLC-stamped KV entries/tombstones -> `{ applied, skipped }` |
| `POST /rpc/v1/federation/kv/sync` | Anti-entropy exchange (`{ since_hlc_map, entries }`) -> `{ entries, applied }` |
| `POST /rpc/v1/federation/versions/replicate` | Eager push of `WorkerVersion` envelope(s) -> `{ applied, skipped }` |
| `POST /rpc/v1/federation/versions/sync` | Digest sync (`{ digests: { script: { version_id, hlc } } }`) -> `{ missing_versions: [...] }` |

### 10.6 TCP RPC (`:9090`) & Web UI (`/api/v1/pop/*`) Multi-POP Contracts

- **TCP RPC Methods (`rpc/`):**
  - `pop.status` -> `{ pop_id, region, priority, public_url, local_leader, is_local_leader, local_term, global_leader_pop, is_global_leader, global_term, lease_expires_at_ms, peers: [{ id, region, endpoint, priority, status, latency_ms, last_seen_ms, is_global_leader }], kv_stats: { entries, tombstones, sync_count }, version_count }`
  - `pop.configure` -> updates POP & federation peers dynamically from Go Operator (`WorkerdClusterReconciler`)!
  - `leader.step_down` -> triggers immediate leader step-down / failover re-election!
  - `version.publish` -> stores & replicates a `WorkerVersion` envelope across POPs.
  - `version.list_replicated` -> returns latest replicated `WorkerVersion` envelopes (for Go Operator reconciliation).
- **Web UI REST Endpoints (`api/`):**
  - `GET /api/v1/pop/status` -> returns `pop.status` (full POP topology, local & global leader, peers, KV & version sync status).
  - `GET /api/v1/pop/peers` -> lists federated peers and live health/RTT.
  - `POST /api/v1/pop/peers` / `DELETE /api/v1/pop/peers/:id` -> register/remove federation peer (`admin`).
  - `POST /api/v1/pop/sync` -> triggers immediate on-demand KV + Worker Version anti-entropy sync across peers (`admin`).
  - `POST /api/v1/pop/failover` -> triggers Global Leader step-down / failover re-election (`admin`).
  - `GET /api/v1/pop/versions` -> lists globally replicated Worker versions with origin POP and HLC timestamps.

---

## 11. Phase 6: Custom Domains & Custom Routes Contract

Workers can bind arbitrary custom hostnames (with optional Kubernetes TLS Secrets) and Cloudflare-compatible wildcard URL routes.

### 11.1 `Worker` CRD Schema Additions (`spec.customDomains` & `spec.routes`)

```yaml
apiVersion: workerd.io/v1alpha1
kind: Worker
metadata:
  name: api-gateway
  namespace: default
spec:
  # ... existing fields ...
  customDomains:
    - hostname: "api.acme.example.com"     # Exact FQDN (lowercase, no scheme/port)
      zoneName: "acme.example.com"         # Optional DNS zone label
      tlsSecretRef: "acme-api-tls"         # Optional K8s kubernetes.io/tls Secret for Ingress/TLS termination
      overrideExistingDNS: false           # Mirrors Cloudflare custom_domain override flag
  routes:
    - pattern: "acme.example.com/api/v1/*" # Cloudflare Workers route pattern (supports host & path wildcards)
      zoneName: "acme.example.com"         # Optional DNS zone name
      priority: 100                        # Lower number = higher priority (default: 100)
      customDomain: false                  # True when originated from Wrangler custom_domain=true
```

### 11.2 Edge Gateway & Anycast Matching Precedence

`api/internal/gateway` (and `api/internal/anycast`) resolves every incoming HTTP request using strict deterministic precedence:

1. **Exact Custom Domain (`spec.customDomains[].hostname`)**: Matches `strings.ToLower(stripPort(r.Host))` against registered custom domains. Sets `X-Workerd-Route-Match: custom-domain:<hostname>`.
2. **Custom Route Pattern (`spec.routes[].pattern`)**: Matches `host + path` against wildcard route patterns (e.g., `api.example.com/v1/*`, `*.example.com/app/*`, `*example.com/*`). Patterns are evaluated in order of:
   - Ascending `priority` (lower integer wins; default `100`)
   - Descending specificity (exact host > wildcard host; longer literal path prefix > shorter prefix)
   - Sets `X-Workerd-Route-Match: route:<pattern>`.
3. **Worker Subdomain (`<worker>.<primaryDomain>`)**: Standard `*.edge.workerd.local` host routing.
4. **Path Prefix (`/w/<worker>/*`)**: Direct gateway path routing (works with bare IP / `localhost:8787`).

### 11.3 Erlang RPC, Wrangler & Management Sync

- **Erlang RPC (`workerd_rpc_registry` & `workerd_rpc_dispatch`)**:
  - `domain.upsert` (`{ worker, namespace, hostname, zone_name, tls_secret_ref, override_existing_dns }`) -> rejects duplicate hostnames owned by another worker unless `override_existing_dns: true`.
  - `domain.delete` (`{ worker, hostname }`), `domain.list` (`{ worker? }`).
  - `route_pattern.upsert` (`{ id, worker, namespace, pattern, zone_name, priority, custom_domain }`), `route_pattern.delete` (`{ worker, id?, pattern? }`), `route_pattern.list` (`{ worker? }`).
  - Both custom domains and route patterns replicate alongside Worker versions across federated POPs.
- **Wrangler v4 API (`api/internal/wrangler`)**:
  - `PUT /client/v4/accounts/:a/workers/domains/records` (attach custom domain), `GET .../workers/domains/records` (list), `DELETE .../workers/domains/records/:id`.
  - `POST /client/v4/zones/:z/workers/routes`, `GET /client/v4/zones/:z/workers/routes`, `DELETE /client/v4/zones/:z/workers/routes/:id`.
- **gRPC-Web (`TriggerService`)**: `ListCustomDomains`, `AddCustomDomain`, `DeleteCustomDomain`, `ListCustomRoutes`, `AddCustomRoute`, `DeleteCustomRoute`, `ListCronTriggers`, `UpdateCronTriggers`, `TriggerCronNow`.
- **Kubernetes Operator (`operator/`)**: When `customDomains[].tlsSecretRef` is non-empty, reconciles a matching `networking.k8s.io/v1` `Ingress` (`worker-domains-<name>`) routing each `hostname` to `worker-<name>:8080` with TLS termination.

---

## 12. Phase 6: Isolate Concurrency Scaling & Live Metrics Contract

Instead of static replica counts alone, every Worker supports concurrency-driven isolate autoscaling and real-time latency/utilization telemetry.

### 12.1 `Worker` CRD Schema Additions (`spec.scaling` & `status.scaling`)

```yaml
spec:
  scaling:
    minIsolates: 1                 # Minimum active isolates / replicas (0 enables scale-to-zero)
    maxIsolates: 10                # Upper bound on isolates / replicas (>= minIsolates)
    maxRequestsPerIsolate: 100     # Max concurrent in-flight requests per isolate before saturation
    scaleUpThresholdPct: 75        # Trigger scale-up when inFlight / (active * maxReqPerIso) >= 75%
    scaleDownCooldownSeconds: 60   # Cooldown seconds before scaling down after last scale event
    targetConcurrency: 50          # Optional target in-flight requests per isolate (0 = derive from threshold)
status:
  scaling:
    activeIsolates: 2
    desiredIsolates: 2
    inFlightRequests: 14
    totalRequests: 12840
    errorCount: 3
    p50Ms: 4.2
    p95Ms: 11.8
    p99Ms: 24.5
    utilizationPct: 7.0
    lastScaleTime: "2026-12-09T22:00:00Z"
    scaleEvents:
      - timestamp: "2026-12-09T21:58:12Z"
        fromIsolates: 1
        toIsolates: 2
        reason: "utilization 82.0% >= scaleUpThresholdPct 75%"
        inFlightRequests: 82
        utilizationPct: 82.0
```

### 12.2 Concurrency Tracking & Autoscaling Algorithm

1. **In-Flight & Latency Instrumentation (`api/internal/gateway`)**:
   - Tracks per-worker atomic `inFlightRequests`, `totalRequests`, `errorCount`, rolling latency ring buffer (last 1024 requests for exact `p50`, `p95`, `p99` ms), and 1-minute bucket time-series (last 60 buckets).
   - Reports snapshots to Erlang RPC (`metrics.report` / `metrics.get`) so cluster-wide telemetry is visible across replicas and POPs.
   - When `activeIsolates == 0` (scale-to-zero) and a request arrives, immediately triggers wake-up (`desiredIsolates = max(1, minIsolates)`) before proxying.
2. **Desired Isolate Calculation** (evaluated on every gateway concurrency spike AND periodic 5s reconciliation tick in `operator/` + `api/`):
   - Let `maxReq = max(1, scaling.maxRequestsPerIsolate)` (default `100`), `threshold = clamp(scaling.scaleUpThresholdPct, 10, 100)` (default `75`).
   - `target = scaling.targetConcurrency > 0 ? scaling.targetConcurrency : max(1, floor(maxReq * threshold / 100))`.
   - `capacity = max(1, activeIsolates) * maxReq`.
   - `utilizationPct = (inFlightRequests * 100.0) / capacity`.
   - **Scale Up (immediate):** If `(activeIsolates == 0 && inFlightRequests > 0)` OR `utilizationPct >= threshold`:
     `desired = clamp(ceil(inFlightRequests / target), max(1, minIsolates), maxIsolates)` (at least `activeIsolates + 1` up to `maxIsolates` when saturated).
   - **Scale Down (cooldown-gated):** If `desired < activeIsolates` and `now - lastScaleTime >= scaleDownCooldownSeconds`:
     step down to `clamp(max(minIsolates, ceil(inFlightRequests / target)), minIsolates, maxIsolates)`.
   - Every transition appends a `ScaleEvent` to a bounded 50-entry ring buffer and updates `Deployment.spec.replicas` (in K8s) or simulated isolate pool count (in local/in-memory mode).
3. **API & gRPC-Web Surfaces**:
   - gRPC-Web: `WorkerService/UpdateWorkerScaling`, `WorkerService/GetWorkerMetrics`.
   - REST fallback: `PUT /api/v1/workers/:name/scaling`, `GET /api/v1/workers/:name/metrics`.
   - Erlang RPC: `metrics.report`, `metrics.get`, `scaling.record_event`.

---

## 13. Modular Per-Binding Plugin Architecture (Zero Merge Conflicts)

To enable **one parallel agent per Cloudflare binding** across all 26 bindings in [BINDINGS_MATRIX.md](./BINDINGS_MATRIX.md) with strictly disjoint files and zero merge conflicts, both `rpc/` (Erlang) and `operator/` (Go) use self-registering plugin registries.

### 13.1 Erlang Native Binding Behaviour (`rpc/src/workerd_native_binding.erl`)

Every Phase 6 binding lives in its own single file `rpc/src/bindings/workerd_binding_<key>.erl` implementing `-behaviour(workerd_native_binding).`:

```erlang
-module(workerd_native_binding).

-callback info() -> #{
    key := binary(),              %% Canonical key matching Helm bindings.<key>.enabled (e.g. <<"vectorize">>)
    name := binary(),             %% Official Cloudflare display name (e.g. <<"Vectorize">>)
    wrangler_types := [binary()], %% Metadata types handled (e.g. [<<"vectorize">>])
    category := binary(),         %% e.g. <<"AI & Data">>, <<"Media">>, <<"Security & Networking">>
    description := binary(),
    toml_block := binary(),       %% e.g. <<"[[vectorize]]">>
    docs_url := binary(),
    default_enabled := boolean(),
    methods := [binary()]         %% Supported Ops
}.

-callback handle_rpc(
    Op :: binary(),
    Payload :: map(),
    Meta :: map()
) ->
    {ok, term()} | {error, Code :: binary(), Message :: binary()}.

%% Optional callbacks:
-callback init(Config :: map()) -> ok | {error, term()}.
-callback handle_http(
    Method :: binary(),
    SubPath :: [binary()],
    Headers :: map(),
    Body :: binary(),
    Meta :: map()
) ->
    {reply, Status :: pos_integer(), Headers :: [{binary(), binary()}], Body :: binary()}.
-callback stats() -> map().

-optional_callbacks([init/1, handle_http/5, stats/0]).
```

**Auto-Discovery Dispatcher (`rpc/src/workerd_native_bindings.erl`):**
- `rpc/Makefile` compiles `SRC_FILES := $(wildcard src/*.erl src/bindings/*.erl)` into `ebin/` automatically.
- At startup (and on demand), `workerd_native_bindings` scans loaded/beam modules matching `workerd_binding_*` that export `info/0` and `handle_rpc/3` — **no hardcoded module list to edit!**
- Checks feature toggle via `workerd_rpc_config:is_binding_enabled(Key)` (reading `BINDING_<KEY_UPPER>_ENABLED` then `BINDINGS_CONFIG_JSON`, defaulting to `true`).
- Routes:
  - HTTP bridge (`:8081`): `POST /rpc/v1/native/:key/:op` (and `GET/POST/PUT/DELETE /rpc/v1/native/:key/*` when `handle_http/5` is exported). Returns `403` `binding_disabled` if disabled in Helm.
  - TCP/HTTP RPC (`:9090` / `:8081`):
    - `native_binding.invoke` (`{ key, op, payload, meta }`)
    - `native_binding.catalog` (`{}` -> returns all discovered + core bindings with `enabled`, `worker_count`, `resource_count`, `helm_flag`, `docs_url`, `methods`).

### 13.2 Go `capnpgen` Self-Registering Registry (`operator/pkg/capnpgen/registry.go`)

Every binding plugin lives in its own single file `operator/pkg/capnpgen/binding_<key>.go` (plus `binding_<key>_test.go`) and self-registers via `init()`:

```go
package capnpgen

import "github.com/ifharry/workerd-operator/operator/api/v1alpha1"

// NativeBindingRenderer renders a single Cloudflare binding type into workerd config.capnp.
type NativeBindingRenderer interface {
    Key() string             // Canonical Helm key e.g. "vectorize"
    WranglerTypes() []string // Wrangler metadata types e.g. []string{"vectorize"}
    Render(ctx *RenderContext, idx int, b v1alpha1.BindingSpec) (string, error)
}

// RegisterNativeBinding is called from func init() in each operator/pkg/capnpgen/binding_<key>.go.
func RegisterNativeBinding(r NativeBindingRenderer)
```

`RenderContext` exposes controlled helpers to plugins so plugins never touch `generator.go`:
- `ctx.RegisterExtension(modName, fileName string, js []byte)`
- `ctx.RenderWrappedBinding(name, modName string, withRPC bool, metaObj any) (string, error)`
- `ctx.AddExternalService(name, address string, headers map[string]string)`
- `ctx.AddDiskService(name, path string)`
- `ctx.RequireErlangRPC()`
- `ctx.IsBindingEnabled(key string) bool`
- `ctx.WorkerName() string`, `ctx.WorkerNamespace() string`, `ctx.ActiveVersionID() string`, `ctx.Annotations() map[string]string`
- `ctx.RPCHTTPAddress() string`, `ctx.RPCAuthToken() string`, `ctx.ClusterDomain() string`

In `capnpgen.Render(in)`:
1. For each binding `b` in `in.Worker.Spec.Bindings`, `generator.go` first checks the native plugin registry (`LookupNativeBinding(b.Type)`).
2. If found, checks `IsBindingEnabled(plugin.Key())` (from `RenderInput.DisabledBindings` / env `BINDING_<KEY>_ENABLED` / `BINDINGS_CONFIG_JSON`). If disabled, returns `fmt.Errorf("capnpgen: binding %q (type=%q, helm=%s) is disabled by cluster policy", b.Name, b.Type, "bindings."+plugin.Key()+".enabled")`.
3. Otherwise calls `plugin.Render(ctx, idx, b)`.
4. If not found in standard built-ins or the native plugin registry, falls through to the existing `CustomBinding` CRD / `[[unsafe.bindings]]` handler!

### 13.3 Helm Toggle Schema (`deploy/helm/workerd-operator/values.yaml`)

All 26 bindings are individually toggleable under `values.yaml` -> `bindings.<key>.enabled: true|false` (see [BINDINGS_MATRIX.md §3](./BINDINGS_MATRIX.md#3-helm-configuration--feature-toggle-schema-deployhelmworkerd-operatorvaluesyaml)) and injected into `workerd-rpc`, `workerd-operator`, and `workerd-api` Deployments via `BINDINGS_CONFIG_JSON`.

---

## 14. Phase 6: gRPC-Web Management API Contract

All management operations for `ui/` and programmatic clients are defined in [proto/workerd/v1/management.proto](../proto/workerd/v1/management.proto) and mounted directly on `workerd-api` (`:8787`) at `/grpc/workerd.v1.<Service>/<Method>`. See [GRPC_WEB.md](./GRPC_WEB.md) for framing, Content-Type negotiation (`application/grpc-web+proto`, `application/grpc-web+json`, Connect-Web `application/json`), gRPC status mapping, CORS, and TypeScript client contracts.

