# Getting Started

Run `workerd-operator` locally with Docker Compose or deploy it to Kubernetes with Helm in under 5 minutes. Every deployment option runs real `cloudflare/workerd` isolates alongside the Erlang/OTP RPC hub, the Wrangler v4 API, and the built-in `shadcn/ui` dashboard.

## Prerequisites

- **Local development:** Docker (with Compose v2), `git`, `curl`, and Node.js 20+ (for `npx wrangler`).
- **Kubernetes deployment:** Kubernetes 1.28+, `kubectl`, and Helm 3.12+.

---

## Option 1: Local East + West Multi-POP Anycast (Recommended)

The fastest way to experience multi-region routing, real `cloudflare/workerd` isolates, all core bindings, and live inter-region lag monitoring is the local East + West Coast stack:

```bash
git clone https://github.com/ifharry/workerd-operator.git
cd workerd-operator

make east-west-up
```

This starts:

| Service | URL | Role |
| --- | --- | --- |
| **Anycast Global Router** | `http://localhost:8787/` | Single-domain entrypoint (`edge.workerd.local`), Web UI, Wrangler v4 API, geo-routed Workers |
| **Anycast Status** | `http://localhost:8787/anycast/status` | Live Anycast VIPs, POP health, backend RTT, and failover state |
| **East Coast POP (direct)** | `http://localhost:8788/` | `pop-us-east` (`us-east-1`, `primary_ingress`) |
| **East Coast `workerd`** | `http://localhost:8080/bindings/all` | Live `cloudflare/workerd` running the all-bindings showcase |
| **West Coast POP (direct)** | `http://localhost:8789/` | `pop-us-west` (`us-west-2`, `edge`) |
| **West Coast `workerd`** | `http://localhost:8083/bindings/all` | Live `cloudflare/workerd` running the all-bindings showcase |

Verify Anycast routing, cross-coast KV CRDT replication, and all bindings automatically:

```bash
make east-west-verify
```

Invoke the showcase Worker through the single-domain Anycast router targeting each coast:

```bash
curl -i -H "Host: showcase.edge.workerd.local" -H "X-Client-Region: us-east-1" http://localhost:8787/bindings/all
curl -i -H "Host: showcase.edge.workerd.local" -H "X-Client-Region: us-west-2" http://localhost:8787/bindings/all
```

Inspect live cluster status or tear down cleanly when finished:

```bash
make east-west-status
make east-west-down
```

---

## Option 2: Local Single-POP Docker Compose

If you prefer a minimal single-POP stack (Erlang RPC, Redis, `cloudflare/workerd`, Wrangler API, and Web UI):

```bash
docker compose -f deploy/docker-compose.yml up -d --build
```

Verify the stack is healthy:

```bash
curl -s http://localhost:8787/api/v1/health | jq
curl -s http://localhost:8080/hello
```

Stop and remove containers:

```bash
docker compose -f deploy/docker-compose.yml down -v
```

::: tip 3-POP Local Cluster
You can also spin up a 3-POP federated cluster (`pop-iad` on `:8787`, `pop-lhr` on `:8788`, `pop-nrt` on `:8789`) using `make multi-pop-up` and tear it down with `make multi-pop-down`.
:::

---

## Option 3: Kubernetes Helm Install

The Helm chart at `deploy/helm/workerd-operator` installs the three CRDs (`Worker`, `CustomBinding`, `WorkerdCluster`), RBAC, the Erlang/OTP RPC StatefulSet, the Go Operator Deployment, the Wrangler API + Web UI Deployment, and default resources into `workerd-system`.

### 1. Build and Push Container Images

```bash
export REGISTRY="ghcr.io/your-org/workerd-operator"
export TAG="v0.1.0"

docker build -f deploy/docker/Dockerfile.rpc      -t "$REGISTRY/rpc:$TAG" .
docker build -f deploy/docker/Dockerfile.operator -t "$REGISTRY/operator:$TAG" .
docker build -f deploy/docker/Dockerfile.api      -t "$REGISTRY/api:$TAG" .
docker build -f deploy/docker/Dockerfile.anycast  -t "$REGISTRY/anycast-router:$TAG" .

docker push "$REGISTRY/rpc:$TAG"
docker push "$REGISTRY/operator:$TAG"
docker push "$REGISTRY/api:$TAG"
docker push "$REGISTRY/anycast-router:$TAG"
```

### 2. Install the Helm Chart

```bash
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system \
  --create-namespace \
  --set rpc.image.repository="$REGISTRY/rpc" --set rpc.image.tag="$TAG" \
  --set operator.image.repository="$REGISTRY/operator" --set operator.image.tag="$TAG" \
  --set api.image.repository="$REGISTRY/api" --set api.image.tag="$TAG" \
  --set branding.companyName="My Company Cloud" \
  --set auth.mode="required" \
  --set auth.apiToken="change-me-ci-token" \
  --set auth.adminPassword="change-me-admin-password" \
  --wait
```

For East Coast Primary Ingress + West Coast Edge POP deployments, use the pre-built overlays in `deploy/anycast/`:

```bash
# East Coast cluster (Primary Ingress, priority 100)
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-east-ingress.yaml

# West Coast cluster (Edge POP, priority 90)
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-west-edge.yaml
```

### 3. Access the API & Web UI

Check the LoadBalancer IP or port-forward locally:

```bash
kubectl -n workerd-system get pods,svc

# Local port-forward if not using an external LoadBalancer
kubectl -n workerd-system port-forward svc/workerd-operator-api 8787:8787
```

Open **`http://localhost:8787/`** in your browser.

---

## Next Steps

- [Deploy Your First Worker](/guide/first-worker) — Log in with `wrangler login`, deploy a Worker, tail live logs, and invoke it over Anycast or a custom domain.
- [Configure Helm Values](/config/helm) — Enable downstream bindings, persistent storage, SSO, and white-label branding.
- [Explore All 26 Bindings](/bindings/) — See every supported Cloudflare Workers binding and how to configure it.
