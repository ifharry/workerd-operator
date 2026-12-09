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

---

## 5. Dual-Region East Coast (`eastus2`) + West Coast (`westus2`) Live Azure AKS Verification (Phase 5)

To validate real transcontinental WAN latency, automated Global Leader election, cross-coast Worker version replication, and HLC CRDT KV convergence over the Azure backbone, we provisioned **two brand-new ephemeral AKS clusters** in a single tagged Resource Group (without touching any existing cluster or `~/.kube/config`):

### Ephemeral Dual-Region Infrastructure

| Component | Details |
| --- | --- |
| **Git Commit Tested** | `main` @ `c86e796` |
| **Resource Group** | `rg-workerd-ew-test-9ac5` (`eastus2`) |
| **Tags** | `project=workerd-operator`, `owner=harry`, `ephemeral=true`, `managed-by=swarm`, `env=test` |
| **Shared ACR** | `acrworkerdew9ac5.azurecr.io` — all 4 Phase 5 images (`rpc`, `operator`, `api`, `anycast-router`, tag `ew-9ac5`) |
| **East Coast AKS (`eastus2`)** | `aks-workerd-east-9ac5` (1x `Standard_D2s_v3`, K8s `v1.36.6`), `pop-us-east`, `role=primary_ingress`, priority `100`, isolated `/tmp/workerd-east-aks.kubeconfig`, API LB `9.169.136.84`, RPC Federation LB `20.72.117.83:8081` |
| **West Coast AKS (`westus2`)** | `aks-workerd-west-9ac5` (1x `Standard_D2s_v3`, K8s `v1.36.6`), `pop-us-west`, `role=edge`, priority `90`, isolated `/tmp/workerd-west-aks.kubeconfig`, API LB `20.99.166.221`, RPC Federation LB `20.29.164.67:8081` |

### Transcontinental Verification Matrix

| Area | Test Case | Result | Verified Evidence |
| --- | --- | --- | --- |
| **Live WAN RTT & Lag Matrix** | `GET /api/v1/clusters` & `/api/v1/pop/lag` across `eastus2` ↔ `westus2` | **PASS** | `pop-us-east -> pop-us-west`: **`rtt_ms: 67 ms`**, `kv_lag_ms: 0`, `version_lag_ms: 0`, `hlc_drift_ms: 0`, `version_parity: true`; `pop-us-west -> pop-us-east`: **`rtt_ms: 68 ms`**, `kv_lag_ms: 0`, `version_lag_ms: 0`, `hlc_drift_ms: 1`, `version_parity: true`; `healthy_pops: 2/2`, VIPs `["9.169.136.84", "20.99.166.221"]`, `single_domain: "edge.workerd.local"` |
| **Global Leader Election** | Cross-coast Erlang federation leader election | **PASS** | Both Azure clusters converged on **`pop-us-east`** (`global_leader_pop: "pop-us-east"`, `global_term: 41`, East `is_global_leader: true`, West `is_global_leader: false`) |
| **Cross-Coast `wrangler deploy` -> `workerd` Pods** | `bunx wrangler deploy` (`wrangler@4.172.1`, Worker `azure-ew-echo`) against East Coast Main Ingress | **PASS** | Version `1b69f7dc-d72c-446d-b548-e5f79c0e0fb3` reconciled live `cloudflare/workerd:1.20261207.1` pods (`1/1 Running`) on **East Coast** (`worker-azure-ew-echo-57f9c9df46-8v9fz`, `GET http://9.169.136.84/w/azure-ew-echo` -> HTTP 200) AND automatically replicated within 3s to **West Coast** (`worker-azure-ew-echo-646f5fbc84-jbjnr`, `SourcePOP: pop-us-east`, `GET http://20.99.166.221/w/azure-ew-echo` -> HTTP 200) |
| **Transcontinental HLC CRDT KV** | Write `ew-crdt-ns/transcontinental-key` on East Coast -> read on West Coast | **PASS** | Replicated to West Coast (`GET http://20.99.166.221/api/v1/resources/kv/ew-crdt-ns/values/transcontinental-key` -> HTTP 200 `"hello-from-azure-eastus2"`) with identical HLC `{ wall_ms: 1796853373059, logical: 0, pop_id: "pop-us-east" }` |
| **Kumo Web UI & Branding** | `GET /` & `GET /api/v1/branding` on East Coast LB | **PASS** | Both returned HTTP 200 (`text/html; charset=utf-8` Kumo UI + `company_name: "Workerd Cloud"`, `primary_domain: "edge.workerd.local"`, `accent_color: "#F6821F"`) |
| **Zero-Residue Teardown** | `az group delete --name rg-workerd-ew-test-9ac5 --yes` | **PASS** | Completed in `8m18s`; `az group exists` -> **`false`**; `az resource list --tag project=workerd-operator --query 'length(@)'` -> **`0`**; isolated `/tmp/workerd-{east,west}-aks.kubeconfig` deleted |
