# Web UI Dashboard

`workerd-operator` ships with a Cloudflare-inspired React 19 + TypeScript + Tailwind CSS v4 dashboard built on canonical **`shadcn/ui`** (Radix UI primitives + `lucide-react`). It communicates with `workerd-api` over **real 5-byte framed gRPC-Web** (`application/grpc-web+json` at `/grpc/workerd.v1.<Service>/<Method>`) with zero Envoy sidecar required.

## Layout & Navigation

- **Left Sidebar (`220px`):** Displays your white-label company logo and name, with grouped sections:
  - **Compute:** Workers
  - **Storage & Bindings:** Bindings & Resources
  - **Network:** Clusters & Lag
  - **Platform:** Custom Bindings, Settings & Branding
- **Top Breadcrumb Bar (`48px`):** Contextual breadcrumbs, active POP leader status pill linking to `#clusters`, light/dark theme toggle (Cloudflare Orange `#F6821F` accent, persisted in `localStorage` as `workerd_theme`), and the user menu (Account/PATs/Users, Branding Settings, Demo Mode toggle, Sign in/out).

---

## Workers & 5-Tab Detail View

The **Workers** list (`#workers`) displays each Worker's name, subdomain URL, readiness status, Custom Domains & Routes summary, **Active Isolates** (`active / max` + `max N req/isolate`), request count, compatibility date, short Version ID, and last modified timestamp. Click **Create Worker** to launch the slide-over deployment drawer with starter templates, scaling bounds, and an inline module editor.

Selecting any Worker opens a 5-tab detail layout (`#workers/:name/:tab`):

### 1. Metrics (`metrics`)
- Time-window selector (`5m`, `1h`, `24h`).
- KPI strip: Total Requests, Errors & Error Rate, Latency (`p50` / `p95` / `p99`), Active Isolates, and In-Flight Concurrency utilization bar against `maxRequestsPerIsolate`.
- Responsive SVG charts for Requests & Errors, Latency percentiles, and Isolates & In-Flight concurrency.
- Active Endpoints summary and Recent Isolate Scale Events table.

### 2. Deployments (`deployments`)
- Version history table showing version number, short version ID, active indicator, Origin POP, compatibility date, author/source, and creation time.
- One-click **Rollback** dialog calling `WorkerService/RollbackDeployment`.

### 3. Triggers (`triggers`)
- **Custom Domains:** Add (`hostname`, `zoneName`, optional `tlsSecretRef`, `overrideExistingDNS`) and delete domains via `TriggerService`.
- **Routes:** Add priority-ordered wildcard route patterns (e.g., `*.example.com/v1/*`) and remove routes.
- **Workers Subdomain:** Enable or disable default `<worker>.<domain>` routing.
- **Cron Triggers:** Edit 5-field UTC schedules and click **Trigger now** (`TriggerService/TriggerCronNow`) to fire `scheduled()` immediately.
- **Queue Consumers:** View attached queue subscriptions.

### 4. Settings (`settings`)
Organized with a left sub-navigation menu:
- **General:** Compatibility date, compatibility flags, Placement (`off` / `smart`), and Usage Model (`standard` / `bundled` / `unbound`) via `WorkerService/UpdateWorkerSettings`.
- **Scaling & Isolates:** Interactive form for `minIsolates`, `maxIsolates`, `maxRequestsPerIsolate`, `scaleUpThresholdPct`, `scaleDownCooldownSeconds`, and `targetConcurrency`—complete with a live concurrency formula preview and What-If simulator saved via `WorkerService/UpdateWorkerScaling`.
- **Variables & Secrets:** Manage plain-text vars, JSON vars, and masked Kubernetes Secrets.
- **Bindings:** Attach bindings from all 26 official Cloudflare bindings (respecting live Helm toggles and downstream connector status) plus Custom Bindings.
- **Observability & Logs:** Toggle Tail/Logpush and inspect real-time SSE tail logs with pause/resume, level filters, and expandable JSON traces.
- **Delete Worker:** Type-to-confirm danger zone.

### 5. Code & Playground (`code`)
- Multi-module code editor with **Save & Deploy**.
- **Anycast Invoke Playground:** Send test HTTP requests with Custom Domain/Route `Host` override, `X-Client-Region` (East vs West Coast) selector, custom headers/body, live response telemetry (`X-Served-By-POP`, `X-POP-Region`, `X-Anycast-IP`, `X-Workerd-Route-Match`), and one-click **Copy as `curl`**.

---

## Bindings Catalog & Resource Explorers (`#bindings`)

- **26-Binding Catalog:** Populated by `BindingService/ListBindingCatalog`, showing category filters, `wrangler.toml` syntax, live Helm `Enabled` / `Disabled` state with copyable `--set bindings.<key>.enabled=true` flags, and downstream status badges (**Connected: ClickHouse**, **Connected: OpenAI / vLLM**, **Connected: Qdrant**, or **Downstream required**).
- **Live Resource Explorers:**
  - **KV:** Browse namespaces, inspect keys/values with HLC CRDT timestamps and Origin POP, and create/delete keys.
  - **R2:** List buckets, attach or update S3/MinIO/filesystem backing buckets (`ResourceService/ConfigureR2Backing`), and upload/download/delete objects.
  - **D1 SQL:** Create databases and execute interactive SQL queries (`ResourceService/QueryD1`).
  - **Durable Objects:** Inspect namespaces, stored entries, and scheduled alarms.
  - **Queues:** Inspect depth/DLQ stats and publish test messages.
  - **Analytics Engine, Vectorize, Workflows, Secrets Store, & Native Binding Console:** Query datasets, trigger workflows, manage secrets, and invoke any enabled native binding via `ResourceService/InvokeNativeBinding`.

---

## Clusters & Inter-Region Lag Matrix (`#clusters`)

- **Anycast Summary Strip:** Single Domain, Anycast VIPs, Primary Ingress POP, and Healthy POP count.
- **Regional POP Cards:** East Coast Primary Ingress and West Coast Edge POP cards displaying leader/term state, active workers, KV keys, storage backends, and lag behind the global leader.
- **Directional Inter-Region Lag Matrix:** Displays `from_pop → to_pop` network RTT (`rtt_ms`), KV CRDT lag (`kv_lag_ms`), Worker version lag (`version_lag_ms`), HLC clock drift (`hlc_drift_ms`), version parity, and link health.
- **POP Detail View (`#clusters/:popId`):** Shows connected Erlang/OTP nodes, **Sync now** (`ClusterService/TriggerSync`), and confirmed **Trigger failover** (`ClusterService/TriggerFailover`).

---

## Custom Bindings, Auth & Branding

- **Custom Bindings (`#custom-bindings`):** Create/edit `CustomBinding` CRDs, view copy-paste `[[unsafe.bindings]]` snippets, and invoke methods interactively (`BindingService/TestCustomBinding`).
- **Auth & Access:** Manage local users (`admin` / `developer` / `viewer`), Personal Access Tokens (`wkd_pat_...`), and inspect configured Okta/OIDC & SAML 2.0 providers.
- **Branding Settings:** Update company name, tagline, primary domain, accent color, and light/dark logos (URL or direct PNG/SVG upload up to 512 KiB) at runtime with instant preview (`PlatformService/UpdateBranding`).

---

## Local UI Development & Demo Mode

```bash
cd ui
npm install
npm run dev         # Dev server on http://localhost:5173 (proxies /grpc, /api, /w, /client, /auth, /oauth2, /anycast -> :8787)
npm run typecheck   # tsc --noEmit
npm run build       # Production build -> ui/dist/
```

Append `?demo=1` (and optionally `&theme=light` or `&theme=dark`) to preview every view with realistic mock data without a backend:

- `http://localhost:5173/?demo=1&theme=light#workers`
- `http://localhost:5173/?demo=1&theme=light#workers/api-gateway/metrics`
- `http://localhost:5173/?demo=1&theme=dark#clusters`
- `http://localhost:5173/?demo=1&theme=light#bindings`
