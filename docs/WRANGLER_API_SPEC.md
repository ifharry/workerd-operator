# Wrangler v4 API & Wire Protocol Specification (Reverse-Engineered)

> **Verified against:** `wrangler@4.171.1` (installed via npm) and `cloudflare/workers-sdk` (`packages/wrangler/src`, `packages/deploy-helpers/src`, `packages/workers-utils/src`, `packages/workers-auth/src`).
> **Empirically verified:** Every command below (`whoami`, `deploy` 1st & 2nd runs, ES module & Service Worker formats, `secret put/list/delete`, `deployments list`, `versions list`, `tail`, `delete`) was executed live using the real `wrangler 4.171.1` binary against a local plain-HTTP/WS mock server (`http://127.0.0.1:<port>/client/v4`) with exit code `0`.

---

## 1. Pointing `wrangler` at a Custom API Host

### 1.1 Environment Variables

| Env Var | Deprecated Alias | Purpose & Exact Behavior | Source Reference |
|---|---|---|---|
| `CLOUDFLARE_API_BASE_URL` | `CF_API_BASE_URL` | Full API base URL. **Do NOT include a trailing slash** because Wrangler appends `resource` starting with `/` (e.g. `${baseUrl}${resource}${queryString}`). Default: `https://api${compliance}${staging}.cloudflare.com/client/v4`. | `packages/workers-utils/src/environment-variables/misc-variables.ts:153-166`, `packages/workers-utils/src/cfetch/index.ts:121-129` |
| `CLOUDFLARE_API_TOKEN` | `CF_API_TOKEN` | Bearer token sent as `Authorization: Bearer <token>`. Must contain only ASCII/Latin-1 code points (`<= 255`). | `packages/workers-auth/src/credentials.ts:20-23`, `packages/workers-utils/src/cfetch/index.ts:396-425` |
| `CLOUDFLARE_ACCOUNT_ID` | `CF_ACCOUNT_ID` | Overrides account discovery (also configurable via `account_id` in `wrangler.toml`/`wrangler.jsonc`). Validated against `/^[A-Za-z0-9_-]+$/` — **arbitrary alphanumeric/hyphen/underscore IDs like `local-dev` or `k8s-default` are accepted** (32-char hex is NOT required!). | `packages/workers-auth/src/env-vars.ts:71-98`, `packages/workers-auth/src/account-id.ts:6-32` |
| `CLOUDFLARE_API_KEY` + `CLOUDFLARE_EMAIL` | `CF_API_KEY` + `CF_EMAIL` | Alternative auth sent as `X-Auth-Key` + `X-Auth-Email` (takes higher precedence than `CLOUDFLARE_API_TOKEN`). | `packages/workers-auth/src/credentials.ts:26-79` |
| `CLOUDFLARE_API_HEADERS` | — | Optional JSON object of custom HTTP headers injected into every API request (e.g. `{"X-Cluster-Tenant":"team-a"}`). Cannot override protected headers (`host`, `content-type`, `content-length`, etc.). | `packages/workers-utils/src/custom-api-headers.ts:23-75` |
| `WRANGLER_API_ENVIRONMENT` | — | `"production"` (default) or `"staging"`. Only used when `CLOUDFLARE_API_BASE_URL` is unset. | `packages/workers-utils/src/environment-variables/misc-variables.ts:94-100` |
| `WRANGLER_SEND_METRICS` / `DO_NOT_TRACK` | — | Set `WRANGLER_SEND_METRICS=false` or `DO_NOT_TRACK=1` to suppress telemetry to Cloudflare Sparrow. | `packages/workers-utils/src/environment-variables/misc-variables.ts:41-66` |
| `WRANGLER_DISABLE_EXPERIMENTAL_WARNING` | — | If set (any value, checked via `"WRANGLER_DISABLE_EXPERIMENTAL_WARNING" in process.env`), suppresses the warning for `unsafe` config fields. | `packages/workers-utils/src/config/validation-helpers.ts:38-53` |
| `WRANGLER_TRACE_ID` | — | If set, adds `Cf-Trace-Id: <value>` header to every API request. | `packages/workers-utils/src/cfetch/index.ts:609-614` |

### 1.2 HTTP vs HTTPS & WebSocket (`ws://` vs `wss://`)

- **Plain `http://` works natively** for `CLOUDFLARE_API_BASE_URL` (Wrangler uses `undici.fetch` with zero scheme restriction).
  - Example: `CLOUDFLARE_API_BASE_URL=http://127.0.0.1:8787/client/v4` or `https://workers-api.mycluster.example.com/client/v4`.
- **Plain `ws://` works natively** for `wrangler tail` WebSocket URLs returned by `POST .../tails` (Wrangler uses Node `ws`).
- **Recommended user setup for `workerd-operator`:**
  ```bash
  export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
  export CLOUDFLARE_API_TOKEN="wkd_..."
  export CLOUDFLARE_ACCOUNT_ID="default"
  export WRANGLER_SEND_METRICS=false
  # Optional: silence warning when using [[unsafe.bindings]] / [unsafe.metadata]
  export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1
  ```

### 1.3 Standard Request Headers Sent by Wrangler

Every HTTP API request includes:
- `Authorization: Bearer <CLOUDFLARE_API_TOKEN>` (or `X-Auth-Key` + `X-Auth-Email`)
- `User-Agent: wrangler/4.171.1`
- `Content-Type`: `application/json`, `application/merge-patch+json`, or `multipart/form-data; boundary=----formdata-undici-...` (set automatically for `FormData`)
- Optional `Cf-Trace-Id` and custom headers from `CLOUDFLARE_API_HEADERS`
- Special header on `POST .../subdomain`: `Cloudflare-Workers-Script-Api-Date: 2025-08-01`

---

## 2. Standard Cloudflare v4 JSON Envelope & Error Codes

Reference: `packages/workers-utils/src/cfetch/index.ts:27-33, 169-291, 348-368, 461-521`

### 2.1 Response Envelope

Every JSON endpoint MUST return:
```json
{
  "success": true,
  "errors": [],
  "messages": [],
  "result": { ... },
  "result_info": {
    "page": 1,
    "per_page": 20,
    "count": 1,
    "total_count": 1
  }
}
```
- `204 No Content` / `205` with empty body is auto-synthesized as `{ success: true, result: {}, errors: [], messages: [] }`.
- Paginated endpoints using `fetchPagedListResult` / `fetchAccountsPaged` stop when `page * per_page >= total_count` (or when `result_info` is omitted).
- Cursor-paginated endpoints (`fetchListResult`) stop when `result_info.cursor` is absent/empty.

### 2.2 Error Envelope & Critical Error Codes

```json
{
  "success": false,
  "errors": [
    {
      "code": 10007,
      "message": "workers.api.error.script_not_found"
    }
  ],
  "messages": [],
  "result": null
}
```

Wrangler branches control flow on **exact numeric `errors[0].code` values** (NOT just HTTP status codes!):

| Error Code | HTTP Status | Meaning & Wrangler Control Flow | Source Reference |
|---|---|---|---|
| `10007` | `404` | **Worker / script / subdomain not found.** CRITICAL: `wrangler deploy` treats `10007` on `GET /workers/services/:name`, `GET .../secrets`, `GET .../deployments`, `GET .../settings` as "new worker (`workerExists = false`)", and on `GET /workers/subdomain` triggers subdomain registration. `wrangler secret put` uses `10007` to trigger creating a draft worker. | `packages/deploy-helpers/src/deploy/helpers/worker-not-found-error.ts:4-30`, `packages/deploy-helpers/src/triggers/subdomain.ts:94` |
| `10090` | `404` | Legacy environment not found (also matches `isWorkerNotFoundError`). | `worker-not-found-error.ts:9` |
| `10000` | `401`/`403` | Unauthorized / authentication error (triggers `whoami` diagnostic dump in Wrangler CLI). | `triggers/subdomain.ts:89` |
| `1000` | `401` | Invalid user API token on `GET /user/tokens/verify` -> Wrangler classifies token as `"Account API Token"` instead of `"User API Token"`. | `packages/wrangler/src/user/whoami.ts:330` |
| `9109` / `9106` | `403` | Permission denied on `/user` or `/memberships` -> Wrangler skips email / falls back to `/accounts`. | `whoami.ts:348`, `packages/workers-auth/src/core/factory.ts:148-155, 507` |
| `10006` | `404` | R2 bucket not found on `GET /accounts/:id/r2/buckets/:name` -> triggers bucket provisioning. | `provision-bindings.ts:262` |
| `10021` | `400` | Script validation / startup error (Wrangler source-maps stack traces from `errors[0].message`). | `deploy.ts:841` |
| `10031` / `10032` | `409`/`404` | Subdomain unavailable (`10031`) vs available (`10032`) during interactive subdomain registration. | `triggers/subdomain.ts:287-291` |

---

## 3. Command-by-Command HTTP & WebSocket Specifications

### 3.1 `wrangler whoami` (and `--json`, `--account <id>`)

Source: `packages/wrangler/src/user/whoami.ts`, `packages/workers-auth/src/core/factory.ts:478-554`, `packages/wrangler/src/user/membership.ts`

Wrangler makes **4 requests**:

1. **`GET /user/tokens/verify`**
   - Purpose: Determine if token is User API Token vs Account API Token.
   - Success response (`200`): `result: { "id": "tok-123", "status": "active" }` -> `"User API Token"`.
   - Error `code: 1000` -> `"Account API Token"`.
2. **`GET /user`**
   - Purpose: Fetch user email.
   - Success response (`200`): `result: { "id": "usr-123", "email": "dev@workerd.local" }`.
   - Error `code: 9109` -> email omitted (non-fatal).
3. **`GET /accounts?page=1`** (called in parallel with `/memberships?page=1`)
   - Success response (`200`):
     ```json
     {
       "success": true,
       "errors": [],
       "messages": [],
       "result": [{ "id": "default", "name": "workerd-operator" }],
       "result_info": { "page": 1, "per_page": 20, "count": 1, "total_count": 1 }
     }
     ```
4. **`GET /memberships?page=1`**
   - **CRITICAL:** `fetchAllAccounts()` (`packages/workers-auth/src/core/factory.ts:537-542`) **intersects** `/accounts` with `/memberships` by `m.account.id`! If `/memberships` returns `[]`, Wrangler reports **0 accounts**!
   - Must return matching account memberships:
     ```json
     {
       "success": true,
       "errors": [],
       "messages": [],
       "result": [
         {
           "id": "mem-1",
           "account": { "id": "default", "name": "workerd-operator" },
           "roles": ["Super Administrator - All Privileges"]
         }
       ],
       "result_info": { "page": 1, "per_page": 20, "count": 1, "total_count": 1 }
     }
     ```

---

### 3.2 `wrangler deploy`

Source: `packages/wrangler/src/deploy/index.ts`, `packages/deploy-helpers/src/deploy/deploy.ts`, `packages/deploy-helpers/src/deploy/helpers/validate-worker-props.ts`, `packages/deploy-helpers/src/deploy/helpers/create-worker-upload-form.ts`, `packages/deploy-helpers/src/triggers/deploy.ts`, `packages/deploy-helpers/src/triggers/subdomain.ts`

#### CRITICAL ARCHITECTURE DETAIL: Two Upload Paths!

Wrangler v4 uses **TWO DIFFERENT UPLOAD FLOWS** depending on whether the Worker already exists (`deploy.ts:506-740`):
- **Path A — First deploy (or Service Worker / DO migrations / dispatch namespace):**
  When `GET /accounts/:accountId/workers/services/:scriptName` returns `404` (`code: 10007`), `workerExists = false`. Wrangler uploads via **`PUT /accounts/:accountId/workers/scripts/:scriptName?excludeScript=true&bindings_inherit=strict`**.
- **Path B — Subsequent deploys of an existing ES-module Worker (`canUseNewVersionsDeploymentsApi === true`):**
  When `GET /accounts/:accountId/workers/services/:scriptName` returns `200` with `default_environment.script` non-null, `workerExists = true`. Wrangler uploads via:
  1. **`POST /accounts/:accountId/workers/scripts/:scriptName/versions?bindings_inherit=strict`** (same multipart body!)
  2. **`POST /accounts/:accountId/workers/scripts/:scriptName/deployments`** (promotes the new version to 100% traffic)
  3. **`PATCH /accounts/:accountId/workers/scripts/:scriptName/script-settings`** (updates non-versioned settings: `tail_consumers`, `logpush`, `observability`, `tags`)

**Our operator API MUST implement BOTH Path A and Path B** so both first-time deploys AND re-deploys work seamlessly!

#### Exact Request Sequence (Empirically Captured)

**Phase 1: Pre-upload checks** (`validate-worker-props.ts:196-417`)
1. `GET /accounts/:accountId/workers/services/:scriptName`
   - If Worker does NOT exist: return `404` with `errors: [{ code: 10007, message: "workers.api.error.script_not_found" }]`.
   - If Worker exists: return `200` with `ServiceMetadataRes`:
     ```json
     {
       "id": "demo-worker",
       "default_environment": {
         "environment": "production",
         "created_on": "2026-12-08T17:48:52.000Z",
         "modified_on": "2026-12-08T17:48:52.000Z",
         "script": {
           "id": "demo-worker",
           "tag": "a1b2c3d4e5f6...",
           "tags": [],
           "etag": "sha256-hex...",
           "handlers": ["fetch"],
           "created_on": "2026-12-08T17:48:52.000Z",
           "modified_on": "2026-12-08T17:48:52.000Z",
           "migration_tag": "",
           "usage_model": "standard",
           "limits": { "cpu_ms": 50, "subrequests": 50 },
           "compatibility_date": "2025-08-01",
           "compatibility_flags": [],
           "last_deployed_from": "wrangler"
         }
       },
       "created_on": "2026-12-08T17:48:52.000Z",
       "modified_on": "2026-12-08T17:48:52.000Z",
       "usage_model": "standard",
       "environments": [{ "environment": "production", "created_on": "...", "modified_on": "..." }]
     }
     ```
     > **Tip:** Set `last_deployed_from: "wrangler"` (NOT `"dash"` or `"api"`), otherwise Wrangler triggers interactive overwrite warnings and config-diff downloads!
2. `GET /accounts/:accountId/workers/scripts/:scriptName/secrets` *(only if config has `vars` or bindings)*
   - If Worker does not exist: `404` (`code: 10007`).
   - If Worker exists: `200` with `result: [{ "name": "API_SECRET", "type": "secret_text" }]` (empty `[]` if none).
3. `GET /accounts/:accountId/workers/subdomain` *(only on first deploy when `workers_dev` is enabled)*
   - Response `200`: `result: { "subdomain": "my-cluster" }` (NOTE: field is `"subdomain"`, NOT `"name"`).
   - If not registered (`404`, `code: 10007`), Wrangler interactively prompts and calls `GET /accounts/:accountId/workers/subdomains/:name` + `PUT /accounts/:accountId/workers/subdomain` with `{"subdomain":"..."}`. Always returning a configured cluster subdomain avoids interactive prompts.
4. `GET /accounts/:accountId/workers/scripts/:scriptName/deployments` *(checks for active multi-version traffic split)*
   - If Worker does not exist: `404` (`code: 10007`).
   - If Worker exists: `200` with `result: { "deployments": [ ApiDeployment, ... ] }`.
5. `GET /accounts/:accountId/workers/scripts/:scriptName/settings` *(when `provisionBindings` runs for non-fully-specified bindings like `r2_buckets`)*
   - If Worker does not exist: `404` (`code: 10007`).
   - If Worker exists: `200` with `result: { "bindings": [ ... ] }`.
   - Note: If `r2_buckets` is configured, Wrangler also calls `GET /accounts/:accountId/r2/buckets/:bucketName` (return `200` `{ "name": "<bucket>", "creation_date": "..." }` so Wrangler doesn't try to auto-create it).

**Phase 2A: First-time / Service Worker Upload**
- `PUT /accounts/:accountId/workers/scripts/:scriptName?excludeScript=true&bindings_inherit=strict`
- Request: `Content-Type: multipart/form-data; boundary=...` (see Section 3.2.1 below).
- Response `200`:
  ```json
  {
    "id": "demo-worker",
    "tag": "a1b2c3d4e5f6...",
    "etag": "deadbeef...",
    "deployment_id": "a7c0659e-b091-48be-9f92-e6431e4ba565",
    "startup_time_ms": 4
  }
  ```
  *(Note: `deployment_id` is printed by Wrangler as `Current Version ID:` after `parseNonHyphenedUuid()`, so use a standard UUID v4.)*

**Phase 2B: Subsequent ES-Module Worker Upload**
1. `POST /accounts/:accountId/workers/scripts/:scriptName/versions?bindings_inherit=strict`
   - Request: identical `multipart/form-data` as Phase 2A.
   - Response `200`: `ApiVersion` object:
     ```json
     {
       "id": "1f36ab48-357d-451a-b50d-d86a2a0c66be",
       "number": 2,
       "metadata": {
         "created_on": "2026-12-08T17:48:52.708Z",
         "modified_on": "2026-12-08T17:48:52.708Z",
         "source": "wrangler",
         "author_id": "usr-123",
         "author_email": "dev@workerd.local",
         "has_preview": true
       },
       "annotations": {
         "workers/triggered_by": "upload",
         "workers/message": "...",
         "workers/tag": "..."
       },
       "resources": {
         "bindings": [],
         "script": {
           "etag": "deadbeef...",
           "handlers": ["fetch"],
           "last_deployed_from": "wrangler"
         },
         "script_runtime": {
           "compatibility_date": "2025-08-01",
           "compatibility_flags": ["nodejs_compat"],
           "usage_model": "standard",
           "limits": {}
         }
       },
       "startup_time_ms": 3
     }
     ```
2. `POST /accounts/:accountId/workers/scripts/:scriptName/deployments`
   - Query param: optional `?force=true`
   - Request `application/json`:
     ```json
     {
       "strategy": "percentage",
       "versions": [
         { "version_id": "1f36ab48-357d-451a-b50d-d86a2a0c66be", "percentage": 100 }
       ],
       "annotations": { "workers/message": "..." },
       "code_update_strategy": { "mode": "deferred", "max_delay": 300 }
     }
     ```
   - Response `200`: `ApiDeployment` object (see `GET .../deployments`).
3. `PATCH /accounts/:accountId/workers/scripts/:scriptName/script-settings`
   - Request `application/json`:
     ```json
     {
       "tail_consumers": [],
       "logpush": false,
       "observability": { "enabled": false },
       "tags": []
     }
     ```
   - Response `200`: echoed settings object.

**Phase 3: Trigger Deployment & Subdomain Enablement** (`triggers/deploy.ts:1078-1191`)
1. `GET /accounts/:accountId/workers/workers/:scriptName`
   - Response `200`:
     ```json
     {
       "id": "demo-worker",
       "name": "demo-worker",
       "subdomain": {
         "enabled": true,
         "previews_enabled": true,
         "url": "https://demo-worker.workers.my-k8s-cluster.example.com",
         "preview_url_suffix": "-demo-worker.workers.my-k8s-cluster.example.com"
       }
     }
     ```
   - **HUGE UX WIN FOR `workerd-operator`:** Because `subdomainDeploy` (`triggers/deploy.ts:1103-1107`) checks `before.url ? new URL(before.url).hostname : ...`, returning our actual Kubernetes ingress URL in `subdomain.url` makes `wrangler deploy` print the **real cluster hostname** directly in the user's terminal instead of `*.workers.dev`!
   - *(Fallback: If `GET /workers/workers/:name` returns `404` with `code: 10007` on `firstDeploy`, Wrangler falls back to `GET /accounts/:accountId/workers/scripts/:scriptName/subdomain`.)*
2. `POST /accounts/:accountId/workers/scripts/:scriptName/subdomain`
   - Headers: `Content-Type: application/json`, `Cloudflare-Workers-Script-Api-Date: 2025-08-01`
   - Request JSON: `{ "enabled": true, "previews_enabled": true }` (`previews_enabled` may be omitted).
   - Response `200`: `{ "enabled": true, "previews_enabled": true }`.
3. Optional trigger endpoints (only called if configured in `wrangler.toml`):
   - Cron triggers: `PUT /accounts/:accountId/workers/scripts/:scriptName/schedules` with JSON `[{ "cron": "*/5 * * * *" }]`.
   - Routes: `GET /zones?name=...`, `GET /zones/:zoneId/workers/routes`, `POST/PUT/DELETE /zones/:zoneId/workers/routes`.
   - Custom domains: `GET/PUT /accounts/:accountId/workers/domains/records`.

#### 3.2.1 Multipart Form-Data Upload Format (`createWorkerUploadForm`)

Source: `packages/deploy-helpers/src/deploy/helpers/create-worker-upload-form.ts`

Every `PUT /workers/scripts/:name` and `POST /workers/scripts/:name/versions` sends a `multipart/form-data` body with these parts:

1. **Part `name="metadata"`** (plain string part, JSON encoded):
   - **ES Module worker:** contains `"main_module": "<entryPointName>"` (e.g. `"index.js"`).
   - **Service Worker format:** contains `"body_part": "<entryPointName>"` (e.g. `"sw.js"`).
   - Full schema:
     ```json
     {
       "main_module": "index.js",
       "bindings": [ ... ],
       "compatibility_date": "2025-08-01",
       "compatibility_flags": ["nodejs_compat"],
       "keep_bindings": ["secret_text", "secret_key"],
       "limits": { "cpu_ms": 50 },
       "placement": { "mode": "smart" },
       "logpush": false,
       "tail_consumers": [],
       "annotations": {
         "workers/message": "deploy msg",
         "workers/tag": "v1.0.0"
       },
       "observability": { "enabled": true },
       "migrations": { ... },
       "x_workerd_operator": { "replicas": 2 }
     }
     ```
   - Note: Wrangler ALWAYS sets `keepSecrets: true` on `deploy` and `versions upload`, which adds `"keep_bindings": ["secret_text", "secret_key"]` so existing secrets set via `wrangler secret put` are **preserved** across deploys unless explicitly overwritten. If `--keep-vars` is passed, `"plain_text"` and `"json"` are also added to `keep_bindings`.

2. **Module / Script Parts** (one file part per module, `name="<module.name>"`, `filename="<module.name>"`):
   Exact MIME type mapping (`create-worker-upload-form.ts:22-32`):
   | `CfModuleType` | `Content-Type` | Notes |
   |---|---|---|
   | `esm` | `application/javascript+module` | Main ES module + additional JS modules |
   | `commonjs` | `application/javascript` | Service Worker script (`body_part`) or CommonJS module |
   | `compiled-wasm` | `application/wasm` | Wasm module or `wasm_module` binding part |
   | `buffer` | `application/octet-stream` | Data module or `data_blob` binding part |
   | `text` | `text/plain` | Text module or `text_blob` binding part |
   | `python` | `text/x-python` | Python worker module |
   | `python-requirement` | `text/x-python-requirement` | Python requirement |
   | *(source maps)* | `application/source-map` | Optional source map files (`upload_source_maps = true`) |

---

### 3.3 `wrangler delete`

Source: `packages/wrangler/src/delete.ts`

1. *(Skipped if `--force` is passed)* Dependency check:
   - `GET /accounts/:accountId/workers/scripts/:scriptName/references`
     - Response `200`: `{ "services": { "incoming": [], "outgoing": [], "pages_function": false }, "durable_objects": [], "dispatch_outbounds": [] }`
   - `GET /accounts/:accountId/workers/tails/by-consumer/:scriptName`
     - Response `200`: `[]`
2. Durable Object / Container cleanup check (non-fatal if error, cleanest to return `[]`):
   - `GET /accounts/:accountId/workers/durable_objects/namespaces?per_page=1000&page=1`
   - Response `200`: `[]`
3. Actual delete:
   - `DELETE /accounts/:accountId/workers/services/:scriptName?force=true|false`
   - Response `200`: `result: null`
4. Legacy Workers Sites KV namespace cleanup (**MUST succeed with `200` or `403`, otherwise `wrangler delete` errors!**):
   - `GET /accounts/:accountId/storage/kv/namespaces?per_page=100&order=title&direction=asc&page=1`
   - Response `200`: `[]` (or existing namespaces list `[{ "id": "...", "title": "..." }]`).

---

### 3.4 `wrangler deployments list` / `status` & `wrangler versions list` / `upload` / `deploy`

Source: `packages/wrangler/src/versions/deployments/list.ts`, `status.ts`, `packages/wrangler/src/versions/list.ts`, `packages/deploy-helpers/src/deploy/helpers/versions-api.ts`

| Command | HTTP Requests | Response `result` Shape |
|---|---|---|
| `wrangler deployments list` | 1. `GET /accounts/:id/workers/scripts/:name/deployments`<br>2. For each unique `version_id`: `GET /accounts/:id/workers/scripts/:name/versions/:versionId` *(skipped with `--json`)* | 1. `{ "deployments": [ ApiDeployment ] }`<br>2. `ApiVersion` |
| `wrangler deployments status` | 1. `GET /accounts/:id/workers/scripts/:name/deployments` (uses `deployments[0]` as latest)<br>2. `GET .../versions/:versionId` for each version in `deployments[0]` | Same as above |
| `wrangler versions list` | `GET /accounts/:id/workers/scripts/:name/versions?deployable=true` | `{ "items": [ ApiVersion ] }` |
| `wrangler versions view <id>` | `GET /accounts/:id/workers/scripts/:name/versions/:versionId` | `ApiVersion` |
| `wrangler versions upload` | Same pre-checks + `POST /accounts/:id/workers/scripts/:name/versions?bindings_inherit=strict` (requires worker to already exist!) | `ApiVersion` (needs `metadata.has_preview`) |
| `wrangler versions deploy` | `GET .../versions?deployable=true`, `GET .../deployments`, `POST /accounts/:id/workers/scripts/:name/deployments` | `ApiDeployment` |

> **Ordering Note:** `fetchLatestDeployment()` takes `deployments.at(0)` as the active/latest deployment (newest-first from the API!), while `deployments list` sorts client-side ascending by `created_on`. Always return `deployments` ordered **newest-first** (`deployments[0]` = active deployment).

---

### 3.5 `wrangler secret put` / `list` / `delete` / `bulk`

Source: `packages/wrangler/src/secret/index.ts`

| Command | HTTP Request | Request Body / Headers | Response `result` |
|---|---|---|---|
| `wrangler secret put <KEY>` | `PUT /accounts/:id/workers/scripts/:name/secrets` | `Content-Type: application/json`<br>`{"name":"KEY","text":"value","type":"secret_text"}` | `{"name":"KEY","type":"secret_text"}` |
| `wrangler secret list` | `GET /accounts/:id/workers/scripts/:name/secrets` | — | `[{"name":"KEY","type":"secret_text"}]` |
| `wrangler secret delete <KEY>` | `DELETE /accounts/:id/workers/scripts/:name/secrets/:encodedKey?url_encoded=true` | — | `null` |
| `wrangler secret bulk [file]` | `PATCH /accounts/:id/workers/scripts/:name/secrets-bulk` | `Content-Type: application/merge-patch+json`<br>`{"secrets":{"K1":{"name":"K1","text":"v1","type":"secret_text"},"K2":null}}` (RFC 7396: `null` deletes) | `{}` |

- **Draft Worker behavior:** If `secret put` or `secret bulk` receives `404` with `code: 10007`, Wrangler prompts (auto-yes in CI) to create a draft worker via `PUT /accounts/:id/workers/scripts/:name` (with `export default { fetch() {} }`), then retries the secret upload!

---

### 3.6 `wrangler tail`

Source: `packages/wrangler/src/tail/createTail.ts`, `packages/wrangler/src/tail/filters.ts`, `packages/wrangler/src/tail/index.ts`

1. **Create Tail Session:**
   - `POST /accounts/:accountId/workers/scripts/:scriptName/tails`
   - Request JSON (`TailFilterMessage`):
     ```json
     {
       "filters": [
         { "outcome": ["ok"] },
         { "method": ["GET", "POST"] },
         { "sampling_rate": 0.5 },
         { "header": { "key": "X-Debug", "query": "1" } },
         { "client_ip": ["self"] },
         { "query": "search-text" },
         { "scriptVersion": "<version-uuid>" }
       ]
     }
     ```
   - Response `200`:
     ```json
     {
       "id": "tail-42",
       "url": "ws://localhost:8787/client/v4/tails/tail-42",
       "expires_at": "2026-12-08T18:48:52.000Z"
     }
     ```
2. **WebSocket Stream (`ws://` or `wss://`):**
   - Wrangler connects with subprotocol **`Sec-WebSocket-Protocol: trace-v1`** (server MUST echo `Sec-WebSocket-Protocol: trace-v1` in the `101 Switching Protocols` response).
   - **CRITICAL RFC 6455 QUIRK (empirically verified!):** On `open`, `createTail.ts:186-188` sends:
     ```ts
     tail.send(JSON.stringify({ debug: debug }), { binary: false, compress: false, mask: false, fin: true })
     ```
     Notice **`mask: false`**! The raw wire bytes sent by Wrangler are `81 0f 7b 22 64 65 62 75 67 22 3a 66 61 6c 73 65 7d` (`FIN=1, opcode=1, MASK=0, len=15, payload={"debug":false}`).
     Standard strict RFC 6455 libraries (including Go's `gorilla/websocket` and `coder/websocket`, and Node `ws`) **reject unmasked client frames with protocol error 1002**!
     **Implementation requirement:** The operator's tail WebSocket handler MUST tolerate unmasked client frames (e.g., handle the RFC 6455 upgrade + frame framing directly or accept `MASK=0` on incoming frames from Wrangler) and respond to WebSocket `Ping` frames (Wrangler sends pings every 10s via `PING_INTERVAL_MS = 10_000`).
   - Server pushes JSON text frames matching `TailEventMessage`:
     ```json
     {
       "outcome": "ok",
       "scriptName": "demo-worker",
       "entrypoint": "default",
       "exceptions": [
         { "name": "Error", "message": "boom", "timestamp": 1733680000000, "stack": "..." }
       ],
       "logs": [
         { "message": ["Hello from workerd!", { "k": "v" }], "level": "log", "timestamp": 1733680000000 }
       ],
       "eventTimestamp": 1733680000000,
       "event": {
         "request": {
           "url": "https://demo-worker.k8s.example.local/api",
           "method": "GET",
           "headers": { "host": "demo-worker.k8s.example.local" }
         }
       }
     }
     ```
     *(Allowed `outcome` values: `"ok" | "canceled" | "exception" | "exceededCpu" | "exceededMemory" | "unknown"`. Allowed `level`: `"debug" | "info" | "log" | "warn" | "error"`.)*
3. **Delete Tail Session (on Ctrl-C / exit):**
   - `DELETE /accounts/:accountId/workers/scripts/:scriptName/tails/:tailId`
   - Response `200`: `result: null`.

---

## 4. Bindings & Custom Bindings in `wrangler.toml` / `wrangler.jsonc`

Source: `packages/workers-utils/src/binding-utils.ts`, `packages/workers-utils/src/config/validation.ts:2980-3060, 3913-3985, 5916-6025`, `packages/deploy-helpers/src/deploy/helpers/create-worker-upload-form.ts:117-773, 947-952`

### 4.1 Standard Bindings -> `metadata.bindings[]` Mapping

| `wrangler.toml` / `wrangler.jsonc` Key | `metadata.bindings[]` JSON Shape | Extra Upload Behavior / Notes |
|---|---|---|
| `[vars]` (string) | `{ "name": "K", "type": "plain_text", "text": "val" }` | CLI `--var K:V` also emits `plain_text` |
| `[vars]` (object/number/bool/array) | `{ "name": "K", "type": "json", "json": { ... } }` | Arbitrary JSON value |
| `wrangler secret put` / `--secrets-file` | `{ "name": "K", "type": "secret_text", "text": "secret" }` | Preserved via `keep_bindings: ["secret_text", "secret_key"]` |
| `[[services]]` | `{ "name": "<binding>", "type": "service", "service": "<worker>", "environment"?: "...", "entrypoint"?: "...", "props"?: { ... } }` | Zero validation warnings; `props` accepts arbitrary JSON object! |
| `[[kv_namespaces]]` | `{ "name": "<binding>", "type": "kv_namespace", "namespace_id": "<id>" }` | Requires `id` (unless inherited/provisioned) |
| `[[r2_buckets]]` | `{ "name": "<binding>", "type": "r2_bucket", "bucket_name": "<name>", "jurisdiction"?: "..." }` | Triggers `GET /accounts/:id/r2/buckets/:name` during deploy! |
| `[[d1_databases]]` | `{ "name": "<binding>", "type": "d1", "database_id": "<id>" }` | Requires `database_id` |
| `[[durable_objects.bindings]]` | `{ "name": "<name>", "type": "durable_object_namespace", "class_name": "<cls>", "script_name"?: "...", "environment"?: "..." }` | Uses `name` (not `binding`) in config |
| `[[queues.producers]]` | `{ "name": "<binding>", "type": "queue", "queue_name": "<queue>", "delivery_delay"?: 0 }` | `ensureQueuesExistByConfig` checks queue API |
| `[[hyperdrive]]` | `{ "name": "<binding>", "type": "hyperdrive", "id": "<id>" }` | — |
| `[[ratelimits]]` | `{ "name": "<name>", "type": "ratelimit", "namespace_id": "...", "simple": { "limit": 100, "period": 60 } }` | — |
| `[version_metadata]` | `{ "name": "<binding>", "type": "version_metadata" }` | — |
| `[wasm_modules]` / `[text_blobs]` / `[data_blobs]` | `{ "name": "<k>", "type": "wasm_module"|"text_blob"|"data_blob", "part": "<k>" }` | Service Worker format ONLY; adds binary/text part `<k>` to multipart form |
| Inherited bindings | `{ "name": "<binding>", "type": "inherit" }` | Tells server to keep previous version's binding |

### 4.2 Custom Bindings for `workerd-operator` (Verified Pass-Through!)

Wrangler provides **THREE** completely sanctioned, zero-patch mechanisms for users to declare custom bindings and operator configuration in standard `wrangler.toml` / `wrangler.jsonc` without Wrangler rejecting them during config validation:

#### Mechanism 1 (PRIMARY — Recommended): `[[unsafe.bindings]]`
- **Config validation (`validation.ts:3913-3985`):** Requires ONLY `name` (string) and `type` (string). **Allows ANY custom `type` name and ANY arbitrary extra fields (strings, numbers, booleans, arrays, nested objects)!**
- **Wire pass-through (`binding-utils.ts:264-272` + `create-worker-upload-form.ts:759-772`):** Wrangler strips its internal `unsafe_` prefix and sends the exact object verbatim in `metadata.bindings[]`!
- **Verified Example (`wrangler.toml`):**
  ```toml
  [[unsafe.bindings]]
  name = "REDIS"
  type = "custom_redis"
  endpoint = "redis://redis.default.svc:6379"
  db = 0
  options = { tls = false, prefix = "demo:" }
  ```
- **Verified Wire Payload in `metadata.bindings[]`:**
  ```json
  {
    "name": "REDIS",
    "type": "custom_redis",
    "endpoint": "redis://redis.default.svc:6379",
    "db": 0,
    "options": { "tls": false, "prefix": "demo:" }
  }
  ```
- **Warning behavior:** Emits a single non-blocking warning (`"unsafe" fields are experimental...`), which does NOT fail deploy and can be silenced completely with `WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1`. Avoid colliding with Wrangler's `safeBindings` type names (e.g. prefix custom types like `custom_redis`, `erlang_rpc`, `k8s_http`, or user-registered CRD binding type names).

#### Mechanism 2: `[[services]]` with `entrypoint` and `props`
- **Config validation (`validation.ts:5916-6025`):** Zero warnings! Accepts `binding`, `service`, `environment?`, `entrypoint?`, and **`props`** (arbitrary JSON object passed straight through in `metadata.bindings[]`).
- **Use case:** Worker-to-Worker RPC bindings AND calling registered custom binding services by service name with typed `props` (e.g. `service = "erlang-rpc:redis"`, `props = { db = 0 }`).
- **Verified Wire Payload:**
  ```json
  {
    "name": "AUTH_SVC",
    "type": "service",
    "service": "auth-worker",
    "entrypoint": "AuthRPC",
    "props": { "role": "admin", "scopes": ["read", "write"] }
  }
  ```

#### Mechanism 3: `[unsafe.metadata]` (Operator-Level Worker Metadata)
- **Wire pass-through (`create-worker-upload-form.ts:947-951`):** Every key inside `[unsafe.metadata]` is merged directly onto the top-level `metadata` JSON object!
- **Verified Example (`wrangler.toml`):**
  ```toml
  [unsafe.metadata]
  x_workerd_operator = { replicas = 2, namespace = "prod" }
  ```
- **Use case:** Lets users optionally specify Kubernetes scheduling hints (replicas, memory/CPU, namespace, binding provider overrides) directly in `wrangler.toml` / `wrangler.jsonc`!

---

## 5. Minimum Endpoint Surface for `workerd-operator` Wrangler API Server

Prefix: `/client/v4` (configurable via `CLOUDFLARE_API_BASE_URL=http://<host>/client/v4`)

| Priority | Method & Path | Used By | Notes |
|---|---|---|---|
| **P0** | `GET /user/tokens/verify` | `whoami` | Return `{ id, status: "active" }` |
| **P0** | `GET /user` | `whoami` | Return `{ id, email }` |
| **P0** | `GET /accounts` | `whoami`, account auto-detect | Return `[ { id, name } ]` + `result_info` |
| **P0** | `GET /memberships` | `whoami`, account auto-detect | **MUST match `/accounts` IDs** (Wrangler intersects them!) |
| **P0** | `GET /accounts/:acct/workers/subdomain` | `deploy` (1st) | Return `{ subdomain }` |
| **P0** | `PUT /accounts/:acct/workers/subdomain` | `deploy` (optional reg) | Store and return `{ subdomain }` |
| **P0** | `GET /accounts/:acct/workers/services/:name` | `deploy`, `deployments` | `404` (`code: 10007`) if new; `ServiceMetadataRes` (`last_deployed_from: "wrangler"`) if exists |
| **P0** | `PUT /accounts/:acct/workers/scripts/:name` | `deploy` (1st / SW), `secret put` draft | Multipart upload (`metadata` + modules); return `{ id, tag, etag, deployment_id, startup_time_ms }` |
| **P0** | `POST /accounts/:acct/workers/scripts/:name/versions` | `deploy` (2nd+ ESM), `versions upload` | Multipart upload (same parser!); return `ApiVersion` |
| **P0** | `GET /accounts/:acct/workers/scripts/:name/versions` | `versions list` (`?deployable=true`) | Return `{ items: ApiVersion[] }` |
| **P0** | `GET /accounts/:acct/workers/scripts/:name/versions/:vid` | `deployments list/status`, `versions view` | Return `ApiVersion` |
| **P0** | `GET /accounts/:acct/workers/scripts/:name/deployments` | `deploy`, `deployments list/status` | `404` (`10007`) if worker missing; else `{ deployments: ApiDeployment[] }` (newest first!) |
| **P0** | `POST /accounts/:acct/workers/scripts/:name/deployments` | `deploy` (2nd+ ESM), `versions deploy` | Activate version(s) by traffic split; return `ApiDeployment` |
| **P0** | `PATCH /accounts/:acct/workers/scripts/:name/script-settings` | `deploy` (2nd+ ESM) | Update `tail_consumers`, `logpush`, `observability`, `tags` |
| **P0** | `GET /accounts/:acct/workers/workers/:name` | `deploy` triggers | Return `{ id, name, subdomain: { enabled, previews_enabled, url, preview_url_suffix } }` — `url` controls printed deploy URL! |
| **P0** | `GET/POST /accounts/:acct/workers/scripts/:name/subdomain` | `deploy` triggers | Return `{ enabled, previews_enabled }` |
| **P0** | `GET /accounts/:acct/workers/scripts/:name/settings` | `deploy` (`provisionBindings`) | `404` (`10007`) if new; `{ bindings: [...] }` if exists |
| **P0** | `GET/PUT /accounts/:acct/workers/scripts/:name/secrets` | `deploy`, `secret list/put` | List `[{name, type:"secret_text"}]` / upsert single secret |
| **P0** | `DELETE /accounts/:acct/workers/scripts/:name/secrets/:key` | `secret delete` | URL-decode `:key` (`?url_encoded=true`) |
| **P1** | `PATCH /accounts/:acct/workers/scripts/:name/secrets-bulk` | `secret bulk` | `application/merge-patch+json`, `null` deletes |
| **P0** | `DELETE /accounts/:acct/workers/services/:name` | `delete` | Delete Worker CRD/resources (`?force=true|false`) |
| **P0** | `GET /accounts/:acct/workers/scripts/:name/references` | `delete` (no `--force`) | Return empty refs object |
| **P0** | `GET /accounts/:acct/workers/tails/by-consumer/:name` | `delete` (no `--force`) | Return `[]` |
| **P0** | `GET /accounts/:acct/workers/durable_objects/namespaces` | `delete` | Return `[]` |
| **P0** | `GET /accounts/:acct/storage/kv/namespaces` | `delete` | Return `[]` (or KV list) — **required for `wrangler delete` to succeed!** |
| **P1** | `POST /accounts/:acct/workers/scripts/:name/tails` | `tail` | Return `{ id, url: "ws(s)://...", expires_at }` |
| **P1** | `DELETE /accounts/:acct/workers/scripts/:name/tails/:tid` | `tail` | Cleanup tail session |
| **P1** | `WS <tail.url>` (`Sec-WebSocket-Protocol: trace-v1`) | `tail` | **MUST tolerate unmasked client frame (`MASK=0`)**, reply to 10s pings, stream `TailEventMessage` JSON |
| **P1** | `GET /accounts/:acct/r2/buckets/:bucket` | `deploy` (if `r2_buckets` used) | Return `{ name, creation_date }` so `provisionBindings` passes |
| **P1** | `PUT/GET /accounts/:acct/workers/scripts/:name/schedules` | `deploy` (if `[triggers] crons` used) | Store cron triggers |

---

## 6. `wrangler login` & `wrangler logout` (OAuth 2.0 + PKCE S256)

Verified directly from `wrangler@4.171.1` (`wrangler-dist/cli.js` lines 25766–28265, 30769–30860).

### 6.1 Environment Variables Controlling OAuth Endpoints

| Env Var | Default Value | Notes |
| --- | --- | --- |
| `WRANGLER_AUTH_DOMAIN` | `dash.cloudflare.com` (or `dash.staging.cloudflare.com`) | Hostname used to construct default `https://` OAuth URLs. |
| `WRANGLER_AUTH_URL` | `https://${WRANGLER_AUTH_DOMAIN}/oauth2/auth` | Full authorize URL. **Supports plain `http://`** (e.g. `http://localhost:8787/oauth2/auth`). |
| `WRANGLER_TOKEN_URL` | `https://${WRANGLER_AUTH_DOMAIN}/oauth2/token` | Full token exchange & refresh URL. **Supports plain `http://`**. |
| `WRANGLER_REVOKE_URL` | `https://${WRANGLER_AUTH_DOMAIN}/oauth2/revoke` | Full revoke URL used by `wrangler logout`. **Supports plain `http://`**. |
| `WRANGLER_CLIENT_ID` | `54d11594-84e4-41aa-b438-e81b8fa78ee7` (prod)<br>`4b2ea6cc-9421-4761-874b-ce550e0e3def` (staging) | Accepted client IDs on our OAuth server MUST include both defaults plus any custom `WRANGLER_CLIENT_ID`. |

> **Access probe note (`domainUsesAccess`, line 25793):** Before calling `WRANGLER_TOKEN_URL`, Wrangler performs a 1-second probe of `https://${WRANGLER_AUTH_DOMAIN}` to check for a `302` redirect to `cloudflareaccess.com`. If unreachable or non-302, it silently returns `false` and proceeds to `WRANGLER_TOKEN_URL`.

### 6.2 Recommended User Setup for `wrangler login` against `workerd-operator`

```bash
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
export WRANGLER_AUTH_URL="http://localhost:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://localhost:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://localhost:8787/oauth2/revoke"
export WRANGLER_SEND_METRICS=false

wrangler login          # Opens browser -> workerd-operator login & consent -> callback on localhost:8976
wrangler whoami         # Uses stored OAuth Bearer token automatically!
wrangler logout         # Calls POST /oauth2/revoke and clears local token
```

### 6.3 Exact OAuth 2.0 + PKCE Wire Flow

1. **Local Callback Listener:** Wrangler starts an HTTP server on `http://localhost:8976/oauth/callback` (configurable via `--callback-host` / `--callback-port`; 2-minute timeout).
2. **Authorize Request (`GET /oauth2/auth`):**
   - Query parameters sent by Wrangler (`generateAuthUrl`, line 28243):
     - `response_type=code`
     - `client_id=<WRANGLER_CLIENT_ID>`
     - `redirect_uri=http://localhost:8976/oauth/callback`
     - `scope=<space-separated DefaultScopeKeys + "offline_access">`
     - `state=<32-char random CSRF token>`
     - `code_challenge=<BASE64URL(SHA256(code_verifier))>`
     - `code_challenge_method=S256`
   - Server authenticates user (local password, OIDC/Okta, or SAML 2.0) and shows a consent page ("Authorize Wrangler CLI").
   - On approval: `302 Found` -> `${redirect_uri}?code=<one-time-code>&state=<state>`.
   - On denial: `302 Found` -> `${redirect_uri}?error=access_denied&state=<state>`.
3. **Token Exchange (`POST /oauth2/token`, `Content-Type: application/x-www-form-urlencoded`):**
   - **Authorization Code Grant:** `grant_type=authorization_code&code=...&redirect_uri=...&client_id=...&code_verifier=...`
     - Server MUST verify `BASE64URL_NO_PAD(SHA256(code_verifier)) === stored.code_challenge`, `redirect_uri` match, single-use code, and expiration.
   - **Refresh Token Grant:** `grant_type=refresh_token&refresh_token=...&client_id=...`
   - **Success Response (`200 application/json`):**
     ```json
     {
       "access_token": "wkd_oa_...",
       "token_type": "Bearer",
       "expires_in": 3600,
       "refresh_token": "wkd_rt_...",
       "scope": "account:read user:read workers:write workers_scripts:write offline_access"
     }
     ```
   - **Error Response (`400 application/json`):**
     ```json
     { "error": "invalid_grant", "error_description": "Authorization code expired or invalid" }
     ```
4. **Revocation (`POST /oauth2/revoke`, `Content-Type: application/x-www-form-urlencoded`):**
   - Body: `client_id=<id>&token_type_hint=refresh_token&token=<refresh_token>`
   - Response: `200 OK` `{}` (revokes refresh token and linked access tokens).
5. **Subsequent API Calls:** Wrangler stores `access_token`, `expiry`, and `refresh_token` locally and sends `Authorization: Bearer <access_token>` on all `/client/v4/*` requests (automatically calling `grant_type=refresh_token` once expired).
