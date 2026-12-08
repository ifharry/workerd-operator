# `workerd-api`: Wrangler v4 API Server, Unified Auth, Web UI API & Edge Gateway

`api/` implements the Go HTTP/WebSocket control-plane, unified authentication/SSO/OAuth2 server, native bindings API, multi-POP federation proxy, and edge-gateway binary (`workerd-api`, entrypoint `./cmd/api`, Go 1.27+).

---

## 1. Architecture & Package Layout

```text
api/
├── cmd/api/main.go               # Binary entrypoint, env config, store init, graceful SIGTERM shutdown
└── internal/
    ├── config/config.go          # Environment variables (API, Auth, OIDC/Okta, SAML 2.0, POP identity)
    ├── model/
    │   ├── types.go              # Shared domain models (Worker, all native Bindings, Migrations, QueueConsumer, POP/HLC)
    │   └── storage.go            # R2 backing bucket config (S3/MinIO/filesystem/memory) with secret sanitization
    ├── auth/
    │   ├── manager.go            # PBKDF2-SHA256 local users, RBAC (admin/developer/viewer), signed HttpOnly sessions, PATs
    │   ├── oauth2.go             # Wrangler login/logout OAuth 2.0 + PKCE S256 (/oauth2/{auth,consent,token,revoke})
    │   ├── oidc.go               # Okta / OIDC Discovery, PKCE + state/nonce, JWKS RS256/ES256 ID-token verification
    │   ├── saml.go               # SAML 2.0 SP (/auth/saml/{metadata,login,acs}), Conditions/Audience/InResponseTo checks
    │   ├── xmldsig.go            # Zero-dependency Exclusive C14N + XMLDSig (RSA-SHA256/RSA-SHA1/ECDSA-SHA256) verifier
    │   └── handlers.go           # /api/v1/auth/{providers,me,login,logout,users,tokens}
    ├── rpcclient/
    │   ├── client.go             # Erlang/OTP TCP {packet,4} JSON-RPC (:9090) & HTTP SSE (:8081) client
    │   └── p4.go                 # Multi-POP, leader, version.publish, cron.upsert, KV/R2/D1/Queue/Analytics & R2 backing RPC
    ├── store/
    │   ├── store.go              # Pluggable Store interface, keep_bindings/inherit merge, SafeModuleKey, TailHub
    │   ├── resources.go          # Native resource registry (KV, R2 + backing configs, D1, Queues, DO discovery, Assets) + version.publish
    │   ├── memory.go             # Thread-safe in-memory backend (standalone dev & tests) with optional RPC sync
    │   └── k8s.go                # Kubernetes dynamic client (Worker & CustomBinding CRDs) + ConfigMap bundles + Secret secrets
    ├── wrangler/
    │   ├── router.go             # /client/v4/* router, unified Bearer auth (OAuth/PAT/API token), Cloudflare v4 error codes
    │   ├── multipart.go          # Multipart upload parser (all native bindings, migrations, unsafe.bindings, unsafe.metadata)
    │   ├── handlers.go           # Auth, accounts, memberships, dual deploy paths, versions, deployments, secrets, delete, tails
    │   ├── native_bindings.go    # Wrangler KV, R2, D1, Durable Objects, Queues, Schedules, and Assets endpoints
    │   └── tail_ws.go            # Custom RFC 6455 WebSocket handler tolerating unmasked MASK=0 frames (trace-v1)
    ├── uiapi/
    │   ├── router.go             # /api/v1/* REST + SSE endpoints, AUTH_MODE + RBAC middleware, CORS, Static SPA server
    │   ├── resources.go          # /api/v1/storage/backends & /api/v1/resources/{kv,r2(+backing),d1,do,queues,analytics}
    │   └── pop.go                # /api/v1/pop/{status,peers,versions,kv/status,sync,failover}
    ├── gateway/gateway.go        # Edge HTTP Gateway (/w/:worker/* and <worker>.<PUBLIC_DOMAIN>) via ReverseProxy
    └── server/server.go          # Top-level dispatcher combining Host Gateway, Probes, OAuth2, OIDC/SAML, Federation proxy, Tail WS, Wrangler, UI, Path Gateway, Static UI
```

---

## 2. Routing Precedence

Incoming requests on `:8787` (`API_PORT`) are dispatched in strict order:

1. **Host-Based Edge Gateway**: If `PUBLIC_DOMAIN` (or `WORKERD_DOMAIN`) is set and `Host` matches `<worker>.<PUBLIC_DOMAIN>`, proxies directly to the Worker's upstream `workerd` endpoint.
2. **Probes**: `/healthz`, `/readyz` -> `200 {"ok": true, "backend": "...", "pop_id": "..."}`.
3. **OAuth 2.0 + PKCE (`wrangler login` / `logout`)**: `/oauth2/{auth,consent,token,revoke}`.
4. **Enterprise SSO**: `/auth/oidc/{login,callback}` and `/auth/saml/{metadata,login,acs}`.
5. **Multi-POP Federation Proxy**: `/rpc/v1/federation/*` -> reverse-proxied to Erlang RPC HTTP `:8081` when `RPC_HTTP_URL` is configured.
6. **Tail WebSocket**: `/ws/tail/:id` (and `/client/v4/tails/:id`) -> RFC 6455 `trace-v1` WebSocket stream.
7. **Wrangler v4 API**: `/client/v4/*` -> Cloudflare v4 compatible API (honoring OAuth tokens `wkd_oa_*`, PATs `wkd_pat_*`, and static `API_TOKEN`).
8. **Web UI API**: `/api/v1/*` -> REST & SSE endpoints for `ui/` (with `AUTH_MODE=disabled|optional|required` + RBAC + CORS).
9. **Path-Based Edge Gateway**: `/w/:worker/*` -> strips `/w/:worker` prefix and proxies to the Worker's upstream `workerd` endpoint.
10. **Static Web UI**: `/` -> serves `UI_DIST_DIR` with SPA `index.html` fallback.

---

## 3. Wrangler v4 Compatibility & Verified Learnings

All endpoints were empirically verified against the real **`wrangler@4.171.1`** binary:

1. **Tokenless `wrangler login` / `whoami` / `deploy` / `logout` (OAuth 2.0 + PKCE S256)**:
   - Verified end-to-end with **ZERO `CLOUDFLARE_API_TOKEN`** set!
   - Point Wrangler at `workerd-api` using `WRANGLER_AUTH_URL`, `WRANGLER_TOKEN_URL`, `WRANGLER_REVOKE_URL`, and `CLOUDFLARE_API_BASE_URL` (all support plain `http://`).
   - Note: `wrangler login` sends `redirect_uri=http://localhost:8976/oauth/callback` even when `--callback-port` is passed; our OAuth server allows all loopback `http://localhost:*`, `http://127.0.0.1:*`, and `http://[::1]:*` redirect URIs.
   - `/oauth2/auth` redirects browsers to the React SPA `/oauth/consent?request_id=...` when `UI_DIST_DIR` is mounted (and renders a sleek self-contained HTML login+consent page when headless); `/oauth2/consent` accepts both JSON (`{request_id, action}` -> `{redirect_url}`) and form POST (`302`).
   - `/oauth2/token` strictly enforces single-use codes, PKCE S256 verification, and `refresh_token` rotation. `/oauth2/revoke` revokes both the refresh token and all linked access tokens.
2. **Envelope & Numeric Error Codes**: Every `/client/v4/*` response uses `{success, errors, messages, result, result_info?}` with exact control-flow codes (`10007` missing worker/subdomain, `1000` invalid user token, `10006` missing R2 bucket, `10021` validation error).
3. **Dual Upload Paths, Native Bindings & Multi-POP Replication**:
   - Path A (`PUT /scripts/:w`) and Path B (`POST /versions -> POST /deployments -> PATCH /script-settings`) share `multipart.go`, preserving `keep_bindings` secrets, `[[unsafe.bindings]]`, `[[services]]` (`entrypoint`+`props`), `[unsafe.metadata]`, `migrations`, and ALL native Cloudflare bindings (KV, Durable Objects, R2, D1, Queues, Analytics Engine, Hyperdrive, RateLimit, CryptoKey, Wasm, Assets, Crons).
   - Every deploy and delete automatically publishes a canonical `ReplicatedVersion` envelope (or delete tombstone) to Erlang RPC (`version.publish`) for multi-POP replication across peer clusters.
4. **RFC 6455 Unmasked Client Frame Quirk (`wrangler tail`)**:
   - `internal/wrangler/tail_ws.go` negotiates `Sec-WebSocket-Protocol: trace-v1`, tolerates Wrangler's unmasked `MASK=0` `{"debug":false}` frame, replies to 10s Ping frames, and streams `TailEventMessage` JSON from Erlang RPC SSE + local `TailHub`.
5. **Enterprise Auth & Storage Backends**:
   - Local passwords use Go 1.27 stdlib `crypto/pbkdf2` (PBKDF2-HMAC-SHA256, 100k iterations, random 16-byte salt, constant-time verify).
   - OIDC/Okta (`AUTH_OKTA_DOMAIN` shortcut supported) verifies RS256/ES256 ID-token signatures against live JWKS + `iss`/`aud`/`exp`/`nonce` + PKCE S256.
   - SAML 2.0 SP verifies enveloped XMLDSig (`rsa-sha256`, `rsa-sha1`, `ecdsa-sha256`) with Exclusive C14N against the IdP X.509 certificate, plus `NotBefore`/`NotOnOrAfter`/`Audience`/`InResponseTo`.
   - `GET /api/v1/storage/backends` surfaces active KV/R2/D1/DO/Queue storage backends from Erlang RPC, and `GET/POST /api/v1/resources/r2/:bucket/backing` configures S3/MinIO/filesystem backing buckets (sanitizing `secret_access_key` on reads and forwarding `r2.configure_bucket` to Erlang RPC).

---

## 4. Running & Testing Locally

```bash
# Run all unit, crypto (OIDC/SAML/OAuth2), K8s fake client, and real wrangler login E2E tests
cd api && go vet ./... && go test -race -v ./...

# Build binary
make build-api

# Tokenless Wrangler Login against local workerd-api
export CLOUDFLARE_API_BASE_URL="http://127.0.0.1:8787/client/v4"
export WRANGLER_AUTH_URL="http://127.0.0.1:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://127.0.0.1:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://127.0.0.1:8787/oauth2/revoke"
export WRANGLER_SEND_METRICS=false
wrangler login
wrangler whoami
wrangler deploy
wrangler logout
```
