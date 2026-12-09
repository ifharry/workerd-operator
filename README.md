# workerd-operator

Run your own **Cloudflare Workers platform** ([`cloudflare/workerd`](https://github.com/cloudflare/workerd)) on Kubernetes — with full **`wrangler` CLI compatibility** (including tokenless `wrangler login`!), **all 13+ native Cloudflare bindings**, **extensible Custom Bindings**, **SSO (Okta OIDC + SAML 2.0)**, a **Cloudflare Kumo Design System Web UI with white-label company branding**, and **East/West Multi-POP Anycast federation with live inter-region lag monitoring & automated failover**.

- **Go Kubernetes Operator (`operator/`)**: Watches `Worker`, `CustomBinding`, and `WorkerdCluster` CRDs (`workerd.io/v1alpha1`), generates native `workerd` Cap'n Proto configs, reconciles hardened distroless `workerd` Deployments/Services/Secrets, and syncs globally replicated Worker versions across POPs.
- **Erlang/OTP RPC Layer (`rpc/`)**: Fault-tolerant, zero-dependency OTP 27–29 RPC hub (`TCP :9090` + `HTTP :8081`) powering all stateful bindings (KV with HLC/LWW CRDT, Durable Objects, R2, D1, Queues, Analytics Engine, Rate Limiting, Cron Triggers, Custom Bindings), pluggable storage backends (ETS/Redis/S3/SQLite/Filesystem), two-tier automated leader election, live inter-region RTT & replication lag tracking, and distributed `pg` tail fan-out.
- **Wrangler v4 API, Anycast Router & Auth (`api/`)**: Drop-in `/client/v4/*` API + OAuth 2.0/PKCE `wrangler login`, Web UI auth (local users, PATs, Okta/OIDC, SAML 2.0 SP), white-label `/api/v1/branding`, multi-region `/api/v1/clusters` lag aggregation, and the single-domain **Anycast Edge Router (`cmd/anycast-router`)** with automatic East ↔ West failover.
- **Cloudflare Kumo Web UI (`ui/`)**: Built with `@cloudflare/kumo`, supporting custom company logo & branding, light/dark theme, **Clusters & Inter-Region Lag Matrix (`/clusters`)**, Workers playground (with East/West region selector), secrets, live SSE logs, Native Resources explorer (KV/R2/D1/DO/Queues/Analytics), Custom Bindings RPC tester, and Auth/SSO management.
- **Anycast & Multi-POP Deployments (`deploy/`)**: One-command East+West Coast Anycast stack (`make east-west-up`) running real `cloudflare/workerd` containers on both coasts, production Kubernetes BGP Anycast manifests (MetalLB, Cilium, ExternalDNS), Helm charts with `branding.*` and `anycast.*`, and brand-new dual-region Azure AKS scripts (`make azure-east-west-up`).

---

## 2-Minute Quickstart

### 1. Run Locally — East + West Coast Multi-POP + Anycast (Recommended!)

Spins up **Anycast Global Router (`http://localhost:8787`)**, **US East Coast Primary Ingress (`pop-us-east`)**, and **US West Coast Edge POP (`pop-us-west`)** with Redis, Erlang RPC federation, and real `cloudflare/workerd` runtimes exercising all 13 native + custom bindings:

```bash
make east-west-up
make east-west-verify
open http://localhost:8787/
```

Or run the single-POP Compose stack or legacy 3-POP cluster:

```bash
# Single POP (Erlang RPC + Redis + real cloudflare/workerd + Wrangler API + Web UI)
docker compose -f deploy/docker-compose.yml up -d --build

# 3-POP federated cluster (pop-iad :8787, pop-lhr :8788, pop-nrt :8789)
make multi-pop-up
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
- **[Getting Started](docs/GETTING_STARTED.md)** — Local East+West Anycast Compose, single-POP Compose, Kubernetes Helm install, `wrangler login`, and first Worker deploy
- **[Anycast & East/West Global Routing Guide](docs/ANYCAST.md)** — Single-domain East Coast Primary Ingress + West Coast Edge POP, BGP Anycast VIPs (MetalLB & Cilium), automatic failover, all-bindings showcase, and dual-region AKS provisioning
- **[White-Label Branding Guide](docs/BRANDING.md)** — Customizing company logo, name, tagline, domain, and colors via Helm, env vars, API, or the Kumo Web UI
- **[Bindings Guide](docs/BINDINGS.md)** — Copy-paste `wrangler.toml` & JS examples for KV, Durable Objects, R2, D1, Queues, Services, Analytics, Rate Limits, Crons, Assets, Secrets, and Custom Bindings
- **[Authentication & SSO Guide](docs/AUTH.md)** — `wrangler login` (OAuth 2.0 + PKCE), local users & PATs, Okta/OIDC SSO, and SAML 2.0 SP setup
- **[Multi-POP & Leader Election Guide](docs/MULTI_POP.md)** — Federated POPs, automated two-tier leader election, live inter-region lag matrix, global Worker replication, and HLC CRDT KV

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
make build                # Build Erlang RPC, Go Operator, Go API + Anycast Router, and Kumo Web UI
make test                 # Run all unit, integration, cluster, and live workerd Docker tests
make docker-build         # Build production images (rpc, operator, api+ui, anycast-router)
make east-west-up         # Spin up East + West Coast Multi-POP + Anycast live stack
make east-west-status     # Inspect live Anycast routing, Clusters lag matrix, & all-bindings showcase
make east-west-verify     # Run automated East/West Anycast, 13-binding, & KV replication checks
make east-west-down       # Tear down local East + West Coast stack
make multi-pop-up         # Spin up 3 federated POPs locally (pop-iad, pop-lhr, pop-nrt)
make multi-pop-down       # Tear down local 3-POP cluster
make azure-east-west-up   # Provision TWO brand-new ephemeral AKS clusters (eastus2 + westus2)
make azure-east-west-down # Delete ephemeral East/West AKS RG & verify 0 tagged resources remain
make deploy               # Apply CRDs & manifests to current kubectl context
```
