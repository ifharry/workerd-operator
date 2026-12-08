# Web UI (`ui/`) — `workerd-operator` Dashboard

The `workerd-operator` Web UI is a lightweight React + TypeScript + Vite single-page application designed as a Cloudflare Workers-inspired control plane for managing `cloudflare/workerd` deployments, native Cloudflare bindings & resources, enterprise authentication (`wrangler login`, Local Users, Okta/OIDC, SAML 2.0), Custom Bindings, and Multi-POP Kubernetes Federation.

---

## Features

### 1. Overview / Cluster Dashboard
- **Live Status KPI Cards**: Cluster mode (`Kubernetes` vs `Local`), control plane health, Erlang/OTP RPC status (OTP release, connected node count, uptime), deployed Workers count (Ready / total + active ETS routes), and Custom Bindings count (CRD vs built-in).
- **Compact POP Header Badge**: Always-visible top-bar badge (`pop-iad • Leader` / `Follower`) showing the active POP and Global Leader election status, clicking straight into the POPs & Federation dashboard.
- **Erlang/OTP RPC Node Topology & ETS Routes**: Live control/data-plane flow (`workerd-api` -> `workerd-rpc` -> `workerd Pods`), Erlang process count, registered bindings, live tail subscribers, connected Erlang nodes, and clickable ETS worker routes.
- **Wrangler CLI Quickstart**: Highlights **tokenless `wrangler login`** (OAuth 2.0 + PKCE via `WRANGLER_AUTH_URL`, `WRANGLER_TOKEN_URL`, `WRANGLER_REVOKE_URL`) as the primary workflow alongside optional API Token / CI auth and sample `wrangler.toml`.

### 2. Authentication, Enterprise SSO & Wrangler Login Consent
- **Dynamic Login View (`#login` or auto-gated when `auth_mode === "required"`)**: Queries `GET /api/v1/auth/providers` and dynamically renders:
  - Local Username & Password sign-in (`POST /api/v1/auth/login`)
  - **Sign in with Okta / OIDC SSO** (`/auth/oidc/login`) when OIDC is enabled
  - **Sign in with SAML 2.0** (`/auth/saml/login`) when SAML is enabled
- **Wrangler OAuth 2.0 + PKCE Consent (`/oauth/consent?request_id=...`)**: Integrates directly with `GET /oauth2/auth` -> `GET/POST /oauth2/consent`, displaying the requesting client (`Wrangler CLI`), scopes with human-readable descriptions, authenticated user badge, and Approve / Deny buttons so `wrangler login` completes seamlessly.
- **Account, Personal API Tokens & Local Users Drawer**: View active user profile & role badge (`admin` / `developer` / `viewer`), sign out, download SAML 2.0 SP Metadata XML (`/auth/saml/metadata`), create/revoke Personal API Tokens (`/api/v1/auth/tokens`), and manage Local Users & RBAC roles (`/api/v1/auth/users`).

### 3. Workers Manager, All Native Bindings & Worker Detail View
- **Workers List**: Searchable and phase-filterable table of deployed Workers showing format (`ESM`/`SW`), status badge, active version, compatibility date, color-coded standard + custom bindings, clickable/copyable `/w/<name>` endpoint URL, and last updated time.
- **Upload / Deploy Worker Drawer**: Monospace line-numbered code editor, `.js`/`.mjs` drag-and-drop file uploader, starter templates, compatibility date/replicas, **Cron Triggers** (`crons`), **ALL Native Cloudflare Bindings** (`plain_text`, `json`, `kv_namespace`, `durable_object_namespace`, `r2_bucket`, `d1`, `queue`, `service` with `entrypoint` + `props`, `analytics_engine`, `hyperdrive`, `ratelimit`, `assets`, `crypto_key`, `wasm_module`, `data_blob`, `text_blob`), and registered Erlang **Custom Bindings**.
- **Worker Detail View (4 Tabs)**:
  - **Invoke Playground**: Method (`GET`/`POST`/`PUT`/`PATCH`/`DELETE`), path, headers, request body -> status badge, latency (`ms`), headers, pretty JSON/raw response, and copyable `curl`.
  - **Bindings & Secrets**: Categorized Native Cloudflare Bindings, Cron Triggers, Custom Bindings (with jump to RPC Tester), Kubernetes Worker Secrets CRUD, and Deployment history.
  - **Live Logs (SSE)**: Real-time stream on `/api/v1/workers/:name/logs/stream` + history `/api/v1/workers/:name/logs` with pause/resume, clear, search, and level badges.
  - **Code**: Multi-module viewer/editor with `.js`/`.mjs` upload and **Save & Redeploy**.

### 4. Native Resources Explorer & Pluggable Storage Backends
Dedicated 6-tab explorer under **Native Resources** (`/api/v1/resources/*` & `/api/v1/storage/backends`) displaying live storage backend badges (`KV: ETS | Redis`, `R2: S3 | Filesystem`, `D1: SQLite`, `DO: ETS | Redis`, `Queues: ETS | Redis`) on both Overview and Native Resources:
- **KV Namespaces**: Browse namespaces & keys with **HLC CRDT sync versions** (`wall_ms · logical`) and **Origin POP** badges, put new keys with optional TTL, and delete keys (propagating CRDT tombstones).
- **R2 Storage & Backing Buckets**: Browse buckets & objects (size, content-type, uploaded time), inspect each bucket's live backing provider (`S3: s3://bucket/prefix`, `PVC: /data/r2/...`, or `Unconfigured — Attach Backing Bucket` warning), attach/reconfigure an S3/MinIO (AWS SigV4), Kubernetes PVC filesystem, or dev memory backing bucket via `POST /api/v1/resources/r2/:bucket/backing`, and upload/inspect/delete objects.
- **D1 SQL Console**: Interactive SQL console with query presets (`sqlite_master`, `SELECT`, `INSERT`), tabular query results, row counts, and execution latency (`ms`).
- **Durable Objects**: Inspect registered DO namespaces, class/script names, storage backend (`SQLite` / `In-Memory` / `RPC`), and active object IDs.
- **Queues**: View queue depth, producers, consumers, and delivered counts + send test JSON messages.
- **Analytics Engine**: Inspect time-series datapoints (`timestamp`, `indexes`, `blobs`, `doubles`) by dataset.

### 5. Custom Bindings Registry & Interactive Erlang RPC Tester
- Lists all `CustomBinding` CRDs and built-in Erlang/OTP providers (`echo`, `kv`, `pubsub`, `redis`, `http_service`, custom).
- Create/Edit drawer with provider presets, optional JS `clientShim` editor, and live auto-generated `wrangler.toml` `[[unsafe.bindings]]` snippet.
- Interactive Erlang RPC Tester invoking `POST /api/v1/bindings/:type/test` (with `/invoke` fallback) displaying live result JSON, RTT (`ms`), and call history.

### 6. Multi-POP Federation & Two-Tier Leader Election
Dedicated **POPs & Federation** page (`/api/v1/pop/*`):
- Displays current POP identity (`POP_ID`, `POP_REGION`, `POP_PRIORITY`), **Intra-POP Erlang Leader** node & term, and elected **Global Leader POP** with term & lease countdown.
- Peer POP topology cards showing live health, RTT (`ms`), priority, last heartbeat, KV CRDT digest/lag, and replicated Worker versions count.
- **Sync Now** (`POST /api/v1/pop/sync`), **Step Down / Failover** (`POST /api/v1/pop/failover`), **Add/Remove Peer POP** (`POST`/`DELETE /api/v1/pop/peers`), and **Globally Replicated Worker Versions** table.

---

## Development & Build

### Local Development (Vite Proxy)
`ui/vite.config.ts` proxies `/api`, `/w`, `/client`, `/auth`, and `/oauth2` to `http://localhost:8787` (`workerd-api`):

```bash
cd ui
npm install
npm run dev
```

### Demo Mode (`?demo=1`)
Explore the complete dashboard without a running backend (including 3-POP Federation, Okta OIDC/SAML Login, Wrangler OAuth Consent, and Native KV/R2/D1/DO/Queues/Analytics data):

- Overview & Multi-POP Header: `http://localhost:5173/?demo=1#overview`
- Native Resources Explorer: `http://localhost:5173/?demo=1#resources`
- POPs & Federation: `http://localhost:5173/?demo=1#pops`
- Login & SSO View: `http://localhost:5173/?demo=1#login`
- Wrangler OAuth Consent: `http://localhost:5173/?demo=1#oauth/consent?request_id=demo`

### Production Build
Production builds emit static assets into `ui/dist/` using relative URLs, served directly by `workerd-api` (`UI_DIST_DIR`):

```bash
cd ui
npm run typecheck   # tsc --noEmit
npm run build       # tsc --noEmit && vite build -> ui/dist/
```
