# Cloudflare Workers Bindings Matrix (`workerd-operator` Phase 6)

> **Authoritative Source:** Fetched directly from `https://developers.cloudflare.com/workers/runtime-apis/bindings/index.md` on 2026-12-09 (Cloudflare Docs `dateModified: 2026-10-12`) plus linked per-binding reference subpages.

This document is the single source of truth for **all 26 official Cloudflare Workers bindings** (plus in-isolate binary/key primitives, Cron Triggers, and extensible `CustomBinding` CRDs), their Helm feature-toggle flags (`bindings.<key>.enabled`), exact Wrangler & JS runtime contracts, and the **disjoint per-binding plugin files** so parallel agents can implement bindings with zero merge conflicts.

---

## 1. Complete Inventory — All 26 Official Cloudflare Workers Bindings

| # | Official Cloudflare Binding | Canonical Key (`<key>`) | Category | `wrangler.toml` Block | Wrangler Metadata `type` | Helm Toggle Flag (`values.yaml`) | Default | Downstream Service | Status | Disjoint Plugin Files (Erlang / Go) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | **AI** | `ai` | AI & ML | `[ai]` | `ai` | `bindings.ai.enabled` | `false` | **Required:** OpenAI / vLLM / Ollama models map (`BINDING_AI_MODELS_JSON` / `BINDING_AI_BASE_URL` + `BINDING_AI_API_KEY`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_ai.erl` / `operator/pkg/capnpgen/binding_ai.go` |
| 2 | **AI Search** | `ai_search` | AI & ML | `[[ai_search]]` / `[[ai_search_namespaces]]` | `ai_search` / `ai_search_namespace` | `bindings.ai_search.enabled` | `false` | **Required:** Qdrant / Meilisearch / HTTP search (`BINDING_AI_SEARCH_ENDPOINT` + `BINDING_AI_SEARCH_API_KEY`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_ai_search.erl` / `operator/pkg/capnpgen/binding_ai_search.go` |
| 3 | **Analytics Engine** | `analytics_engine` | Observability | `[[analytics_engine_datasets]]` | `analytics_engine` | `bindings.analytics_engine.enabled` | `true` | Native ETS + optional ClickHouse/OTLP sink (`BINDING_ANALYTICS_ENGINE_CLICKHOUSE_URL`) | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_analytics.erl` |
| 4 | **Analytics SQL binding** | `analytics_sql` | Observability | `[analytics]` | `analytics_sql` / `analytics` | `bindings.analytics_sql.enabled` | `false` | **Required:** ClickHouse (`BINDING_ANALYTICS_SQL_CLICKHOUSE_URL`, `USER`, `PASSWORD`, `DATABASE`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_analytics_sql.erl` / `operator/pkg/capnpgen/binding_analytics_sql.go` |
| 5 | **Assets** | `assets` | Compute & Assets | `[assets]` | `assets` | `bindings.assets.enabled` | `true` | Native `workerd` DiskDirectory / ConfigMap | Implemented (Phase 4/5) | `operator/pkg/capnpgen/generator.go` + `shims.go` |
| 6 | **Browser Run** | `browser_run` | Compute & Browser | `[browser]` | `browser` | `bindings.browser_run.enabled` | `false` | **Required:** Browserless / Playwright / Browser-Use / CDP (`BINDING_BROWSER_RUN_ENDPOINT` + `BINDING_BROWSER_RUN_TOKEN`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_browser_run.erl` / `operator/pkg/capnpgen/binding_browser_run.go` |
| 7 | **D1** | `d1` | Storage & Data | `[[d1_databases]]` | `d1` | `bindings.d1.enabled` | `true` | Native SQLite (PVC) / ETS | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_d1.erl` |
| 8 | **Dispatcher (Workers for Platforms)** | `dispatcher` | Compute & Routing | `[[dispatch_namespaces]]` | `dispatch_namespace` | `bindings.dispatcher.enabled` | `true` | Native Operator/Erlang Worker registry & proxy | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_dispatcher.erl` / `operator/pkg/capnpgen/binding_dispatcher.go` |
| 9 | **Durable Objects** | `durable_objects` | Compute & State | `[[durable_objects.bindings]]` | `durable_object_namespace` | `bindings.durable_objects.enabled` | `true` | Native `workerd` / Erlang ETS / Redis | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_do.erl` |
| 10 | **Dynamic Worker Loaders** | `worker_loader` | Compute & Sandboxing | `[[worker_loaders]]` | `worker_loader` | `bindings.worker_loader.enabled` | `true` | Native Operator/Erlang sandboxed `workerd` loader | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_worker_loader.erl` / `operator/pkg/capnpgen/binding_worker_loader.go` |
| 11 | **Environment Variables** | `vars` | Configuration | `[vars]` | `plain_text`, `json` | `bindings.vars.enabled` | `true` | In-isolate (`workerd` native) | Implemented (Phase 4/5) | In-isolate (`capnpgen/generator.go`) |
| 12 | **Hyperdrive** | `hyperdrive` | Networking & DB | `[[hyperdrive]]` | `hyperdrive` | `bindings.hyperdrive.enabled` | `true` | User Postgres/MySQL connection string | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_hyperdrive.erl` |
| 13 | **Images** | `images` | Media | `[images]` | `images` | `bindings.images.enabled` | `false` | **Required:** imgproxy / Thumbor / Imaginary (`BINDING_IMAGES_ENDPOINT` + `BINDING_IMAGES_API_KEY`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_images.erl` / `operator/pkg/capnpgen/binding_images.go` |
| 14 | **KV** | `kv` | Storage & Data | `[[kv_namespaces]]` | `kv_namespace` | `bindings.kv.enabled` | `true` | Native ETS / Redis (`KV_BACKEND`) | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_registry.erl` + `workerd_rpc_provider_redis.erl` |
| 15 | **Media Transformations** | `media` | Media | `[media]` | `media` | `bindings.media.enabled` | `false` | **Required:** FFmpeg service / Mux / Livepeer (`BINDING_MEDIA_ENDPOINT` + `BINDING_MEDIA_API_KEY`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_media.erl` / `operator/pkg/capnpgen/binding_media.go` |
| 16 | **mTLS** | `mtls` | Security & Networking | `[[mtls_certificates]]` | `mtls_certificate` | `bindings.mtls.enabled` | `false` | **Required:** K8s TLS Secrets (`BINDING_MTLS_CERTS_JSON`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_mtls.erl` / `operator/pkg/capnpgen/binding_mtls.go` |
| 17 | **Queues** | `queues` | Messaging | `[[queues.producers]]` / `[[queues.consumers]]` | `queue` | `bindings.queues.enabled` | `true` | Native Erlang ETS / Redis (`QUEUE_BACKEND`) | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_queue.erl` |
| 18 | **R2** | `r2` | Storage & Data | `[[r2_buckets]]` | `r2_bucket` | `bindings.r2.enabled` | `true` | S3 / MinIO / GCS / PVC backing bucket (`R2_REQUIRE_BACKING_BUCKET`) | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_r2.erl` + `workerd_rpc_s3.erl` |
| 19 | **Rate Limiting** | `rate_limiting` | Security & Networking | `[[ratelimits]]` | `ratelimit` | `bindings.rate_limiting.enabled` | `true` | Native Erlang sliding/fixed window | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_ratelimit.erl` |
| 20 | **Secrets** | `secrets` | Security & Config | `wrangler secret put` | `secret_text`, `secret_key` | `bindings.secrets.enabled` | `true` | Kubernetes Secret (`worker-secrets-*`) | Implemented (Phase 4/5) | K8s Secret (`capnpgen/generator.go`) |
| 21 | **Secrets Store** | `secrets_store` | Security & Config | `[[secrets_store_secrets]]` | `secrets_store_secret` | `bindings.secrets_store.enabled` | `false` | **Required:** Vault / K8s Secrets / Azure Key Vault (`BINDING_SECRETS_STORE_PROVIDER`, `ENDPOINT`, `TOKEN`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_secrets_store.erl` / `operator/pkg/capnpgen/binding_secrets_store.go` |
| 22 | **Service bindings** | `services` | Compute & Routing | `[[services]]` | `service` | `bindings.services.enabled` | `true` | Direct K8s ClusterIP `ExternalServer` | Implemented (Phase 4/5) | Direct K8s ClusterIP `ExternalServer` |
| 23 | **Stream** | `stream` | Media | `[stream]` | `stream` | `bindings.stream.enabled` | `false` | **Required:** Mux / MediaMTX / Livepeer (`BINDING_STREAM_ENDPOINT` + `BINDING_STREAM_API_KEY`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_stream.erl` / `operator/pkg/capnpgen/binding_stream.go` |
| 24 | **Vectorize** | `vectorize` | AI & Data | `[[vectorize]]` | `vectorize` | `bindings.vectorize.enabled` | `false` | **Required:** Qdrant / Milvus / pgvector / Pinecone (`BINDING_VECTORIZE_PROVIDER`, `ENDPOINT`, `API_KEY`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_vectorize.erl` / `operator/pkg/capnpgen/binding_vectorize.go` |
| 25 | **Version metadata** | `version_metadata` | Observability | `[version_metadata]` | `version_metadata` | `bindings.version_metadata.enabled` | `true` | Native Operator in-isolate `json` binding | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_version_metadata.erl` / `operator/pkg/capnpgen/binding_version_metadata.go` |
| 26 | **Workflows** | `workflows` | Orchestration | `[[workflows]]` | `workflow` | `bindings.workflows.enabled` | `true` | Native Erlang durable workflow engine + optional Temporal override (`BINDING_WORKFLOWS_PROVIDER`) | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_workflows.erl` / `operator/pkg/capnpgen/binding_workflows.go` |

### Additional Built-In Primitives & Extensions (Already Implemented)

| Primitive / Extension | `wrangler.toml` / CRD | Metadata `type` | Status |
| --- | --- | --- | --- |
| Binary / Text / Wasm / CryptoKey In-Isolate Bindings | `[[data_blobs]]`, `[[text_blobs]]`, `[[wasm_modules]]`, `crypto_key` | `data`, `data_blob`, `text_blob`, `wasm_module`, `crypto_key` | Implemented (Phase 4/5) |
| Cron Triggers | `[triggers] crons = [...]` | `Worker.spec.crons` | Implemented (Phase 4/5) |
| Extensible Custom Bindings | `[[unsafe.bindings]]` + `CustomBinding` CRD | Any custom `bindingType` | Implemented (Phase 1–5) |

**Summary:** 12 of 26 official bindings are live from Phases 4–5; **14 new bindings** are being added in Phase 6 to achieve **26/26 (100%) parity** with Cloudflare's official Workers Bindings index.

---

## 2. Detailed Specifications for All 14 New Phase 6 Bindings

Every new binding follows the **Modular Per-Binding Plugin Architecture** (see [PROTOCOL.md §13](./PROTOCOL.md#13-modular-per-binding-plugin-architecture)):
- **Erlang module:** `rpc/src/bindings/workerd_binding_<key>.erl` implementing `-behaviour(workerd_native_binding).`
- **Go capnpgen plugin:** `operator/pkg/capnpgen/binding_<key>.go` self-registering via `init()` (`RegisterNativeBinding(...)`) with its embedded ES module shim `"workerd-operator:<key>-binding"`.
- **Erlang HTTP route:** `POST /rpc/v1/native/<key>/<op>` (routed automatically by `workerd_native_bindings`, gated by `bindings.<key>.enabled`).
- **Disabled behavior:** If `bindings.<key>.enabled == false`, `capnpgen` rejects deployment with `binding '<key>' is disabled by cluster configuration (bindings.<key>.enabled=false)`, and `workerd_native_bindings` returns HTTP `403` `{ "ok": false, "error": { "code": "binding_disabled", "message": "..." } }`.
- **Real Downstream Service Guard (`412 downstream_not_configured`):** For all **10 downstream-backed Phase 6 bindings** (`ai`, `ai_search`, `analytics_sql`, `browser_run`, `images`, `media`, `mtls`, `secrets_store`, `stream`, `vectorize`), `workerd-operator` does **NOT** fake or re-implement an LLM, ClickHouse, headless browser, vector database, or video transcoder from scratch. Instead, each plugin is a **real downstream service connector**! If a downstream-backed binding is enabled (`bindings.<key>.enabled: true`) without its required downstream endpoint/credentials configured, EVERY invocation MUST return HTTP `412 Precondition Failed` with `{ "ok": false, "error": { "code": "downstream_not_configured", "message": "<actionable Helm/env hint>" } }`. Unit & integration tests spin up real local Erlang HTTP mock downstream servers to verify full protocol translation end-to-end!

---

### 2.1 AI (`ai`)
- **Docs:** `https://developers.cloudflare.com/workers-ai/get-started/workers-wrangler/`
- **Wrangler config:** `[ai]` `binding = "AI"` (metadata `type: "ai"`).
- **JS API Surface (`env.AI`):**
  - `await env.AI.run(model, inputs, options?)`:
    - Supports chat/text models (`{ prompt }` or `{ messages: [{ role, content }] }`), embeddings (`{ text: string | string[] }` -> `{ shape, data: number[][] }`), classification (`{ text }` -> `[{ label, score }]`), and translation/summarization.
    - Returns `{ response, usage, model }` (or `{ shape, data }` for embedding models like `@cf/baai/bge-*`).
  - `env.AI.gateway(gatewayId)`: returns gateway helper `{ getLog(id), patchLog(id, data), getUrl(provider?) }`.
  - `await env.AI.models(params?)`: lists available models.
- **Erlang Backend (`workerd_binding_ai`):**
  - **Requires downstream service (`412 downstream_not_configured` if unconfigured):** Reads `BINDING_AI_MODELS_JSON` (mapping Cloudflare model IDs like `@cf/meta/llama-3.1-8b-instruct` -> `{ provider, endpoint, model, apiKey }`) and fallback `BINDING_AI_BASE_URL` + `BINDING_AI_API_KEY`.
  - Translates `env.AI.run(model, inputs)` into real downstream OpenAI-compatible (`/v1/chat/completions`, `/v1/embeddings`, `/v1/images/generations`) or Ollama (`/api/chat`, `/api/embeddings`) HTTP calls via Erlang `httpc`, returning normalized Cloudflare Workers AI response envelopes (`{ response, usage, model }` or `{ shape, data }`).
- **Ops:** `run`, `models`, `gateway_log`.

### 2.2 AI Search (`ai_search`)
- **Docs:** `https://developers.cloudflare.com/ai-search/api/search/workers-binding/`
- **Wrangler config:** `[[ai_search]]` (`binding`, `instance_name`) and `[[ai_search_namespaces]]` (`binding`, `namespace`). Metadata `type: "ai_search"` or `"ai_search_namespace"`.
- **JS API Surface (`env.AI_SEARCH` / `env.MY_SEARCH`):**
  - Instance methods:
    - `await env.MY_SEARCH.search({ query, max_num_results?, filters?, rewrite_query?, ranking_options? })` -> `{ search_query, data: [{ file_id, filename, score, attributes, content: [{ id, type: "text", text }] }], has_more, next_page }`.
    - `await env.MY_SEARCH.chatCompletions({ messages, model?, max_num_results?, stream? })` -> `{ response, data: [...sources], model }`.
  - Namespace methods:
    - `env.AI_SEARCH.get(instanceName)` -> instance handle with `.search(...)` and `.chatCompletions(...)`.
    - `await env.AI_SEARCH.search(instanceName, params)` / `chatCompletions(instanceName, params)`.
- **Erlang Backend (`workerd_binding_ai_search`):**
  - **Requires downstream service (`412 downstream_not_configured` if unconfigured):** Connects to configured `BINDING_AI_SEARCH_PROVIDER` (`qdrant` | `meilisearch` | `http`), `BINDING_AI_SEARCH_ENDPOINT`, and `BINDING_AI_SEARCH_API_KEY` (plus optional `BINDING_AI_BASE_URL` for `chatCompletions` synthesis).
- **Ops:** `search`, `chat_completions`, `index_document`, `delete_document`, `list_instances`.

### 2.3 Analytics SQL Binding (`analytics_sql`)
- **Docs:** `https://developers.cloudflare.com/workers/runtime-apis/bindings/analytics-sql/`
- **Wrangler config:** `[analytics]` `binding = "ANALYTICS_SQL"`. Metadata `type: "analytics_sql"` (also accept `"analytics"`).
- **JS API Surface (`env.ANALYTICS_SQL`):**
  - `await env.ANALYTICS_SQL.query({ query: string, params?: Record<string, string | number | boolean> })` -> `{ data: Row[], meta: [{ name, type }], rows: number, rows_before_limit_at_least: number }`.
- **Erlang Backend (`workerd_binding_analytics_sql`):**
  - **Requires downstream ClickHouse (`412 downstream_not_configured` if unconfigured):** Connects to `BINDING_ANALYTICS_SQL_CLICKHOUSE_URL` with `BINDING_ANALYTICS_SQL_DATABASE`, `BINDING_ANALYTICS_SQL_USER`, and `BINDING_ANALYTICS_SQL_PASSWORD` over ClickHouse's native HTTP interface (`POST /?database=...&default_format=JSON&param_<k>=<v>`), returning ClickHouse's `{ data, meta, rows, rows_before_limit_at_least }` directly!
- **Ops:** `query`, `datasets`.

### 2.4 Browser Run (`browser_run`)
- **Docs:** `https://developers.cloudflare.com/browser-run/` & `https://developers.cloudflare.com/browser-run/get-started/`
- **Wrangler config:** `[browser]` `binding = "BROWSER"`. Metadata `type: "browser"`.
- **JS API Surface (`env.BROWSER`):**
  - `await env.BROWSER.quickAction(action, options)` where `action` is `"screenshot" | "pdf" | "content" | "markdown" | "json" | "scrape" | "links"`.
  - `await env.BROWSER.fetch(requestOrUrl, init?)`: forwards browser session/CDP requests.
  - `await env.BROWSER.sessions()` / `limits()`: queries downstream browser pool sessions/limits.
- **Erlang Backend (`workerd_binding_browser_run`):**
  - **Requires downstream browser service (`412 downstream_not_configured` if unconfigured):** Connects to `BINDING_BROWSER_RUN_ENDPOINT` (Browserless `/screenshot`, `/pdf`, `/content`, `/scrape`, Playwright, Browser-Use, or Chrome DevTools Protocol) authenticated with `BINDING_BROWSER_RUN_TOKEN`.
- **Ops:** `quick_action`, `fetch`, `sessions`, `limits`.

### 2.5 Dispatcher — Workers for Platforms (`dispatcher`)
- **Docs:** `https://developers.cloudflare.com/cloudflare-for-platforms/workers-for-platforms/configuration/dynamic-dispatch/`
- **Wrangler config:** `[[dispatch_namespaces]]` `binding = "DISPATCHER"`, `namespace = "my-dispatch-namespace"`, optional `outbound = { service, parameters }`. Metadata `type: "dispatch_namespace"`.
- **JS API Surface (`env.DISPATCHER`):**
  - `env.DISPATCHER.get(scriptName, args?, options?)` -> returns a `Fetcher` stub:
    - `await userWorker.fetch(requestOrUrl, init?)` routes the HTTP request to the target user Worker (resolved via Erlang `workerd_rpc_registry` dispatch namespace -> worker service URL) injecting `X-Workerd-Dispatch-Namespace`, `X-Workerd-Dispatch-Script`, and base64 JSON `X-Workerd-Props` (from `args.props` / `options.props`) + optional `limits` headers!
    - Throws an Error if the target script does not exist in the dispatch namespace.
- **Erlang Backend (`workerd_binding_dispatcher`):**
  - Maintains dispatch namespace -> script routing table (ETS) AND falls back to looking up any deployed Worker in `workerd_rpc_registry` matching `scriptName` (or `<dispatch_ns>--<scriptName>`), executing HTTP proxy dispatch via `httpc` and returning status, headers, and body.
- **Ops:** `dispatch`, `register_script`, `unregister_script`, `list_scripts`, `list_namespaces`.

### 2.6 Dynamic Worker Loaders (`worker_loader`)
- **Docs:** `https://developers.cloudflare.com/dynamic-workers/` & `https://developers.cloudflare.com/dynamic-workers/api-reference/`
- **Wrangler config:** `[[worker_loaders]]` `binding = "LOADER"`. Metadata `type: "worker_loader"`.
- **JS API Surface (`env.LOADER`):**
  - `env.LOADER.get(id, getCodeCallback)` -> synchronously returns a `WorkerStub`:
    - `stub.getEntrypoint(name?, options?)` -> `Fetcher` (`fetch(req)` / RPC method call)
    - `stub.fetch(requestOrUrl, init?)` -> lazily invokes `getCodeCallback()` when `id` is not cached, uploads `{ id, code: WorkerCode }` (`compatibilityDate`, `compatibilityFlags`, `mainModule`, `modules`, `env`, `globalOutbound`), and executes the request in an isolated dynamic sandbox!
  - `env.LOADER.load(code)` -> uncached ephemeral `WorkerStub` with unique random ID.
- **Erlang Backend (`workerd_binding_worker_loader`):**
  - Caches loaded `WorkerCode` definitions by `id` in ETS with TTL/LRU eviction.
  - Execution engine: if `workerd` binary is locally available (`WORKER_LOADER_WORKERD_BIN`), spawns an ephemeral sandboxed `workerd` process on an ephemeral loopback port with `globalOutbound` enforcement (`null` -> no internet network binding); otherwise evaluates lightweight JS fetch handlers via a safe isolated evaluator/pool and caches responses/metadata cleanly for tests.
- **Ops:** `load`, `get`, `invoke`, `evict`, `list`.

### 2.7 Images (`images`)
- **Docs:** `https://developers.cloudflare.com/images/optimization/binding/`
- **Wrangler config:** `[images]` `binding = "IMAGES"`. Metadata `type: "images"`.
- **JS API Surface (`env.IMAGES`):**
  - `await env.IMAGES.info(stream)` -> `{ format: "image/png"|"image/jpeg"|"image/gif"|"image/webp"|"image/svg+xml", fileSize: number, width: number, height: number }`.
  - Fluent pipeline:
    ```js
    const out = await env.IMAGES.input(stream)
      .transform({ width?, height?, fit?, rotate?, blur?, quality?, gravity?, trim?, background? })
      .draw(overlayStream, { top?, left?, bottom?, right?, opacity?, repeat? })
      .output({ format: "image/webp" | "image/avif" | "image/jpeg" | "image/png", quality? });
    out.response();     // Response with Content-Type
    out.image();        // ReadableStream<Uint8Array>
    out.contentType();  // string
    ```
- **Erlang Backend (`workerd_binding_images`):**
  - **Requires downstream image service (`412 downstream_not_configured` if unconfigured):** Connects to configured `BINDING_IMAGES_PROVIDER` (`imgproxy` | `thumbor` | `imaginary`), `BINDING_IMAGES_ENDPOINT`, and `BINDING_IMAGES_API_KEY` to execute real image info extraction and resize/format/overlay transforms over HTTP!
- **Ops:** `info`, `transform`.

### 2.8 Media Transformations (`media`)
- **Docs:** `https://developers.cloudflare.com/stream/transform-videos/bindings/`
- **Wrangler config:** `[media]` `binding = "MEDIA"`. Metadata `type: "media"`.
- **JS API Surface (`env.MEDIA`):**
  - Fluent pipeline:
    ```js
    const result = env.MEDIA.input(stream)
      .transform({ width?, height?, fit? })
      .output({ mode: "video" | "frame" | "audio" | "spritesheet", format?, time?, duration?, quality? });
    await result.response();    // Response
    await result.media();       // ReadableStream<Uint8Array>
    result.contentType();       // string
    ```
- **Erlang Backend (`workerd_binding_media`):**
  - **Requires downstream media service (`412 downstream_not_configured` if unconfigured):** Connects to `BINDING_MEDIA_PROVIDER` (`ffmpeg` | `mux` | `livepeer`), `BINDING_MEDIA_ENDPOINT`, and `BINDING_MEDIA_API_KEY` to forward video/frame/audio transcoding jobs over HTTP!
- **Ops:** `transform`, `probe`.

### 2.9 mTLS (`mtls`)
- **Docs:** `https://developers.cloudflare.com/workers/runtime-apis/bindings/mtls/`
- **Wrangler config:** `[[mtls_certificates]]` `binding = "MY_CERT"`, `certificate_id = "<CERTIFICATE_ID>"`. Metadata `type: "mtls_certificate"`.
- **JS API Surface (`env.MY_CERT`):**
  - `await env.MY_CERT.fetch(input, init?)` -> `Promise<Response>` presenting the bound client TLS certificate and private key during the TLS handshake to the target HTTPS origin.
- **Erlang Backend (`workerd_binding_mtls`):**
  - **Requires configured K8s TLS certificate(s) (`412 downstream_not_configured` if no certs configured):** Loads client cert/key PEM bundles from `BINDING_MTLS_CERTS_JSON` (synced from Kubernetes `kubernetes.io/tls` Secrets referenced in `bindings.mtls.certificates[]`) and executes real mutual-TLS HTTPS requests natively via Erlang OTP `httpc` + `ssl`.
- **Ops:** `fetch`, `upsert_cert`, `list_certs`, `get_cert`, `delete_cert`.

### 2.10 Secrets Store (`secrets_store`)
- **Docs:** `https://developers.cloudflare.com/secrets-store/integrations/workers/`
- **Wrangler config:** `[[secrets_store_secrets]]` `binding = "MY_SECRET"`, `store_id = "<STORE_ID>"`, `secret_name = "<MY_SECRET_NAME>"`. Metadata `type: "secrets_store_secret"`.
- **JS API Surface (`env.MY_SECRET`):**
  - `await env.MY_SECRET.get()` -> `Promise<string>` (resolves the account-level secret value at runtime without redeploying the Worker!).
- **Erlang Backend (`workerd_binding_secrets_store`):**
  - **Requires downstream secrets backend (`412 downstream_not_configured` if unconfigured):** Connects to configured `BINDING_SECRETS_STORE_PROVIDER` (`vault` KV v2 API | `k8s` Kubernetes Secrets API | `azure_key_vault`), `BINDING_SECRETS_STORE_ENDPOINT`, and `BINDING_SECRETS_STORE_TOKEN`.
- **Ops:** `get`, `put`, `delete`, `list_stores`, `list_secrets`.

### 2.11 Stream (`stream`)
- **Docs:** `https://developers.cloudflare.com/stream/manage-video-library/bindings/`
- **Wrangler config:** `[stream]` `binding = "STREAM"`. Metadata `type: "stream"`.
- **JS API Surface (`env.STREAM`):**
  - Binding-level methods: `upload(url, opts?)`, `createDirectUpload(opts?)`, `list(opts?)`.
  - Video-scoped handle `env.STREAM.video(uid)`: `.get()`, `.update(meta)`, `.delete()`, `.createSignedToken(opts?)`.
  - Watermarks handle `env.STREAM.watermarks`: `.list()`, `.create(opts)`, `.delete(uid)`.
- **Erlang Backend (`workerd_binding_stream`):**
  - **Requires downstream video platform (`412 downstream_not_configured` if unconfigured):** Connects to `BINDING_STREAM_PROVIDER` (`mux` | `mediamtx` | `livepeer`), `BINDING_STREAM_ENDPOINT`, and `BINDING_STREAM_API_KEY`, mapping Cloudflare Stream operations onto the downstream video API.
- **Ops:** `upload`, `create_direct_upload`, `list`, `video_get`, `video_update`, `video_delete`, `video_sign`, `watermarks_list`, `watermarks_create`, `watermarks_delete`.

### 2.12 Vectorize (`vectorize`)
- **Docs:** `https://developers.cloudflare.com/vectorize/reference/client-api/`
- **Wrangler config:** `[[vectorize]]` `binding = "PROD_SEARCH"`, `index_name = "production-doc-search"`. Metadata `type: "vectorize"`.
- **JS API Surface (`env.PROD_SEARCH`):**
  - `insert(vectors)`, `upsert(vectors)`, `query(vector, opts?)`, `queryById(id, opts?)`, `getByIds(ids)`, `deleteByIds(ids)`, `describe()`, `createMetadataIndex(...)`, `listMetadataIndexes()`, `deleteMetadataIndex(...)`.
- **Erlang Backend (`workerd_binding_vectorize`):**
  - **Requires downstream vector DB (`412 downstream_not_configured` if unconfigured):** Connects to configured `BINDING_VECTORIZE_PROVIDER` (`qdrant` | `milvus` | `pgvector` | `pinecone`), `BINDING_VECTORIZE_ENDPOINT`, and `BINDING_VECTORIZE_API_KEY`, translating Cloudflare Vectorize API calls directly to the downstream vector store's HTTP API!
- **Ops:** `create_index`, `delete_index`, `list_indexes`, `describe`, `insert`, `upsert`, `query`, `query_by_id`, `get_by_ids`, `delete_by_ids`, `create_metadata_index`, `list_metadata_indexes`, `delete_metadata_index`.

### 2.13 Version Metadata (`version_metadata`)
- **Docs:** `https://developers.cloudflare.com/workers/runtime-apis/bindings/version-metadata/`
- **Wrangler config:** `[version_metadata]` `binding = "CF_VERSION_METADATA"`. Metadata `type: "version_metadata"`.
- **JS API Surface (`env.CF_VERSION_METADATA`):**
  - Synchronous object `{ id: string, tag: string, timestamp: string }` (ISO-8601 UTC deployment timestamp).
- **Go `capnpgen` + Erlang Implementation:**
  - `operator/pkg/capnpgen/binding_version_metadata.go` renders a native in-isolate `json` binding populated directly from `Worker.Spec.ActiveVersionID`, `Worker.Spec.Annotations["workers/tag"]`, and deploy timestamp (zero runtime network hop!).
  - `rpc/src/bindings/workerd_binding_version_metadata.erl` registers catalog metadata & supports `inspect` RPC for `BindingService.ListBindingCatalog`.
- **Ops:** `inspect`.

### 2.14 Workflows (`workflows`)
- **Docs:** `https://developers.cloudflare.com/workflows/build/workers-api/`
- **Wrangler config:** `[[workflows]]` `name = "my-workflow"`, `binding = "MY_WORKFLOW"`, `class_name = "MyWorkflow"`, optional `script_name`. Metadata `type: "workflow"`.
- **JS API Surface (`env.MY_WORKFLOW` & `WorkflowEntrypoint`):**
  - Binding methods:
    - `await env.MY_WORKFLOW.create({ id?, params? })` -> `WorkflowInstance`.
    - `await env.MY_WORKFLOW.createBatch(batch)` -> `WorkflowInstance[]`.
    - `await env.MY_WORKFLOW.get(id)` -> `WorkflowInstance`.
  - `WorkflowInstance` methods:
    - `instance.id`
    - `await instance.status()` -> `{ status: "queued"|"running"|"paused"|"errored"|"terminated"|"complete"|"waiting", error?, output?, steps? }`.
    - `await instance.pause()`, `.resume()`, `.terminate()`, `.restart()`.
    - `await instance.sendEvent({ type, payload })`.
  - Inside Worker (`export class MyWorkflow extends WorkflowEntrypoint`):
    - `run(event, step)` with `step.do(name, config?, fn)`, `step.sleep(name, duration)`, `step.sleepUntil(name, timestamp)`, `step.waitForEvent(name, { type, timeout? })`.
    - Dispatched by Erlang workflow runner via `POST http://worker-<name>:8080/__workerd_workflow` with step memoization persisted in Erlang ETS!
- **Erlang Backend (`workerd_binding_workflows`):**
  - Durable ETS state machine tracking workflow definitions, instances, memoized step results (idempotent retries with backoff), sleep timers, and event mailboxes.
- **Ops:** `create`, `create_batch`, `get`, `status`, `pause`, `resume`, `terminate`, `restart`, `send_event`, `step_get`, `step_put`, `list_instances`, `list_workflows`.

---

## 3. Helm Configuration & Downstream Connector Schema (`deploy/helm/workerd-operator/values.yaml`)

Native operator-runtime bindings (`vars`, `secrets`, `kv`, `r2`, `d1`, `durable_objects`, `queues`, `services`, `analytics_engine`, `hyperdrive`, `rate_limiting`, `assets`, `dispatcher`, `worker_loader`, `version_metadata`, `workflows`) default to `enabled: true`.

All 10 **downstream-backed bindings** default to `enabled: false` and require configuring a real downstream service (returning HTTP `412 downstream_not_configured` if enabled without downstream config):

```yaml
bindings:
  ai:
    enabled: false
    baseUrl: "https://api.openai.com/v1"
    apiKeySecretRef: { name: "openai-secret", key: "apiKey" }
    models:
      "@cf/meta/llama-3.1-8b-instruct":
        provider: "openai"
        endpoint: "https://api.openai.com/v1"
        model: "gpt-4o-mini"
  ai_search:
    enabled: false
    provider: "qdrant"              # qdrant | meilisearch | http
    endpoint: "http://qdrant.ai.svc:6333"
    apiKeySecretRef: { name: "qdrant-secret", key: "apiKey" }
  analytics_sql:
    enabled: false
    provider: "clickhouse"
    clickhouseUrl: "http://clickhouse.obs.svc:8123"
    database: "analytics"
    username: "default"
    passwordSecretRef: { name: "clickhouse-secret", key: "password" }
  browser_run:
    enabled: false
    provider: "browserless"         # browserless | playwright | browser-use | cdp
    endpoint: "http://browserless.tools.svc:3000"
    tokenSecretRef: { name: "browserless-secret", key: "token" }
  images:
    enabled: false
    provider: "imgproxy"            # imgproxy | thumbor | imaginary
    endpoint: "http://imgproxy.media.svc:8080"
    apiKeySecretRef: { name: "", key: "apiKey" }
  media:
    enabled: false
    provider: "ffmpeg"              # ffmpeg | mux | livepeer
    endpoint: "http://ffmpeg-svc.media.svc:8080"
    apiKeySecretRef: { name: "", key: "apiKey" }
  stream:
    enabled: false
    provider: "mux"                 # mux | mediamtx | livepeer
    endpoint: "https://api.mux.com"
    apiKeySecretRef: { name: "mux-secret", key: "apiKey" }
  vectorize:
    enabled: false
    provider: "qdrant"              # qdrant | milvus | pgvector | pinecone
    endpoint: "http://qdrant.ai.svc:6333"
    apiKeySecretRef: { name: "qdrant-secret", key: "apiKey" }
  mtls:
    enabled: false
    certificates:
      - id: "origin-cert-1"
        secretRef: { name: "origin-client-tls" }
  secrets_store:
    enabled: false
    provider: "vault"               # vault | k8s | azure_key_vault
    endpoint: "https://vault.security.svc:8200"
    tokenSecretRef: { name: "vault-token", key: "token" }
```

### Environment Variable Mapping (Operator, RPC, and API)

Helm templates render the `bindings:` block into a ConfigMap (`<release>-bindings`) mounted into `workerd-rpc`, `workerd-operator`, and `workerd-api` (`envFrom` + `/etc/workerd-operator/bindings/bindings.json`) plus `secretKeyRef` credentials on `workerd-rpc`:
- `BINDINGS_CONFIG_JSON`: full JSON representation of `values.bindings`.
- `BINDING_<KEY_UPPER>_ENABLED=true|false`: per-binding toggle override (all 26 bindings).
- Downstream env vars:
  - AI: `BINDING_AI_MODELS_JSON`, `BINDING_AI_BASE_URL`, `BINDING_AI_API_KEY`
  - AI Search: `BINDING_AI_SEARCH_PROVIDER`, `BINDING_AI_SEARCH_ENDPOINT`, `BINDING_AI_SEARCH_API_KEY`
  - Analytics SQL: `BINDING_ANALYTICS_SQL_CLICKHOUSE_URL`, `BINDING_ANALYTICS_SQL_DATABASE`, `BINDING_ANALYTICS_SQL_USER`, `BINDING_ANALYTICS_SQL_PASSWORD`
  - Browser Run: `BINDING_BROWSER_RUN_PROVIDER`, `BINDING_BROWSER_RUN_ENDPOINT`, `BINDING_BROWSER_RUN_TOKEN`
  - Images: `BINDING_IMAGES_PROVIDER`, `BINDING_IMAGES_ENDPOINT`, `BINDING_IMAGES_API_KEY`
  - Media: `BINDING_MEDIA_PROVIDER`, `BINDING_MEDIA_ENDPOINT`, `BINDING_MEDIA_API_KEY`
  - Stream: `BINDING_STREAM_PROVIDER`, `BINDING_STREAM_ENDPOINT`, `BINDING_STREAM_API_KEY`
  - Vectorize: `BINDING_VECTORIZE_PROVIDER`, `BINDING_VECTORIZE_ENDPOINT`, `BINDING_VECTORIZE_API_KEY`
  - mTLS: `BINDING_MTLS_CERTS_JSON`
  - Secrets Store: `BINDING_SECRETS_STORE_PROVIDER`, `BINDING_SECRETS_STORE_ENDPOINT`, `BINDING_SECRETS_STORE_TOKEN`
  - Workflows (optional override): `BINDING_WORKFLOWS_PROVIDER`, `BINDING_WORKFLOWS_ENDPOINT`
  - Analytics Engine (optional sink): `BINDING_ANALYTICS_ENGINE_CLICKHOUSE_URL`, `BINDING_ANALYTICS_ENGINE_OTLP_ENDPOINT`
