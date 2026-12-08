# `ui/` — Web UI (React + TypeScript + Vite)

Lightweight management dashboard served by `workerd-api` (`ui/dist/`):
- Cluster overview, Erlang RPC stats, and copy-pasteable Wrangler CLI setup
- Worker list, quick deploy, HTTP playground/tester, secrets management, and real-time SSE tail logs
- Custom Bindings list, creation form, and interactive Erlang RPC method tester

Build command expected by root `Makefile`: `cd ui && npm install && npm run build` (outputs to `ui/dist/`).
Contracts: see `../docs/PROTOCOL.md` Section 6.
