# workerd-operator

Run your own Cloudflare Workers runtime ([`cloudflare/workerd`](https://github.com/cloudflare/workerd)) on Kubernetes with:

- **Go Kubernetes Operator (`operator/`)**: Watches `Worker`, `CustomBinding`, and `WorkerdCluster` CRDs (`workerd.io/v1alpha1`), generates native `workerd` Cap'n Proto configurations, and reconciles hardened distroless `workerd` Deployments, Services, and Secrets.
- **Erlang/OTP RPC Layer (`rpc/`)**: Fault-tolerant, zero-dependency OTP 27+ RPC hub (`TCP :9090` + `HTTP :8081`) powering pluggable Custom Bindings, ETS KV, Pub/Sub, Redis RESP, HTTP Service bindings, live Worker routing, and real-time `pg` log tail fan-out.
- **Wrangler v4 Compatible API & Edge Gateway (`api/`)**: Point the official `wrangler` CLI directly at your cluster (`wrangler whoami`, `wrangler deploy`, `wrangler secret`, `wrangler deployments`, `wrangler versions`, `wrangler tail`, `wrangler delete`), plus host-based and path-based Worker routing.
- **Custom Bindings**: Register custom bindings as Kubernetes `CustomBinding` CRDs, declare them in standard `wrangler.toml` via `[[unsafe.bindings]]`, and invoke them cleanly inside Workers (`await env.MY_BINDING.doThing(...)`) through `workerd` internal `wrapped` bindings -> Erlang RPC -> any backend.
- **Web UI (`ui/`)**: Management dashboard for inspecting Workers, testing requests, managing secrets, configuring custom bindings, and streaming live Worker logs.

---

## Documentation

- [System Architecture](docs/ARCHITECTURE.md) — Topology, component boundaries, CRD design, and security model
- [Wire Protocols & Shared Contracts](docs/PROTOCOL.md) — Authoritative TCP/HTTP RPC methods, CRD schemas, `config.capnp` generation, and REST/SSE APIs
- [Engineering Learnings & Gotchas](docs/LEARNINGS.md) — Living log of empirically verified discoveries and pitfalls
- [Erlang/OTP RPC Layer](docs/ERLANG_RPC.md) — Supervision tree, distributed cluster sync, providers, and OTP 29 notes
- [Go Kubernetes Operator](docs/OPERATOR.md) — CRD reconcilers, deterministic `config.capnp` generator, and live `workerd` verification
- [Wrangler API & Gateway](docs/API_SERVER.md) — Wrangler v4 endpoints, custom unmasked-frame tail WebSocket, and Edge Gateway
- [Web UI](docs/WEB_UI.md) — React + TypeScript dashboard, playgrounds, SSE live logs, and demo mode
- [Wrangler v4 API Specification](docs/WRANGLER_API_SPEC.md) — Verified wire behavior reverse-engineered from `wrangler@4.171.1`
- [`workerd` Runtime Specification](docs/WORKERD_SPEC.md) — Verified `cloudflare/workerd` (`v1.20261207.1`) Cap'n Proto schema, `wrapped` bindings, and distroless K8s pod requirements

---

## Using Wrangler with `workerd-operator`

Point the official `wrangler` CLI at your `workerd-api` endpoint using standard environment variables (both `http://` and `https://` work natively):

```bash
export CLOUDFLARE_API_BASE_URL="http://<workerd-api-host>:8787/client/v4"
export CLOUDFLARE_API_TOKEN="dev-token"
export CLOUDFLARE_ACCOUNT_ID="default"
export WRANGLER_SEND_METRICS=false
export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1

# Verify connection
npx wrangler whoami

# Deploy a Worker (including custom bindings!)
cd examples/hello-custom-binding
npx wrangler deploy

# Manage secrets
echo "super-secret" | npx wrangler secret put API_SECRET
npx wrangler secret list

# Inspect deployments & versions
npx wrangler deployments list
npx wrangler versions list

# Stream live console.log and request traces
npx wrangler tail

# Delete a Worker
npx wrangler delete --force
```

---

## Defining & Using Custom Bindings

1. **Register a `CustomBinding` in Kubernetes** (built-in providers `custom_echo`, `custom_kv`, `custom_pubsub`, `custom_redis`, and `custom_http` are supported out of the box):

   ```yaml
   apiVersion: workerd.io/v1alpha1
   kind: CustomBinding
   metadata:
     name: custom-echo
     namespace: workerd-system
   spec:
     bindingType: custom_echo
     description: "Built-in Erlang echo & arithmetic binding"
     provider:
       kind: echo
     methods: [ping, echo, add, info]
   ```

2. **Bind it in `wrangler.toml`**:

   ```toml
   name = "hello-custom-binding"
   main = "src/index.js"
   compatibility_date = "2026-10-01"

   [[unsafe.bindings]]
   name = "ECHO"
   type = "custom_echo"
   greeting = "hello from kubernetes"

   [[unsafe.bindings]]
   name = "STATE"
   type = "custom_kv"
   prefix = "hello:"
   ```

3. **Call it directly from your Worker**:

   ```js
   export default {
     async fetch(request, env) {
       const count = await env.STATE.incr("hits", 1);
       const pong = await env.ECHO.ping();
       return Response.json({ hits: count, rpc: pong });
     },
   };
   ```

Behind the scenes, `workerd` injects a capability-isolated internal `wrapped` binding (`workerd-operator:rpc-binding`) that forwards `env.STATE.incr("hits", 1)` over an `ExternalServer` to the Erlang/OTP RPC layer (`workerd-rpc`), which dispatches it to the supervised provider!

---

## Development & Build

### Prerequisites
- Go `1.24+` (tested on `1.27.4`)
- Erlang/OTP `27+` (tested on `OTP 29`, uses stdlib `json` — no `rebar3` required)
- Node.js `20+` & npm (for `ui/`)
- Docker & `kubectl` / `helm` (for container builds & Kubernetes deployment)

### Common Commands

```bash
make build          # Build Erlang RPC, Go Operator, Go API, and Web UI
make test           # Run unit tests across rpc/, operator/, api/, and ui/
make docker-build   # Build container images for operator, rpc, and api+ui
make deploy-crds    # Apply workerd.io/v1alpha1 CRDs to current kubectl context
make deploy         # Apply full workerd-operator manifests
```

---

## Repository Structure

```text
workerd-operator/
├── operator/   # Go Kubernetes operator (Worker, CustomBinding, WorkerdCluster controllers)
├── rpc/        # Erlang/OTP RPC layer (TCP :9090, HTTP :8081, custom bindings, KV, tail pub/sub)
├── api/        # Go Wrangler v4 API (/client/v4/*), Web UI API (/api/v1/*), Edge Gateway
├── ui/         # React + TypeScript + Vite management dashboard
├── deploy/     # CRDs, RBAC, K8s manifests, Helm chart, Dockerfiles, docker-compose
├── docs/       # Architecture, wire protocols, Wrangler & workerd specifications
└── examples/   # Sample Workers and CustomBinding manifests
```
