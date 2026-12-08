# workerd-operator

Run your own Cloudflare Workers runtime (`cloudflare/workerd`) on Kubernetes with:

- **Go Kubernetes Operator** (`operator/`): Custom Resource Definitions (`Worker`, `WorkerBinding`, `WorkerdCluster`) and reconciliation loops managing `workerd` runtime workloads, Cap'n Proto configs, and Kubernetes Secrets.
- **Erlang/OTP RPC Layer** (`rpc/`): Fault-tolerant, supervised Erlang/OTP control and data-plane RPC hub connecting the Go operator, Wrangler API, `workerd` runtime instances, and custom bindings.
- **Wrangler-Compatible API** (`api/`): Drop-in API server compatible with the official `wrangler` CLI (`wrangler deploy`, `wrangler whoami`, `wrangler secret`, `wrangler deployments`, `wrangler delete`, `wrangler tail`).
- **Custom Bindings**: Extensible binding system allowing users to register custom Kubernetes-backed bindings and invoke them directly from Workers (`env.MY_BINDING.*`) via `workerd` wrapped bindings + Erlang RPC.
- **Web UI** (`ui/`): Lightweight management dashboard for inspecting Workers, deployments, bindings, and logs.
- **Deployment Manifests** (`deploy/`): CRDs, RBAC, Helm chart, and Dockerfiles for deploying to Kubernetes (including AKS).

> Initial repository bootstrap in progress — architecture and protocol specifications coming next.
