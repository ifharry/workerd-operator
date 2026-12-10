# Routing & Isolate Concurrency Scaling

`workerd-operator` supports Cloudflare-compatible **Custom Domains** (with automatic Kubernetes TLS `Ingress` reconciliation), priority-ordered **Wildcard Custom Routes**, and live **Per-Worker Isolate Concurrency Autoscaling**.

---

## 1. 4-Tier Request Routing Precedence

Both `workerd-api`'s Edge Gateway (`api/internal/gateway/routing.go`) and `anycast-router` resolve incoming HTTP requests in strict deterministic order:

| Priority | Match Type | Example | Response Header (`X-Workerd-Route-Match`) |
| --- | --- | --- | --- |
| **1** | **Exact Custom Domain** | `Host: api.acme.example.com` | `custom-domain:api.acme.example.com` |
| **2** | **Wildcard Custom Route** | `*.acme.example.com/v1/*` | `route:*.acme.example.com/v1/*` |
| **3** | **Worker Subdomain** | `Host: my-worker.edge.workerd.local` | `subdomain:my-worker` |
| **4** | **Gateway Path Prefix** | `GET /w/my-worker/hello` | `path:my-worker` |

When multiple Custom Routes match a request, ties are broken by:
1. **Ascending `priority`** (lower integer wins; default `100`).
2. **Descending specificity** (exact hostname beats wildcard hostname; longer literal path prefix beats shorter prefix).

Custom Domains and Custom Routes are synced to Erlang RPC (`domain.upsert`, `route.pattern_upsert`) and automatically replicated across federated POPs using HLC LWW CRDTs.

---

## 2. Custom Domains (with Automatic TLS Ingress)

Bind exact hostnames directly on a `Worker` CR, in `wrangler.toml`, in the Web UI (**Triggers** tab), or via `TriggerService/AddCustomDomain`:

```yaml
apiVersion: workerd.io/v1alpha1
kind: Worker
metadata:
  name: api-gateway
  namespace: default
spec:
  scriptName: api-gateway
  customDomains:
    - hostname: api.acme.example.com
      zoneName: acme.example.com
      tlsSecretRef: acme-api-tls       # Optional Kubernetes kubernetes.io/tls Secret
      overrideExistingDNS: false       # Set true to steal hostname from another Worker
```

When `customDomains[]` or `routes[]` are declared, `workerd-operator` automatically reconciles a `networking.k8s.io/v1` `Ingress` named `worker-domains-<name>` pointing to `worker-<name>:8080`, attaching `spec.tls[]` for every domain that specifies `tlsSecretRef`. Removing all domains and routes deletes the `Ingress` automatically.

Duplicate hostnames owned by another Worker are rejected with `ALREADY_EXISTS` (`409`) unless `overrideExistingDNS: true` is passed.

---

## 3. Wildcard Custom Routes

Attach Cloudflare-style wildcard route patterns (`api.example.com/v1/*`, `*.example.com/app/*`, `*/health`):

```yaml
spec:
  routes:
    - pattern: "api.acme.example.com/v1/admin/*"
      zoneName: acme.example.com
      priority: 10
    - pattern: "*.acme.example.com/v1/*"
      zoneName: acme.example.com
      priority: 50
```

Or add a route dynamically via gRPC-Web:

```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.TriggerService/AddCustomRoute \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{
    "workerName": "api-gateway",
    "pattern": "*.acme.example.com/v1/*",
    "zoneName": "acme.example.com",
    "priority": 10
  }'
```

---

## 4. Per-Worker Isolate Concurrency Autoscaling

Instead of relying solely on static replica counts or slow CPU-based HPAs, every Worker supports concurrency-driven isolate autoscaling configured via `Worker.spec.scaling`, the Web UI (**Settings → Scaling & Isolates**), or `WorkerService/UpdateWorkerScaling`.

### Configuration Schema

```yaml
spec:
  scaling:
    minIsolates: 1                  # 0 enables scale-to-zero
    maxIsolates: 10                 # Upper bound (>= minIsolates)
    maxRequestsPerIsolate: 50       # Max concurrent in-flight requests per isolate
    scaleUpThresholdPct: 75         # Scale up when utilization >= 75% (10..100)
    scaleDownCooldownSeconds: 60    # Minimum seconds before scaling down (>= 5)
    targetConcurrency: 0            # Optional explicit target req/isolate (0 = derived)
```

| Field | Default | Bounds | Description |
| --- | --- | --- | --- |
| `minIsolates` | `1` | `>= 0` | Minimum active isolates (`0` enables scale-to-zero with instant wake-up) |
| `maxIsolates` | `10` | `>= 1` | Maximum isolates / `workerd` replicas |
| `maxRequestsPerIsolate` | `100` | `>= 1` | Hard per-isolate concurrent request cap enforced by the gateway |
| `scaleUpThresholdPct` | `75` | `10..100` | Utilization percentage that triggers immediate scale-up |
| `scaleDownCooldownSeconds` | `60` | `>= 5` | Cooldown window protecting against scale flapping |
| `targetConcurrency` | `0` | `>= 0` | Target in-flight requests per isolate (`0` computes `floor(maxRequestsPerIsolate * scaleUpThresholdPct / 100)`) |

### How the Concurrency Algorithm Works

1. **Gateway Instrumentation (`api/internal/gateway/concurrency.go`):**
   - Tracks atomic `inFlightRequests`, `totalRequests`, `errorCount`, a 1024-sample rolling latency ring (`p50`, `p95`, `p99`), and 60-minute time-series buckets per Worker.
   - Routes requests to the least-loaded isolate slot, stamping `X-Workerd-Isolate-Slot` and `X-Workerd-Active-Isolates`.
   - Applies backpressure queueing when saturated (returning `429 Too Many Requests` if the request context expires before a slot opens).
   - Reports telemetry asynchronously to Erlang RPC (`workerd_rpc_autoscaler`).

2. **Scaling Formula:**
   - `target = targetConcurrency > 0 ? targetConcurrency : max(1, floor(maxRequestsPerIsolate * scaleUpThresholdPct / 100))`
   - `capacity = max(1, activeIsolates) * maxRequestsPerIsolate`
   - `utilizationPct = (inFlightRequests * 100.0) / capacity`
   - **Immediate Scale-Up:** If `(activeIsolates == 0 && inFlightRequests > 0)` OR `utilizationPct >= scaleUpThresholdPct`, desired isolates immediately increases to `clamp(ceil(inFlightRequests / target), max(1, minIsolates), maxIsolates)` (at least `activeIsolates + 1` up to `maxIsolates` when saturated).
   - **Cooldown-Gated Scale-Down:** When `desired < activeIsolates` and `now - lastScaleTime >= scaleDownCooldownSeconds`, isolates step down cleanly toward `minIsolates`.

3. **Kubernetes Reconciliation (`IsolateAutoscaler`):**
   - Runs on the leader-elected `workerd-operator` every `AUTOSCALER_POLL_INTERVAL_SEC` (default `5s`), patches `Deployment.spec.replicas` clamped to `[minIsolates, maxIsolates]`, and records up to 50 recent scale transitions in `Worker.status.scaleEvents`.

### Updating Scaling via gRPC-Web

```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.WorkerService/UpdateWorkerScaling \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{
    "name": "api-gateway",
    "scaling": {
      "minIsolates": 1,
      "maxIsolates": 12,
      "maxRequestsPerIsolate": 40,
      "scaleUpThresholdPct": 75,
      "scaleDownCooldownSeconds": 45
    }
  }'
```
