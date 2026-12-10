# System Architecture

`workerd-operator` runs official [`cloudflare/workerd`](https://github.com/cloudflare/workerd) isolates on Kubernetes by combining four focused, independently testable components.

---

## High-Level Topology

```text
  Developers (Wrangler v4)      Browsers (shadcn/ui)      End-User Traffic
            │                            │                       │
            └────────────────────────────┼───────────────────────┘
                                         ▼
                      ┌─────────────────────────────────────┐
                      │  anycast-router (Optional, :8787)   │
                      │  Single-domain geo-routing & BGP    │
                      └──────────────────┬──────────────────┘
                                         ▼
  ┌──────────────────────── workerd-system Namespace ────────────────────────┐
  │                                                                          │
  │  ┌──────────────────────────────┐    ┌────────────────────────────────┐  │
  │  │  workerd-api (Go, :8787)     │    │  workerd-operator (Go, :8082)  │  │
  │  │  • /grpc/workerd.v1.*        │    │  • Worker Reconciler           │  │
  │  │  • /client/v4/* (Wrangler)   │    │  • CustomBinding Reconciler    │  │
  │  │  • /oauth2/* & OIDC / SAML   │    │  • WorkerdCluster Reconciler   │  │
  │  │  • Edge Gateway & Scaling    │    │  • capnpgen (26 binding plugins│  │
  │  │  • Static shadcn/ui SPA      │    │  • FederationSync & Autoscaler │  │
  │  └──────┬─────────────┬─────────┘    └────────┬──────────────┬────────┘  │
  │         │             │                       │              │           │
  │         │ K8s API     │ TCP :9090             │ K8s API      │ TCP :9090 │
  │         ▼             ▼                       ▼              ▼           │
  │  ┌──────────────┐   ┌─────────────────────────────────────────────────┐  │
  │  │  Kubernetes  │   │  workerd-rpc (Erlang/OTP 27–29 StatefulSet)     │  │
  │  │  API Server  │   │  • TCP :9090 ({packet,4} JSON-RPC)              │  │
  │  │  CRDs/Secrets│   │  • HTTP :8081 (workerd ExternalServer + SSE)    │  │
  │  └──────┬───────┘   │  • KV/R2/D1/DO/Queues/Crons + 26 Binding Plugins│  │
  │         │           │  • Two-Tier Leader Election & WAN Federation    │  │
  │         │           └───────────────────────▲─────────────────────────┘  │
  └─────────┼───────────────────────────────────┼────────────────────────────┘
            │ Reconciles Deployments            │ HTTP :8081 (ExternalServer)
            ▼                                   │
  ┌─────────────────────────────────────────────┴────────────────────────────┐
  │  Worker Pods (docker.io/cloudflare/workerd:1.20261207.1, non-root 65532) │
  │  • :8080 User Worker + operator-ingress (cron & queue RPC bridge)        │
  │  • :8081 operator-health (isolated K8s liveness/readiness socket)        │
  │  • operator-tail (streams TraceItem logs to Erlang RPC)                  │
  │  • Internal wrapped bindings (internal = true, capability-isolated)      │
  └──────────────────────────────────────────────────────────────────────────┘
```

---

## Component Responsibilities

### 1. Go Kubernetes Operator (`operator/`)
- Watches `Worker`, `CustomBinding`, and `WorkerdCluster` CRDs (`workerd.io/v1alpha1`) via `controller-runtime`.
- Renders native `workerd` text Cap'n Proto configs (`config.capnp`) with **zero `capnp` compiler** and **zero `--experimental` flags** using a self-registering modular plugin registry (`operator/pkg/capnpgen/binding_<key>.go`).
- Reconciles a dedicated hardened `Deployment`, `Service`, `Secret` (`workerd-cfg-<name>`), and optional TLS `Ingress` (`worker-domains-<name>`) per `Worker` CR.
- Runs leader-elected background runnables for Multi-POP version reconciliation (`FederationSync`) and concurrency-driven replica scaling (`IsolateAutoscaler`).

### 2. Erlang/OTP RPC Hub (`rpc/`)
- Pure Erlang/OTP 27–29 application (zero Hex dependencies, compiles with `erlc -Wall -Werror`) under a `rest_for_one` supervision tree (`workerd_rpc_sup`).
- Exposes dual transports: **TCP `:9090`** (`{packet, 4}` length-prefixed JSON-RPC for Go control-plane calls) and **HTTP/1.1 `:8081`** (for `workerd` `ExternalServer` calls, SSE tail streams, and WAN federation).
- Powers stateful Cloudflare bindings (KV with HLC/LWW CRDT on ETS or Redis, R2 with AWS SigV4 S3/MinIO or PVC, D1 SQLite/ETS, Durable Objects, Queues, Analytics Engine, Rate Limiting, Hyperdrive, Cron Triggers), auto-discovered native binding plugins (`rpc/src/bindings/workerd_binding_*.erl`), custom binding providers, two-tier leader election, and live `pg` tail fan-out.

### 3. Wrangler API, gRPC-Web, Auth & Edge Gateway (`api/`)
- **Zero-Envoy gRPC-Web Server (`/grpc/workerd.v1.<Service>/<Method>`):** Serves all 6 management services (`WorkerService`, `TriggerService`, `BindingService`, `ResourceService`, `ClusterService`, `PlatformService`) over framed `grpc-web+proto`, `grpc-web+json`, and Connect-Web `application/json`.
- **Wrangler v4 API (`/client/v4/*`):** Full drop-in compatibility for Path A & Path B uploads, secrets, KV/R2/D1/Queues/Domains/Routes/Crons, and unmasked-frame-tolerant `wrangler tail` WebSockets.
- **Unified Auth (`/oauth2/*`, `/auth/oidc/*`, `/auth/saml/*`):** PBKDF2-SHA256 local users, RBAC, PATs, OAuth 2.0 + PKCE `wrangler login`, OIDC/Okta JWKS verification, and SAML 2.0 XMLDSig SP.
- **Edge Gateway & Concurrency Limiter:** 4-tier route matcher (Custom Domain → Wildcard Route → Subdomain → `/w/:worker/*`) with atomic per-worker concurrency limiting, least-loaded isolate slot routing, and rolling `p50`/`p95`/`p99` metrics.
- **Anycast Edge Router (`cmd/anycast-router`):** Standalone single-domain global router with active POP health checks, geo-affinity, and automatic cross-coast failover.

### 4. Hardened `cloudflare/workerd` Data Plane
- Runs official distroless `docker.io/cloudflare/workerd:1.20261207.1` (`runAsNonRoot: true`, UID/GID `65532`, `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`).
- Mounts a unified read-only Kubernetes `ProjectedVolume` at `/etc/workerd` combining `config.capnp` (from a `Secret`, never a `ConfigMap`), bundle modules, internal shims, and optional static assets.
- Uses a dedicated health socket (`*:8081`, `operator-health`) so Kubernetes probes never collide with user Worker routes on `*:8080`.
- Marks all binding shims with `internal = true` so untrusted Worker JavaScript cannot import shims or reach `workerd-rpc` directly—only via capability objects injected on `env`.
