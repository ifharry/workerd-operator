# Downstream-Backed Bindings

Ten of the 26 official Cloudflare Workers bindings require connecting to a real downstream service (such as an LLM gateway, ClickHouse, Qdrant, Browserless, imgproxy, FFmpeg/Mux, Vault, or Kubernetes TLS Secrets). `workerd-operator` acts as a real protocol-translating connector rather than faking these engines.

## `412 downstream_not_configured` Guard

All 10 downstream-backed bindings default to `enabled: false` in Helm. If you enable one (`bindings.<key>.enabled: true`) without configuring its required downstream endpoint or credentials, every runtime call returns **HTTP `412 Precondition Failed`**:

```json
{
  "ok": false,
  "error": {
    "code": "downstream_not_configured",
    "message": "Configure bindings.<key> downstream endpoint and credentials in Helm or env vars"
  }
}
```

In the Web UI **Bindings Catalog**, each downstream binding displays either **`Downstream required`** (with setup hint) or **`Connected: <Provider>`** once configured.

---

## 1. Workers AI (`ai`)

Translates `env.AI.run(model, inputs)` into real OpenAI-compatible (`/v1/chat/completions`, `/v1/embeddings`, `/v1/images/generations`) or Ollama (`/api/chat`, `/api/embeddings`) HTTP calls and normalizes responses into Cloudflare Workers AI envelopes (`{ response, usage, model }` or `{ shape, data }`).

::: code-group
```yaml [Helm values.yaml]
bindings:
  ai:
    enabled: true
    baseUrl: "https://api.openai.com/v1"
    apiKeySecretRef:
      name: "openai-creds"
      key: "apiKey"
    models:
      "@cf/meta/llama-3.1-8b-instruct":
        provider: "openai"
        endpoint: "https://api.openai.com/v1"
        model: "gpt-4o-mini"
        apiKeySecretRef:
          name: "openai-creds"
          key: "apiKey"
      "@cf/baai/bge-base-en-v1.5":
        provider: "ollama"
        endpoint: "http://ollama.ai.svc:11434"
        model: "nomic-embed-text"
```

```toml [wrangler.toml]
[ai]
binding = "AI"
```

```js [Worker JS]
const res = await env.AI.run("@cf/meta/llama-3.1-8b-instruct", {
  messages: [{ role: "user", content: "Explain Anycast in one sentence." }],
});
const models = await env.AI.models();
```
:::

Env vars: `BINDING_AI_MODELS_JSON`, `BINDING_AI_BASE_URL`, `BINDING_AI_API_KEY`.

---

## 2. AI Search (`ai_search`)

Connects to **Qdrant**, **Meilisearch**, or an **HTTP** search service (`qdrant` | `meilisearch` | `http`) plus optional `BINDING_AI_BASE_URL` for `chatCompletions()` RAG synthesis.

::: code-group
```yaml [Helm values.yaml]
bindings:
  ai_search:
    enabled: true
    provider: "qdrant"              # qdrant | meilisearch | http
    endpoint: "http://qdrant.ai.svc:6333"
    apiKeySecretRef:
      name: "qdrant-creds"
      key: "apiKey"
```

```toml [wrangler.toml]
[[ai_search]]
binding = "MY_SEARCH"
instance_name = "docs-index"
```

```js [Worker JS]
const hits = await env.MY_SEARCH.search({ query: "isolate autoscaling", max_num_results: 5 });
const answer = await env.MY_SEARCH.chatCompletions({
  messages: [{ role: "user", content: "How does scaling work?" }],
});
```
:::

Env vars: `BINDING_AI_SEARCH_PROVIDER`, `BINDING_AI_SEARCH_ENDPOINT`, `BINDING_AI_SEARCH_API_KEY`.

---

## 3. Analytics SQL (`analytics_sql`)

Executes parameterized SQL queries over **ClickHouse**'s native HTTP interface (`POST /?database=...&default_format=JSON&param_<k>=<v>`), returning `{ data, meta, rows, rows_before_limit_at_least }`.

::: code-group
```yaml [Helm values.yaml]
bindings:
  analytics_sql:
    enabled: true
    provider: "clickhouse"
    clickhouseUrl: "http://clickhouse.obs.svc:8123"
    database: "analytics"
    username: "default"
    passwordSecretRef:
      name: "clickhouse-creds"
      key: "password"
```

```toml [wrangler.toml]
[analytics]
binding = "ANALYTICS_SQL"
```

```js [Worker JS]
const result = await env.ANALYTICS_SQL.query({
  query: "SELECT status, count() AS cnt FROM requests WHERE path = {p:String} GROUP BY status",
  params: { p: "/api/v1/orders" },
});
```
:::

Env vars: `BINDING_ANALYTICS_SQL_CLICKHOUSE_URL`, `BINDING_ANALYTICS_SQL_DATABASE`, `BINDING_ANALYTICS_SQL_USER`, `BINDING_ANALYTICS_SQL_PASSWORD`.

---

## 4. Browser Run (`browser_run`)

Connects to **Browserless**, **Playwright**, **Browser-Use**, or a **Chrome DevTools Protocol (CDP)** endpoint.

::: code-group
```yaml [Helm values.yaml]
bindings:
  browser_run:
    enabled: true
    provider: "browserless"         # browserless | playwright | browser-use | cdp
    endpoint: "http://browserless.tools.svc:3000"
    tokenSecretRef:
      name: "browserless-creds"
      key: "token"
```

```toml [wrangler.toml]
[browser]
binding = "BROWSER"
```

```js [Worker JS]
const shot = await env.BROWSER.quickAction("screenshot", { url: "https://example.com" });
const sessions = await env.BROWSER.sessions();
```
:::

Supported `quickAction` modes: `screenshot`, `pdf`, `content`, `markdown`, `json`, `scrape`, `links`, plus `fetch()`, `sessions()`, and `limits()`.

Env vars: `BINDING_BROWSER_RUN_PROVIDER`, `BINDING_BROWSER_RUN_ENDPOINT`, `BINDING_BROWSER_RUN_TOKEN`.

---

## 5. Images (`images`)

Connects to **imgproxy**, **Thumbor**, or **Imaginary** (`imgproxy` | `thumbor` | `imaginary`) for image metadata inspection and fluent transformation pipelines.

::: code-group
```yaml [Helm values.yaml]
bindings:
  images:
    enabled: true
    provider: "imgproxy"            # imgproxy | thumbor | imaginary
    endpoint: "http://imgproxy.media.svc:8080"
    apiKeySecretRef:
      name: "imgproxy-creds"
      key: "apiKey"
```

```toml [wrangler.toml]
[images]
binding = "IMAGES"
```

```js [Worker JS]
const info = await env.IMAGES.info(stream);
const out = await env.IMAGES.input(stream)
  .transform({ width: 640, fit: "cover" })
  .output({ format: "image/webp", quality: 82 });
return out.response();
```
:::

Env vars: `BINDING_IMAGES_PROVIDER`, `BINDING_IMAGES_ENDPOINT`, `BINDING_IMAGES_API_KEY`.

---

## 6. Media Transformations (`media`)

Connects to an **FFmpeg** service, **Mux**, or **Livepeer** (`ffmpeg` | `mux` | `livepeer`) for video, frame, audio, and spritesheet transformations.

::: code-group
```yaml [Helm values.yaml]
bindings:
  media:
    enabled: true
    provider: "ffmpeg"              # ffmpeg | mux | livepeer
    endpoint: "http://ffmpeg-svc.media.svc:8080"
    apiKeySecretRef:
      name: "media-creds"
      key: "apiKey"
```

```toml [wrangler.toml]
[media]
binding = "MEDIA"
```

```js [Worker JS]
const result = env.MEDIA.input(videoStream)
  .transform({ width: 1280, height: 720, fit: "contain" })
  .output({ mode: "frame", format: "jpg", time: "5s" });
return await result.response();
```
:::

Env vars: `BINDING_MEDIA_PROVIDER`, `BINDING_MEDIA_ENDPOINT`, `BINDING_MEDIA_API_KEY`.

---

## 7. Stream (`stream`)

Connects to **Mux**, **MediaMTX**, or **Livepeer** (`mux` | `mediamtx` | `livepeer`) for video library management, direct uploads, signed playback tokens, and watermarks.

::: code-group
```yaml [Helm values.yaml]
bindings:
  stream:
    enabled: true
    provider: "mux"                 # mux | mediamtx | livepeer
    endpoint: "https://api.mux.com"
    apiKeySecretRef:
      name: "mux-creds"
      key: "apiKey"
```

```toml [wrangler.toml]
[stream]
binding = "STREAM"
```

```js [Worker JS]
const upload = await env.STREAM.createDirectUpload({ maxDurationSeconds: 600 });
const video = await env.STREAM.video(upload.uid).get();
const token = await env.STREAM.video(upload.uid).createSignedToken({ exp: 3600 });
```
:::

Env vars: `BINDING_STREAM_PROVIDER`, `BINDING_STREAM_ENDPOINT`, `BINDING_STREAM_API_KEY`.

---

## 8. Vectorize (`vectorize`)

Translates Cloudflare Vectorize client calls directly to **Qdrant**, **Milvus**, **pgvector**, or **Pinecone** (`qdrant` | `milvus` | `pgvector` | `pinecone`).

::: code-group
```yaml [Helm values.yaml]
bindings:
  vectorize:
    enabled: true
    provider: "qdrant"              # qdrant | milvus | pgvector | pinecone
    endpoint: "http://qdrant.ai.svc:6333"
    apiKeySecretRef:
      name: "qdrant-creds"
      key: "apiKey"
```

```toml [wrangler.toml]
[[vectorize]]
binding = "PROD_SEARCH"
index_name = "production-doc-search"
```

```js [Worker JS]
await env.PROD_SEARCH.upsert([
  { id: "doc-1", values: [0.12, 0.84, 0.31], metadata: { category: "docs" } },
]);
const matches = await env.PROD_SEARCH.query([0.11, 0.82, 0.30], { topK: 5, returnMetadata: "all" });
```
:::

Env vars: `BINDING_VECTORIZE_PROVIDER`, `BINDING_VECTORIZE_ENDPOINT`, `BINDING_VECTORIZE_API_KEY`.

---

## 9. mTLS (`mtls`)

Loads client TLS certificate + private key bundles from Kubernetes `kubernetes.io/tls` Secrets and executes real mutual-TLS HTTPS requests via Erlang OTP `httpc` + `ssl`.

::: code-group
```yaml [Helm values.yaml]
bindings:
  mtls:
    enabled: true
    certificates:
      - id: "origin-cert-1"
        secretRef:
          name: "origin-client-tls"
```

```toml [wrangler.toml]
[[mtls_certificates]]
binding = "MY_CERT"
certificate_id = "origin-cert-1"
```

```js [Worker JS]
const resp = await env.MY_CERT.fetch("https://internal-bank.example.com/api/ledger");
```
:::

Env var: `BINDING_MTLS_CERTS_JSON`.

---

## 10. Secrets Store (`secrets_store`)

Resolves account-level secrets at runtime without redeploying Workers from **HashiCorp Vault** (KV v2), **Kubernetes Secrets**, or **Azure Key Vault** (`vault` | `k8s` | `azure_key_vault`).

::: code-group
```yaml [Helm values.yaml]
bindings:
  secrets_store:
    enabled: true
    provider: "vault"               # vault | k8s | azure_key_vault
    endpoint: "https://vault.security.svc:8200"
    tokenSecretRef:
      name: "vault-token"
      key: "token"
```

```toml [wrangler.toml]
[[secrets_store_secrets]]
binding = "DB_PASSWORD"
store_id = "prod-store"
secret_name = "postgres_password"
```

```js [Worker JS]
const secretValue = await env.DB_PASSWORD.get();
```
:::

Env vars: `BINDING_SECRETS_STORE_PROVIDER`, `BINDING_SECRETS_STORE_ENDPOINT`, `BINDING_SECRETS_STORE_TOKEN`.
