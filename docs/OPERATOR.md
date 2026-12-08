# Go Kubernetes Operator (`operator/`)

This document covers the architecture, package layout, complete native Cloudflare bindings support, multi-POP federation & leader election, verified `cloudflare/workerd` Cap'n Proto discoveries, and testing guide for `workerd-operator`'s Go Kubernetes operator.

---

## 1. Package Layout

| Package | Responsibility |
| --- | --- |
| `operator/api/v1alpha1/` | Strongly-typed Kubernetes CRDs (`Worker`, `CustomBinding`, `WorkerdCluster`) with `AddToScheme` registration and complete `DeepCopy` implementations matching [PROTOCOL.md](./PROTOCOL.md) §3 and §7–§10 (all native bindings, `crons`, `queueConsumers`, `migrations`, `sourcePOP`/`replicatedVersion`, `WorkerdCluster.spec.pop`, `spec.federation`, `spec.leaderElection`, `status.leaderStatus`, `status.federationPeers`). |
| `operator/pkg/capnpgen/` | Deterministic Cap'n Proto (`config.capnp`) generator + built-in internal ES module shims (`workerd-operator:rpc-binding`, `do-binding`, `r2-binding`, `d1-binding`, `analytics-binding`, `hyperdrive-binding`, `ratelimit-binding`, `assets-binding`, `operator-ingress`, `operator-health`, `operator-tail`). Verified live against `docker.io/cloudflare/workerd:1.20261207.1`. |
| `operator/pkg/rpcclient/` | Thread-safe, auto-reconnecting TCP `{packet, 4}` (4-byte big-endian uint32 length-prefixed) JSON-RPC client for Erlang `workerd_rpc` (`:9090`), covering routes, bindings, crons, POP configuration/status, leader election, and replicated Worker versions. |
| `operator/internal/controller/` | `controller-runtime` reconcilers for `Worker`, `CustomBinding`, `WorkerdCluster`, plus leader-elected `FederationSync` runnable that reconciles replicated multi-POP `WorkerVersion` envelopes into local Kubernetes `ConfigMap`s and `Worker` CRs. |
| `operator/internal/app/` & `cmd/{operator,manager}/` | Shared operator entrypoint wiring CLI flags, environment variables, POP-scoped Kubernetes Lease leader election, health/ready probes (`:8082`), metrics, and `FederationSync`. Both `./cmd/operator` (expected by root `Makefile`) and `./cmd/manager` build the same binary. |

---

## 2. Complete Native Cloudflare Bindings Support (`pkg/capnpgen/`)

Every native Cloudflare Workers binding type runs on stock `docker.io/cloudflare/workerd:1.20261207.1` with **zero `--experimental` flags**:

- **In-Isolate Bindings**: `plain_text`, `secret_text` (stored strictly in `workerd-cfg-<name>` Secret), `json`, `data`/`data_blob` (`0x"<hex>"` or `embed`), `text_blob`, `wasm_module` (`modules[].wasm` in ESM, `wasmModule` in SW), `crypto_key` (native Web Crypto `CryptoKey` struct).
- **Service Bindings**: `service` -> dedicated `ExternalServer` pointing at `worker-<target>.<ns>.svc.cluster.local:8080` with `X-Workerd-Entrypoint` and base64 `X-Workerd-Props` header injection.
- **KV Namespace**: `kv_namespace` -> native `kvNamespace` backed by per-binding `ExternalServer` to Erlang RPC (`:8081`) with `X-KV-Namespace`, `X-Workerd-Binding-Namespace`, and `X-Workerd-Operator-Token`.
- **Durable Objects**: `durable_object_namespace` -> native `workerd` `durableObjectNamespaces` + `durableObjectStorage = (inMemory = void)` for local DO classes, OR internal wrapped shim `"workerd-operator:do-binding"` backed by Erlang RPC (`/rpc/v1/do/:ns/:id/*`) for cross-worker or `config.backend: "rpc"` cluster-coordinated Durable Objects.
- **R2, D1, Analytics Engine, RateLimit, Hyperdrive**: internal wrapped ES module shims (`internal = true`, non-`file:` URL scheme) backed by Erlang RPC (`/rpc/v1/r2/*`, `/rpc/v1/d1/*`, `/rpc/v1/analytics/*`, `/rpc/v1/ratelimit/*`) and in-isolate Hyperdrive config parsing.
- **Queue Producer & Consumer**: native `queue` binding with `X-Queue-Name` for producers; internal `operator-ingress` Worker bridges `POST /__workerd_queue` directly to `userWorker.queue(batch)` via `workerd` JS RPC.
- **Cron Triggers**: `WorkerReconciler` syncs `spec.crons` / `spec.triggers.crons` to Erlang RPC (`cron.upsert` / `cron.delete`); internal `operator-ingress` Worker bridges `POST /__workerd_cron` and `GET /__scheduled` directly to `userWorker.scheduled({ cron, scheduledTime })`.
- **Static Assets**: `assets` mounts `assetConfigMap` into `/etc/workerd/assets/` via `ProjectedVolume` and exposes a read-only `workerd` `DiskDirectory` service (or falls back to `"workerd-operator:assets-binding"` over Erlang RPC).
- **Custom Bindings**: Any non-standard type uses `"workerd-operator:rpc-binding"` JS `Proxy` (or a `CustomBinding` CRD's custom `clientShim`) dispatching to `POST /rpc/v1/binding/invoke`.

---

## 3. Empirically Verified `workerd` & Cap'n Proto Discoveries

All rules below were empirically verified by executing `docker.io/cloudflare/workerd:1.20261207.1` in `operator/pkg/capnpgen/workerd_docker_test.go`:

1. **Cap'n Proto `embed` paths MUST be relative to `config.capnp` (NOT leading `/`):**
   - Leading `/` searches Cap'n Proto's `-I` import roots (like `/workerd/workerd.capnp`) and fails with `Couldn't read file for embed`. Always emit relative `embed "modules/<safeKey>"` and `embed "extensions/<file>"`.
2. **Unified Kubernetes `ProjectedVolume` for `/etc/workerd`:**
   - Combines `workerd-cfg-<name>` Secret (`config.capnp`, `extensions/`, and inline `modules/`), optional bundle `ConfigMap` (`modules/`), and optional `assetConfigMap` (`assets/`) into one read-only `/etc/workerd` mount compatible with `readOnlyRootFilesystem: true` and UID/GID `65532`.
3. **Native `queue` binding requires `SendMetadata` JSON response (`workerd v1.20261207.1`):**
   - Native `Worker.Binding.queue` (`POST /message` & `POST /batch`) parses the HTTP 200 JSON body into `SendMetadata` and throws `TypeError: Cannot initialize SendMetadata with required members` unless `{"metadata":{"metrics":{"backlogCount":N,"backlogBytes":B,"oldestMessageTimestamp":0}}}` is returned.
4. **`Worker.Binding.wasmModule` is SW-only in `workerd`:**
   - `workerd` explicitly rejects `wasmModule` bindings on ESM module workers (`Wasm bindings are not allowed in modules-based scripts. Use Wasm modules instead`). `capnpgen` emits `wasmModule` only for `format: sw` and relies on `modules[].wasm` for ESM workers.
5. **Single-argument JS RPC for `scheduled()` and `queue()` via `operator-ingress`:**
   - Top-level `export default { scheduled(controller), queue(batch) }` handlers invoked over a `service` binding (`env.TARGET.scheduled({ cron, scheduledTime })`, `env.TARGET.queue({ queue, messages })`) MUST be passed a single argument object (otherwise `workerd` raises `Attempted to call RPC function ... with the wrong number of arguments`).

---

## 4. Multi-POP Federation & Leader Election

- **Intra-POP Operator Leader Election**: Pass `--leader-elect=true`. The Kubernetes `Lease` ID is POP-scoped (`workerd-operator-<pop-id>-leader` when `POP_ID` is set, else `workerd-operator-leader`) inside `OPERATOR_NAMESPACE`.
- **Dynamic POP Configuration, Storage Backends & Telemetry**: `WorkerdClusterReconciler` pushes `spec.pop` + `spec.federation` (including `sharedSecretRef`) to local Erlang RPC via `pop.configure`, reconciles `spec.storage.r2.buckets` (resolving `credentialsSecretRef` + `defaultS3` fallbacks) via `r2.configure_bucket`, and queries `pop.status` to populate `status.leaderStatus` and `status.federationPeers`.
- **Replicated Worker Version Sync (`FederationSync`)**: Runs only on the elected Kubernetes Lease leader (`NeedLeaderElection() == true`), polling `version.list_replicated` every `FEDERATION_SYNC_INTERVAL_SEC` (default `5s`), creating/updating local bundle `ConfigMap`s and `Worker` CRs idempotently by `version_id`, and honoring deletion tombstones (`deleted: true`).

---

## 5. Running Locally & Testing

```bash
# Run all unit tests + race detector + live workerd Docker smoke tests (all native + custom bindings):
cd operator
go vet ./...
go test -v -race ./...

# Build operator binary:
go build -o ../bin/workerd-operator ./cmd/operator
```

### Key Flags / Environment Variables

| Flag | Environment Variable | Default |
| --- | --- | --- |
| `--rpc-addr` | `RPC_TCP_ADDR` | `workerd-rpc.workerd-system.svc.cluster.local:9090` |
| `--rpc-http-addr` | `RPC_HTTP_ADDR` | `workerd-rpc.workerd-system.svc.cluster.local:8081` |
| `--rpc-auth-token` | `RPC_AUTH_TOKEN` | *(empty)* |
| `--operator-namespace` | `OPERATOR_NAMESPACE` | `workerd-system` |
| `--workers-namespace` | `WORKERS_NAMESPACE` | *(empty = watch all namespaces)* |
| `--workerd-image` | `WORKERD_IMAGE` | `docker.io/cloudflare/workerd:1.20261207.1` |
| `--public-base-url` | `PUBLIC_BASE_URL` | `http://localhost:8787` |
| `--public-domain` | `PUBLIC_DOMAIN` | *(empty)* |
| `--shutdown-delay-ms` | `WORKERD_SHUTDOWN_DELAY_MS` | `5000` |
| `--pop-id` | `POP_ID` | *(empty)* |
| `--pop-region` | `POP_REGION` | *(empty)* |
| `--federation-sync-interval` | `FEDERATION_SYNC_INTERVAL_SEC` | `5` |
| `--health-probe-bind-address` | `HEALTH_PROBE_BIND_ADDRESS` | `:8082` |
| `--metrics-bind-address` | `METRICS_BIND_ADDRESS` | `0` |
| `--leader-elect` | — | `false` |
