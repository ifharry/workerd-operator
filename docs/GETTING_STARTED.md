# Getting Started with `workerd-operator`

Run Cloudflare Workers (`cloudflare/workerd`) locally with Docker Compose or on any Kubernetes cluster in under 5 minutes — using the standard `wrangler` CLI and a built-in Web UI.

---

## Option 1: Fastest Local Tryout (Docker Compose)

Start Erlang RPC, Redis, a real `cloudflare/workerd` container, and the Wrangler API + Web UI locally:

```bash
git clone https://github.com/ifharry/workerd-operator.git
cd workerd-operator

docker compose -f deploy/docker-compose.yml up -d --build
```

Verify everything is running:

```bash
# Open the Web UI in your browser:
open http://localhost:8787/

# Hit the demo Cloudflare Worker (runs real JS in workerd -> Erlang RPC custom bindings):
curl http://localhost:8080/hello
```

When finished:

```bash
docker compose -f deploy/docker-compose.yml down -v
```

---

## Option 2: Deploy to Kubernetes with Helm

Install CRDs, Erlang/OTP RPC cluster, Go Operator, and Wrangler API + Web UI into `workerd-system`:

```bash
# 1. Build and push images to your registry (e.g. ACR, GCR, ECR, Docker Hub)
export REGISTRY="myregistry.azurecr.io/workerd-operator"
docker build -f deploy/docker/Dockerfile.rpc      -t "$REGISTRY/rpc:v0.1.0" .
docker build -f deploy/docker/Dockerfile.operator -t "$REGISTRY/operator:v0.1.0" .
docker build -f deploy/docker/Dockerfile.api      -t "$REGISTRY/api:v0.1.0" .
docker push "$REGISTRY/rpc:v0.1.0"
docker push "$REGISTRY/operator:v0.1.0"
docker push "$REGISTRY/api:v0.1.0"

# 2. Install via Helm (2 Erlang RPC replicas for HA clustering + pluggable storage backends)
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  --set rpc.replicas=2 \
  --set rpc.image.repository="$REGISTRY/rpc" --set rpc.image.tag=v0.1.0 \
  --set operator.image.repository="$REGISTRY/operator" --set operator.image.tag=v0.1.0 \
  --set api.image.repository="$REGISTRY/api" --set api.image.tag=v0.1.0 \
  --set storage.kv.backend=ets \
  --set storage.r2.backend=s3 \
  --set storage.r2.requireBackingBucket=true \
  --set storage.persistence.enabled=true \
  --set auth.apiToken="change-me-token" \
  --wait
```

> **Storage Backends:** Choose `storage.kv.backend=ets|redis` (set `storage.kv.redisURL` for Redis), attach a real S3/MinIO/GCS/PVC backing bucket for R2 (`storage.r2.buckets` or via **Web UI -> Native Resources -> R2**), and enable `storage.persistence.enabled=true` for persistent D1 SQLite & filesystem storage. See [Bindings Guide](./BINDINGS.md).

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

npx wrangler login     # Opens browser login & consent -> saves token locally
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

## Next Steps

- [Bindings Guide (All Native Cloudflare + Custom Bindings)](./BINDINGS.md)
- [Authentication Guide (`wrangler login`, Users, Okta/OIDC, SAML 2.0)](./AUTH.md)
- [Multi-POP Federation & Automated Leader Election](./MULTI_POP.md)
- [System Architecture](./ARCHITECTURE.md) & [Wire Protocols](./PROTOCOL.md)
