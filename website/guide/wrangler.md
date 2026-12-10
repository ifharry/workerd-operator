# Wrangler v4 CLI Reference

`workerd-api` implements Cloudflare's `/client/v4/*` API surface and OAuth 2.0/PKCE endpoints so stock **Wrangler v4** works with zero forks or patches.

## Environment Variables

Configure these shell variables to point `wrangler` at your `workerd-operator` instance:

```bash
# Required for all Wrangler commands
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"

# Recommended to disable Cloudflare telemetry and experimental warnings
export WRANGLER_SEND_METRICS=false
export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1
```

Choose **either** interactive OAuth login **or** static API token authentication:

::: code-group
```bash [OAuth 2.0 + PKCE (wrangler login)]
export WRANGLER_AUTH_URL="http://localhost:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://localhost:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://localhost:8787/oauth2/revoke"
```

```bash [Static Token / PAT (CI & Headless)]
export CLOUDFLARE_API_TOKEN="dev-token"   # or a Personal Access Token (wkd_pat_...)
export CLOUDFLARE_ACCOUNT_ID="default"
```
:::

---

## Authentication Commands

### `wrangler login` / `wrangler logout`

```bash
npx wrangler login     # Opens browser OAuth 2.0 + PKCE S256 consent screen
npx wrangler whoami    # Displays authenticated user email, account name, and account ID
npx wrangler logout    # Calls /oauth2/revoke to invalidate refresh & access tokens
```

- Supports local users, Okta/OIDC SSO, and SAML 2.0 SSO behind the `/oauth2/auth` login flow.
- Allows loopback callback URIs (`http://localhost:*`, `http://127.0.0.1:*`, `http://[::1]:*`, including default port `8976`).
- Automatically rotates refresh tokens on `/oauth2/token`.

---

## Deploying Workers (Path A & Path B)

```bash
npx wrangler deploy
npx wrangler deployments list
npx wrangler versions list
npx wrangler delete --force
```

`workerd-api` implements **both** Wrangler v4 upload flows:

- **Path A (First deploy / Service Worker format):** `PUT /client/v4/accounts/:accountId/workers/scripts/:name`
- **Path B (Subsequent ES module deploys):** `POST .../versions` → `POST .../deployments` → `PATCH .../script-settings`

Both upload paths share the multipart parser (`api/internal/wrangler/multipart.go`) and automatically:
- Preserve existing `secret_text` bindings when `keep_bindings` includes `"secret_text"`.
- Parse all 26 official bindings, `routes[]`, `custom_domain` / `custom_domains[]`, `placement`, `scaling`, `migrations`, and `[[unsafe.bindings]]`.
- Parse optional `[unsafe.metadata]` under `x_workerd_operator` (for example `x_workerd_operator = { replicas = 2 }`).
- Publish an immutable `WorkerVersion` envelope to Erlang RPC (`version.publish`) for automatic Multi-POP replication.
- Return the real cluster URL in `subdomain.url` so `wrangler deploy` prints the actual reachable URL.

---

## Secrets Management

Secrets are stored in a dedicated Kubernetes `Secret` (`worker-secrets-<name>`) and injected into the Worker's rendered `config.capnp` `Secret`—never in `ConfigMap`s.

```bash
echo "sk_live_example" | npx wrangler secret put STRIPE_KEY
npx wrangler secret list
npx wrangler secret delete STRIPE_KEY
```

---

## Live Log Streaming (`wrangler tail`)

```bash
npx wrangler tail
npx wrangler tail --format pretty
npx wrangler tail --format json
```

`workerd-api` exposes an RFC 6455 WebSocket handler (`Sec-WebSocket-Protocol: trace-v1`) at `/ws/tail/:id` and `/client/v4/tails/:id` that explicitly tolerates Wrangler's unmasked client frames (`MASK=0` on `{"debug":false}`), answers ping frames, and streams `TraceItem` events collected from `workerd` pods via Erlang RPC.

---

## Native Storage & Messaging Commands

`workerd-api` implements the Cloudflare v4 provisioning endpoints for KV, R2, D1, Queues, Schedules, Assets, Custom Domains, and Routes:

### Workers KV

```bash
npx wrangler kv namespace list
npx wrangler kv namespace create MY_KV
```

Bind in `wrangler.toml`:

```toml
[[kv_namespaces]]
binding = "MY_KV"
id = "app-cache"
```

### R2 Object Storage

```bash
npx wrangler r2 bucket list
npx wrangler r2 bucket create user-uploads
```

::: warning R2 Backing Bucket Required in Production
When `R2_REQUIRE_BACKING_BUCKET=true` (default in Kubernetes Helm deployments), attach an S3, MinIO, GCS S3-interop, or PVC filesystem backing bucket via Helm `storage.r2`, `WorkerdCluster`, or the Web UI before reading/writing objects. See [Storage Backends](/config/storage#r2-object-storage).
:::

### D1 SQL Databases

```bash
npx wrangler d1 list
npx wrangler d1 create app-db
```

Bind in `wrangler.toml`:

```toml
[[d1_databases]]
binding = "DB"
database_name = "app-db"
database_id = "app-db-01"
```

### Custom Domains & Wildcard Routes

Wrangler's domain and route API endpoints are mapped directly to `Worker.spec.customDomains` and `Worker.spec.routes`:

```toml
# wrangler.toml
routes = [
  { pattern = "api.example.com", custom_domain = true },
  { pattern = "*.example.com/v1/*", zone_name = "example.com" }
]
```

Supported v4 endpoints:
- `GET` / `PUT` / `DELETE /client/v4/accounts/:accountId/workers/domains/records`
- `GET` / `POST` / `PUT` / `DELETE /client/v4/zones/:zoneId/workers/routes`

### Cron Triggers

```toml
[triggers]
crons = ["*/5 * * * *"]
```

Synced via `PUT /client/v4/accounts/:accountId/workers/scripts/:name/schedules` to `Worker.spec.crons` and scheduled by the elected POP leader in Erlang RPC.

---

## Custom Bindings via `[[unsafe.bindings]]`

Reference any registered `CustomBinding` CRD (or built-in Erlang provider such as `custom_echo`, `custom_kv`, `custom_pubsub`, `custom_redis`, `custom_http`) directly in `wrangler.toml`:

```toml
[[unsafe.bindings]]
name = "BILLING"
type = "billing_rpc"
currency = "USD"
region = "us-east"
```

All extra keys (`currency`, `region`) are passed verbatim into `Worker.spec.bindings[].config` and delivered to your custom binding provider on every invocation. See [Custom Bindings](/bindings/custom) for details.
