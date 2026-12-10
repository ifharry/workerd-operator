---
layout: home

hero:
  name: workerd-operator
  text: Cloudflare Workers on Kubernetes
  tagline: Run official cloudflare/workerd isolates on your own clusters with Wrangler v4 compatibility, all 26 official bindings, custom bindings, Multi-POP Anycast, and a gRPC-Web dashboard.
  image:
    src: /logo.svg
    alt: workerd-operator
  actions:
    - theme: brand
      text: Get Started
      link: /guide/getting-started
    - theme: alt
      text: Explore All 26 Bindings
      link: /bindings/
    - theme: alt
      text: View on GitHub
      link: https://github.com/ifharry/workerd-operator

features:
  - title: Official cloudflare/workerd Runtime
    details: Reconciles every Worker CRD into hardened, non-root distroless cloudflare/workerd Deployments with native Cap'n Proto configs, zero --experimental flags, and concurrency-driven isolate autoscaling.
    link: /reference/architecture
    linkText: System architecture
  - title: Erlang/OTP Fault-Tolerant RPC
    details: Pure Erlang/OTP 27–29 control and data-plane hub (TCP :9090 + HTTP :8081) backing KV (ETS/Redis + HLC CRDT), R2 (S3/MinIO/PVC), D1 SQLite, Durable Objects, Queues, Crons, and live tail fan-out.
    link: /reference/protocol
    linkText: Wire protocol
  - title: Go Kubernetes Operator & CRDs
    details: Declarative Worker, CustomBinding, and WorkerdCluster CRDs (workerd.io/v1alpha1) with automatic TLS Ingress generation for Custom Domains, wildcard Custom Routes, and Lease leader election.
    link: /config/crds
    linkText: CRD reference
  - title: All 26 Official Bindings + Custom CRDs
    details: Complete coverage of Cloudflare's 26 official Workers bindings—each individually toggleable in Helm—plus extensible CustomBinding CRDs backed by Erlang providers or your own HTTP microservices.
    link: /bindings/
    linkText: Bindings catalog
  - title: Multi-POP Federation & Anycast
    details: POP-per-cluster architecture with two-tier automated leader election, live inter-region RTT & lag matrix, shared Worker version replication, HLC CRDT KV, and BGP Anycast manifests for MetalLB & Cilium.
    link: /operations/anycast
    linkText: Anycast & Multi-POP
  - title: shadcn/ui Dashboard, gRPC-Web & SSO
    details: Cloudflare-style React 19 + shadcn/ui control plane powered by a zero-Envoy gRPC-Web API, tokenless OAuth 2.0/PKCE wrangler login, Okta/OIDC & SAML 2.0 SSO, RBAC, and white-label branding.
    link: /guide/web-ui
    linkText: Explore the Web UI
---

## Quick Start

Spin up a complete two-coast (**US East Primary Ingress** + **US West Edge POP**) stack with the **Anycast Global Router**, Redis, Erlang/OTP federation, and real `cloudflare/workerd` runtimes in one command:

```bash
git clone https://github.com/ifharry/workerd-operator.git
cd workerd-operator

make east-west-up
make east-west-verify
```

Open the dashboard at **`http://localhost:8787/`**, or log in and deploy with standard Wrangler v4:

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

Ready for Kubernetes? Jump straight to the [Helm installation guide](/guide/getting-started#kubernetes-helm-install).
