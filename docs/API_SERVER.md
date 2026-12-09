# `workerd-api`: Wrangler v4 API Server, Unified Auth, Web UI API & Edge Gateway

`api/` implements the Go HTTP/WebSocket control-plane, unified authentication/SSO/OAuth2 server, native bindings API, multi-POP federation proxy, and edge-gateway binary (`workerd-api`, entrypoint `./cmd/api`, Go 1.27+).

---

## 1. Architecture & Package Layout

```text
api/
├── cmd/
│   ├── api/main.go               # workerd-api entrypoint, env config, store init, graceful SIGTERM shutdown
│   └── anycast-router/main.go    # anycast-router entrypoint, active health checker, graceful SIGTERM shutdown
└── internal/
    ├── config/config.go          # Environment variables (API, Auth, OIDC/Okta, SAML 2.0, POP identity, Branding, Multi-POP)
    ├── model/
    │   ├── types.go              # Shared domain models (Worker, all 26 Bindings, CustomDomains, CustomRoutes, IsolateScalingConfig, ScaleEvent, POP/HLC)
    │   ├── catalog.go            # Authoritative 26-binding Cloudflare catalog with Helm toggle & downstream metadata
    │   └── storage.go            # R2 backing bucket config (S3/MinIO/filesystem/memory) with secret sanitization
    ├── auth/
    │   ├── manager.go            # PBKDF2-SHA256 local users, RBAC (admin/developer/viewer), signed HttpOnly sessions, PATs
    │   ├── oauth2.go             # Wrangler login/logout OAuth 2.0 + PKCE S256 (/oauth2/{auth,consent,token,revoke})
    │   ├── oidc.go               # Okta / OIDC Discovery, PKCE + state/nonce, JWKS RS256/ES256 ID-token verification
    │   ├── saml.go               # SAML 2.0 SP (/auth/saml/{metadata,login,acs}), Conditions/Audience/InResponseTo checks
    │   ├── xmldsig.go            # Zero-dependency Exclusive C14N + XMLDSig (RSA-SHA256/RSA-SHA1/ECDSA-SHA256) verifier
    │   └── handlers.go           # /api/v1/auth/{providers,me,login,logout,users,tokens}
    ├── rpcclient/
    │   ├── client.go             # Erlang/OTP TCP {packet,4} JSON-RPC (:9090) & HTTP SSE (:8081) client
    │   ├── p4.go                 # Multi-POP, pop.lag_matrix, storage.backends, leader, version.publish, cron.upsert, KV/R2/D1/Queue/Analytics & R2 backing RPC
    │   └── p6.go                 # Phase 6 RPC: binding.catalog, native_binding.invoke, domain.*, route.pattern_*, route.match, scaling.*, metrics.*, cron.trigger
    ├── store/
    │   ├── store.go              # Pluggable Store interface, keep_bindings/inherit merge, SafeModuleKey, TailHub
    │   ├── triggers.go           # Custom Domain hostname & wildcard Custom Route pattern validation/normalization
    │   ├── resources.go          # Native resource registry (KV, R2 + backing configs, D1, Queues, DO discovery, Assets) + version.publish
    │   ├── memory.go             # Thread-safe in-memory backend (standalone dev & tests) with optional RPC sync
    │   └── k8s.go                # Kubernetes dynamic client (Worker & CustomBinding CRDs incl. customDomains/routes/scaling/placement) + ConfigMaps + Secrets
    ├── wrangler/
    │   ├── router.go             # /client/v4/* router, unified Bearer auth (OAuth/PAT/API token), Cloudflare v4 error codes
    │   ├── multipart.go          # Multipart upload parser (all 26 bindings, routes, custom_domain, placement, scaling, migrations, unsafe.bindings)
    │   ├── handlers.go           # Auth, accounts, memberships, dual deploy paths, versions, deployments, secrets, delete, tails
    │   ├── domains_routes.go     # Wrangler Custom Domains (/accounts/:a/workers/domains) & Custom Routes (/zones/:z/workers/routes)
    │   ├── native_bindings.go    # Wrangler KV, R2, D1, Durable Objects, Queues, Schedules, and Assets endpoints
    │   └── tail_ws.go            # Custom RFC 6455 WebSocket handler tolerating unmasked MASK=0 frames (trace-v1)
    ├── grpcweb/
    │   ├── workerdv1/management.pb.go  # Generated Proto3 Go types from proto/workerd/v1/management.proto
    │   ├── codec.go              # Real 5-byte gRPC-Web frame encoder/decoder (0x00 data, 0x80 trailer), base64 -text, proto3 binary & camelCase/snake_case JSON
    │   ├── server.go             # Zero-Envoy /grpc/workerd.v1.<Service>/<Method> dispatcher, CORS & Auth/RBAC middleware
    │   ├── service_worker.go     # WorkerService (14 RPCs: CRUD, Settings, Scaling, Deployments, Rollback, Invoke, Metrics, Secrets, Logs)
    │   ├── service_trigger.go    # TriggerService (9 RPCs: Custom Domains, Custom Routes, Cron Triggers)
    │   ├── service_binding.go    # BindingService (7 RPCs: 26-Binding Catalog w/ Helm & downstream metadata, Worker Bindings, Custom Bindings)
    │   ├── service_resource.go   # ResourceService (KV, R2 + backing, D1, DO, Queues, Analytics/SQL, Vectorize, Workflows, Secrets Store, Native Invoke)
    │   ├── service_cluster.go    # ClusterService (GetClusters, GetClusterDetail, GetLagMatrix, TriggerSync, TriggerFailover, GetAnycastStatus)
    │   └── service_platform.go   # PlatformService (Branding, AuthProviders, CurrentUser, Login/Logout, Users, PAT Tokens)
    ├── uiapi/
    │   ├── router.go             # /api/v1/* REST + SSE endpoints, AUTH_MODE + RBAC middleware, CORS, Static SPA server
    │   ├── p6.go                 # Phase 6 REST compatibility (/api/v1/bindings/catalog, /api/v1/routes/table, /api/v1/workers/:name/{settings,scaling,domains,routes,metrics})
    │   ├── branding.go           # Public GET /api/v1/branding & admin-only PUT /api/v1/branding (data URI <= 512 KiB)
    │   ├── clusters.go           # Multi-region GET /api/v1/clusters, /api/v1/clusters/:popId, /api/v1/pop/lag aggregation
    │   ├── resources.go          # /api/v1/storage/backends & /api/v1/resources/{kv,r2(+backing),d1,do,queues,analytics}
    │   └── pop.go                # /api/v1/pop/{status,lag,peers,versions,kv/status,sync,failover}
    ├── anycast/
    │   ├── config.go             # Anycast VIPs, single domain, JSON or compact pipe-delimited ANYCAST_POPS parser
    │   └── router.go             # Anycast Edge Router (East Main Ingress incl. /grpc/* + Geo Worker Data Plane incl. Custom Domains & Wildcard Routes)
    ├── gateway/
    │   ├── gateway.go            # Edge HTTP Gateway via ReverseProxy with X-Workerd-Route-Match & isolate slot headers
    │   ├── routing.go            # Exact precedence matcher: Custom Domain -> priority-sorted wildcard Custom Route -> subdomain -> /w/:worker/*
    │   └── concurrency.go        # Live per-worker Isolate Concurrency Limiter, least-loaded slot routing, backpressure queue, p50/p95/p99 latency ring & scale events
    └── server/server.go          # Top-level dispatcher combining Custom Domain/Route/Host Gateway, Probes, OAuth2, OIDC/SAML, Federation proxy, Tail WS, gRPC-Web, Wrangler, UI, Path Gateway, Static UI
```

---

## 2. Routing Precedence

Incoming requests on `:8787` (`API_PORT`) are dispatched in strict order:

1. **Edge Gateway Host & Custom Route Matching** (strict precedence):
   1. Exact Custom Domain (`spec.customDomains[].hostname`) -> stamps `X-Workerd-Route-Match: custom-domain:<hostname>`.
   2. Priority-sorted wildcard Custom Route (`spec.routes[].pattern`, e.g., `*.example.com/api/*`) -> stamps `X-Workerd-Route-Match: route:<pattern>`.
   3. Worker Subdomain (`<worker>.<PUBLIC_DOMAIN>`) -> stamps `X-Workerd-Route-Match: subdomain:<worker>`.
2. **Probes**: `/healthz`, `/readyz` -> `200 {"ok": true, "backend": "...", "pop_id": "..."}`.
3. **OAuth 2.0 + PKCE (`wrangler login` / `logout`)**: `/oauth2/{auth,consent,token,revoke}`.
4. **Enterprise SSO**: `/auth/oidc/{login,callback}` and `/auth/saml/{metadata,login,acs}`.
5. **Multi-POP Federation Proxy**: `/rpc/v1/federation/*` -> reverse-proxied to Erlang RPC HTTP `:8081` when `RPC_HTTP_URL` is configured.
6. **Tail WebSocket**: `/ws/tail/:id` (and `/client/v4/tails/:id`) -> RFC 6455 `trace-v1` WebSocket stream.
7. **Zero-Envoy gRPC-Web & Connect-Web Management API**: `/grpc/workerd.v1.<Service>/<Method>` -> all 6 management services (`WorkerService`, `TriggerService`, `BindingService`, `ResourceService`, `ClusterService`, `PlatformService`).
8. **Wrangler v4 API**: `/client/v4/*` -> Cloudflare v4 compatible API (including Custom Domains `/accounts/:a/workers/domains` & Custom Routes `/zones/:z/workers/routes`).
9. **Web UI REST & SSE API**: `/api/v1/*` -> backwards-compatible REST & SSE endpoints (including `/api/v1/bindings/catalog`, `/api/v1/routes/table`, and `/api/v1/workers/:name/{settings,scaling,domains,routes,metrics}`).
10. **Path-Based Edge Gateway**: `/w/:worker/*` -> strips `/w/:worker` prefix and proxies to the Worker's upstream `workerd` endpoint.
11. **Static Web UI**: `/` -> serves `UI_DIST_DIR` with SPA `index.html` fallback.

---

## 3. Wrangler v4 Compatibility & Verified Learnings

All endpoints were empirically verified against the real **`wrangler@4.171.1`** binary:

1. **Tokenless `wrangler login` / `whoami` / `deploy` / `logout` (OAuth 2.0 + PKCE S256)**:
   - Verified end-to-end with **ZERO `CLOUDFLARE_API_TOKEN`** set!
   - Point Wrangler at `workerd-api` using `WRANGLER_AUTH_URL`, `WRANGLER_TOKEN_URL`, `WRANGLER_REVOKE_URL`, and `CLOUDFLARE_API_BASE_URL` (all support plain `http://`).
   - Note: `wrangler login` sends `redirect_uri=http://localhost:8976/oauth/callback` even when `--callback-port` is passed; our OAuth server allows all loopback `http://localhost:*`, `http://127.0.0.1:*`, and `http://[::1]:*` redirect URIs.
   - `/oauth2/auth` redirects browsers to the React SPA `/oauth/consent?request_id=...` when `UI_DIST_DIR` is mounted (and renders a sleek self-contained HTML login+consent page when headless); `/oauth2/consent` accepts both JSON (`{request_id, action}` -> `{redirect_url}`) and form POST (`302`).
   - `/oauth2/token` strictly enforces single-use codes, PKCE S256 verification, and `refresh_token` rotation. `/oauth2/revoke` revokes both the refresh token and all linked access tokens.
2. **Envelope & Numeric Error Codes**: Every `/client/v4/*` response uses `{success, errors, messages, result, result_info?}` with exact control-flow codes (`10007` missing worker/subdomain, `1000` invalid user token, `10006` missing R2 bucket, `10021` validation error).
3. **Dual Upload Paths, Native Bindings & Multi-POP Replication**:
   - Path A (`PUT /scripts/:w`) and Path B (`POST /versions -> POST /deployments -> PATCH /script-settings`) share `multipart.go`, preserving `keep_bindings` secrets, `[[unsafe.bindings]]`, `[[services]]` (`entrypoint`+`props`), `[unsafe.metadata]`, `migrations`, and ALL native Cloudflare bindings (KV, Durable Objects, R2, D1, Queues, Analytics Engine, Hyperdrive, RateLimit, CryptoKey, Wasm, Assets, Crons).
   - Every deploy and delete automatically publishes a canonical `ReplicatedVersion` envelope (or delete tombstone) to Erlang RPC (`version.publish`) for multi-POP replication across peer clusters.
4. **RFC 6455 Unmasked Client Frame Quirk (`wrangler tail`)**:
   - `internal/wrangler/tail_ws.go` negotiates `Sec-WebSocket-Protocol: trace-v1`, tolerates Wrangler's unmasked `MASK=0` `{"debug":false}` frame, replies to 10s Ping frames, and streams `TailEventMessage` JSON from Erlang RPC SSE + local `TailHub`.
5. **Enterprise Auth & Storage Backends**:
   - Local passwords use Go 1.27 stdlib `crypto/pbkdf2` (PBKDF2-HMAC-SHA256, 100k iterations, random 16-byte salt, constant-time verify).
   - OIDC/Okta (`AUTH_OKTA_DOMAIN` shortcut supported) verifies RS256/ES256 ID-token signatures against live JWKS + `iss`/`aud`/`exp`/`nonce` + PKCE S256.
   - SAML 2.0 SP verifies enveloped XMLDSig (`rsa-sha256`, `rsa-sha1`, `ecdsa-sha256`) with Exclusive C14N against the IdP X.509 certificate, plus `NotBefore`/`NotOnOrAfter`/`Audience`/`InResponseTo`.
   - `GET /api/v1/storage/backends` surfaces active KV/R2/D1/DO/Queue storage backends from Erlang RPC, and `GET/POST /api/v1/resources/r2/:bucket/backing` configures S3/MinIO/filesystem backing buckets (sanitizing `secret_access_key` on reads and forwarding `r2.configure_bucket` to Erlang RPC).

---

## 4. Phase 5: White-Label Branding, Multi-Region Clusters & Anycast Edge Router

### 4.1 White-Label Company Branding API (`internal/uiapi/branding.go`)
- **`GET /api/v1/branding`**: Always public (exempt from `AUTH_MODE=required`) so the Web UI Login screen and Wrangler OAuth Consent screen display the organization's logo, name, tagline, primary domain, accent color, and support URL prior to authentication.
- **`PUT /api/v1/branding`** (also supports `PATCH`): Updates runtime branding fields (`company_name`, `tagline`, `logo_url`, `logo_dark_url`, `favicon_url`, `primary_domain`, `accent_color`, `support_url`).
  - Enforces **Admin** RBAC role when `AUTH_MODE=required` (or when credentials are supplied).
  - Validates data URI logos (`data:image/*`) are `<= 512 KiB`, blocks unsafe schemes (`javascript:`, non-image `data:`), and validates hex colors (`#RGB`/`#RRGGBB`/`#RRGGBBAA`).
- **Environment Seed Variables**: `BRAND_NAME`, `BRAND_TAGLINE`, `BRAND_LOGO_URL`, `BRAND_LOGO_DARK_URL`, `BRAND_FAVICON_URL`, `BRAND_DOMAIN`, `BRAND_ACCENT_COLOR`, `BRAND_SUPPORT_URL`.

### 4.2 Multi-Region Cluster & Inter-Region Lag Aggregation (`internal/uiapi/clusters.go`)
- **`GET /api/v1/pop/lag`**: Queries local Erlang RPC `pop.lag_matrix` (with HTTP `/rpc/v1/pop/lag` fallback) + `pop.status` + `storage.backends`.
- **`GET /api/v1/clusters`** and **`GET /api/v1/clusters/:popId`**:
  - Fans out concurrently (2s timeout) to local Erlang RPC, peer POP APIs configured via `CLUSTER_PEER_APIS` (e.g. `pop-us-west=http://api-west:8787`), discovered Erlang federation peers, and optional `ANYCAST_ROUTER_URL` (`GET /anycast/status`).
  - Returns unified `{ primary_ingress_pop, single_domain, measured_at, anycast, clusters[], lag_matrix[] }` including per-POP leader election state, Erlang nodes, `workerd` health, storage backends, lag behind global leader (`lag_behind_leader_ms`, `kv_lag_ms`, `version_lag_ms`), and the full directional `from_pop -> to_pop` lag matrix (`rtt_ms`, `kv_lag_ms`, `version_lag_ms`, `hlc_drift_ms`, `version_parity`, `status`).
  - Also exposes `POST /api/v1/clusters/:popId/sync` and `POST /api/v1/clusters/:popId/failover` to trigger sync or leader failover on local or peer POPs.
- **Geo-Aware Worker Invoke**: `POST /api/v1/workers/:name/invoke` forwards `X-Client-Region`, `X-Client-Coast`, and `X-Anycast-POP` (from request headers or JSON body fields `headers`, `client_region`, `client_coast`, `target_pop`) through `ANYCAST_ROUTER_URL` when configured, returning `served_by_pop` alongside `status`, `headers`, `body`, and `duration_ms`.

### 4.3 Anycast Edge Router (`cmd/anycast-router` + `internal/anycast/`)
- Standalone Go reverse proxy & Anycast VIP router binary (`./cmd/anycast-router`, default `:8787` via `LISTEN_ADDR`).
- **Configuration**:
  - `ANYCAST_VIPS` (e.g. `198.51.100.10,203.0.113.10`)
  - `ANYCAST_DOMAIN` (single global domain, e.g. `edge.workerd.local`)
  - `ANYCAST_POPS`: JSON array OR compact pipe-delimited CSV:
    `pop-us-east|us-east-1|east|primary_ingress|http://api-east:8787|http://workerd-east:8080,pop-us-west|us-west-2|west|edge|http://api-west:8787|http://workerd-west:8080`
- **Active Health Checking**: Polls every POP's `/api/v1/health` (measuring live RTT) and `workerd` TCP listener every 2s (`ANYCAST_HEALTH_INTERVAL_MS`), plus immediate on-the-fly transport failover if an upstream drops between checks.
- **Routing Rules**:
  - **Control Plane / Main Ingress** (`/client/v4/*`, `/oauth2/*`, `/auth/*`, `/api/v1/*`, `/ws/*`, Web UI `/`): Always routes to the `primary_ingress` POP (East Coast), automatically failing over to the lowest-RTT healthy POP if Main Ingress is unreachable.
  - **Worker Data Plane** (`/w/:worker/*` or Host `<worker>.<ANYCAST_DOMAIN>`): Routes to the nearest healthy POP selected in priority order: (1) `X-Anycast-POP` header / `?pop=` override, (2) `X-Client-Region` / `X-Client-Coast` geo-affinity, (3) client IP CIDR affinity (`X-Forwarded-For` / `RemoteAddr`), (4) lowest measured RTT healthy POP — with automatic cross-coast failover!
- **Anycast Response Headers** (stamped on every response): `X-Anycast-IP`, `X-Served-By-POP`, `X-POP-Region`, `X-Ingress-Role`, `X-Anycast-Failover`, `X-Edge-RTT-Ms`.
- **Observability**: `GET /anycast/status` and `GET /anycast/healthz`.

---

## 5. Phase 6: Zero-Envoy gRPC-Web API, Custom Domains/Routes & Isolate Concurrency

### 5.1 Zero-Envoy gRPC-Web Management Server (`internal/grpcweb/`)
- Mounted directly inside `workerd-api` (`:8787`) at `/grpc/workerd.v1.<Service>/<Method>` — **zero Envoy sidecar required** (see [GRPC_WEB.md](./GRPC_WEB.md)).
- Implements all 6 services defined in [proto/workerd/v1/management.proto](../proto/workerd/v1/management.proto) with generated Proto3 Go types (`internal/grpcweb/workerdv1/management.pb.go`):
  - **`WorkerService`**: `ListWorkers`, `GetWorker`, `DeployWorker`, `DeleteWorker`, `UpdateWorkerSettings`, `UpdateWorkerScaling`, `ListDeployments`, `RollbackDeployment`, `InvokeWorker`, `GetWorkerMetrics`, `ListWorkerSecrets`, `UpsertWorkerSecret`, `DeleteWorkerSecret`, `GetWorkerLogs`.
  - **`TriggerService`**: `ListCustomDomains`, `AddCustomDomain`, `DeleteCustomDomain`, `ListCustomRoutes`, `AddCustomRoute`, `DeleteCustomRoute`, `ListCronTriggers`, `UpdateCronTriggers`, `TriggerCronNow`.
  - **`BindingService`**: `ListBindingCatalog` (all 26 official Cloudflare bindings with live `BINDINGS_CONFIG_JSON` / `BINDING_<KEY_UPPER>_ENABLED` Helm toggles plus `requiresDownstream`, `downstreamConfigured`, `downstreamProvider`, and `downstreamHint` metadata), `ListWorkerBindings`, `UpdateWorkerBindings`, `ListCustomBindings`, `UpsertCustomBinding`, `DeleteCustomBinding`, `TestCustomBinding`.
  - **`ResourceService`**: `GetStorageBackends`, KV CRUD/keys/values, R2 buckets + `ConfigureR2Backing` + objects, D1 CRUD + `QueryD1`, Durable Objects (`ListDurableObjectNamespaces` / `ListDurableObjects` + `InspectDurableObject`), Queues, Analytics + `QueryAnalyticsSQL`, Vectorize, Workflows, Secrets Store, and `InvokeNativeBinding`.
  - **`ClusterService`**: `GetClusters`, `GetClusterDetail`, `GetLagMatrix`, `TriggerSync`, `TriggerFailover`, `GetAnycastStatus`.
  - **`PlatformService`**: `GetBranding` (public), `UpdateBranding` (admin), `GetAuthProviders` (public), `GetCurrentUser` (public), `Login` (public), `Logout`, `ListUsers`/`CreateUser`/`UpdateUser`/`DeleteUser` (admin), `ListTokens`/`CreateToken`/`DeleteToken`.
- **Wire Protocol Support**:
  - `application/grpc-web+json` & `application/grpc-web-text+json` (5-byte length-prefixed `0x00` JSON data frame + `0x80` trailer frame; base64-encoded for `-text`; accepts both `camelCase` and `snake_case` input and emits deterministic `camelCase` JSON).
  - `application/grpc-web+proto` & `application/grpc-web-text+proto` (real Proto3 binary wire format via `google.golang.org/protobuf` with 5-byte framing + `0x80` trailer frame).
  - `application/json` (Connect-Web unary JSON fallback for `curl` debugging with `Grpc-Status` / `Grpc-Message` HTTP headers).
- **CORS & Auth/RBAC**: Exposes `grpc-status, grpc-message, grpc-status-details-bin, x-grpc-web`; wires into `auth.Manager` (keeping `PlatformService/GetBranding`, `GetAuthProviders`, `GetCurrentUser`, and `Login` public even under `AUTH_MODE=required`).

### 5.2 Custom Domains & Wildcard Custom Routes (Wrangler + Store + Gateway + Anycast)
- **Wrangler v4 API (`internal/wrangler/domains_routes.go`)**:
  - `GET/PUT/DELETE /client/v4/accounts/:a/workers/domains[ /records ][/:id]`
  - `GET/POST/PUT/DELETE /client/v4/zones/:z/workers/routes[/:id]`
  - Parses `routes[]`, `custom_domain`, `custom_domains[]`, `placement`, and `scaling` directly from Wrangler deploy multipart `metadata` JSON.
- **Persistence (`internal/store/`)**: Both `MemoryStore` and `K8sStore` persist `customDomains[]`, `routes[]`, `scaling`, `placement`, `usageModel`, and `bindings` on the `Worker` CRD `spec` and sync changes to Erlang RPC (`domain.upsert`, `route.pattern_upsert`, `scaling.set_policy`).
- **Anycast Router (`internal/anycast/router.go`)**: Syncs the live custom domain/route table from Primary Ingress (`GET /api/v1/routes/table`), routes Custom Domain and wildcard Custom Route traffic to the nearest healthy POP (with `X-Workerd-Route-Match` and cross-coast failover), and forwards `/grpc/*` to East Coast Primary Ingress with automatic failover.

### 5.3 Live Per-Worker Isolate Concurrency Limiter & Metrics (`internal/gateway/concurrency.go`)
- Instruments every proxied Worker request with per-worker atomic `inFlight` tracking, active/desired isolate pools, request/error counters, a 1024-sample `p50`/`p95`/`p99` latency ring buffer, 60-minute time-series buckets, and a bounded 50-entry `scaleEvents[]` log.
- Enforces `maxRequestsPerIsolate` using least-loaded isolate slot routing (`X-Workerd-Isolate-Slot`, `X-Workerd-Active-Isolates`), automatic scale-up within `[minIsolates, maxIsolates]`, queueing/backpressure when saturated (returning `429 Too Many Requests` on context expiration), cooldown-protected scale-down (`scaleDownCooldownSeconds`), and asynchronous Erlang RPC `scaling.record_request` telemetry.

---

## 6. Running & Testing Locally

```bash
# Run all unit, crypto (OIDC/SAML/OAuth2), Branding, Multi-Region Clusters, Anycast Router, K8s fake client, and real wrangler login E2E tests
cd api && go vet ./... && go test -race -v ./...

# Build both binaries (workerd-api + anycast-router)
cd api && go build ./cmd/api ./cmd/anycast-router

# Tokenless Wrangler Login against local workerd-api
export CLOUDFLARE_API_BASE_URL="http://127.0.0.1:8787/client/v4"
export WRANGLER_AUTH_URL="http://127.0.0.1:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://127.0.0.1:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://127.0.0.1:8787/oauth2/revoke"
export WRANGLER_SEND_METRICS=false
wrangler login
wrangler whoami
wrangler deploy
wrangler logout
```
