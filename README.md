# workerd-operator

Run your own **Cloudflare Workers platform** ([`cloudflare/workerd`](https://github.com/cloudflare/workerd)) on Kubernetes — with full **`wrangler` CLI compatibility** (including `wrangler login`!), **all native Cloudflare bindings**, **extensible Custom Bindings**, **SSO (Okta OIDC + SAML 2.0)**, a **Web UI**, and **Multi-POP federation with automated leader election**.

- **Go Kubernetes Operator (`operator/`)**: Watches `Worker`, `CustomBinding`, and `WorkerdCluster` CRDs (`workerd.io/v1alpha1`), generates native `workerd` Cap'n Proto configs, reconciles hardened distroless `workerd` Deployments/Services/Secrets, and syncs globally replicated Worker versions across POPs.
- **Erlang/OTP RPC Layer (`rpc/`)**: Fault-tolerant, zero-dependency OTP 27–29 RPC hub (`TCP :9090` + `HTTP :8081`) powering all stateful bindings (KV with HLC/LWW CRDT, Durable Objects, R2, D1, Queues, Analytics Engine, Rate Limiting, Cron Triggers, Custom Bindings), two-tier automated leader election, live routing, and distributed `pg` tail fan-out.
- **Wrangler v4 Compatible API & Auth (`api/`)**: Drop-in `/client/v4/*` API + OAuth 2.0/PKCE `wrangler login`, Web UI auth (local users, PATs, Okta/OIDC, SAML 2.0 SP), and Edge HTTP Gateway (`/w/:worker/*` & `<worker>.<domain>`).
- **Web UI (`ui/`)**: Management dashboard for Workers, playground/invoker, secrets, live SSE logs, Native Resources explorer (KV/R2/D1/DO/Queues), Custom Bindings RPC tester, Auth/SSO management, and Multi-POP topology.
- **Multi-POP Federation (`deploy/`)**: Spin up 3 federated POPs (`pop-iad`, `pop-lhr`, `pop-nrt`) locally in one command (`make multi-pop-up`) or deploy to real Kubernetes clusters with Helm.

---

## 2-Minute Quickstart

### 1. Run Locally (Single POP or 3-POP Federated Cluster)

```bash
# Single POP (Erlang RPC + Redis + real cloudflare/workerd + Wrangler API + Web UI)
docker compose -f deploy/docker-compose.yml up -d --build
open http://localhost:8787/

# OR spin up a 3-POP federated cluster (pop-iad :8787, pop-lhr :8788, pop-nrt :8789)
make multi-pop-up
make multi-pop-status
```

### 2. Log In & Deploy with `wrangler`

```bash
# Tokenless browser login (OAuth 2.0 + PKCE):
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
export WRANGLER_AUTH_URL="http://localhost:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://localhost:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://localhost:8787/oauth2/revoke"
export WRANGLER_SEND_METRICS=false
export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1

npx wrangler login
npx wrangler whoami

# Deploy the sample Worker with custom bindings!
cd examples/hello-custom-binding
npx wrangler deploy
npx wrangler tail
```

*(For CI/headless environments, skip `wrangler login` and set `CLOUDFLARE_API_TOKEN=dev-token` + `CLOUDFLARE_ACCOUNT_ID=default`.)*

---

## Documentation

### User Guides
- **[Getting Started](docs/GETTING_STARTED.md)** — Local Docker Compose, Kubernetes Helm install, `wrangler login`, and first Worker deploy
- **[Bindings Guide](docs/BINDINGS.md)** — Copy-paste `wrangler.toml` & JS examples for KV, Durable Objects, R2, D1, Queues, Services, Analytics, Rate Limits, Crons, Assets, Secrets, and Custom Bindings
- **[Authentication & SSO Guide](docs/AUTH.md)** — `wrangler login` (OAuth 2.0 + PKCE), local users & PATs, Okta/OIDC SSO, and SAML 2.0 SP setup
- **[Multi-POP & Leader Election Guide](docs/MULTI_POP.md)** — Spinning up federated POPs, automated leader election, global Worker replication, and HLC CRDT KV

### Architecture, Specs & Verification
- [System Architecture](docs/ARCHITECTURE.md) — Topology, component boundaries, CRD design, Auth, and Multi-POP federation
- [Wire Protocols & Shared Contracts](docs/PROTOCOL.md) — Authoritative TCP/HTTP RPC methods, CRD schemas, OAuth/Auth, and Federation APIs
- [Azure AKS E2E Verification Report](docs/AZURE_E2E.md) — Live multi-pod AKS verification matrix & findings
- [Engineering Learnings & Gotchas](docs/LEARNINGS.md) — Living log of empirically verified discoveries
- Component Deep Dives: [Erlang RPC](docs/ERLANG_RPC.md) · [Go Operator](docs/OPERATOR.md) · [API Server](docs/API_SERVER.md) · [Web UI](docs/WEB_UI.md)
- Reference Specs: [Wrangler v4 API Spec](docs/WRANGLER_API_SPEC.md) · [`workerd` Runtime Spec](docs/WORKERD_SPEC.md)

---

## Make Targets

```bash
make build           # Build Erlang RPC, Go Operator, Go API, and Web UI
make test            # Run all unit, integration, cluster, and live workerd Docker tests
make docker-build    # Build production images (rpc, operator, api+ui)
make multi-pop-up    # Spin up 3 federated POPs locally (pop-iad, pop-lhr, pop-nrt)
make multi-pop-down  # Tear down local 3-POP cluster
make deploy          # Apply CRDs & manifests to current kubectl context
```
