# Web UI (`ui/`) — Cloudflare-Style `shadcn/ui` + gRPC-Web Control Plane

The `workerd-operator` Web UI is a React 19 + TypeScript + Vite + Tailwind CSS v4 single-page application built with canonical **`shadcn/ui`** (`https://ui.shadcn.com/`, Radix UI primitives + `class-variance-authority` + `lucide-react`) and talking **real 5-byte framed gRPC-Web** (`application/grpc-web+json`) to `workerd-api` (`/grpc/workerd.v1.<Service>/<Method>`).

---

## 1. Design System & `shadcn/ui` Architecture

- **Removed legacy dependencies:** `@cloudflare/kumo` and `@phosphor-icons/react` are completely removed.
- **Canonical `shadcn/ui` stack:** Tailwind CSS v4 (`@tailwindcss/vite`), Radix UI primitives (`@radix-ui/react-{tabs,dialog,select,switch,dropdown-menu,tooltip,separator,slot,label,progress}`), `class-variance-authority`, `clsx`, `tailwind-merge`, and `lucide-react`.
- **Primitives (`ui/src/components/ui/*`):** `alert.tsx`, `badge.tsx`, `button.tsx`, `card.tsx`, `dialog.tsx`, `dropdown-menu.tsx`, `input.tsx`, `label.tsx`, `progress.tsx`, `select.tsx`, `separator.tsx`, `sheet.tsx`, `switch.tsx`, `table.tsx`, `tabs.tsx`, `textarea.tsx`, `toast.tsx`, `tooltip.tsx`.
- **Theme Tokens (`ui/src/styles/theme.css`):**
  - Clean light default (`:root`) + crisp zinc dark mode (`.dark`, toggled via `<html class="dark">` and `?theme=light|dark`, persisted in `localStorage` under `workerd_theme`).
  - Cloudflare Orange primary accent (`#F6821F` / `oklch(0.723 0.172 53.8)`) with high-contrast dark foreground (`zinc-950`, 7.7:1 AA/AAA) and `#C2410C` (`--brand-text`, 5.18:1 AA) for orange links on light surfaces.
  - Calm visual hierarchy: 1px hairline borders, flattened card/control shadows, generous whitespace, Inter/system sans + JetBrains Mono for routes, versions, and code.
- **Shell Layout:**
  - **220px left sidebar:** Company Logo + Name, grouped navigation (`Compute` → Workers; `Storage & Bindings` → Bindings & Resources; `Network` → Clusters & Lag; `Platform` → Custom Bindings, Settings / Branding).
  - **48px top breadcrumb bar:** Clean text breadcrumbs, active POP leader status pill linking to `/clusters`, theme toggle, and user menu (Account/PATs/Users, Branding Settings, Demo toggle, Sign in/out).

---

## 2. Real gRPC-Web Transport (`ui/src/api/grpcWebClient.ts` & `ui/src/lib/grpc.ts`)

All management calls use `grpcUnary()` targeting `POST /grpc/workerd.v1.<Service>/<Method>` across all 6 services defined in [proto/workerd/v1/management.proto](../proto/workerd/v1/management.proto):

- **Request Framing (`encodeGrpcWebFrame`):** Sends real 5-byte gRPC-Web data frames (`0x00` flag + big-endian `uint32` payload length + UTF-8 JSON bytes) with `Content-Type: application/grpc-web+json`, `X-Grpc-Web: 1`, and `credentials: "include"`.
- **Response Decoding (`decodeGrpcWebFrames`):** Parses consecutive 5-byte frames — `0x00` data frame(s) and `0x80` trailer frame (`grpc-status`, `grpc-message`), plus `application/grpc-web-text+json` and Connect-Web `application/json` support. Missing trailers throw `GrpcWebError(INTERNAL)`.
- **Graceful REST Fallback (`grpcWithFallback`):** Automatically falls back to `/api/v1/*` only when the server returns `UNIMPLEMENTED (12)` or HTTP `404/405/501` (preserving real gRPC `NOT_FOUND` and permission errors).
- **Services wired:** `WorkerService`, `TriggerService`, `BindingService`, `ResourceService`, `ClusterService`, `PlatformService`.

---

## 3. Feature Views

### Workers List (`#workers`)
- Searchable table showing Worker name + subdomain host, status dot, Custom Domains & Routes summary, **Active Isolates** (`active / max` + `max N req/isolate`), Requests, Compatibility Date, short Version ID, and Last Modified.
- **Create Worker** slide-over `Sheet` (`DeployWorkerDrawer.tsx`) with starter templates, compatibility date, isolate concurrency bounds, and ES module code editor.

### Worker Detail — Authentic Cloudflare 5-Tab Layout (`#workers/:name/:tab`)
1. **Metrics (`metrics`)**: Time-window selector (`5m | 1h | 24h`), divided KPI strip (Requests, Errors & rate, Latency p50/p95/p99, Active Isolates, In-Flight Concurrency progress bar vs `maxRequestsPerIsolate`), responsive SVG charts (Requests & Errors, Latency percentiles, Isolates & In-Flight), Active Endpoints summary, and Recent Isolate Scale Events table.
2. **Deployments (`deployments`)**: Version history table (`v#`, short version ID, Active traffic split, Origin POP, Compatibility Date, Author/Source, Created) with one-click **Rollback** confirmation dialog (`WorkerService/RollbackDeployment`).
3. **Triggers (`triggers`)**:
   - **Custom Domains**: List + Add Custom Domain dialog (`hostname`, `zoneName`, optional `tlsSecretRef`, override DNS toggle) + confirmed delete (`TriggerService/*`).
   - **Routes**: List + Add Custom Route dialog (`pattern` e.g. `*.example.com/v1/*`, `zoneName`, `priority`) + delete.
   - **Workers Subdomain**: Toggle default `<worker>.<domain>` routing.
   - **Cron Triggers**: List with human-readable UTC schedules + Add/Remove + **Trigger now** (`TriggerService/TriggerCronNow`).
   - **Queue Consumers**: Attached queue subscriptions.
4. **Settings (`settings`)** — Left 180px sub-navigation:
   - **General**: Name, Compatibility Date, Compatibility Flags, Placement (`off` / `smart`), Usage Model (`standard` / `unbound`) via `WorkerService/UpdateWorkerSettings`.
   - **Scaling & Isolates**: Interactive configuration for `minIsolates`, `maxIsolates`, `maxRequestsPerIsolate`, `scaleUpThresholdPct`, and `scaleDownCooldownSeconds` with a **live concurrency formula preview** (mirroring `docs/PROTOCOL.md §12.2`) and What-If in-flight simulator, saved via `WorkerService/UpdateWorkerScaling`.
   - **Variables & Secrets**: Plain-text vars, JSON vars, and encrypted Kubernetes Secrets (masked values, confirmed delete).
   - **Bindings**: Attached bindings + Add Binding picker across all 26 official Cloudflare bindings (respecting live Helm `enabled`/`disabled` flags and downstream connector configuration) plus Custom Bindings.
   - **Observability & Logs**: Tail & Logpush switches + live SSE tail viewer with pause/resume, clear, level filter, and expandable JSON traces.
   - **Delete Worker**: Danger zone with type-the-name confirmation dialog.
5. **Code & Playground (`code`)**: Multi-module code editor + Save & Deploy paired with the Anycast Invoke Playground (Custom Domain / Route host override selector, `X-Client-Region` East vs West selector, method/path/headers/body, `X-Served-By-POP` / `X-POP-Region` / `X-Anycast-IP` response telemetry, and Copy as `curl`).

### Bindings & Resources (`#bindings`)
- **Bindings Catalog (26):** Complete inventory of all 26 official Cloudflare Workers bindings fetched via `BindingService/ListBindingCatalog`, showing category filters, Wrangler block syntax, live Helm `Enabled` / `Disabled` status with copyable `--set bindings.<key>.enabled=true` flags, and downstream connector badges (**`Connected: ClickHouse`**, **`Connected: OpenAI / vLLM`**, **`Connected: Qdrant`**, **`Downstream required`**) with configuration hints.
- **Live Resource Explorers:** Tabbed explorers for **KV** (with HLC CRDT timestamps & Origin POP), **R2** (with S3/PVC Backing Bucket attachment dialog & object CRUD), **D1 SQL** console, **Durable Objects**, **Queues** (with message producer), **Analytics Engine**, **Vectorize**, **Workflows**, **Secrets Store**, and an interactive **Native Binding Console** (`ResourceService/InvokeNativeBinding`).

### Clusters & Region Lag (`#clusters` & `#clusters/:popId`)
- Divided Anycast summary strip (Single Domain, Anycast VIPs, Primary Ingress POP, Healthy POPs).
- Regional POP cards (East Coast Primary Ingress + West Coast Edge POP) with leader/term status, active workers, KV keys, lag metrics, and storage backends.
- Directional **Inter-Region Lag Matrix** table (Network RTT, KV CRDT lag, Version lag, HLC drift, Version Parity, Health).
- Per-POP Detail view with Erlang/OTP node inventory, **Sync now**, and confirmed **Trigger failover**.

### Custom Bindings, Auth & White-Label Branding
- **Custom Bindings (`#custom-bindings`)**: `CustomBinding` CRD registry, `wrangler.toml` snippet, and interactive Erlang RPC tester (`BindingService/TestCustomBinding`).
- **Auth & OAuth**: Login page (`#login`, local credentials + Okta OIDC + SAML 2.0), Wrangler OAuth Consent (`/oauth/consent?request_id=...`), Account/PATs/Users dialog, and White-Label Branding Settings dialog (`PlatformService/*`).

---

## 4. Development & Build

`ui/vite.config.ts` proxies `/grpc`, `/api`, `/w`, `/client`, `/auth`, `/oauth2`, and `/anycast` to `http://localhost:8787`.

```bash
cd ui
npm install
npm run dev         # Local dev server on http://localhost:5173
npm run typecheck   # tsc --noEmit
npm run build       # tsc --noEmit && vite build -> ui/dist/
```

### Demo Mode (`?demo=1`)
- Workers List (Light): `http://localhost:5173/?demo=1&theme=light#workers`
- Worker Metrics & Isolate Scaling: `http://localhost:5173/?demo=1&theme=light#workers/api-gateway/metrics`
- Worker Triggers (Domains / Routes / Crons): `http://localhost:5173/?demo=1&theme=light#workers/api-gateway/triggers`
- Worker Settings (Dark): `http://localhost:5173/?demo=1&theme=dark#workers/api-gateway/settings`
- 26-Binding Catalog & Explorers: `http://localhost:5173/?demo=1&theme=light#bindings`
- Clusters & Lag Matrix (Dark): `http://localhost:5173/?demo=1&theme=dark#clusters`
