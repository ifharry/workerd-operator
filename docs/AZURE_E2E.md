# Azure AKS End-to-End Verification Report

This document records the live end-to-end verification of `workerd-operator` on Azure Kubernetes Service (AKS), including multi-pod distributed Erlang/OTP clustering, real `cloudflare/workerd` pod reconciliation, real `wrangler@4.171.1` CLI workflows, custom bindings, live tail streaming, and verified zero-residue cleanup.

---

## 1. Ephemeral AKS Environment

| Component | Details |
| --- | --- |
| **Git Commit Tested** | `main` @ `1799154` |
| **Resource Group** | `rg-workerd-op-test-7cf7` (`eastus2`) |
| **Tags** | `project=workerd-operator`, `owner=harry`, `ephemeral=true`, `managed-by=swarm`, `env=test` |
| **Container Registry** | `acrworkerdop7cf7.azurecr.io` (Basic SKU, `--attach-acr`) |
| **AKS Cluster** | `aks-workerd-op-7cf7` — 2x `Standard_D2s_v3`, Kubernetes `v1.36.5` (Ubuntu 24.04.5 LTS, `amd64`) |
| **Kubeconfig Isolation** | `/tmp/workerd-aks-test.kubeconfig` (isolated from `~/.kube/config`; `az-production` never touched) |
| **Helm Release** | `workerd-operator` in `workerd-system` (`rpc.replicas=2`, `operator.replicas=1`, `api.replicas=1`, LoadBalancer IP `74.157.181.66`) |

---

## 2. Live Multi-Pod Bug Found, Fixed & Re-Verified on AKS

Live multi-node AKS testing caught a subtle real-world distributed Erlang bug that single-node local tests could not expose:

- **Symptom:** With `rpc.replicas=2` over headless service `workerd-operator-rpc-headless.workerd-system.svc.cluster.local`, both pods clustered cleanly, but every 15s both pods logged `** Cannot get connection id for node 'workerd_rpc@...'` and concurrent `workerd` custom-binding calls (`STATE.incr`) experienced 5000ms timeouts during that window.
- **Root Cause (`rpc/src/workerd_rpc_registry.erl`):**
  1. `handle_info(discover_peers, ...)` ran `discover_and_connect_peers()` synchronously inside the `workerd_rpc_registry` `gen_server` loop.
  2. `discover_dns_peers()` emitted both the resolved PTR FQDN AND the raw pod IP (`workerd_rpc@10.244.x.x`), causing `net_adm:ping` against non-matching IP node names to block the `gen_server` for ~7s every 15s.
- **Fix (`1799154`):** Moved peer discovery to an asynchronous monitored process (`spawn_monitor`, guarded against overlapping runs) and emitted ONLY the PTR FQDN when reverse DNS succeeds.
- **Live AKS Re-Verification:**
  - Rolled out the fixed `rpc` image via `helm upgrade` on AKS.
  - **30/30 HTTP 200 (0 failures, 0 timeouts)** over 30s spanning two full 15s discovery cycles.
  - **0 error logs** on both `workerd-operator-rpc-0` and `workerd-operator-rpc-1`.
  - **ETS KV state survived the StatefulSet rolling restart** of both Erlang pods (`hits: 18 -> 19 -> 48`) via distributed Erlang anti-entropy snapshot sync!

---

## 3. End-to-End Verification Matrix

| Area | Test Case | Result | Verified Evidence |
| --- | --- | --- | --- |
| **Control Plane** | Helm install (`rpc.replicas=2`) | **PASS** | All 4 pods `1/1 Running` (`0` restarts) across both AKS nodes (`vmss000000`, `vmss000001`); LoadBalancer `74.157.181.66` |
| **Erlang Cluster** | `GET /rpc/v1/cluster` on `rpc-0` & `rpc-1` | **PASS** | Both OTP 28 nodes showed each other in `connected_peers` over headless service; `active_routes` & ETS KV replicated across both pods |
| **CRDs & Operator** | `WorkerdCluster/default`, `CustomBinding`s | **PASS** | `WorkerdCluster/default`: `phase=Ready`, `rpcConnected=true`, `customBindingCount=3`; `custom-echo`, `custom-kv`, `custom-pubsub` all `registered=true, phase=Ready` |
| **Wrangler `whoami`** | `CLOUDFLARE_API_BASE_URL=http://127.0.0.1:8787/client/v4` | **PASS** | `wrangler@4.171.1` authenticated as `dev@workerd.local`, account `workerd-operator (default)` |
| **1st `wrangler deploy`** | `examples/hello-custom-binding/` (`[[unsafe.bindings]]` `custom_echo`, `custom_kv`) | **PASS** | Version `4f36d4f4-1c35-4e88-9ee0-5cd967ecf40f`; operator reconciled `Worker` CRD -> `secret/workerd-cfg-hello-custom-binding` -> `deploy/worker-hello-custom-binding` (`cloudflare/workerd:1.20261207.1`, `1/1 Running` in 7s) + `svc` -> `Worker.status.phase=Ready`, `publicURL=http://74.157.181.66/w/hello-custom-binding` |
| **Live Invocations** | Edge Gateway (port-forward & LoadBalancer) + `/api/v1/workers/.../invoke` | **PASS** | Real JS execution in AKS `workerd` pod -> Erlang RPC `STATE.incr` (`hits` monotonic), `ECHO.echo`, `ECHO.add`; 30/30 HTTP 200 post-fix |
| **Secret + 2nd Deploy** | `wrangler secret put API_SECRET` + 2nd `wrangler deploy` (Path B rolling update) | **PASS** | Version `7cff3965-a4ca-43cb-81fa-56268a683746`; `workerd` Deployment rolled over to new pod, `configHash` updated, `API_SECRET` preserved (`hasSecret: true, secretLen: 27`), served updated code; `deployments list` & `versions list` listed both versions |
| **Live `wrangler tail`** | `wrangler tail --format pretty` | **PASS** | Streamed live `console.log` lines (`/aks-tail-live-2`, `/aks-tail-live-3`) and uncaught exception trace from AKS `workerd` -> Erlang RPC -> Go API WS -> `wrangler tail` stdout |
| **Web UI & API Deploy** | `GET /`, `/api/v1/bindings`, `/bindings/custom_echo/test`, `POST /api/v1/workers` (`ui-aks-worker`) | **PASS** | `GET /` HTTP 200; `custom_echo.add(19,23) -> 42`; operator spawned live `worker-ui-aks-worker` (`1/1 Running`), live invoke returned `pong: true` from `workerd-operator-rpc-1` |
| **`wrangler delete`** | `wrangler delete --force` + `DELETE /api/v1/workers/ui-aks-worker` | **PASS** | Operator finalizers removed Deployments, Services, Secrets, ConfigMaps, and cleared Erlang RPC routes (`active_routes: 0` on both pods) |

---

## 4. Verified Teardown & Zero Residue

- `az group delete --name rg-workerd-op-test-7cf7 --yes` completed cleanly (`6m17s`).
- `az group exists --name rg-workerd-op-test-7cf7` returned **`false`**.
- `az resource list --tag project=workerd-operator --query 'length(@)'` returned **`0`**.
- Isolated `/tmp/workerd-aks-test.kubeconfig` deleted.
