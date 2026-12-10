# Dual-Region Azure AKS Deployment

`workerd-operator` ships with turnkey scripts to provision and tear down **two ephemeral Azure Kubernetes Service (AKS) clusters** in `eastus2` (East Coast Primary Ingress) and `westus2` (West Coast Edge POP) with real transcontinental Erlang/OTP federation, shared ACR images, and zero residue cleanup.

---

## Provisioning & Teardown Scripts

```bash
# Provision one tagged Resource Group, one shared ACR, and two AKS clusters:
#   - aks-workerd-east-<id> (eastus2, pop-us-east, primary_ingress, priority 100)
#   - aks-workerd-west-<id> (westus2, pop-us-west, edge, priority 90)
make azure-east-west-up

# Tear down the tagged Resource Group and assert 0 tagged resources remain:
make azure-east-west-down
```

The underlying scripts are:
- `scripts/azure-east-west-up.sh`
- `scripts/azure-east-west-down.sh`

### Built-In Safety Rails

- **Isolated kubeconfigs:** Writes cluster credentials strictly to `/tmp/workerd-east.kubeconfig` and `/tmp/workerd-west.kubeconfig` (never modifies `~/.kube/config`).
- **Production guard:** Hard-refuses any context matching `az-production` or `*prod*`.
- **Mandatory resource tagging:** Every created Azure resource carries `project=workerd-operator`, `owner=<user>`, `ephemeral=true`, and `env=test`.
- **Verified cleanup:** `azure-east-west-down.sh` validates tags before deleting the Resource Group and verifies `az resource list --tag project=workerd-operator` returns `0`.

---

## Verified Real-World Azure AKS E2E Benchmarks

The following results were verified live on real Azure Kubernetes Service infrastructure (see full report in `docs/AZURE_E2E.md`):

### 1. Single-Cluster Multi-Pod AKS Verification (`eastus2`)
- **Cluster:** 2× `Standard_D2s_v3`, Kubernetes `v1.36.5`, `rpc.replicas=2` (distributed Erlang OTP 28 over headless Service), `operator.replicas=1`, `api.replicas=1`.
- **Wrangler v4 (`wrangler@4.171.1`):** Verified `whoami`, Path A first deploy, `secret put` + Path B rolling deploy (`API_SECRET` preserved across rollout), live `wrangler tail --format pretty` streaming console logs and exceptions, and `wrangler delete --force` finalizer cleanup.
- **Resilience:** Achieved **30/30 HTTP 200 (0 timeouts)** across two 15-second peer discovery cycles; ETS KV state survived a full StatefulSet rolling restart of both `workerd-rpc` pods via distributed Erlang anti-entropy snapshot sync.

### 2. Dual-Region Transcontinental AKS Verification (`eastus2` ↔ `westus2`)

| Verification Check | Result | Measured Live Evidence |
| --- | --- | --- |
| **Live Transcontinental RTT** | **PASS** | `pop-us-east → pop-us-west`: **`67 ms`**, `pop-us-west → pop-us-east`: **`68 ms`** (`healthy_pops: 2/2`) |
| **Replication Lag & Drift** | **PASS** | `kv_lag_ms: 0`, `version_lag_ms: 0`, `hlc_drift_ms: 0–1 ms`, `version_parity: true` |
| **Global Leader Election** | **PASS** | Both Azure clusters converged cleanly on `pop-us-east` (`is_global_leader: true`, priority `100` vs `90`) |
| **Cross-Coast `wrangler deploy`** | **PASS** | Deployed `azure-ew-echo` to East Coast (`eastus2`) → `cloudflare/workerd` pod live on East Coast AND automatically replicated & reconciled onto West Coast (`westus2`) within **3 seconds** (HTTP 200 on both LBs) |
| **Transcontinental HLC CRDT KV** | **PASS** | Key written in `eastus2` converged in `westus2` with identical HLC `{ wall_ms, logical: 0, pop_id: "pop-us-east" }` |
| **Zero-Residue Teardown** | **PASS** | `az group delete` completed cleanly; `az group exists` → `false`; `az resource list --tag project=workerd-operator` → `0` |
