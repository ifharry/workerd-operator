# All 26 Official Cloudflare Workers Bindings

`workerd-operator` supports **all 26 official Cloudflare Workers bindings**—plus in-isolate binary/Wasm/CryptoKey primitives, Cron Triggers, and extensible [`CustomBinding` CRDs](/bindings/custom).

Every binding is implemented as an isolated plugin across `rpc/` (Erlang) and `operator/` (Go `capnpgen`) and can be enabled or disabled independently per cluster in Helm via `bindings.<key>.enabled`.

- **16 Native Operator-Runtime Bindings** run out of the box (`enabled: true` by default).
- **10 Downstream-Backed Bindings** connect to real external services (`enabled: false` by default) and return HTTP `412 Precondition Failed` (`downstream_not_configured`) if enabled without downstream configuration.

---

## Complete 26-Binding Inventory

| # | Official Binding | Key | Category | `wrangler.toml` Block | Wrangler Metadata `type` | Helm Toggle Flag | Default | Downstream Required? |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | **AI** | `ai` | AI & ML | `[ai]` | `ai` | `bindings.ai.enabled` | `false` | **Yes** (OpenAI / vLLM / Ollama) |
| 2 | **AI Search** | `ai_search` | AI & ML | `[[ai_search]]` / `[[ai_search_namespaces]]` | `ai_search` / `ai_search_namespace` | `bindings.ai_search.enabled` | `false` | **Yes** (Qdrant / Meilisearch / HTTP) |
| 3 | **Analytics Engine** | `analytics_engine` | Observability | `[[analytics_engine_datasets]]` | `analytics_engine` | `bindings.analytics_engine.enabled` | `true` | Optional (ClickHouse / OTLP sink) |
| 4 | **Analytics SQL** | `analytics_sql` | Observability | `[analytics]` | `analytics_sql` / `analytics` | `bindings.analytics_sql.enabled` | `false` | **Yes** (ClickHouse) |
| 5 | **Assets** | `assets` | Compute & Assets | `[assets]` | `assets` | `bindings.assets.enabled` | `true` | No (Native `workerd` DiskDirectory / ConfigMap) |
| 6 | **Browser Run** | `browser_run` | Compute & Browser | `[browser]` | `browser` | `bindings.browser_run.enabled` | `false` | **Yes** (Browserless / Playwright / Browser-Use / CDP) |
| 7 | **D1** | `d1` | Storage & Data | `[[d1_databases]]` | `d1` | `bindings.d1.enabled` | `true` | No (Native SQLite PVC / ETS SQL) |
| 8 | **Dispatcher (Workers for Platforms)** | `dispatcher` | Compute & Routing | `[[dispatch_namespaces]]` | `dispatch_namespace` | `bindings.dispatcher.enabled` | `true` | No (Native Operator/Erlang Worker registry) |
| 9 | **Durable Objects** | `durable_objects` | Compute & State | `[[durable_objects.bindings]]` | `durable_object_namespace` | `bindings.durable_objects.enabled` | `true` | No (Native `workerd` / Erlang ETS / Redis) |
| 10 | **Dynamic Worker Loaders** | `worker_loader` | Compute & Sandboxing | `[[worker_loaders]]` | `worker_loader` | `bindings.worker_loader.enabled` | `true` | No (Native sandboxed `workerd` loader) |
| 11 | **Environment Variables** | `vars` | Configuration | `[vars]` | `plain_text`, `json` | `bindings.vars.enabled` | `true` | No (In-isolate native) |
| 12 | **Hyperdrive** | `hyperdrive` | Networking & DB | `[[hyperdrive]]` | `hyperdrive` | `bindings.hyperdrive.enabled` | `true` | User Postgres/MySQL connection string |
| 13 | **Images** | `images` | Media | `[images]` | `images` | `bindings.images.enabled` | `false` | **Yes** (imgproxy / Thumbor / Imaginary) |
| 14 | **KV** | `kv` | Storage & Data | `[[kv_namespaces]]` | `kv_namespace` | `bindings.kv.enabled` | `true` | No (Native ETS or Redis + HLC CRDT) |
| 15 | **Media Transformations** | `media` | Media | `[media]` | `media` | `bindings.media.enabled` | `false` | **Yes** (FFmpeg service / Mux / Livepeer) |
| 16 | **mTLS** | `mtls` | Security & Networking | `[[mtls_certificates]]` | `mtls_certificate` | `bindings.mtls.enabled` | `false` | **Yes** (Kubernetes `kubernetes.io/tls` Secrets) |
| 17 | **Queues** | `queues` | Messaging | `[[queues.producers]]` / `[[queues.consumers]]` | `queue` | `bindings.queues.enabled` | `true` | No (Native Erlang ETS / Redis) |
| 18 | **R2** | `r2` | Storage & Data | `[[r2_buckets]]` | `r2_bucket` | `bindings.r2.enabled` | `true` | Backing S3/MinIO/GCS/PVC bucket |
| 19 | **Rate Limiting** | `rate_limiting` | Security & Networking | `[[ratelimits]]` | `ratelimit` | `bindings.rate_limiting.enabled` | `true` | No (Native Erlang sliding window) |
| 20 | **Secrets** | `secrets` | Security & Config | `wrangler secret put` | `secret_text`, `secret_key` | `bindings.secrets.enabled` | `true` | No (Kubernetes `Secret`) |
| 21 | **Secrets Store** | `secrets_store` | Security & Config | `[[secrets_store_secrets]]` | `secrets_store_secret` | `bindings.secrets_store.enabled` | `false` | **Yes** (Vault / K8s Secrets / Azure Key Vault) |
| 22 | **Service Bindings** | `services` | Compute & Routing | `[[services]]` | `service` | `bindings.services.enabled` | `true` | No (Direct K8s ClusterIP `ExternalServer`) |
| 23 | **Stream** | `stream` | Media | `[stream]` | `stream` | `bindings.stream.enabled` | `false` | **Yes** (Mux / MediaMTX / Livepeer) |
| 24 | **Vectorize** | `vectorize` | AI & Data | `[[vectorize]]` | `vectorize` | `bindings.vectorize.enabled` | `false` | **Yes** (Qdrant / Milvus / pgvector / Pinecone) |
| 25 | **Version Metadata** | `version_metadata` | Observability | `[version_metadata]` | `version_metadata` | `bindings.version_metadata.enabled` | `true` | No (Native in-isolate `json` binding) |
| 26 | **Workflows** | `workflows` | Orchestration | `[[workflows]]` | `workflow` | `bindings.workflows.enabled` | `true` | Optional (Native Erlang engine or Temporal) |

### Additional Built-In Primitives

- **In-Isolate Blobs & Crypto:** `[[data_blobs]]` (`data` / `data_blob`), `[[text_blobs]]` (`text_blob`), `[[wasm_modules]]` (`wasm_module` / ESM `.wasm`), and `crypto_key`.
- **Cron Triggers:** `[triggers] crons = [...]` dispatched by the elected POP leader.
- **Custom Bindings:** Arbitrary `[[unsafe.bindings]]` types backed by [`CustomBinding` CRDs](/bindings/custom).

---

## Feature Gating Behavior

Toggle precedence (highest first):
1. Environment variable `BINDING_<KEY_UPPER>_ENABLED=true|false`
2. Helm ConfigMap `BINDINGS_CONFIG_JSON` (from `values.yaml` → `bindings.<key>.enabled`)
3. `WorkerdCluster.spec.bindings.<key>.enabled`

When a binding is disabled (`enabled: false`):
- `workerd-operator` (`capnpgen`) rejects Workers attempting to bind it and sets `Worker.status.phase=Failed` with condition `BindingDisabled=True`.
- `workerd-rpc` returns HTTP `403` `{ "ok": false, "error": { "code": "binding_disabled", "message": "..." } }`.
- The Web UI Binding Catalog marks it **Disabled** and shows the exact Helm `--set bindings.<key>.enabled=true` flag.

Inspect the live catalog via gRPC-Web:

```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.BindingService/ListBindingCatalog \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{}' | jq '.bindings[] | {key, enabled, requiresDownstream, downstreamConfigured}'
```

---

## Browse by Category

- [Core Native Bindings](/bindings/core) — KV, Durable Objects, R2, D1, Queues, Services, Assets, Vars, Secrets, Analytics Engine, Rate Limiting, Hyperdrive, Cron Triggers
- [Downstream-Backed Bindings](/bindings/downstream) — AI, AI Search, Analytics SQL, Browser Run, Images, Media, Stream, Vectorize, mTLS, Secrets Store
- [Platform Runtime Bindings](/bindings/platform) — Dispatcher (Workers for Platforms), Dynamic Worker Loaders, Version Metadata, Workflows
- [Custom Bindings (CRD)](/bindings/custom) — Build your own binding types with `CustomBinding` CRDs, Erlang providers, custom JS `clientShim`, and `[[unsafe.bindings]]`
