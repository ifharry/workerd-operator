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
