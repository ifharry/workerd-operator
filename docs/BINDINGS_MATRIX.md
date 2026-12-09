# Cloudflare Workers Bindings Matrix (`workerd-operator` Phase 6)

> **Authoritative Source:** Fetched directly from `https://developers.cloudflare.com/workers/runtime-apis/bindings/index.md` on 2026-12-09 (Cloudflare Docs `dateModified: 2026-10-12`) plus linked per-binding reference subpages.

This document is the single source of truth for **all 26 official Cloudflare Workers bindings** (plus in-isolate binary/key primitives, Cron Triggers, and extensible `CustomBinding` CRDs), their Helm feature-toggle flags (`bindings.<key>.enabled`), exact Wrangler & JS runtime contracts, and the **disjoint per-binding plugin files** so parallel agents can implement bindings with zero merge conflicts.

---

## 1. Complete Inventory — All 26 Official Cloudflare Workers Bindings

| # | Official Cloudflare Binding | Canonical Key (`<key>`) | Category | `wrangler.toml` Block | Wrangler Metadata `type` | Helm Toggle Flag (`values.yaml`) | Default | Status | Disjoint Plugin Files (Erlang / Go) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | **AI** | `ai` | AI & ML | `[ai]` | `ai` | `bindings.ai.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_ai.erl` / `operator/pkg/capnpgen/binding_ai.go` |
| 2 | **AI Search** | `ai_search` | AI & ML | `[[ai_search]]` / `[[ai_search_namespaces]]` | `ai_search` / `ai_search_namespace` | `bindings.ai_search.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_ai_search.erl` / `operator/pkg/capnpgen/binding_ai_search.go` |
| 3 | **Analytics Engine** | `analytics_engine` | Observability | `[[analytics_engine_datasets]]` | `analytics_engine` | `bindings.analytics_engine.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_analytics.erl` (adapter in `bindings/`) |
| 4 | **Analytics SQL binding** | `analytics_sql` | Observability | `[analytics]` | `analytics_sql` / `analytics` | `bindings.analytics_sql.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_analytics_sql.erl` / `operator/pkg/capnpgen/binding_analytics_sql.go` |
| 5 | **Assets** | `assets` | Compute & Assets | `[assets]` | `assets` | `bindings.assets.enabled` | `true` | Implemented (Phase 4/5) | `operator/pkg/capnpgen/generator.go` + `shims.go` |
| 6 | **Browser Run** | `browser_run` | Compute & Browser | `[browser]` | `browser` | `bindings.browser_run.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_browser_run.erl` / `operator/pkg/capnpgen/binding_browser_run.go` |
| 7 | **D1** | `d1` | Storage & Data | `[[d1_databases]]` | `d1` | `bindings.d1.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_d1.erl` |
| 8 | **Dispatcher (Workers for Platforms)** | `dispatcher` | Compute & Routing | `[[dispatch_namespaces]]` | `dispatch_namespace` | `bindings.dispatcher.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_dispatcher.erl` / `operator/pkg/capnpgen/binding_dispatcher.go` |
| 9 | **Durable Objects** | `durable_objects` | Compute & State | `[[durable_objects.bindings]]` | `durable_object_namespace` | `bindings.durable_objects.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_do.erl` |
| 10 | **Dynamic Worker Loaders** | `worker_loader` | Compute & Sandboxing | `[[worker_loaders]]` | `worker_loader` | `bindings.worker_loader.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_worker_loader.erl` / `operator/pkg/capnpgen/binding_worker_loader.go` |
| 11 | **Environment Variables** | `vars` | Configuration | `[vars]` | `plain_text`, `json` | `bindings.vars.enabled` | `true` | Implemented (Phase 4/5) | In-isolate (`capnpgen/generator.go`) |
| 12 | **Hyperdrive** | `hyperdrive` | Networking & DB | `[[hyperdrive]]` | `hyperdrive` | `bindings.hyperdrive.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_hyperdrive.erl` |
| 13 | **Images** | `images` | Media | `[images]` | `images` | `bindings.images.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_images.erl` / `operator/pkg/capnpgen/binding_images.go` |
| 14 | **KV** | `kv` | Storage & Data | `[[kv_namespaces]]` | `kv_namespace` | `bindings.kv.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_registry.erl` + `workerd_rpc_provider_redis.erl` |
| 15 | **Media Transformations** | `media` | Media | `[media]` | `media` | `bindings.media.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_media.erl` / `operator/pkg/capnpgen/binding_media.go` |
| 16 | **mTLS** | `mtls` | Security & Networking | `[[mtls_certificates]]` | `mtls_certificate` | `bindings.mtls.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_mtls.erl` / `operator/pkg/capnpgen/binding_mtls.go` |
| 17 | **Queues** | `queues` | Messaging | `[[queues.producers]]` / `[[queues.consumers]]` | `queue` | `bindings.queues.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_queue.erl` |
| 18 | **R2** | `r2` | Storage & Data | `[[r2_buckets]]` | `r2_bucket` | `bindings.r2.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_r2.erl` + `workerd_rpc_s3.erl` |
| 19 | **Rate Limiting** | `rate_limiting` | Security & Networking | `[[ratelimits]]` | `ratelimit` | `bindings.rate_limiting.enabled` | `true` | Implemented (Phase 4/5) | `rpc/src/workerd_rpc_ratelimit.erl` |
| 20 | **Secrets** | `secrets` | Security & Config | `wrangler secret put` | `secret_text`, `secret_key` | `bindings.secrets.enabled` | `true` | Implemented (Phase 4/5) | K8s Secret (`capnpgen/generator.go`) |
| 21 | **Secrets Store** | `secrets_store` | Security & Config | `[[secrets_store_secrets]]` | `secrets_store_secret` | `bindings.secrets_store.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_secrets_store.erl` / `operator/pkg/capnpgen/binding_secrets_store.go` |
| 22 | **Service bindings** | `services` | Compute & Routing | `[[services]]` | `service` | `bindings.services.enabled` | `true` | Implemented (Phase 4/5) | Direct K8s ClusterIP `ExternalServer` |
| 23 | **Stream** | `stream` | Media | `[stream]` | `stream` | `bindings.stream.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_stream.erl` / `operator/pkg/capnpgen/binding_stream.go` |
| 24 | **Vectorize** | `vectorize` | AI & Data | `[[vectorize]]` | `vectorize` | `bindings.vectorize.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_vectorize.erl` / `operator/pkg/capnpgen/binding_vectorize.go` |
| 25 | **Version metadata** | `version_metadata` | Observability | `[version_metadata]` | `version_metadata` | `bindings.version_metadata.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_version_metadata.erl` / `operator/pkg/capnpgen/binding_version_metadata.go` |
| 26 | **Workflows** | `workflows` | Orchestration | `[[workflows]]` | `workflow` | `bindings.workflows.enabled` | `true` | **New (Phase 6)** | `rpc/src/bindings/workerd_binding_workflows.erl` / `operator/pkg/capnpgen/binding_workflows.go` |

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
  - If `AI_UPSTREAM_URL` (OpenAI-compatible `/v1/chat/completions` & `/v1/embeddings` or Ollama) is configured in Helm (`bindings.ai.upstreamURL`, `bindings.ai.apiKey`), proxies requests upstream via `httpc`.
  - Otherwise executes a deterministic built-in local inference engine (chat echo/template response, deterministic unit-normalized 384-dim/64-dim hash embeddings for BGE models so AI + Vectorize + AI Search work end-to-end with zero external GPU/API keys!).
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
  - Admin/index ingestion (via `ResourceService` / RPC): `index_document` (`{ instance, file_id, filename, text, attributes }`), `delete_document`, `list_instances`.
- **Erlang Backend (`workerd_binding_ai_search`):**
  - ETS-backed document index per `{namespace, instance}` with tokenized BM25/TF-IDF + cosine scoring, optional attribute filtering, and answer synthesis (delegating to `workerd_binding_ai` if available or extractive synthesis).
- **Ops:** `search`, `chat_completions`, `index_document`, `delete_document`, `list_instances`.

### 2.3 Analytics SQL Binding (`analytics_sql`)
- **Docs:** `https://developers.cloudflare.com/workers/runtime-apis/bindings/analytics-sql/`
- **Wrangler config:** `[analytics]` `binding = "ANALYTICS_SQL"`. Metadata `type: "analytics_sql"` (also accept `"analytics"`).
- **JS API Surface (`env.ANALYTICS_SQL`):**
  - `await env.ANALYTICS_SQL.query({ query: string, params?: Record<string, string | number | boolean> })` -> `{ data: Row[], meta: [{ name, type }], rows: number, rows_before_limit_at_least: number }`.
- **Erlang Backend (`workerd_binding_analytics_sql`):**
  - Materializes `workerd_rpc_analytics` ETS dataset rows (and platform `events.httpRequests` gateway telemetry) into queryable tabular form supporting `$param` named bindings, `SELECT ... FROM <dataset> [WHERE ...] [GROUP BY ...] [ORDER BY ...] [LIMIT ...]`, `COUNT(*)`, `SUM(...)`, `AVG(...)`, `MIN(...)`, `MAX(...)`.
- **Ops:** `query`, `datasets`.

### 2.4 Browser Run (`browser_run`)
- **Docs:** `https://developers.cloudflare.com/browser-run/` & `https://developers.cloudflare.com/browser-run/get-started/`
- **Wrangler config:** `[browser]` `binding = "BROWSER"`. Metadata `type: "browser"`.
- **JS API Surface (`env.BROWSER`):**
  - `await env.BROWSER.quickAction(action, options)` where `action` is `"screenshot" | "pdf" | "content" | "markdown" | "json" | "scrape" | "links"`:
    - `content` / `markdown` / `links` / `scrape` / `json`: fetches target URL (or renders provided `html`) and returns `Response` with extracted content/links/JSON.
    - `screenshot` / `pdf`: proxies to configured headless Chromium CDP endpoint (`bindings.browser_run.cdpURL` / `BROWSER_CDP_URL`) or returns a valid deterministic PNG/PDF fallback artifact when running headless-free.
  - `await env.BROWSER.fetch(requestOrUrl, init?)`: forwards browser session/CDP requests.
  - `await env.BROWSER.sessions()` / `limits()`: returns active browser session telemetry.
- **Erlang Backend (`workerd_binding_browser_run`):**
  - Supports upstream CDP/Playwright service (`BROWSER_CDP_URL`) plus pure-Erlang `httpc` HTML fetcher, `<title>`/`<a>`/text extractor, and valid minimal PNG/PDF generator for air-gapped/local tests.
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
  - Pure-Erlang binary header parser accurately extracts `{format, width, height, fileSize}` from PNG (`IHDR`), JPEG (`SOF0`/`SOF2`), GIF (`GIF87a`/`GIF89a`), WebP (`VP8`/`VP8L`/`VP8X`), and SVG headers!
  - Transform pipeline executes `magick`/`convert` or `vips` if installed on the host, or applies pure-Erlang metadata/format passthrough with `X-Workerd-Image-Transform` response headers when image libraries are absent.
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
  - Invokes `ffmpeg` when available (`MEDIA_FFMPEG_BIN`), or performs deterministic container header detection (MP4 `ftyp`, WebM `EBML`, Ogg, MP3) and returns valid mode-appropriate output (`video/mp4`, `image/jpeg` frame, `audio/mp4`) with transformation metadata headers.
- **Ops:** `transform`, `probe`.

### 2.9 mTLS (`mtls`)
- **Docs:** `https://developers.cloudflare.com/workers/runtime-apis/bindings/mtls/`
- **Wrangler config:** `[[mtls_certificates]]` `binding = "MY_CERT"`, `certificate_id = "<CERTIFICATE_ID>"`. Metadata `type: "mtls_certificate"`.
- **JS API Surface (`env.MY_CERT`):**
  - `await env.MY_CERT.fetch(input, init?)` -> `Promise<Response>` presenting the bound client TLS certificate and private key during the TLS handshake to the target HTTPS origin.
- **Erlang Backend (`workerd_binding_mtls`):**
  - Stores certificate bundles `{ certificate_id, name, cert_pem, key_pem, ca_pem, expires_on, uploaded_on }` in ETS (synced from K8s `kubernetes.io/tls` Secrets or uploaded via API/UI).
  - Executes outbound HTTPS requests via Erlang OTP `httpc` + `ssl` (`{cert, DerCert}`, `{key, {'RSAPrivateKey'|'ECPrivateKey', DerKey}}`) so real mutual-TLS handshakes work natively in OTP with zero external binaries!
- **Ops:** `fetch`, `upsert_cert`, `list_certs`, `get_cert`, `delete_cert`.

### 2.10 Secrets Store (`secrets_store`)
- **Docs:** `https://developers.cloudflare.com/secrets-store/integrations/workers/`
- **Wrangler config:** `[[secrets_store_secrets]]` `binding = "MY_SECRET"`, `store_id = "<STORE_ID>"`, `secret_name = "<MY_SECRET_NAME>"`. Metadata `type: "secrets_store_secret"`.
- **JS API Surface (`env.MY_SECRET`):**
  - `await env.MY_SECRET.get()` -> `Promise<string>` (resolves the account-level secret value at runtime without redeploying the Worker!).
- **Erlang Backend (`workerd_binding_secrets_store`):**
  - ETS-backed account-scoped secret store keyed by `{store_id, secret_name}` (with optional encryption-at-rest via `SECRETS_STORE_MASTER_KEY` AES-256-GCM using OTP `crypto`).
  - Supports secret rotation, metadata listing (never returning plaintext in list calls), and scoping to allowed workers/scopes.
- **Ops:** `get`, `put`, `delete`, `list_stores`, `list_secrets`.

### 2.11 Stream (`stream`)
- **Docs:** `https://developers.cloudflare.com/stream/manage-video-library/bindings/`
- **Wrangler config:** `[stream]` `binding = "STREAM"`. Metadata `type: "stream"`.
- **JS API Surface (`env.STREAM`):**
  - Binding-level methods:
    - `await env.STREAM.upload(url, opts?)` -> video object `{ uid, status, meta, creator, allowedOrigins, playback: { hls, dash }, created, modified }`.
    - `await env.STREAM.createDirectUpload(opts?)` -> `{ uid, uploadURL }`.
    - `await env.STREAM.list(opts?)` -> `{ videos: [...], total }`.
  - Video-scoped handle `env.STREAM.video(uid)`:
    - `.get()`, `.update(meta)`, `.delete()`, `.createSignedToken(opts?)` -> `{ token }`.
  - Watermarks handle `env.STREAM.watermarks`:
    - `.list()`, `.create(opts)`, `.delete(uid)`.
- **Erlang Backend (`workerd_binding_stream`):**
  - ETS-backed video & watermark library with HMAC-SHA256 signed JWT playback tokens and optional R2/filesystem media storage integration.
- **Ops:** `upload`, `create_direct_upload`, `list`, `video_get`, `video_update`, `video_delete`, `video_sign`, `watermarks_list`, `watermarks_create`, `watermarks_delete`.

### 2.12 Vectorize (`vectorize`)
- **Docs:** `https://developers.cloudflare.com/vectorize/reference/client-api/`
- **Wrangler config:** `[[vectorize]]` `binding = "PROD_SEARCH"`, `index_name = "production-doc-search"`. Metadata `type: "vectorize"`.
- **JS API Surface (`env.PROD_SEARCH`):**
  - `await env.PROD_SEARCH.insert(vectors)` -> `{ mutationId, count }` (errors on duplicate IDs).
  - `await env.PROD_SEARCH.upsert(vectors)` -> `{ mutationId, count }`.
  - `await env.PROD_SEARCH.query(vector, { topK?, namespace?, returnValues?, returnMetadata?, filter? })` -> `{ count, matches: [{ id, score, values?, namespace?, metadata? }] }`.
  - `await env.PROD_SEARCH.queryById(vectorId, opts?)` -> same query response.
  - `await env.PROD_SEARCH.getByIds(ids)` -> `Vector[]`.
  - `await env.PROD_SEARCH.deleteByIds(ids)` -> `{ mutationId, count }`.
  - `await env.PROD_SEARCH.describe()` -> `{ dimensions, vectorsCount, processedUpToDatetime, processedUpToMutation, config: { dimensions, metric } }`.
  - `await env.PROD_SEARCH.createMetadataIndex({ propertyName, type })` / `listMetadataIndexes()` / `deleteMetadataIndex(propertyName)`.
- **Erlang Backend (`workerd_binding_vectorize`):**
  - Pure-Erlang exact k-NN vector store supporting `cosine` (default), `euclidean`, and `dot-product` metrics, `namespace` partitioning, and Cloudflare metadata filter operators (`$eq`, `$ne`, `$in`, `$nin`, `$lt`, `$lte`, `$gt`, `$gte`).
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

## 3. Helm Configuration & Feature-Toggle Schema (`deploy/helm/workerd-operator/values.yaml`)

Every one of the 26 bindings can be independently enabled or disabled per POP/cluster in Helm:

```yaml
bindings:
  # Core Configuration & Security
  vars:
    enabled: true
  secrets:
    enabled: true
  secrets_store:
    enabled: true
    masterKeySecretRef: ""
  mtls:
    enabled: true

  # Storage & Data
  kv:
    enabled: true
  r2:
    enabled: true
  d1:
    enabled: true
  vectorize:
    enabled: true

  # Compute, State & Routing
  durable_objects:
    enabled: true
  services:
    enabled: true
  assets:
    enabled: true
  dispatcher:
    enabled: true
  worker_loader:
    enabled: true
    workerdBinary: ""        # Optional path to workerd binary for live ephemeral sandboxes
    maxCachedIsolates: 64
  workflows:
    enabled: true

  # Messaging & Networking
  queues:
    enabled: true
  hyperdrive:
    enabled: true
  rate_limiting:
    enabled: true

  # Observability
  analytics_engine:
    enabled: true
  analytics_sql:
    enabled: true
  version_metadata:
    enabled: true

  # AI & Browser
  ai:
    enabled: true
    upstreamURL: ""          # Optional OpenAI/Ollama-compatible endpoint
    apiKeySecretRef: ""
  ai_search:
    enabled: true
  browser_run:
    enabled: true
    cdpURL: ""               # Optional headless Chromium CDP/Playwright endpoint

  # Media
  images:
    enabled: true
  media:
    enabled: true
    ffmpegBinary: ""
  stream:
    enabled: true
```

### Environment Variable Mapping (Operator, RPC, and API)

Helm templates render the `bindings:` block into a single JSON env var plus optional per-binding overrides:
- `BINDINGS_CONFIG_JSON`: full JSON representation of `values.bindings` (e.g. `{"ai":{"enabled":true}, "stream":{"enabled":false}, ...}`).
- Per-binding override env vars take highest precedence: `BINDING_<KEY_UPPER>_ENABLED=true|false` (e.g., `BINDING_AI_ENABLED=false`, `BINDING_VECTORIZE_ENABLED=true`).
- Default when omitted: `enabled: true` (100% backward-compatible with local dev & existing deployments).
