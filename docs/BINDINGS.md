# Bindings Guide (`workerd-operator`)

`workerd-operator` supports **all standard Cloudflare Workers bindings** plus **extensible Custom Bindings** backed by Kubernetes `CustomBinding` CRDs and Erlang/OTP RPC.

---

## 1. Environment Variables, JSON, Secrets & Binary Data

```toml
# wrangler.toml
name = "my-worker"
main = "src/index.js"
compatibility_date = "2026-10-01"

[vars]
APP_ENV = "production"
CONFIG = { retries = 3, features = ["edge", "rpc"] }
```

```bash
# Secrets are stored in a Kubernetes Secret (never in ConfigMaps) and preserved across deploys
echo "sk_live_123" | npx wrangler secret put STRIPE_KEY
```

```js
export default {
  async fetch(request, env) {
    return Response.json({
      env: env.APP_ENV,           // plain_text
      retries: env.CONFIG.retries, // json
      hasKey: Boolean(env.STRIPE_KEY), // secret_text
    });
  },
};
```

---

## 2. Workers KV (`kv_namespace`)

Choose your storage backend via `KV_BACKEND` (or `WorkerdCluster.spec.storage.kv`):
- **`ets`** (default): In-memory Erlang ETS replicated across pods in the POP.
- **`redis`**: Persisted to Redis (`KV_REDIS_URL=redis://redis.default.svc:6379/0`) via our pure-Erlang RESP2 client.

Both backends support TTL, cursor pagination, and **eventually-consistent multi-POP HLC + LWW CRDT replication**.

```toml
[[kv_namespaces]]
binding = "MY_KV"
id = "app-cache"
```

```js
await env.MY_KV.put("session:42", JSON.stringify({ user: "alice" }), { expirationTtl: 300 });
const raw = await env.MY_KV.get("session:42");
const keys = await env.MY_KV.list({ prefix: "session:" });
await env.MY_KV.delete("session:42");
```

---

## 3. R2 Object Storage (`r2_bucket`)

R2 bindings require attaching a real backing bucket under the hood (`R2_REQUIRE_BACKING_BUCKET=true` in Kubernetes, or explicit `memory` for quick local dev):

- **`s3`** (Recommended): Real AWS SigV4 client compatible with AWS S3, MinIO, GCS S3-interop, or Cloudflare R2.
- **`filesystem`**: Persistent directory on a Kubernetes PVC (`/data/r2`).
- **`memory`**: In-memory store for local dev/tests only.

Attach a backing bucket declaratively in `WorkerdCluster` (or in **Web UI -> Native Resources -> R2 -> Attach Backing Bucket**):

```yaml
spec:
  storage:
    r2:
      backend: s3
      requireBackingBucket: true
      buckets:
        - name: user-uploads
          provider: s3
          endpoint: "https://s3.us-east-1.amazonaws.com"
          region: "us-east-1"
          backingBucket: "my-corp-uploads-bucket"
          prefix: "workerd/"
          credentialsSecretRef:
            name: r2-s3-creds   # keys: accessKeyId, secretAccessKey
```

Then bind and use it normally in `wrangler.toml`:

```toml
[[r2_buckets]]
binding = "UPLOADS"
bucket_name = "user-uploads"
```

```js
await env.UPLOADS.put("avatars/alice.txt", "hello r2", {
  httpMetadata: { contentType: "text/plain" },
  customMetadata: { owner: "alice" },
});
const obj = await env.UPLOADS.get("avatars/alice.txt");
const text = await obj.text();
const listed = await env.UPLOADS.list({ prefix: "avatars/" });
await env.UPLOADS.delete("avatars/alice.txt");
```

---

## 4. D1 SQL Database (`d1`)

Backed by Erlang/OTP SQL engine (`workerd_rpc_d1`) supporting parameterized queries, `first()`, `all()`, `run()`, `raw()`, `batch()`, and `exec()`.

```toml
[[d1_databases]]
binding = "DB"
database_name = "app-db"
database_id = "app-db-01"
```

```js
await env.DB.exec("CREATE TABLE IF NOT EXISTS users (id INTEGER PRIMARY KEY, name TEXT)");
await env.DB.prepare("INSERT INTO users (id, name) VALUES (?, ?)").bind(1, "Alice").run();
const { results } = await env.DB.prepare("SELECT * FROM users WHERE id = ?").bind(1).all();
```

---

## 5. Durable Objects (`durable_object_namespace`)

Supports native `workerd` Durable Objects AND Erlang-coordinated cluster-wide DO storage, locks, and alarms.

```toml
[[durable_objects.bindings]]
name = "COUNTER"
class_name = "Counter"
```

```js
export class Counter {
  constructor(state) { this.state = state; }
  async fetch(request) {
    const n = ((await this.state.storage.get("count")) || 0) + 1;
    await this.state.storage.put("count", n);
    return Response.json({ count: n });
  }
}

export default {
  async fetch(request, env) {
    const id = env.COUNTER.idFromName("global");
    return env.COUNTER.get(id).fetch(request);
  },
};
```

---

## 6. Queues (`queue` Producers & Consumers)

```toml
[[queues.producers]]
binding = "JOBS"
queue = "email-jobs"

[[queues.consumers]]
queue = "email-jobs"
max_batch_size = 10
```

```js
export default {
  async fetch(request, env) {
    await env.JOBS.send({ to: "alice@example.com", subject: "Welcome!" });
    return new Response("queued");
  },
  async queue(batch, env) {
    for (const msg of batch.messages) {
      console.log("Processing job:", msg.body);
      msg.ack();
    }
  },
};
```

---

## 7. Service Bindings (`service` with `entrypoint` & `props`)

Calls another deployed Worker directly over its Kubernetes ClusterIP Service (`worker-<service>.<ns>.svc.cluster.local:8080`).

```toml
[[services]]
binding = "AUTH_SVC"
service = "auth-worker"
entrypoint = "AuthAPI"
props = { scope = "internal" }
```

```js
const resp = await env.AUTH_SVC.fetch("http://internal/verify");
```

---

## 8. Analytics Engine, Rate Limiting, Hyperdrive, Assets & Cron Triggers

```toml
# Analytics Engine
[[analytics_engine_datasets]]
binding = "METRICS"
dataset = "api_requests"

# Rate Limiting
[[ratelimits]]
name = "RATE_LIMITER"
namespace_id = "1001"
simple = { limit = 100, period = 60 }

# Cron Triggers (dispatched by the elected Erlang POP leader!)
[triggers]
crons = ["*/5 * * * *"]
```

```js
export default {
  async fetch(request, env) {
    const { success } = await env.RATE_LIMITER.limit({ key: request.headers.get("cf-connecting-ip") || "anon" });
    if (!success) return new Response("Rate limit exceeded", { status: 429 });

    env.METRICS.writeDataPoint({ blobs: [request.method], doubles: [1], indexes: ["req"] });
    return new Response("ok");
  },
  async scheduled(controller, env, ctx) {
    console.log("Cron tick:", controller.cron, controller.scheduledTime);
  },
};
```

---

## 9. Custom Bindings (`CustomBinding` CRD + `[[unsafe.bindings]]`)

Create ANY custom binding type backed by Erlang/OTP built-in providers (`echo`, `kv`, `pubsub`, `redis`) or your own HTTP microservice (`http_service`) in any language:

### Step 1: Register the `CustomBinding` in Kubernetes (or Web UI -> Custom Bindings)

```yaml
apiVersion: workerd.io/v1alpha1
kind: CustomBinding
metadata:
  name: billing-rpc
  namespace: workerd-system
spec:
  bindingType: billing_rpc
  description: "Internal billing microservice binding"
  provider:
    kind: http_service
    endpoint: "http://billing-svc.default.svc.cluster.local:8080/invoke"
    timeoutMs: 5000
    secretRef:
      name: billing-api-key
      key: token
  methods: ["charge", "refund", "getBalance"]
```

### Step 2: Reference it in `wrangler.toml`

```toml
[[unsafe.bindings]]
name = "BILLING"
type = "billing_rpc"
currency = "USD"
```

### Step 3: Call ANY method directly from your Worker

```js
export default {
  async fetch(request, env) {
    const balance = await env.BILLING.getBalance("cust_123");
    return Response.json({ balance });
  },
};
```

No `wrangler` patches or `workerd` recompilation required — `workerd` injects a capability-isolated internal `wrapped` Proxy binding (`workerd-operator:rpc-binding`) that forwards method invocations securely through Erlang RPC!

---

## 10. All 26 Official Cloudflare Bindings & Helm Feature Toggles (Phase 6)

`workerd-operator` supports **all 26 official Cloudflare Workers bindings** (verified against `developers.cloudflare.com/workers/runtime-apis/bindings/index.md` — see the complete API & implementation inventory in [BINDINGS_MATRIX.md](./BINDINGS_MATRIX.md)):

- **Core & Security:** `vars` (`[vars]`), `secrets`, `secrets_store` (`[[secrets_store_secrets]]`), `mtls` (`[[mtls_certificates]]`)
- **Storage & Data:** `kv` (`[[kv_namespaces]]`), `r2` (`[[r2_buckets]]`), `d1` (`[[d1_databases]]`), `vectorize` (`[[vectorize]]`)
- **Compute, State & Routing:** `durable_objects`, `services`, `assets`, `dispatcher` (`[[dispatch_namespaces]]`), `worker_loader` (`[[worker_loaders]]`), `workflows` (`[[workflows]]`)
- **Messaging & Networking:** `queues`, `hyperdrive`, `rate_limiting`
- **Observability:** `analytics_engine`, `analytics_sql` (`[analytics]`), `version_metadata` (`[version_metadata]`)
- **AI & Browser:** `ai` (`[ai]`), `ai_search` (`[[ai_search]]`), `browser_run` (`[browser]`)
- **Media:** `images` (`[images]`), `media` (`[media]`), `stream` (`[stream]`)

### Enabling / Disabling Bindings & Configuring Downstream Services via Helm

Every binding can be toggled independently per POP/cluster in `deploy/helm/workerd-operator/values.yaml` (rendered into a ConfigMap mounted into `workerd-rpc`, `workerd-operator`, and `workerd-api` as `BINDINGS_CONFIG_JSON` and `BINDING_<KEY_UPPER>_ENABLED`, plus `secretKeyRef` credentials on `workerd-rpc`).

Downstream-backed bindings (`ai`, `ai_search`, `analytics_sql`, `browser_run`, `images`, `media`, `mtls`, `secrets_store`, `stream`, `vectorize`) connect to real user-supplied services and default to `enabled: false`. If enabled without downstream credentials/endpoints, runtime calls return HTTP `412` (`downstream_not_configured`):

```bash
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  --set bindings.ai.enabled=true \
  --set bindings.ai.baseUrl="https://api.openai.com/v1" \
  --set bindings.ai.apiKeySecretRef.name="openai-creds" \
  --set bindings.analytics_sql.enabled=true \
  --set bindings.analytics_sql.clickhouseUrl="http://clickhouse.obs.svc:8123" \
  --set bindings.analytics_sql.passwordSecretRef.name="clickhouse-creds" \
  --set bindings.browser_run.enabled=true \
  --set bindings.browser_run.endpoint="http://browserless.tools.svc:3000" \
  --set bindings.vectorize.enabled=true \
  --set bindings.vectorize.provider="qdrant" \
  --set bindings.vectorize.endpoint="http://qdrant.ai.svc:6333"
```

When a binding is disabled (`bindings.<key>.enabled=false`), `workerd-operator` rejects Workers attempting to bind it with a `BindingDisabled` status condition, `workerd-rpc` returns HTTP `403` (`binding_disabled`), and the Web UI's Binding Catalog clearly displays its disabled Helm flag or `"Downstream Required"` badge.
