# workerd-operator

[![Documentation](https://img.shields.io/badge/docs-ifharry.github.io%2Fworkerd--operator-F6821F?style=flat-square&logo=cloudflare&logoColor=white)](https://ifharry.github.io/workerd-operator/)
[![Kubernetes](https://img.shields.io/badge/Kubernetes-CRDs%20%2B%20Helm-326CE5?style=flat-square&logo=kubernetes&logoColor=white)](https://ifharry.github.io/workerd-operator/config/helm)
[![Wrangler v4](https://img.shields.io/badge/Wrangler-v4%20Compatible-F6821F?style=flat-square)](https://ifharry.github.io/workerd-operator/guide/wrangler)

Run your own self-hosted **Cloudflare Workers** platform on Kubernetes using official [`cloudflare/workerd`](https://github.com/cloudflare/workerd) isolates. Deploy with stock `wrangler` CLI or a built-in dashboard, backed by a Go Kubernetes operator, an Erlang/OTP RPC runtime, all 26 official bindings, custom bindings, and Multi-POP Anycast routing.

**[Read the Documentation →](https://ifharry.github.io/workerd-operator/)**

---

## Highlights

- **Official `cloudflare/workerd` Runtime** — Reconciles `Worker` CRDs into hardened, non-root distroless `workerd` Deployments with native Cap'n Proto configs and concurrency-driven isolate autoscaling.
- **Drop-In Wrangler v4 Compatibility** — Full `/client/v4/*` API, tokenless OAuth 2.0 + PKCE `wrangler login`, `wrangler deploy`, `wrangler secret`, and live `wrangler tail`.
- **All 26 Official Bindings + Custom Bindings** — KV (ETS/Redis), R2 (S3/MinIO/PVC), D1 SQLite, Durable Objects, Queues, Services, Workflows, Dispatcher, Dynamic Worker Loaders, and 10 downstream connectors (AI, ClickHouse Analytics SQL, Vectorize, Browser Run, Images, Stream, Vault, mTLS), each individually toggleable in Helm — plus extensible `CustomBinding` CRDs.
- **Multi-POP Federation & Global Anycast** — POP-per-cluster federation with two-tier automated leader election, live inter-region lag monitoring, global Worker replication, HLC CRDT KV, and MetalLB / Cilium BGP Anycast manifests.
- **Dashboard, gRPC-Web & Enterprise Auth** — Cloudflare-style `shadcn/ui` control plane powered by a zero-Envoy gRPC-Web API, RBAC, Personal Access Tokens, Okta/OIDC & SAML 2.0 SSO, and white-label branding.

---

## Quick Start

### 1. Run Locally

Spin up a local East + West Coast Multi-POP stack with the Anycast Router (`http://localhost:8787/`), Redis, Erlang federation, and live `cloudflare/workerd` containers:

```bash
git clone https://github.com/ifharry/workerd-operator.git
cd workerd-operator

make east-west-up
make east-west-verify
```

Or run a minimal single-POP stack:

```bash
docker compose -f deploy/docker-compose.yml up -d --build
```

### 2. Install on Kubernetes (Helm)

```bash
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system \
  --create-namespace \
  --set branding.companyName="My Cloud" \
  --set auth.mode="required" \
  --wait
```

### 3. Log In & Deploy with Wrangler

```bash
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
export WRANGLER_AUTH_URL="http://localhost:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://localhost:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://localhost:8787/oauth2/revoke"
export WRANGLER_SEND_METRICS=false

npx wrangler login
cd examples/hello-custom-binding
npx wrangler deploy
npx wrangler tail
```

---

## Architecture

| Component | Directory | Role |
| --- | --- | --- |
| **Go Operator** | `operator/` | Watches `Worker`, `CustomBinding`, and `WorkerdCluster` CRDs (`workerd.io/v1alpha1`), generates `config.capnp`, reconciles `workerd` pods & TLS Ingresses, and drives isolate autoscaling |
| **Erlang/OTP RPC** | `rpc/` | Fault-tolerant OTP hub (`:9090` TCP / `:8081` HTTP+SSE) powering stateful bindings, custom providers, live tail fan-out, two-tier leader election, and WAN federation |
| **API & Edge Gateway** | `api/` | Wrangler v4 API, zero-Envoy gRPC-Web management API, OAuth/OIDC/SAML auth, 4-tier custom domain/route gateway, and the standalone Anycast Edge Router |
| **Web UI** | `ui/` | React 19 + `shadcn/ui` dashboard for Workers, metrics, triggers, scaling, the 26-binding catalog, resource explorers, cluster lag matrix, and branding |

---

## Documentation

Full guides, configuration references, and API contracts live at **[https://ifharry.github.io/workerd-operator/](https://ifharry.github.io/workerd-operator/)**:

- [Getting Started](https://ifharry.github.io/workerd-operator/guide/getting-started) & [First Worker](https://ifharry.github.io/workerd-operator/guide/first-worker)
- [Configuration (Helm, CRDs, Storage, Routing & Scaling)](https://ifharry.github.io/workerd-operator/config/helm)
- [All 26 Official Bindings & Custom Bindings](https://ifharry.github.io/workerd-operator/bindings/)
- [Authentication & Enterprise SSO](https://ifharry.github.io/workerd-operator/config/auth)
- [Multi-POP Federation & Anycast](https://ifharry.github.io/workerd-operator/operations/multi-pop)
- [System Architecture, gRPC-Web & Wire Protocols](https://ifharry.github.io/workerd-operator/reference/architecture)

---

## Development

```bash
make build       # Build Erlang RPC, Go Operator, Go API + Anycast Router, and Web UI
make test        # Run all unit, integration, and live workerd tests
make docs-dev    # Preview documentation site locally (VitePress)
make docs-build  # Build static documentation site (website/.vitepress/dist)
```
