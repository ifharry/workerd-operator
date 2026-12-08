# `api/` — Go Wrangler v4 API, Web UI API & Edge Gateway

Implements:
- Wrangler v4 compatible `/client/v4/*` API (including unmasked-frame-tolerant `wrangler tail` WebSocket)
- Web UI REST & SSE API (`/api/v1/*`) + static UI file serving (`/`)
- Edge HTTP Gateway (`/w/:worker/*` and host-based `<worker>.<domain>`)
- Kubernetes dynamic client backend (`BACKEND_MODE=k8s`) + in-memory backend (`BACKEND_MODE=memory`) + Erlang RPC client

Entrypoint expected by root `Makefile`: `./cmd/api` (module `api/go.mod`).
Contracts: see `../docs/PROTOCOL.md` and `../docs/WRANGLER_API_SPEC.md`.
