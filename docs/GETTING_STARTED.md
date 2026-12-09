# Getting Started with `workerd-operator`

Run Cloudflare Workers (`cloudflare/workerd`) locally with Docker Compose or across multi-region Kubernetes clusters in under 5 minutes — using the standard `wrangler` CLI and a built-in **Cloudflare Kumo Web UI** with white-label branding and live East/West cluster lag monitoring.

---

## Option 1: East + West Coast Multi-POP + Anycast Stack (Recommended!)

Spin up an **Anycast Global Router (`http://localhost:8787`, single domain `edge.workerd.local`)**, **East Coast Primary Ingress (`pop-us-east`)**, and **West Coast Edge POP (`pop-us-west`)** — complete with Redis, SQLite D1, filesystem R2, Erlang OTP federation, and live `cloudflare/workerd` runtimes running all 13 native + custom bindings:

```bash
git clone https://github.com/ifharry/workerd-operator.git
cd workerd-operator

make east-west-up
```

Verify everything is running:

```bash
# Open the Kumo Web UI (try the Clusters & Region Lag view and Branding Settings!):
open http://localhost:8787/

# Run automated end-to-end checks (Anycast East/West geo-routing + 13/13 bindings + KV CRDT sync):
make east-west-verify

# Hit the All-Bindings Showcase directly through the single-domain Anycast router:
curl -i -H "Host: showcase.edge.workerd.local" -H "X-Client-Region: us-east-1" http://localhost:8787/bindings/all
curl -i -H "Host: showcase.edge.workerd.local" -H "X-Client-Region: us-west-2" http://localhost:8787/bindings/all
```

When finished:

```bash
make east-west-down
```

*(Want a minimal single-POP local stack instead? Run `docker compose -f deploy/docker-compose.yml up -d --build` and `curl http://localhost:8080/hello`.)*

---

## Option 2: Deploy to Kubernetes with Helm

Install CRDs, Erlang/OTP RPC cluster, Go Operator, and Wrangler API + Kumo Web UI into `workerd-system`:

```bash
# 1. Build and push images to your registry (e.g. ACR, GCR, ECR, Docker Hub)
export REGISTRY="myregistry.azurecr.io/workerd-operator"
docker build -f deploy/docker/Dockerfile.rpc      -t "$REGISTRY/rpc:v0.1.0" .
docker build -f deploy/docker/Dockerfile.operator -t "$REGISTRY/operator:v0.1.0" .
docker build -f deploy/docker/Dockerfile.api      -t "$REGISTRY/api:v0.1.0" .
docker push "$REGISTRY/rpc:v0.1.0"
docker push "$REGISTRY/operator:v0.1.0"
docker push "$REGISTRY/api:v0.1.0"

# 2. Install via Helm (with East Coast Primary Ingress + Company Branding + Storage Backends)
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-east-ingress.yaml \
  --set rpc.image.repository="$REGISTRY/rpc" --set rpc.image.tag=v0.1.0 \
  --set operator.image.repository="$REGISTRY/operator" --set operator.image.tag=v0.1.0 \
  --set api.image.repository="$REGISTRY/api" --set api.image.tag=v0.1.0 \
  --set branding.companyName="My Company Cloud" \
  --set auth.apiToken="change-me-token" \
  --wait
```

> **Storage Backends:** Choose `storage.kv.backend=ets|redis` (set `storage.kv.redisURL` for Redis), attach a real S3/MinIO/GCS/PVC backing bucket for R2 (`storage.r2.buckets` or via **Web UI -> Native Resources -> R2**), and enable `storage.persistence.enabled=true` for persistent D1 SQLite & filesystem storage. See [Bindings Guide](./BINDINGS.md).
>
> **Brand-New Dual-Region Azure AKS:** Run `make azure-east-west-up` to provision two brand-new ephemeral AKS clusters (`eastus2` + `westus2`) with live transcontinental federation, and `make azure-east-west-down` to delete everything cleanly. See [Anycast Guide](./ANYCAST.md).

Port-forward (or use the LoadBalancer IP from `kubectl -n workerd-system get svc workerd-operator-api`):

```bash
kubectl -n workerd-system port-forward svc/workerd-operator-api 8787:8787
```

---

## Deploy Your First Worker with `wrangler`

### Method A: Static API Token (CI / Quick Dev)

```bash
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
export CLOUDFLARE_API_TOKEN="dev-token"
export CLOUDFLARE_ACCOUNT_ID="default"
export WRANGLER_SEND_METRICS=false
export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1

npx wrangler whoami
cd examples/hello-custom-binding
npx wrangler deploy
```

### Method B: Interactive Browser Login (`wrangler login` OAuth 2.0 + PKCE)

```bash
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
export WRANGLER_AUTH_URL="http://localhost:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://localhost:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://localhost:8787/oauth2/revoke"
export WRANGLER_SEND_METRICS=false

npx wrangler login     # Opens branded Kumo login & consent screen -> saves token locally
npx wrangler whoami    # Authenticated with your user identity!
npx wrangler deploy
```

### Invoke, Secrets, Tail, & Cleanup

```bash
# Call your deployed Worker through the Edge Gateway
curl http://localhost:8787/w/hello-custom-binding/

# Add a secret (preserved automatically across subsequent deploys!)
echo "my-secret-value" | npx wrangler secret put API_SECRET
npx wrangler secret list

# Stream real-time console.log & exceptions from workerd pods
npx wrangler tail

# Inspect versions & deployments
npx wrangler deployments list
npx wrangler versions list

# Delete the Worker (automatically cleans up K8s Deployment, Service, Secret & RPC route)
npx wrangler delete --force
```

---

## Phase 6 Features: Custom Domains, Isolate Scaling, 26 Bindings & gRPC-Web API

### Toggle Any of the 26 Official Cloudflare Bindings in Helm

```bash
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  --set bindings.vectorize.enabled=true \
  --set bindings.workflows.enabled=true \
  --set bindings.browser_run.enabled=false
```

### Custom Domains, Custom Routes & Isolate Concurrency Scaling

Declare custom hostnames, wildcard routes, and concurrency-driven isolate scaling directly on a `Worker` CR (or via the Web UI / gRPC-Web API):

```yaml
apiVersion: workerd.io/v1alpha1
kind: Worker
metadata:
  name: api-gateway
spec:
  scriptName: api-gateway
  customDomains:
    - hostname: api.acme.example.com
      zoneName: acme.example.com
      tlsSecretRef: acme-api-tls
  routes:
    - pattern: "*.acme.example.com/v1/*"
      zoneName: acme.example.com
      priority: 10
  scaling:
    minIsolates: 1
    maxIsolates: 10
    maxRequestsPerIsolate: 50
    scaleUpThresholdPct: 75
    scaleDownCooldownSeconds: 60
```

### Calling the Zero-Envoy gRPC-Web Management API

All management operations are exposed directly at `/grpc/workerd.v1.<Service>/<Method>` (supporting `application/grpc-web+proto`, `application/grpc-web+json`, and Connect-Web `application/json`):

```bash
# Inspect all 26 official bindings and their live Helm enabled/disabled flags
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.BindingService/ListBindingCatalog \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{}' | jq '.bindings[] | {key, enabled, helmFlag}'

# Configure Isolate Concurrency Scaling for a Worker
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.WorkerService/UpdateWorkerScaling \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{"name":"showcase","scaling":{"minIsolates":1,"maxIsolates":8,"maxRequestsPerIsolate":25,"scaleUpThresholdPct":75,"scaleDownCooldownSeconds":30}}'

# Attach a Custom Domain
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.TriggerService/AddCustomDomain \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{"workerName":"showcase","hostname":"app.example.com","zoneName":"example.com"}'
```

---

## Next Steps

- [Complete 26-Binding Matrix](./BINDINGS_MATRIX.md)
- [gRPC-Web Management API Spec](./GRPC_WEB.md) & [management.proto](../proto/workerd/v1/management.proto)
- [Anycast & East/West Global Routing Guide](./ANYCAST.md)
- [White-Label Company Branding Guide](./BRANDING.md)
- [Bindings Guide (All Native Cloudflare + Custom Bindings)](./BINDINGS.md)
- [Authentication Guide (`wrangler login`, Users, Okta/OIDC, SAML 2.0)](./AUTH.md)
- [Multi-POP Federation & Inter-Region Lag](./MULTI_POP.md)
- [System Architecture](./ARCHITECTURE.md) & [Wire Protocols](./PROTOCOL.md)
