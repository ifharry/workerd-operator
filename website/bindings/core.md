# Core Native Bindings

Copy-paste `wrangler.toml`, JavaScript, and Helm examples for the core native Cloudflare Workers bindings that run out of the box (`enabled: true` by default).

---

## 1. Environment Variables (`vars`) & Secrets (`secrets`)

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
# Stored in Kubernetes Secret `worker-secrets-my-worker` and preserved across deploys
echo "sk_live_example" | npx wrangler secret put STRIPE_KEY
```

```js
export default {
  async fetch(request, env) {
    return Response.json({
      env: env.APP_ENV,
      retries: env.CONFIG.retries,
      hasStripeKey: Boolean(env.STRIPE_KEY),
    });
  },
};
```

---

## 2. Workers KV (`kv`)

Backed by Erlang ETS (default) or Redis (`storage.kv.backend=redis`), with TTL expiry, cursor pagination, and Multi-POP HLC + LWW CRDT replication.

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

```yaml
# Helm override for Redis-backed KV
storage:
  kv:
    backend: "redis"
    redisURL: "redis://redis.workerd-system.svc.cluster.local:6379/0"
```

---

## 3. Durable Objects (`durable_objects`)

Supports both native in-isolate `workerd` Durable Objects and Erlang-coordinated cluster-wide Durable Objects (`config.backend: "rpc"` or cross-worker bindings) with distributed single-owner locks, atomic transactions, and leader-only alarms.

```toml
[[durable_objects.bindings]]
name = "COUNTER"
class_name = "Counter"
```

```js
export class Counter {
  constructor(state) {
    this.state = state;
  }
  async fetch(request) {
    const count = ((await this.state.storage.get("count")) || 0) + 1;
    await this.state.storage.put("count", count);
    return Response.json({ count });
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

## 4. R2 Object Storage (`r2`)

Backed by real S3-compatible buckets (AWS S3, MinIO, GCS S3-interop, Cloudflare R2 via pure-Erlang AWS SigV4), Kubernetes PVC `filesystem`, or local `memory`.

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

```yaml
# Helm backing bucket configuration
storage:
  r2:
    backend: "s3"
    requireBackingBucket: true
    buckets:
      - name: "user-uploads"
        provider: "s3"
        endpoint: "https://s3.us-east-1.amazonaws.com"
        region: "us-east-1"
        backingBucket: "corp-uploads-bucket"
        prefix: "workerd/"
```

---

## 5. D1 SQL Database (`d1`)

Backed by SQLite `.sqlite` files on a PVC (`storage.d1.backend=sqlite`) or pure-Erlang ETS SQL (`memory`), supporting `prepare().bind().first()/all()/run()/raw()`, `batch()`, and `exec()`.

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

## 6. Queues (`queues`)

Producers send messages directly over native `workerd` queue bindings (honoring `X-Msg-Delay-Secs` and returning `SendMetadata`). Consumer batches are dispatched by the elected POP leader via `POST /__workerd_queue` with automatic retries and DLQ routing.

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
      console.log("Processing:", msg.body);
      msg.ack();
    }
  },
};
```

---

## 7. Service Bindings (`services`)

Routes directly over Kubernetes ClusterIP DNS (`worker-<service>.<ns>.svc.cluster.local:8080`) with `entrypoint` (`X-Workerd-Entrypoint`) and `props` (`X-Workerd-Props`) header injection.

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

## 8. Static Assets (`assets`)

Mounts uploaded static assets into `/etc/workerd/assets/` via a read-only `workerd` `DiskDirectory` (or falls back to Erlang RPC asset serving) with `Content-Type` preservation and `/` → `index.html` resolution.

```toml
[assets]
directory = "./public"
binding = "ASSETS"
```

```js
export default {
  async fetch(request, env) {
    return env.ASSETS.fetch(request);
  },
};
```

---

## 9. Analytics Engine, Rate Limiting, Hyperdrive & Cron Triggers

```toml
# Analytics Engine (native ETS + optional ClickHouse/OTLP sink in Helm)
[[analytics_engine_datasets]]
binding = "METRICS"
dataset = "api_requests"

# Rate Limiting (sliding-window counter in Erlang RPC)
[[ratelimits]]
name = "RATE_LIMITER"
namespace_id = "1001"
simple = { limit = 100, period = 60 }

# Hyperdrive (database connection config)
[[hyperdrive]]
binding = "HYPERDRIVE"
id = "prod-postgres"

# Cron Triggers (dispatched by elected POP leader to scheduled())
[triggers]
crons = ["*/5 * * * *"]
```

```js
export default {
  async fetch(request, env) {
    const ip = request.headers.get("cf-connecting-ip") || "anon";
    const { success } = await env.RATE_LIMITER.limit({ key: ip });
    if (!success) return new Response("Too Many Requests", { status: 429 });

    env.METRICS.writeDataPoint({
      blobs: [request.method, new URL(request.url).pathname],
      doubles: [1],
      indexes: [ip],
    });

    return Response.json({
      ok: true,
      dbHost: env.HYPERDRIVE?.host,
    });
  },
  async scheduled(controller, env, ctx) {
    console.log("Cron fired:", controller.cron, controller.scheduledTime);
  },
};
```

```yaml
# Optional Analytics Engine external sink in Helm
bindings:
  analytics_engine:
    enabled: true
    clickhouseUrl: "http://clickhouse.obs.svc:8123"
    otlpEndpoint: "http://otel-collector.obs.svc:4318"
```
