# Deploy Your First Worker

This guide walks through authenticating with tokenless `wrangler login`, deploying a Worker with native and custom bindings, streaming live logs with `wrangler tail`, deploying from the Web UI, and invoking your Worker through Anycast or a custom domain.

## 1. Authenticate with Tokenless `wrangler login`

`workerd-operator` implements a full OAuth 2.0 + PKCE (S256) server at `/oauth2/*` wired to your local users, Okta/OIDC, or SAML 2.0 identity provider—so developers never need to copy static API tokens.

Point Wrangler v4 at your `workerd-api` endpoint (plain `http://` works locally; use `https://` in production):

```bash
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
export WRANGLER_AUTH_URL="http://localhost:8787/oauth2/auth"
export WRANGLER_TOKEN_URL="http://localhost:8787/oauth2/token"
export WRANGLER_REVOKE_URL="http://localhost:8787/oauth2/revoke"
export WRANGLER_SEND_METRICS=false
export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1
```

Run `wrangler login`:

```bash
npx wrangler login
```

Wrangler opens your browser to the branded login and OAuth consent screen. Sign in (default dev credentials: `admin` / `admin`) and click **Approve**. Verify your session:

```bash
npx wrangler whoami
```

::: tip Headless CI / Automation
Skip `wrangler login` in CI by setting a static Bearer token or Personal Access Token:
```bash
export CLOUDFLARE_API_BASE_URL="http://localhost:8787/client/v4"
export CLOUDFLARE_API_TOKEN="dev-token"   # or a scoped wkd_pat_... token
export CLOUDFLARE_ACCOUNT_ID="default"
```
:::

---

## 2. Deploy with `wrangler deploy`

The repository includes a ready-to-deploy sample Worker at `examples/hello-custom-binding/` configured with `[vars]` and two Erlang-backed custom bindings (`custom_echo` and `custom_kv`):

```toml
# examples/hello-custom-binding/wrangler.toml
name = "hello-custom-binding"
main = "src/index.js"
compatibility_date = "2026-10-01"

[vars]
GREETING = "Hello from workerd-operator on Kubernetes!"

[[unsafe.bindings]]
name = "ECHO"
type = "custom_echo"
label = "k8s-demo"

[[unsafe.bindings]]
name = "STATE"
type = "custom_kv"
prefix = "hello-demo:"

[unsafe.metadata]
x_workerd_operator = { replicas = 1 }
```

Deploy it:

```bash
cd examples/hello-custom-binding
npx wrangler deploy
```

What happens under the hood:
1. `workerd-api` parses the multipart bundle, writes the module bundle `ConfigMap`, and creates or updates the `Worker` CR (`hello-custom-binding`).
2. `workerd-operator` renders a native `config.capnp` into a Kubernetes `Secret` (`workerd-cfg-hello-custom-binding`), reconciles the distroless `cloudflare/workerd` `Deployment` and `Service`, and registers the route in Erlang RPC.
3. In Multi-POP clusters, the immutable `WorkerVersion` replicates automatically to all peer POPs so their local operators spawn matching pods.

Add an encrypted secret (stored in Kubernetes `Secret` `worker-secrets-hello-custom-binding` and preserved across future deploys):

```bash
echo "super-secret-value" | npx wrangler secret put API_SECRET
npx wrangler secret list
```

---

## 3. Stream Live Logs with `wrangler tail`

Start a real-time log stream from your running `workerd` pods:

```bash
npx wrangler tail
```

In another terminal, send requests to your Worker:

```bash
curl -s http://localhost:8787/w/hello-custom-binding/ | jq
```

Console logs, HTTP request metadata, and uncaught exceptions stream immediately from `workerd` (`operator-tail`) through Erlang RPC (`pg` fan-out) and over the `trace-v1` WebSocket to `wrangler tail`.

---

## 4. Deploy from the Web UI

You can also create and edit Workers directly in the browser without installing Wrangler:

1. Open **`http://localhost:8787/`** and navigate to **Compute → Workers**.
2. Click **Create Worker** to open the slide-over deployment drawer.
3. Enter a Worker name (for example `hello-ui`), choose a starter template or paste ES module JavaScript, configure compatibility date and isolate scaling bounds, and click **Deploy**.
4. Open the Worker's **Code & Playground** tab to edit modules live and send test HTTP requests with region and host overrides.

---

## 5. Invoke via Path, Subdomain, Anycast, or Custom Domain

`workerd-operator` supports four routing modes in strict precedence order:

```bash
# 1. Path-based routing (works everywhere, including localhost and bare LoadBalancer IPs)
curl http://localhost:8787/w/hello-custom-binding/

# 2. Subdomain routing (via PUBLIC_DOMAIN or ANYCAST_DOMAIN)
curl -H "Host: hello-custom-binding.edge.workerd.local" http://localhost:8787/

# 3. Geo-targeted Anycast invocation (East vs West Coast)
curl -i -H "Host: showcase.edge.workerd.local" -H "X-Client-Region: us-west-2" http://localhost:8787/bindings/all

# 4. Custom Domain (attached via Worker CR, Web UI Triggers tab, or TriggerService gRPC-Web)
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.TriggerService/AddCustomDomain \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{"workerName":"hello-custom-binding","hostname":"api.example.com","zoneName":"example.com"}'

curl -i -H "Host: api.example.com" http://localhost:8787/
```

Every response routed through the Edge Gateway and Anycast Router includes observability headers such as `X-Workerd-Route-Match`, `X-Served-By-POP`, `X-POP-Region`, `X-Anycast-Failover`, and `X-Edge-RTT-Ms`.

---

## 6. Clean Up

Remove a deployed Worker and all reconciled Kubernetes resources (Deployment, Service, ConfigMap, Secret, Ingress, and Erlang route):

```bash
npx wrangler delete --force
```
