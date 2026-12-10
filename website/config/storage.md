# Storage Backends

All stateful Cloudflare bindings in `workerd-operator` support pluggable storage backends configured via Helm (`storage.*`), the `WorkerdCluster` CRD (`spec.storage.*`), or `workerd-rpc` environment variables.

## Backend Summary

| Binding | Supported Backends | Default (Helm) | Multi-POP / Persistence Notes |
| --- | --- | --- | --- |
| **KV** | `ets`, `redis` | `ets` | Both preserve full HLC + LWW CRDT + 24h delete tombstones across POPs |
| **R2** | `s3`, `filesystem`, `memory` | `s3` | Pure-Erlang AWS SigV4 client (AWS S3, MinIO, GCS S3-interop, Cloudflare R2) or PVC |
| **D1** | `sqlite`, `memory` | `sqlite` | Persists `.sqlite` files under `D1_DATA_DIR` on a PVC; falls back to ETS SQL if `sqlite3` is absent |
| **Durable Objects** | `ets`, `redis`, `filesystem` | `ets` | Cluster-wide locks, atomic transactions, storage, and leader-only alarms |
| **Queues** | `ets`, `redis` | `ets` | Leader-only consumer batch dispatch (`/__workerd_queue`) with retries & DLQ |

Inspect live active storage backends at any time via gRPC-Web or REST:

```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.ResourceService/GetStorageBackends \
  -H "Content-Type: application/json" -d '{}' | jq

# Or REST:
curl -s http://localhost:8787/api/v1/storage/backends | jq
```

---

## Workers KV (`ets` vs `redis`)

- **`ets`**: Zero-dependency in-memory Erlang ETS replicated across all `workerd-rpc` StatefulSet pods in the POP via distributed Erlang anti-entropy sync.
- **`redis`**: Persisted to Redis via `workerd-rpc`'s pure-Erlang RESP2 TCP client while preserving TTL, cursor pagination, and cross-POP Hybrid Logical Clock (HLC) CRDT convergence.

```yaml
# Helm values.yaml
storage:
  kv:
    backend: "redis"
    redisURL: "redis://redis.workerd-system.svc.cluster.local:6379/0"
```

Environment variables on `workerd-rpc`:
- `KV_BACKEND=ets|redis`
- `KV_REDIS_URL=redis://host:6379/0`

---

## R2 Object Storage

In production Kubernetes deployments, R2 bindings enforce attaching a real backing bucket (`R2_REQUIRE_BACKING_BUCKET=true`, matching `storage.r2.requireBackingBucket: true` in Helm). If a Worker calls an R2 bucket that has no default or per-bucket backing configured, `workerd-rpc` returns a clear precondition error instructing you to attach an S3/MinIO/filesystem backing bucket.

### Option A: S3-Compatible Backing Bucket (Recommended)

Works with **AWS S3**, **MinIO**, **Google Cloud Storage (S3 interop)**, or **Cloudflare R2** using `workerd-rpc`'s pure-Erlang AWS SigV4 client (`workerd_rpc_s3.erl`):

```yaml
# Helm values.yaml
storage:
  r2:
    backend: "s3"
    requireBackingBucket: true
    defaultS3:
      endpoint: "https://s3.us-east-1.amazonaws.com"
      region: "us-east-1"
      backingBucket: "my-corp-workerd-r2"
      prefix: "prod/"
      accessKeyId: "AKIA..."
      secretAccessKey: "..."
    # Optional per-bucket overrides:
    buckets:
      - name: "user-uploads"
        provider: "s3"
        endpoint: "http://minio.storage.svc.cluster.local:9000"
        region: "us-east-1"
        backingBucket: "uploads-minio"
        prefix: "workerd/"
```

In `WorkerdCluster`, you can reference Kubernetes Secrets via `credentialsSecretRef.name` (containing keys `accessKeyId` and `secretAccessKey`) instead of inline credentials.

### Option B: Kubernetes PVC Filesystem Backing

```yaml
storage:
  r2:
    backend: "filesystem"
    requireBackingBucket: false
    dataDir: "/data/r2"
  persistence:
    enabled: true
    storageClassName: "managed-csi"
    size: 20Gi
```

### Option C: Attach a Backing Bucket at Runtime

Administrators can attach or update an R2 bucket's backing store at runtime without restarting pods—via **Web UI → Bindings & Resources → R2 → Attach Backing Bucket**, or via gRPC-Web:

```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.ResourceService/ConfigureR2Backing \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer dev-token" \
  -d '{
    "backing": {
      "bucket": "user-uploads",
      "provider": "s3",
      "endpoint": "http://minio.storage.svc:9000",
      "region": "us-east-1",
      "backingBucket": "corp-uploads",
      "prefix": "workerd/"
    }
  }'
```

Reads (`GetR2Backing` / `GET /api/v1/resources/r2/:bucket/backing`) always sanitize `secret_access_key` before returning responses.

---

## D1 SQL Databases (`sqlite` PVC vs `memory`)

- **`sqlite`** (default in Helm): Persists one `.sqlite` file per D1 database under `D1_DATA_DIR` (`/data/d1`). Enable `storage.persistence.enabled=true` in Helm so data survives `workerd-rpc` pod restarts.
- **`memory`**: Zero-dependency pure-Erlang ETS SQL engine supporting `CREATE/DROP TABLE`, `INSERT [OR REPLACE]`, `SELECT` (`WHERE`/`AND`/`OR`/`LIKE`/`ORDER BY`/`LIMIT`/`OFFSET`/`COUNT(*)`), `UPDATE`, `DELETE`, `?`/`?N` bindings, `batch()`, and `exec()`.

```yaml
storage:
  d1:
    backend: "sqlite"
    dataDir: "/data/d1"
  persistence:
    enabled: true
    size: 10Gi
```

---

## Durable Objects & Queues

- **Durable Objects (`DO_BACKEND=ets|redis|filesystem`, `DO_DATA_DIR=/data/do`):** Local single-worker Durable Objects can run natively inside `workerd` (`inMemory`), while cross-worker or `config.backend: "rpc"` Durable Objects use `workerd-rpc` (`workerd_rpc_do`) for cluster-wide single-owner locks (`409` on conflict), persistent transactional storage, and leader-only alarm dispatch.
- **Queues (`QUEUE_BACKEND=ets|redis`):** Supports producer delay headers (`X-Msg-Delay-Secs`), native `workerd` `SendMetadata` responses, leader-only consumer batch dispatch (`POST /__workerd_queue`), configurable retries, and dead-letter queues (DLQ).
