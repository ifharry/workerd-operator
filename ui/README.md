# `ui/` — Web UI (React + TypeScript + Vite)

Lightweight dark-slate management dashboard served by `workerd-api` (`ui/dist/`):
- **Overview**: Cluster mode, Erlang/OTP RPC node topology, ETS worker routes, and copyable Wrangler v4 CLI Quickstart.
- **Workers**: Searchable Workers list, Upload/Create Worker drawer (code editor + `.js`/`.mjs` upload + vars + Custom Bindings), and Worker Detail View (Invoke Playground, Bindings & Secrets, Live SSE Logs, Code Editor & Redeploy).
- **Custom Bindings**: `CustomBinding` CRD registry, Create/Edit drawer with live `wrangler.toml` `[[unsafe.bindings]]` snippet generator, and Interactive Erlang RPC Tester.

## Commands

```bash
npm install
npm run dev        # Vite dev server on :5173 (proxies /api, /w, /client -> :8787)
npm run typecheck  # tsc --noEmit
npm run build      # outputs production bundle to ui/dist/
```

Add `?demo=1` in the browser URL to run with built-in mock cluster data.
See `../docs/WEB_UI.md` and `../docs/PROTOCOL.md` Section 6 for full details.
