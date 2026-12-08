# Go Kubernetes Operator (`operator/`)

This document covers the architecture, package layout, verified `cloudflare/workerd` Cap'n Proto discoveries, and testing guide for `workerd-operator`'s Go Kubernetes operator.

---

## 1. Package Layout

| Package | Responsibility |
| --- | --- |
| `operator/api/v1alpha1/` | Strongly-typed Kubernetes CRDs (`Worker`, `CustomBinding`, `WorkerdCluster`) with `AddToScheme` registration and complete `DeepCopy` implementations matching [PROTOCOL.md](./PROTOCOL.md). |
| `operator/pkg/capnpgen/` | Deterministic Cap'n Proto (`config.capnp`) generator + built-in internal ES module shims (`workerd-operator:rpc-binding`, `operator-health`, `operator-tail`). Verified live against `docker.io/cloudflare/workerd:1.20261207.1`. |
| `operator/pkg/rpcclient/` | Thread-safe, auto-reconnecting TCP `{packet, 4}` (4-byte big-endian uint32 length-prefixed) JSON-RPC client for Erlang `workerd_rpc` (`:9090`). |
| `operator/internal/controller/` | `controller-runtime` reconcilers for `Worker`, `CustomBinding`, and `WorkerdCluster`, including secondary watches so updating a `CustomBinding`, bundle `ConfigMap`, or secrets `Secret` automatically re-reconciles dependent `Worker` CRs. |
| `operator/internal/app/` & `cmd/{operator,manager}/` | Shared operator entrypoint wiring CLI flags, environment variables, health/ready probes (`:8082`), metrics, and leader election. Both `./cmd/operator` (expected by root `Makefile`) and `./cmd/manager` build the same binary. |

---

## 2. Empirically Verified `workerd` & Cap'n Proto Discoveries

All Cap'n Proto rules below were empirically verified by executing `docker.io/cloudflare/workerd:1.20261207.1` in `operator/pkg/capnpgen/workerd_docker_test.go`:

1. **Cap'n Proto `embed` paths MUST be relative to `config.capnp` (NOT leading `/`):**
   - In Cap'n Proto, `embed "/etc/workerd/modules/index.js"` fails with `Couldn't read file for embed` because a leading `/` instructs Cap'n Proto's parser to search `-I` import roots (such as the embedded `/workerd/workerd.capnp`), **not** the container's root filesystem.
   - Emitting relative paths (`embed "modules/index.js"`, `embed "extensions/rpc-binding.js"`) resolves cleanly relative to `/etc/workerd/config.capnp`!
2. **Unified Kubernetes `ProjectedVolume` for `/etc/workerd`:**
   - Because `workerd` pods run with `readOnlyRootFilesystem: true` and UID/GID `65532:65532` (`gcr.io/distroless/cc-debian13:nonroot`), mounting a bundle `ConfigMap` on top of a read-only `Secret` mount at `/etc/workerd/modules` can fail if the parent read-only volume lacks an existing `modules/` directory.
   - `WorkerReconciler` instead mounts a **single read-only `ProjectedVolume`** at `/etc/workerd`, combining:
     - `SecretProjection` (`workerd-cfg-<name>`): `config.capnp`, `extensions/<shim>.js`, and (for `inlineModules`) `modules/<safeKey>`.
     - `ConfigMapProjection` (`bundleRef.configMapName`, when present): maps each ConfigMap `<safeKey>` into `modules/<safeKey>`.
   - This keeps `config.capnp`, `extensions/`, and `modules/` in one unified read-only directory tree while keeping secret values strictly inside the `Secret`.
3. **Zero `--experimental` flags required:**
   - ESM Workers (with multi-module imports), legacy Service Workers (`serviceWorkerScript`), `plain_text`, `secret_text`, `json`, `data` (`0x"<hex>"`), `service`, `kvNamespace`, `queue`, `wrapped` custom bindings (both the generic JS `Proxy` shim `"workerd-operator:rpc-binding"` and CRD-supplied `clientShim` modules), dedicated `:8081/healthz` socket, `logging = (structuredLogging = true)`, `shutdownDelayMs`, and `tails = ["operator-tail"]` all run cleanly on stock `workerd serve /etc/workerd/config.capnp` without `--experimental`.
4. **Main module ordering & extension URL rules:**
   - `workerd` treats index `0` of `Worker.modules` as the entrypoint module; `capnpgen.Render` always places `spec.mainModule` first and sorts remaining modules deterministically by name.
   - Extension module names use valid non-`file:` URL schemes (`workerd-operator:rpc-binding`, `workerd-operator:binding-<type>`) with `internal = true` so user Worker code cannot directly import them or reach `erlang-rpc`.
5. **KV & Queue `ExternalServer` Header Injection:**
   - Each `kv_namespace` binding receives a dedicated `ExternalServer` pointing at Erlang RPC `:8081` with `injectRequestHeaders` containing `X-KV-Namespace`, `X-Workerd-Binding-Namespace`, and optional `X-Workerd-Operator-Token`.
   - Each `queue` binding receives a dedicated `ExternalServer` with `X-Queue-Name` and optional `X-Workerd-Operator-Token`.

---

## 3. Running Locally & Testing

```bash
# Run all unit tests + race detector + live workerd Docker smoke tests:
cd operator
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
| `--health-probe-bind-address` | `HEALTH_PROBE_BIND_ADDRESS` | `:8082` |
| `--metrics-bind-address` | `METRICS_BIND_ADDRESS` | `0` |
| `--leader-elect` | — | `false` |
