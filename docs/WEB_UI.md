# Web UI (`ui/`) — `workerd-operator` Dashboard

The `workerd-operator` Web UI is a lightweight React + TypeScript + Vite single-page application designed as a Cloudflare Workers-inspired control plane for managing `cloudflare/workerd` deployments, secrets, live tail logs, and Erlang/OTP Custom Bindings on Kubernetes.

---

## Features

### 1. Overview / Cluster Dashboard
- **Live Status KPI Cards**: Displays cluster mode (`Kubernetes` vs `Local`), control plane health, Erlang/OTP RPC status (OTP release, connected node count, uptime), deployed Workers count (Ready / total + active ETS routes), and Custom Bindings count (CRD vs built-in).
- **Erlang/OTP RPC Node Topology & ETS Routes**: Shows the live control/data-plane flow (`workerd-api` -> `workerd-rpc` -> `workerd Pods`), Erlang process count, registered bindings, live tail subscribers, connected Erlang nodes, and clickable ETS worker routes.
- **Wrangler CLI Quickstart**: Copyable environment setup (`CLOUDFLARE_API_BASE_URL`, `CLOUDFLARE_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID`), Wrangler v4 commands (`whoami`, `deploy`, `secret`, `deployments`, `tail`), and sample `wrangler.toml` with `[[unsafe.bindings]]`, pointed dynamically at the current host.

### 2. Workers Manager, Uploader & Detail View
- **Workers List**: Searchable and status-filterable table of all deployed Workers showing format (`ESM`/`SW`), status badge (`Ready`, `Deploying`, `Pending`, `Failed`), active version hash, compatibility date, attached standard & custom bindings, clickable/copyable `/w/<name>` endpoint URL, and last updated time.
- **Upload / Deploy Worker Drawer**: Create or redeploy a Worker from the browser with a monospace line-numbered code editor, drag-and-drop or file-picker `.js`/`.mjs` uploader, starter templates, compatibility date & replicas configuration, plain text environment variables, and one-click attachment of registered Custom Bindings.
- **Worker Detail View (4 Tabs)**:
  - **Invoke Playground**: Choose HTTP method (`GET`/`POST`/`PUT`/`PATCH`/`DELETE`), path, custom request headers, and request body; click **Send Request** to invoke `POST /api/v1/workers/:name/invoke` and inspect color-coded HTTP status, latency (`ms`), payload size, response headers, pretty-printed/raw response body, and copyable `curl` command.
  - **Bindings & Secrets**: Inspect all standard and custom bindings (with direct jump to the Erlang RPC Tester), add/update/delete Kubernetes Worker Secrets (`PUT`/`DELETE /api/v1/workers/:name/secrets/:key`), and view recent deployment history.
  - **Live Logs**: Real-time SSE log viewer subscribing to `/api/v1/workers/:name/logs/stream` (plus initial history from `/api/v1/workers/:name/logs`) with Live/Paused status indicator, Pause/Resume, Clear, search filter, and level badges (`LOG`, `INFO`, `WARN`, `ERROR`, `EXCEPTION`).
  - **Code**: Multi-module code viewer/editor with `.js`/`.mjs` file upload replacement and **Save & Redeploy**.

### 3. Custom Bindings Registry & Interactive Erlang RPC Tester
- **Custom Bindings Registry**: Lists all `CustomBinding` CRDs and built-in Erlang/OTP providers (`echo`, `kv`, `pubsub`, `redis`, `http_service`, custom) with provider badges, endpoint/config summary, registration status, and clickable method chips.
- **Create / Edit Custom Binding Drawer**: Configure provider kind, backend endpoint, timeout, HTTP headers, default JSON config, exposed methods, and optional custom `workerd` JS wrapper shim (`clientShim`). Automatically renders a live copyable **`wrangler.toml` `[[unsafe.bindings]]` snippet** plus Worker JS usage preview.
- **Interactive Erlang RPC Tester**: Pick any registered custom binding, click a method chip (auto-filling sample arguments) or enter any method + JSON arguments array + config override, invoke via `POST /api/v1/bindings/:type/test` (with `/invoke` fallback), and inspect live Erlang RPC results, round-trip timing (`ms`), and recent invocation history.

---

## Development & Build

### Prerequisites
- Node.js `20+` and npm

### Local Development (with Vite Proxy)
`ui/vite.config.ts` proxies `/api`, `/w`, and `/client` to `http://localhost:8787` (`workerd-api`):

```bash
cd ui
npm install
npm run dev
```

Open `http://localhost:5173`.

### Demo Mode (`?demo=1`)
To preview and interact with the full dashboard without a running backend (including realistic Workers, Custom Bindings, Invoke Playground, live simulated SSE tail logs, and Erlang RPC Tester):

```text
http://localhost:5173/?demo=1
```

You can also toggle Demo Mode at any time via the **Demo Data** button in the top bar.

### Production Build
Production builds emit static assets into `ui/dist/` using relative URLs (`/api/v1/...`, `/w/...`), served directly by `workerd-api` (`UI_DIST_DIR`):

```bash
cd ui
npm run typecheck   # tsc --noEmit
npm run build       # tsc --noEmit && vite build -> ui/dist/
```

---

## API Contract Alignment

The UI client (`ui/src/api/client.ts`) targets `docs/PROTOCOL.md` Section 6:
- `GET /api/v1/health` & `GET /api/v1/rpc/status`
- `GET/POST /api/v1/workers`, `GET/DELETE /api/v1/workers/:name`
- `POST /api/v1/workers/:name/invoke`
- `GET /api/v1/workers/:name/secrets`, `PUT/DELETE /api/v1/workers/:name/secrets/:key`
- `GET /api/v1/workers/:name/logs` (JSON history) & `GET /api/v1/workers/:name/logs/stream` (SSE)
- `GET/POST /api/v1/bindings`, `PUT/DELETE /api/v1/bindings/:name`
- `POST /api/v1/bindings/:type/test` (with automatic fallback to `POST /api/v1/bindings/:name/invoke`)
