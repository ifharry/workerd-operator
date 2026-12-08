# `ui/` — Web UI (React + TypeScript + Vite)

Lightweight dark-slate management dashboard served by `workerd-api` (`ui/dist/`):
- **Overview**: Cluster mode, Erlang/OTP RPC topology, ETS routes, POP leadership badge, and tokenless `wrangler login` Quickstart.
- **Auth & Enterprise SSO**: Local Username/Password, Okta/OIDC SSO, SAML 2.0 SP, Wrangler CLI OAuth 2.0 + PKCE Consent (`/oauth/consent`), Personal API Tokens, and Local Users RBAC admin.
- **Workers & All Native Bindings**: Workers list, Upload/Create drawer (all 16+ native Cloudflare bindings + Crons + Custom Bindings), and Worker Detail View (Invoke Playground, Bindings & Secrets, Live SSE Logs, Code Editor).
- **Native Resources Explorer**: Interactive KV (with HLC sync version & origin POP), R2, D1 SQL Console, Durable Objects, Queues, and Analytics Engine.
- **Custom Bindings**: `CustomBinding` CRD registry, live `wrangler.toml` `[[unsafe.bindings]]` generator, and Interactive Erlang RPC Tester.
- **POPs & Federation**: Multi-POP topology, two-tier automated leader election, KV CRDT sync status, on-demand Sync Now, manual leader failover, and replicated Worker versions.

## Commands

```bash
npm install
npm run dev        # Vite dev server on :5173 (proxies /api, /w, /client, /auth, /oauth2 -> :8787)
npm run typecheck  # tsc --noEmit
npm run build      # outputs production bundle to ui/dist/
```

Append `?demo=1` to run with built-in 3-POP / SSO / Native Resources mock data.
See `../docs/WEB_UI.md` and `../docs/PROTOCOL.md` §6–§10 for full details.
