# Architecture: `workerd-operator`

`workerd-operator` is a Kubernetes operator and developer platform for running Cloudflare Workers (`cloudflare/workerd`) on your own Kubernetes cluster. It combines:

- **Go** for Kubernetes operator internals (`operator/`) and the Wrangler-compatible API & Edge Gateway (`api/`).
- **Erlang/OTP** for the fault-tolerant control/data-plane RPC layer (`rpc/`), custom binding dispatch, KV/Queue runtime backing, routing registry, and live log tail fan-out.
- **Official `cloudflare/workerd`** (`docker.io/cloudflare/workerd:1.20261207.1`) for isolated Worker execution pods.
- **React + TypeScript Web UI** (`ui/`) for managing Workers, secrets, custom bindings, and real-time logs.

---

## 1. High-Level System Topology

```mermaid
flowchart TB
    subgraph Clients["Developer & User Clients"]
        WR["Wrangler CLI (v4)"]
        UI["Web Browser (Web UI)"]
        HTTP["End-User HTTP Requests"]
    end

    subgraph ControlPlane["workerd-system Namespace"]
        API["workerd-api (Go :8787)<br/>• /client/v4/* (Wrangler v4 API + WS tail)<br/>• /api/v1/* + / (Web UI)<br/>• /w/:worker/* & *.domain (Edge Gateway)"]
        RPC["workerd-rpc (Erlang/OTP)<br/>• TCP :9090 (Length-prefixed JSON-RPC)<br/>• HTTP :8081 (workerd & SSE bridge)<br/>• Binding Dispatcher + ETS KV + pg Tail"]
        OP["workerd-operator (Go)<br/>• Worker Reconciler<br/>• CustomBinding Reconciler<br/>• WorkerdCluster Reconciler<br/>• config.capnp Renderer"]
        K8S[("Kubernetes API Server<br/>CRDs: Worker, CustomBinding,<br/>WorkerdCluster + Secrets/ConfigMaps")]
    end

    subgraph DataPlane["Worker Workloads (per Worker CR)"]
        W1["Deployment: worker-hello<br/>docker.io/cloudflare/workerd<br/>:8080 HTTP | :8081 Health<br/>+ operator-tail + wrapped bindings"]
        W2["Deployment: worker-payments<br/>docker.io/cloudflare/workerd<br/>:8080 HTTP | :8081 Health<br/>+ operator-tail + wrapped bindings"]
    end

    subgraph Backends["Custom Binding Backends"]
        B1["Built-in Erlang Providers<br/>(ETS KV, PubSub, Echo, Redis RESP)"]
        B2["External K8s Services<br/>(HTTP / Redis / Postgres / Custom)"]
    end

    WR -->|HTTP/WS /client/v4| API
    UI -->|HTTP/SSE /api/v1| API
    HTTP -->|Host or /w/:worker| API

    API -->|CRD CRUD & Bundles| K8S
    API -->|TCP :9090 / HTTP :8081<br/>Routes, Tail, RPC Status| RPC
    API -->|Reverse Proxy :8080| W1
    API -->|Reverse Proxy :8080| W2

    K8S -->|Watch Events| OP
    OP -->|Reconcile Deployments,<br/>Services, Secrets| K8S
    OP -->|TCP :9090 RPC<br/>binding.register / route.upsert| RPC

    W1 -->|ExternalServer :8081<br/>wrapped bindings, KV, Queue, Tail| RPC
    W2 -->|ExternalServer :8081<br/>wrapped bindings, KV, Queue, Tail| RPC

    RPC --> B1
    RPC --> B2
```

---

## 2. Repository Layout & Ownership Boundaries

Each top-level directory is designed to be developed, built, and tested independently without file or dependency collisions:

| Directory | Language / Stack | Go Module / Build | Responsibility |
| --- | --- | --- | --- |
| `operator/` | Go 1.27+ | `operator/go.mod` | Kubernetes controller watching `Worker`, `CustomBinding`, and `WorkerdCluster` CRDs; generates `workerd` Cap'n Proto configs; reconciles `Deployment`/`Service`/`Secret`; syncs bindings & routes to Erlang RPC over TCP `:9090`. |
| `rpc/` | Erlang/OTP 27–29 | Pure OTP stdlib (`erlc` + `Makefile`, zero Hex deps) | Supervised OTP application (`workerd_rpc`): TCP JSON-RPC server (`:9090`), HTTP/1.1 bridge (`:8081`), pluggable custom binding dispatcher, built-in providers (`echo`, `kv`, `redis`, `pubsub`, `http_service`), native workerd KV & Queue HTTP handlers, routing table, and `pg` live tail fan-out + ring buffer. |
| `api/` | Go 1.27+ | `api/go.mod` | Wrangler v4 compatible `/client/v4/*` API (including unmasked-frame-tolerant `wrangler tail` WebSocket), Web UI `/api/v1/*` API, static UI file server (`/`), and Edge HTTP Gateway (`/w/:worker/*` and `<worker>.<domain>`). Uses K8s dynamic client (or in-memory store for local/unit testing) + Erlang RPC client. |
| `ui/` | React + TypeScript + Vite | `ui/package.json` | Lightweight SPA dashboard for cluster overview, Wrangler CLI onboarding snippet, Worker deployment/playground/secrets/live-logs, and Custom Binding management + RPC tester. |
| `deploy/` | YAML / Helm / Docker | `deploy/` | OpenAPI-validated CRD manifests, RBAC, K8s manifests, Helm chart, multi-stage Dockerfiles (`operator`, `rpc`, `api+ui`), and local `docker-compose.yml`. |
| `docs/` | Markdown | — | System architecture (`ARCHITECTURE.md`), wire contracts (`PROTOCOL.md`), and verified reference specs (`WRANGLER_API_SPEC.md`, `WORKERD_SPEC.md`). |
| `examples/` | JS / TOML / YAML | — | Ready-to-deploy sample Workers (`wrangler.toml`, ESM code, `CustomBinding` CRDs) demonstrating standard and custom bindings end-to-end. |

---

## 3. Core Architectural Decisions

### 3.1 Dedicated `Deployment` per `Worker` CRD (Primary Runtime Model)

Based on our verified `cloudflare/workerd` analysis ([WORKERD_SPEC.md](./WORKERD_SPEC.md)), each `Worker` CR reconciles to a dedicated Kubernetes `Deployment` + `Service`:

- **Zero `--experimental` flags required** for ESM Workers, legacy Service Workers, `wrapped` bindings, `kvNamespace`, `queue`, and `tails`.
- **Unrestricted `wrapped` bindings**: Supports our zero-boilerplate JavaScript `Proxy` custom binding shim (`workerd-operator:rpc-binding`) as well as custom CRD-provided ES module shims.
- **Kubernetes-native isolation & operations**: Independent pod CPU/memory limits, HPA scaling, NetworkPolicies, `kubectl logs`, and zero-downtime RollingUpdates driven by `workerd.io/config-hash` + `WORKERD_SHUTDOWN_DELAY_MS` (`shutdownDelayMs = 5000`).
- **Official distroless runtime image**: `docker.io/cloudflare/workerd:1.20261207.1` (`gcr.io/distroless/cc-debian13:nonroot`, UID/GID `65532`, read-only rootfs, glibc 2.35+ + `libgcc_s.so.1`).
- **Dedicated Health Socket (`:8081`)**: Every generated `config.capnp` adds an internal `operator-health` Worker bound to socket `*:8081` so Kubernetes `readinessProbe` and `livenessProbe` never collide with user Worker routes on `*:8080`.
- **No external `capnp` compiler needed**: `workerd` embeds `/workerd/workerd.capnp` inside the binary and parses text `.capnp` files natively.

### 3.2 Why Erlang/OTP for the RPC Layer?

Erlang/OTP (`workerd_rpc`) sits at the intersection of the control plane and data plane:

1. **Fault-isolated binding execution**: Each binding provider or invocation runs in lightweight supervised Erlang processes with strict timeouts (`timeoutMs`) so a misbehaving external backend cannot crash the RPC hub or block other Workers.
2. **Unified dual-transport hub**:
   - **TCP `:9090`** (4-byte big-endian length-prefixed JSON-RPC) for low-latency persistent connections from Go components (`operator/` and `api/`).
   - **HTTP/1.1 `:8081`** for `workerd` `ExternalServer` bindings (since `workerd` natively speaks HTTP to `ExternalServer` services), KV/Queue HTTP endpoints, Tail ingestion, and SSE live log streaming.
3. **In-memory concurrency primitives**:
   - `ets` tables power the custom binding registry, Worker routing table, built-in `kv` store (with TTL), and per-worker tail event ring buffer (last 200 events).
   - `pg` process groups power zero-copy real-time pub/sub fan-out from `workerd` Tail Workers (`POST /rpc/v1/tail`) to all connected `wrangler tail` WebSockets and Web UI SSE streams.
4. **Zero external Hex dependencies**: Built purely on OTP 27+ stdlib (`json`, `gen_tcp`, `inets`/`httpc`, `ets`, `pg`, `supervisor`, `gen_server`), ensuring deterministic builds with `erlc` locally (OTP 29) and in slim Docker images (`erlang:27-slim` / `erlang:28-slim`).

### 3.3 Custom Bindings End-to-End Flow

`workerd-operator` enables arbitrary custom bindings with zero patches to `wrangler` or `workerd`:

```mermaid
sequenceDiagram
    participant Admin as Platform Admin
    participant Dev as Developer (wrangler)
    participant API as workerd-api (Go)
    participant K8S as Kubernetes API
    participant OP as workerd-operator (Go)
    participant RPC as workerd-rpc (Erlang)
    participant WK as workerd Pod
    participant BE as Backend Service

    Admin->>K8S: kubectl apply CustomBinding (type: custom_redis)
    K8S-->>OP: Watch CustomBinding
    OP->>RPC: TCP RPC binding.register(type, provider, auth)
    RPC-->>OP: ok

    Dev->>API: wrangler deploy ([[unsafe.bindings]] type="custom_redis")
    API->>K8S: Create/Update ConfigMap (bundle) + Worker CR
    K8S-->>OP: Watch Worker CR
    OP->>K8S: Reconcile Secret (config.capnp) + Deployment + Service
    OP->>RPC: TCP RPC route.upsert(worker, svcURL, version)

    Note over WK: User Worker calls: await env.CACHE.get("k1")
    WK->>WK: Internal wrapped binding Proxy ("workerd-operator:rpc-binding")
    WK->>RPC: HTTP POST /rpc/v1/binding/invoke (via ExternalServer + pod token)
    RPC->>BE: Execute provider (Redis RESP / HTTP / ETS / PubSub / Echo)
    BE-->>RPC: Result
    RPC-->>WK: {"ok": true, "result": "v1"}
    WK-->>WK: Resolves Promise with "v1"
```

Key security properties:
- Internal extension modules (`"workerd-operator:rpc-binding"` and any CRD `clientShim`) are declared with **`internal = true`**, so untrusted user Worker code cannot import them or access the `erlang-rpc` `ExternalServer` directly — only through the capability object bound onto `env.<BINDING_NAME>`.
- The rendered `config.capnp` (which contains `secret_text` values and the `X-Workerd-Operator-Token` injected header) is stored in a Kubernetes `Secret`, never a `ConfigMap`.
- Worker pods run with `runAsNonRoot: true` (`65532:65532`), `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, and `capabilities.drop: ["ALL"]`.

### 3.4 Wrangler v4 Drop-In Compatibility

Verified live against `wrangler@4.171.1` ([WRANGLER_API_SPEC.md](./WRANGLER_API_SPEC.md)):

- Developers configure only standard environment variables:
  - `CLOUDFLARE_API_BASE_URL=http://<api-host>/client/v4` (plain `http://` and `ws://` work natively!)
  - `CLOUDFLARE_API_TOKEN=<token>`
  - `CLOUDFLARE_ACCOUNT_ID=default`
  - Optional: `WRANGLER_SEND_METRICS=false`, `WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1`
- Supports **both** Wrangler v4 upload flows:
  1. First deploy / Service Worker: `PUT /accounts/:acct/workers/scripts/:name`
  2. Subsequent ES-module deploys: `POST .../versions` -> `POST .../deployments` -> `PATCH .../script-settings`
- Returns the real cluster URL in `GET /accounts/:acct/workers/workers/:name` (`subdomain.url`), so `wrangler deploy` prints the actual reachable Kubernetes URL.
- Custom RFC 6455 WebSocket handler for `wrangler tail` explicitly tolerates Wrangler's unmasked client frames (`MASK=0` on `{"debug":false}`).

### 3.5 Edge Gateway Routing (Subdomain + Path-Based)

`workerd-api` includes an Edge HTTP Gateway so deployed Workers are immediately reachable both with and without wildcard DNS:
1. **Path-based routing (works with bare IP / LoadBalancer / `kubectl port-forward`):**
   `http://<gateway-host>/w/<worker-name>/<path>` -> strips `/w/<worker-name>` prefix and proxies to `http://worker-<worker-name>.<ns>.svc.cluster.local:8080/<path>`.
2. **Host-based subdomain routing (works with wildcard DNS or `*.<ip>.nip.io`):**
   `http(s)://<worker-name>.<base-domain>/<path>` -> matches `<worker-name>` from `Host` header and proxies to the Worker's Kubernetes Service.

---

## 4. Kubernetes Custom Resources (`workerd.io/v1alpha1`)

1. **`Worker`** (`workers.workerd.io`, shortName `wk`, namespaced)
   - Declarative spec for a Worker's modules (`bundleRef` ConfigMap or `inlineModules`), secrets (`secretsRef`), standard & custom bindings, compatibility date/flags, replicas, resources, and tail settings.
   - Status reports `phase`, `readyReplicas`, `activeVersionId`, `serviceURL`, `publicURL`, `configHash`, and `conditions`.
2. **`CustomBinding`** (`custombindings.workerd.io`, shortName `cb`, namespaced)
   - Declarative spec for a reusable custom binding provider (`bindingType`, `provider.kind`, `endpoint`, `headers`, `secretRef`, `defaultConfig`, optional `clientShim` ES module, `methods`).
   - Lookup order when reconciling a `Worker`: Worker's own namespace first, then operator system namespace (`workerd-system`) for cluster-wide shared bindings.
3. **`WorkerdCluster`** (`workerdclusters.workerd.io`, shortName `wc`, namespaced)
   - Cluster-level runtime defaults (`defaultImage`, `rpcTcpAddress`, `rpcHttpAddress`, `publicBaseURL`, `publicDomain`, `shutdownDelayMs`), POP identity (`spec.pop`), and Multi-POP federation configuration (`spec.federation`).

---

## 5. Phase 4 Extensions: Full Native Bindings, Unified Auth, & Multi-POP Federation

### 5.1 Complete Native Cloudflare Bindings Support

Every standard Cloudflare Workers binding works seamlessly alongside extensible `CustomBinding` CRDs:
- **In-Isolate Bindings**: `plain_text`, `secret_text` (stored in K8s `Secret`), `json`, `data` / `data_blob`, `text_blob`, `wasm_module`, `crypto_key`.
- **Service-to-Service Bindings**: `service` (including `entrypoint` and `props` headers) routed directly to target Worker K8s Services.
- **Native `workerd` + Erlang RPC Stateful Bindings**:
  - `kv_namespace` (native `workerd` KV HTTP -> Erlang ETS + HLC/LWW multi-POP CRDT)
  - `durable_object_namespace` (native `workerd` DO or Erlang-coordinated persistent DO storage, distributed locks, & alarms)
  - `r2_bucket` (wrapped `R2Bucket` shim -> Erlang object store / S3 backend)
  - `d1` (wrapped `D1Database` shim -> Erlang SQL engine)
  - `queue` (producer HTTP -> Erlang queue + batch consumer dispatch to Worker `/__workerd_queue`)
  - `analytics_engine` (`writeDataPoint` + query over Erlang time-series ETS)
  - `hyperdrive`, `ratelimit` (fixed/sliding window in Erlang), `assets` (static assets serving), and `triggers.crons` (leader-only Erlang cron scheduler -> Worker `/__workerd_cron`).

### 5.2 Unified Authentication (`wrangler login`, Local Users, OIDC/Okta, SAML 2.0)

```mermaid
flowchart LR
    WR["wrangler login (PKCE S256)"] -->|GET /oauth2/auth| API["workerd-api Auth Engine"]
    UI["Web UI Browser"] -->|Cookie workerd_session| API
    API -->|Local scrypt/PBKDF2| USERS["Internal User & PAT Store"]
    API -->|OIDC Discovery + PKCE| OKTA["Okta / Entra / Keycloak OIDC"]
    API -->|SAML 2.0 SP + X.509 Verify| SAML["Okta / Entra / SAML 2.0 IdP"]
    API -->|Bearer Access Token| CF["/client/v4/* & /api/v1/*"]
```

- **Role-Based Access Control**: `admin`, `developer`, `viewer` (mapped from local users or OIDC/SAML `groups` claims).
- **`wrangler login` OAuth 2.0 + PKCE**: Users authenticate via local password, Okta/OIDC, or SAML 2.0, approve Wrangler scopes on the consent screen, and receive `access_token` + `refresh_token` seamlessly on `http://localhost:8976/oauth/callback`.

### 5.3 Multi-POP Federation & Two-Tier Automated Leader Election

```mermaid
flowchart LR
    subgraph POP1["POP 1: pop-east (us-east, Priority 100) — GLOBAL LEADER"]
        OP1["Go Operator<br/>(K8s Lease Leader)"]
        RPC1["Erlang RPC StatefulSet<br/>(Intra-POP Leader: rpc-0)<br/>HLC KV + Version Store + Cron"]
        W1["workerd Pods"]
        OP1 <-->|TCP :9090| RPC1
        W1 -->|HTTP :8081| RPC1
    end

    subgraph POP2["POP 2: pop-west (us-west, Priority 90) — FOLLOWER"]
        OP2["Go Operator<br/>(K8s Lease Leader)<br/>Reconciles Replicated Versions"]
        RPC2["Erlang RPC StatefulSet<br/>(Intra-POP Leader: rpc-0)<br/>HLC KV + Version Store"]
        W2["workerd Pods"]
        OP2 <-->|TCP :9090| RPC2
        W2 -->|HTTP :8081| RPC2
    end

    RPC1 <-->|"WAN HTTP/JSON /rpc/v1/federation/*<br/>• Global Leader Heartbeat & Election<br/>• Worker Version Replication<br/>• HLC + LWW CRDT KV Anti-Entropy"| RPC2
```

- **Intra-POP Leader Election**: Kubernetes `Lease` for Go operator replicas + deterministic Erlang OTP leader election (`workerd_rpc_leader`) across StatefulSet pods in each POP.
- **Inter-POP Global Leader Election**: Term + priority + lease-TTL heartbeats over `/rpc/v1/federation/{heartbeat,election}` with automatic failover when the leader POP goes unreachable, plus manual failover trigger (`POST /api/v1/pop/failover`).
- **Global Worker Version Replication**: Deploying a Worker to ANY POP replicates the immutable bundle + metadata across all peers; each peer's Go Operator reconciles replicated versions into local `Worker` CRDs and `workerd` pods.
- **Eventually-Consistent Global KV**: Hybrid Logical Clock `(wall_ms, logical, pop_id)` LWW CRDT with tombstones for safe deletes, eager push deltas, and periodic anti-entropy digest sync.

---

## 6. Phase 6 Extensions: 26/26 Cloudflare Bindings, gRPC-Web, Custom Domains/Routes & Isolate Scaling

### 6.1 Modular Per-Binding Plugin Architecture (All 26 Official Bindings)

To achieve 100% parity with Cloudflare's official Workers Bindings index ([BINDINGS_MATRIX.md](./BINDINGS_MATRIX.md)) while keeping every binding cleanly isolated and individually toggleable via Helm (`bindings.<key>.enabled`):

```mermaid
flowchart LR
    HELM["Helm values.yaml<br/>bindings.<key>.enabled"] -->|BINDINGS_CONFIG_JSON| OP["workerd-operator (Go)<br/>capnpgen/registry.go<br/>+ binding_<key>.go (init())"]
    HELM -->|BINDINGS_CONFIG_JSON| RPC["workerd-rpc (Erlang)<br/>workerd_native_bindings.erl<br/>+ bindings/workerd_binding_<key>.erl"]
    HELM -->|BINDINGS_CONFIG_JSON| API["workerd-api (Go)<br/>gRPC-Web BindingService<br/>/grpc/workerd.v1.*"]
    OP -->|config.capnp + internal ES shim| WK["workerd Pod<br/>env.<BINDING>.*"]
    WK -->|HTTP POST /rpc/v1/native/:key/:op| RPC
```

- **Erlang OTP Behaviour (`workerd_native_binding`)**: Each binding is a single self-contained module at `rpc/src/bindings/workerd_binding_<key>.erl` auto-discovered at runtime by `workerd_native_bindings.erl` and gated by `bindings.<key>.enabled`.
- **Go Self-Registering `capnpgen` Plugins**: Each binding is a single file at `operator/pkg/capnpgen/binding_<key>.go` registering its `NativeBindingRenderer` + internal JS shim via `func init()`.
- **Zero Merge Conflicts**: Adding or modifying a binding touches only its dedicated `.erl` and `.go` plugin files without editing central switch statements or dispatch tables.

### 6.2 Native gRPC-Web Management API (No Envoy Sidecar)

`workerd-api` (`:8787`) natively serves all 6 management services defined in [proto/workerd/v1/management.proto](../proto/workerd/v1/management.proto) under `/grpc/workerd.v1.<Service>/<Method>`:
- **`WorkerService`**, **`TriggerService`**, **`BindingService`**, **`ResourceService`**, **`ClusterService`**, and **`PlatformService`**.
- Supports standard 5-byte framed `application/grpc-web+proto`, `application/grpc-web-text+proto`, `application/grpc-web+json`, AND Connect-Web `application/json` (see [GRPC_WEB.md](./GRPC_WEB.md)).
- Legacy `/api/v1/*` REST routes remain fully functional alongside `/grpc/*`.

### 6.3 Custom Domains, Custom Routes & Isolate Concurrency Scaling

- **Custom Domains (`Worker.spec.customDomains[]`) & Custom Routes (`Worker.spec.routes[]`)**:
  - Gateway & Anycast router resolve traffic in strict order: exact Custom Domain -> priority-sorted wildcard Custom Route -> `<worker>.<primaryDomain>` subdomain -> `/w/<worker>/*`.
  - When `tlsSecretRef` is set on a Custom Domain, `operator/` reconciles a Kubernetes `Ingress` with TLS termination automatically.
- **Isolate Concurrency Scaling (`Worker.spec.scaling`)**:
  - Configures `minIsolates`, `maxIsolates`, `maxRequestsPerIsolate`, `scaleUpThresholdPct`, `scaleDownCooldownSeconds`, and `targetConcurrency`.
  - Gateway instruments per-worker `inFlightRequests`, request/error rates, and `p50`/`p95`/`p99` latencies; the autoscaler dynamically scales `Deployment.spec.replicas` (and records `scaleEvents[]`) as concurrency crosses `scaleUpThresholdPct` and cools down cleanly after `scaleDownCooldownSeconds`.

See [PROTOCOL.md](./PROTOCOL.md), [BINDINGS_MATRIX.md](./BINDINGS_MATRIX.md), and [GRPC_WEB.md](./GRPC_WEB.md) for the exact schemas, wire messages, and API contracts.
