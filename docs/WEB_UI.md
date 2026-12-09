# Web UI (`ui/`) — Cloudflare Kumo Design Control Plane

The `workerd-operator` Web UI is a React 19 + TypeScript + Vite + Tailwind CSS v4 single-page application built with **Cloudflare Kumo Design** (`@cloudflare/kumo`) and `@phosphor-icons/react`. It provides a white-labelable Cloudflare Workers control plane for managing `cloudflare/workerd` deployments, East/West Coast Anycast Multi-POP clusters and inter-region lag, native Cloudflare resources, Custom Bindings, and Enterprise SSO (`wrangler login`, Okta/OIDC, SAML 2.0).

---

## Cloudflare Kumo Design Architecture

- **Component Library**: `@cloudflare/kumo` (`Button`, `Badge`, `Surface`, `LayerCard`, `Table`, `Tabs`, `Dialog`, `Input`, `InputArea`, `Select`, `Banner`, `Empty`, `Text`, `Tooltip`, `Meter`, `InlineCopyText`, `Toasty`).
- **Icons**: `@phosphor-icons/react` aligned optically with first-line text (`h-lh flex items-center`).
- **Styling & Semantic Tokens**: Tailwind CSS v4 (`@tailwindcss/vite`) configured in `ui/src/styles/theme.css`:
  ```css
  @source "../../node_modules/@cloudflare/kumo/dist/**/*.{js,jsx,ts,tsx}";
  @import "@cloudflare/kumo/styles/tailwind";
  @import "tailwindcss";
  ```
  All surfaces, text, lines, and feedback states use Kumo semantic tokens (`bg-kumo-canvas`, `bg-kumo-base`, `bg-kumo-elevated`, `bg-kumo-recessed`, `text-kumo-strong`, `text-kumo-default`, `text-kumo-subtle`, `border-kumo-line`, `ring-kumo-line`).
- **Light & Dark Theme Toggle**: Controlled via `<html data-mode="light" | "dark" data-theme="kumo">`, persisted in `localStorage` (`kumo_color_mode`), and overrideable via `?theme=light` or `?theme=dark` query parameters.
- **Design Discipline**: Adheres to Cloudflare's `kumo-design` guidelines — 14px body text, sentence-case headings, `font-semibold` headings (no `font-bold`), no `tracking-*` overrides, instant hover backgrounds, no nested `LayerCard`s, sticky `border-b border-kumo-line` headers, and always-mounted `Dialog.Root` overlays.

---

## White-Label Company Branding

The UI supports full organization white-labeling backed by `GET /api/v1/branding` (public, unauthenticated) and `PUT /api/v1/branding` (admin-protected when `AUTH_MODE=required`).

### Runtime Branding Fields

| Field | Env Var (API) | Description |
|---|---|---|
| `company_name` | `BRAND_NAME` | Organization name shown in Sidebar, Login, OAuth Consent, and `document.title` |
| `tagline` | `BRAND_TAGLINE` | Subtitle shown under the brand name and in the page title |
| `logo_url` | `BRAND_LOGO_URL` | Light/default logo URL or Base64 data URI (<= 512 KiB); crisp SVG emblem fallback when empty |
| `logo_dark_url` | `BRAND_LOGO_DARK_URL` | Optional dark-mode logo override |
| `favicon_url` | `BRAND_FAVICON_URL` | Dynamic browser tab favicon (defaults to `logo_url`) |
| `primary_domain` | `BRAND_DOMAIN` | Single global Anycast domain (e.g. `edge.workerd.local`) |
| `accent_color` | `BRAND_ACCENT_COLOR` | Hex accent color applied to the fallback emblem and `--brand-accent` |
| `support_url` | `BRAND_SUPPORT_URL` | Optional organization support/status link |

### In-App Branding Settings
Admins can click **Branding settings** (paintbrush icon in the top bar or sidebar footer) to customize all branding fields, pick an accent preset, paste an HTTPS logo URL, or upload an SVG/PNG logo file (converted to a data URI) with live light/dark Navigation & Login previews.

---

## Feature Views

### 1. Clusters & Region Lag (`#clusters` and `#clusters/:popId`)
Dedicated **Global edge** navigation section backed by `GET /api/v1/clusters` and `GET /api/v1/clusters/:popId` (with graceful fallback to `GET /api/v1/pop/status`):
- **Global Anycast & Single-Domain Ingress Panel**: Displays Anycast BGP VIPs (e.g. `198.51.100.10`, `203.0.113.10`), Single Global Domain (`edge.workerd.local` / `*.edge.workerd.local`), Primary Ingress indicator (`pop-us-east` — East Coast Main Ingress), healthy POP count, average inter-region RTT, max KV lag, and per-POP traffic distribution `Meter` bars.
- **Regional POP Cluster Cards**: East Coast (`pop-us-east`, `us-east-1`), West Coast (`pop-us-west`, `us-west-2`), and peer POP cards showing role (`Primary Ingress` / `Edge POP`), Global Leader election & term, `workerd` runtime health, Erlang/OTP node count, active Workers, CRDT KV keys, lag behind leader (`ms`), and pluggable storage backend pills.
- **Inter-Region Replication & Network Lag Matrix**: Directional `From POP/Region -> To POP/Region` table showing color-coded **Network RTT (ms)**, **KV CRDT Lag (ms)**, **Worker Version Sync Lag (ms)**, **HLC Clock Drift (ms)**, **Version Parity**, and peer health (`<= 50 ms` green, `51–120 ms` amber, `> 120 ms` red).
- **Cluster Detail View (`#clusters/:popId`)**: Inspects that POP's Erlang/OTP nodes, intra-POP & global leader leases/terms, pluggable storage backends, directional lag to every peer region, and local vs replicated Worker versions, with **Sync now** (`POST /api/v1/pop/sync`) and **Trigger failover** (`POST /api/v1/pop/failover`) actions.

### 2. Cluster Overview (`#overview`)
- Kumo KPI summary cards (Cluster Runtime, Erlang/OTP RPC Hub, Deployed Workers, Custom Bindings).
- **East & West Coast Anycast Edge Summary** linking directly to regional POP details and the lag matrix.
- **Erlang/OTP RPC Node Topology** (`workerd-api` -> `workerd-rpc` -> `workerd pods`), process & route counters, active storage backend badges (handling both `raw.backends` and flat responses), connected Erlang nodes, and ETS active routes.
- **Wrangler CLI Quickstart** featuring tokenless `wrangler login` (OAuth 2.0 + PKCE), API token / CI, and `wrangler.toml` snippets.

### 3. Workers Manager & Anycast Invoke Playground (`#workers`, `#workers/:name`)
- Searchable, phase-filterable Workers table with format, replicas, version, compatibility date, bindings/secrets summary, and copyable endpoints.
- **Deploy / Upload Worker Dialog**: Line-numbered ES Module editor, `.js`/`.mjs` drag-and-drop upload, starter templates, all 16+ native Cloudflare bindings, Cron Triggers, and Erlang Custom Bindings.
- **Worker Detail View (4 Tabs)**:
  - **Invoke Playground**: Request builder with **`X-Client-Region` selector** (`Auto`, `us-east`, `us-west`, `eu-west`) to test East vs West Coast Anycast routing directly from the browser, surfacing `X-Served-By-POP`, `X-POP-Region`, and `X-Anycast-IP` response headers alongside pretty JSON/raw response and generated `curl`.
  - **Bindings & Secrets**: Native bindings, Custom Bindings (with quick jump to RPC Tester), and encrypted Kubernetes Secrets CRUD.
  - **Live Logs (SSE)**: Real-time stream on `/api/v1/workers/:name/logs/stream` with pause/resume, level filter, and search.
  - **Code**: Multi-module editor with `.js`/`.mjs` upload and Save & Redeploy.

### 4. Native Resources Explorer (`#resources`)
6-tab explorer backed by `/api/v1/resources/*` and `/api/v1/storage/backends`:
- **KV Namespaces**: Browse/put/delete keys with HLC CRDT versions (`wall_ms · logical`) and Origin POP badges.
- **R2 Storage**: Per-bucket backing status (`S3`, `PVC`, or unconfigured warning), **Attach Backing Bucket** Kumo Dialog (`POST /api/v1/resources/r2/:bucket/backing`), object upload, viewer, and delete.
- **D1 SQL Console**: Query presets, live SQL execution, tabular results, row count, and latency.
- **Durable Objects**, **Queues** (with message producer), and **Analytics Engine**.

### 5. Custom Bindings & Interactive Erlang RPC Tester (`#bindings`)
- Registry of `CustomBinding` CRDs and built-in Erlang providers (`echo`, `kv`, `pubsub`, `redis`, `http_service`).
- Create/Edit dialog with live `wrangler.toml` and JS usage previews.
- Interactive Erlang RPC Tester (`POST /api/v1/bindings/:type/test`) with JSON args/config, RTT badge, syntax-highlighted result, and call history.

### 6. Authentication, Okta/OIDC, SAML 2.0 & Wrangler OAuth Consent
- **Login Screen (`#login`)**: Renders custom company logo/name, Okta/OIDC SSO, SAML 2.0 SSO, and local credentials.
- **Wrangler OAuth Consent (`/oauth/consent?request_id=...`)**: Shows company logo paired with Wrangler CLI, authenticated user badge, requested scopes, and Approve/Deny actions.
- **Account, PATs & Local Users Dialog**: Session profile, SAML SP Metadata link, Personal API Token generation/revocation, and admin RBAC user management.

---

## Development & Build

### Local Development (Vite Proxy)
`ui/vite.config.ts` proxies `/api`, `/w`, `/client`, `/auth`, `/oauth2`, and `/anycast` to `http://localhost:8787`:

```bash
cd ui
npm install
npm run dev
```

### Demo Mode (`?demo=1`)
Explore the complete Kumo dashboard without a running backend (East + West Coast Anycast Multi-POP cluster, inter-region lag matrix, white-label branding, Okta/SAML login, Wrangler OAuth consent, and native resources):

- Overview (Light): `http://localhost:5173/?demo=1&theme=light#overview`
- Clusters & Region Lag (Light / Dark): `http://localhost:5173/?demo=1&theme=dark#clusters`
- Cluster Detail (`pop-us-west`): `http://localhost:5173/?demo=1#clusters/pop-us-west`
- Worker Invoke Playground: `http://localhost:5173/?demo=1#workers/hello-custom-binding`
- Native Resources Explorer (R2): `http://localhost:5173/?demo=1#resources?tab=r2`
- Custom Bindings & RPC Tester: `http://localhost:5173/?demo=1#bindings`
- Login Screen: `http://localhost:5173/?demo=1#login`
- Wrangler OAuth Consent: `http://localhost:5173/?demo=1#oauth/consent?request_id=demo-req-wrangler`

### Production Build

```bash
cd ui
npm run typecheck   # tsc --noEmit
npm run build       # tsc --noEmit && vite build -> ui/dist/
```
