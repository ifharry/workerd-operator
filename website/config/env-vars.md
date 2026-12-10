# Environment Variables Reference

Authoritative reference of all environment variables read by `workerd-rpc`, `workerd-operator`, `workerd-api`, and `anycast-router`.

---

## 1. `workerd-rpc` (Erlang/OTP)

### Core Transport & Clustering

| Variable | Default | Description |
| --- | --- | --- |
| `RPC_TCP_PORT` | `9090` | Length-prefixed `{packet, 4}` TCP JSON-RPC listen port (`0` = ephemeral) |
| `RPC_HTTP_PORT` | `8081` | HTTP/1.1 & SSE bridge listen port (`0` = ephemeral) |
| `RPC_AUTH_TOKEN` | *(empty)* | Shared control-plane token (`X-Workerd-Operator-Token` / `Bearer` / JSON `auth_token`) |
| `RPC_NODE_NAME` / `ERLANG_NODE_NAME` | *(unset)* | Distributed Erlang node name (enables `-name` + dist port `9100`) |
| `RPC_COOKIE` / `ERLANG_COOKIE` | `workerd_rpc_cluster_cookie` | Distributed Erlang cluster cookie |
| `RPC_HEADLESS_SERVICE` / `ERLANG_PEER_DNS` | *(unset)* | Kubernetes headless Service FQDN for async A+PTR peer discovery |

### POP Identity, Anycast & Federation

| Variable | Default | Description |
| --- | --- | --- |
| `POP_ID` | `pop-local` | Unique POP identifier |
| `POP_NAME` | `POP_ID` | Human-readable POP name |
| `POP_REGION` | `local` | Region label (e.g. `us-east-1`, `us-west-2`) |
| `POP_COAST` | `""` | Coast/geo grouping (`east`, `west`, or `""`) |
| `POP_ROLE` | `edge` | Anycast role (`primary_ingress` or `edge`) |
| `POP_PRIORITY` | `100` | Global Leader election priority (higher preferred) |
| `POP_PUBLIC_URL` | `""` | Public base URL of this POP |
| `ANYCAST_IPS` / `ANYCAST_VIPS` | `[]` | Comma-separated Anycast VIPs |
| `ANYCAST_DOMAIN` | `""` | Single global Anycast domain |
| `PUBLIC_DOMAIN` | `ANYCAST_DOMAIN` | Primary wildcard domain for `<worker>.<domain>` routing |
| `SIMULATED_WAN_RTT_MS` | `0` | Optional artificial WAN RTT (ms) for local multi-POP testing |
| `FEDERATION_ENABLED` | auto | Enables federation (`true` automatically if `FEDERATION_PEERS` is non-empty) |
| `FEDERATION_TOKEN` / `FEDERATION_SECRET` | *(empty)* | Shared secret validated via `X-Workerd-Federation-Token` |
| `FEDERATION_PEERS` | `[]` | JSON array or CSV `id@region=http://host:8081` peer list |
| `FEDERATION_SYNC_INTERVAL_MS` / `_SEC` | `5000` | Heartbeat & anti-entropy sync interval |
| `FEDERATION_LEASE_TTL_MS` / `_SEC` | `15000` | Global Leader lease TTL |

### Storage Backends

| Variable | Default | Description |
| --- | --- | --- |
| `KV_BACKEND` | `ets` | `ets` or `redis` |
| `KV_REDIS_URL` | `""` | Redis URL (`redis://host:6379/0`) when `KV_BACKEND=redis` |
| `R2_BACKEND` | `memory` | `s3`, `filesystem`, or `memory` |
| `R2_REQUIRE_BACKING_BUCKET` | `false` (`true` in Helm) | Enforce configured backing bucket before R2 operations |
| `R2_DATA_DIR` | `/data/r2` | Directory for `filesystem` R2 storage |
| `R2_S3_ENDPOINT`, `R2_S3_REGION`, `R2_S3_BUCKET`, `R2_S3_ACCESS_KEY_ID`, `R2_S3_SECRET_ACCESS_KEY` | `""` | Default S3 backing bucket configuration |
| `D1_BACKEND` | `memory` (`sqlite` in Helm) | `sqlite` or `memory` |
| `D1_DATA_DIR` | `/data/d1` | Directory for `.sqlite` D1 files |
| `DO_BACKEND` / `DO_DATA_DIR` | `ets` / `/data/do` | Durable Objects storage backend (`ets`, `redis`, `filesystem`) |
| `QUEUE_BACKEND` | `ets` | Queues backend (`ets` or `redis`) |

### Bindings Feature Toggles & Downstream Connectors

| Variable | Description |
| --- | --- |
| `BINDINGS_CONFIG_JSON` | Full JSON representation of `values.bindings` |
| `BINDING_<KEY_UPPER>_ENABLED` | Highest-precedence `true`\|`false` override for any of the 26 bindings |
| `BINDING_AI_MODELS_JSON`, `BINDING_AI_BASE_URL`, `BINDING_AI_API_KEY` | Workers AI downstream OpenAI/vLLM/Ollama config |
| `BINDING_AI_SEARCH_PROVIDER`, `BINDING_AI_SEARCH_ENDPOINT`, `BINDING_AI_SEARCH_API_KEY` | AI Search (`qdrant` \| `meilisearch` \| `http`) |
| `BINDING_ANALYTICS_SQL_CLICKHOUSE_URL`, `BINDING_ANALYTICS_SQL_DATABASE`, `BINDING_ANALYTICS_SQL_USER`, `BINDING_ANALYTICS_SQL_PASSWORD` | Analytics SQL ClickHouse connector |
| `BINDING_ANALYTICS_ENGINE_CLICKHOUSE_URL`, `BINDING_ANALYTICS_ENGINE_OTLP_ENDPOINT` | Optional Analytics Engine external sinks |
| `BINDING_BROWSER_RUN_PROVIDER`, `BINDING_BROWSER_RUN_ENDPOINT`, `BINDING_BROWSER_RUN_TOKEN` | Browser Run (`browserless` \| `playwright` \| `browser-use` \| `cdp`) |
| `BINDING_IMAGES_PROVIDER`, `BINDING_IMAGES_ENDPOINT`, `BINDING_IMAGES_API_KEY` | Images (`imgproxy` \| `thumbor` \| `imaginary`) |
| `BINDING_MEDIA_PROVIDER`, `BINDING_MEDIA_ENDPOINT`, `BINDING_MEDIA_API_KEY` | Media Transformations (`ffmpeg` \| `mux` \| `livepeer`) |
| `BINDING_STREAM_PROVIDER`, `BINDING_STREAM_ENDPOINT`, `BINDING_STREAM_API_KEY` | Stream (`mux` \| `mediamtx` \| `livepeer`) |
| `BINDING_VECTORIZE_PROVIDER`, `BINDING_VECTORIZE_ENDPOINT`, `BINDING_VECTORIZE_API_KEY` | Vectorize (`qdrant` \| `milvus` \| `pgvector` \| `pinecone`) |
| `BINDING_MTLS_CERTS_JSON` | JSON array of mTLS client certificate/key bundles from K8s TLS Secrets |
| `BINDING_SECRETS_STORE_PROVIDER`, `BINDING_SECRETS_STORE_ENDPOINT`, `BINDING_SECRETS_STORE_TOKEN` | Secrets Store (`vault` \| `k8s` \| `azure_key_vault`) |
| `BINDING_WORKFLOWS_PROVIDER`, `BINDING_WORKFLOWS_ENDPOINT` | Optional Workflows engine override (`native` \| `temporal`) |
| `WORKER_LOADER_WORKERD_BIN` | Optional local `workerd` binary path for Dynamic Worker Loaders |

---

## 2. `workerd-operator` (Go Controller)

| Environment Variable | CLI Flag | Default | Description |
| --- | --- | --- | --- |
| `RPC_TCP_ADDR` | `--rpc-addr` | `workerd-rpc.workerd-system.svc.cluster.local:9090` | Erlang RPC TCP endpoint |
| `RPC_HTTP_ADDR` | `--rpc-http-addr` | `workerd-rpc.workerd-system.svc.cluster.local:8081` | Erlang RPC HTTP endpoint embedded into Worker `config.capnp` |
| `RPC_AUTH_TOKEN` | `--rpc-auth-token` | *(empty)* | Shared Erlang RPC control-plane token |
| `OPERATOR_NAMESPACE` | `--operator-namespace` | `workerd-system` | Namespace for shared `CustomBinding`s & leader `Lease` |
| `WORKERS_NAMESPACE` | `--workers-namespace` | *(empty = all)* | Restrict `Worker` reconciliation to one namespace |
| `WORKERD_IMAGE` | `--workerd-image` | `docker.io/cloudflare/workerd:1.20261207.1` | Default `cloudflare/workerd` runtime image |
| `PUBLIC_BASE_URL` | `--public-base-url` | `http://localhost:8787` | Base URL reported in `Worker.status.publicURL` |
| `PUBLIC_DOMAIN` | `--public-domain` | *(empty)* | Wildcard domain for subdomain URLs |
| `WORKERD_SHUTDOWN_DELAY_MS` | `--shutdown-delay-ms` | `5000` | Graceful drain delay injected into `workerd` pods |
| `POP_ID` / `POP_REGION` | `--pop-id` / `--pop-region` | *(empty)* | Scopes Kubernetes Lease ID (`workerd-operator-<pop-id>-leader`) |
| `FEDERATION_SYNC_INTERVAL_SEC` | `--federation-sync-interval` | `5` | Replicated `WorkerVersion` poll interval |
| `AUTOSCALER_POLL_INTERVAL_SEC` | `--autoscaler-poll-interval` | `5` | Isolate concurrency autoscaler poll interval |
| `HEALTH_PROBE_BIND_ADDRESS` | `--health-probe-bind-address` | `:8082` | Health and readiness probe bind address |
| `METRICS_BIND_ADDRESS` | `--metrics-bind-address` | `0` | Controller metrics bind address (`0` = disabled) |
| — | `--leader-elect` | `false` (`true` in Helm) | Enable Kubernetes Lease leader election |
| `BINDINGS_CONFIG_JSON` / `BINDING_<KEY_UPPER>_ENABLED` | — | all `true` | Binding enable/disable gating in `capnpgen` |

---

## 3. `workerd-api` (Go API, gRPC-Web, Auth & Gateway)

| Variable | Default | Description |
| --- | --- | --- |
| `API_PORT` | `8787` | HTTP/WebSocket listen port |
| `API_TOKEN` | `dev-token` | Static admin Bearer token for CI/Wrangler |
| `ACCOUNT_ID` / `ACCOUNT_NAME` / `USER_EMAIL` | `default` / `workerd-operator` / `dev@workerd.local` | Account identity returned to Wrangler |
| `SUBDOMAIN` | `workerd-local` | Default `workers.dev` preview subdomain |
| `PUBLIC_BASE_URL` | `http://localhost:8787` | External API base URL |
| `PUBLIC_DOMAIN` / `WORKERD_DOMAIN` | *(empty)* | Wildcard domain for `<worker>.<domain>` routing |
| `BACKEND_MODE` | auto (`k8s` in-cluster, else `memory`) | Persistence store backend |
| `WORKERS_NAMESPACE` / `OPERATOR_NAMESPACE` | `default` / `workerd-system` | Target Kubernetes namespaces |
| `RPC_TCP_ADDR` / `RPC_HTTP_URL` / `RPC_AUTH_TOKEN` | *(empty)* | Erlang RPC connection settings |
| `UI_DIST_DIR` | *(empty)* | Path to built static Web UI bundle (`ui/dist`) |
| `DEFAULT_WORKERD_URL` | *(empty)* | Fallback `workerd` upstream URL in local Compose mode |
| `POP_ID`, `POP_NAME`, `POP_REGION`, `POP_COAST`, `POP_ROLE`, `POP_PRIORITY` | `pop-local`, `""`, `local`, auto, `edge`, `100` | POP identity metadata |
| `ANYCAST_IPS` / `ANYCAST_VIPS`, `ANYCAST_DOMAIN`, `ANYCAST_ROUTER_URL` | `[]`, `""`, `""` | Anycast metadata and router status URL |
| `CLUSTER_PEER_APIS` | *(empty)* | CSV `popId=url` entries for `/api/v1/clusters` fan-out |
| `BRAND_NAME`, `BRAND_TAGLINE`, `BRAND_LOGO_URL`, `BRAND_LOGO_DARK_URL`, `BRAND_FAVICON_URL`, `BRAND_DOMAIN`, `BRAND_ACCENT_COLOR`, `BRAND_SUPPORT_URL` | `"Workerd Operator"`, `"#F6821F"`, etc. | Seed values for white-label branding |
| `AUTH_MODE` / `AUTH_ENABLED` | `optional` | `disabled`, `optional`, or `required` (`AUTH_ENABLED=true` → `required`) |
| `AUTH_ADMIN_USER`, `AUTH_ADMIN_EMAIL`, `AUTH_ADMIN_PASSWORD`, `AUTH_SESSION_SECRET` | `admin`, `admin@workerd.local`, `admin`, random | Local bootstrap admin and session signing secret |
| `OAUTH_ALLOWED_CLIENT_IDS` / `WRANGLER_CLIENT_ID` | Wrangler prod & staging IDs | Extra allowed OAuth 2.0 client IDs |
| `OIDC_ENABLED`, `OIDC_NAME`, `AUTH_OKTA_DOMAIN`, `OIDC_ISSUER_URL`, `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET`, `OIDC_REDIRECT_URL`, `OIDC_SCOPES`, `OIDC_GROUPS_CLAIM`, `OIDC_ADMIN_GROUPS`, `OIDC_DEV_GROUPS` | disabled | Okta / OIDC SSO configuration |
| `SAML_ENABLED`, `SAML_NAME`, `SAML_ENTITY_ID`, `SAML_ACS_URL`, `SAML_IDP_SSO_URL`, `SAML_IDP_CERT_PEM`, `SAML_IDP_METADATA_URL`, `SAML_GROUPS_ATTR`, `SAML_ADMIN_GROUPS`, `SAML_DEV_GROUPS` | disabled | SAML 2.0 SP configuration |
| `BINDINGS_CONFIG_JSON` / `BINDING_<KEY_UPPER>_ENABLED` | — | Binding catalog toggle visibility |

---

## 4. `anycast-router` (Go Edge Anycast Router)

| Variable | Default | Description |
| --- | --- | --- |
| `LISTEN_ADDR` / `ANYCAST_PORT` | `:8787` | HTTP listen address |
| `ANYCAST_VIPS` / `ANYCAST_IPS` | `198.51.100.10,203.0.113.10` | Comma-separated advertised Anycast VIPs |
| `ANYCAST_DOMAIN` | `edge.workerd.local` | Single global Anycast domain |
| `ANYCAST_POPS` | *(empty)* | JSON array or pipe-delimited CSV: `pop_id\|region\|coast\|role\|api_url[\|workerd_url[\|cidrs[\|name]]]` |
| `ANYCAST_HEALTH_INTERVAL_MS` | `2000` | Active POP health probe interval (ms) |
| `ANYCAST_HEALTH_TIMEOUT_MS` | `1500` | Active POP health probe timeout (ms) |
| `ANYCAST_DATA_PLANE_VIA_GATEWAY` | `false` | Route Worker data plane via each POP's `api_url` gateway instead of direct `workerd_url` |
