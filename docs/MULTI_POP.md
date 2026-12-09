# Multi-POP Architecture, Automated Leader Election & Inter-Region Lag

`workerd-operator` treats each Kubernetes cluster as an independent **Point of Presence (POP)** and lets multiple POPs federate cleanly over WAN HTTP/JSON with:

- **Two-tier automated leader election** (intra-POP within each cluster + inter-POP Global Leader across clusters with automatic failover).
- **Live inter-region lag monitoring** — continuous peer HTTP RTT (`rtt_ms`), KV CRDT replication lag (`kv_lag_ms`), Worker version sync lag (`version_lag_ms` + `version_parity`), and HLC clock drift (`hlc_drift_ms`), surfaced in `GET /api/v1/clusters` and the Kumo Web UI's **Clusters & Region Lag (`/clusters`)** dashboard.
- **Shared Worker Version replication** — deploy a Worker with `wrangler deploy` to *any* POP (typically East Coast Primary Ingress) and every peer POP automatically reconciles local `workerd` pods!
- **Eventually-consistent Global KV** — Hybrid Logical Clocks (HLC) + Last-Write-Wins (LWW) CRDT + tombstones + periodic anti-entropy digest sync so KV writes converge cleanly even across network partitions!

> For single-domain BGP Anycast VIPs, MetalLB/Cilium manifests, and East Coast Main Ingress + West Coast Edge POP routing, see **[Anycast & Global Routing Guide](./ANYCAST.md)**.

---

## 1. How It Works

```text
  POP 1: pop-us-east (us-east-1, priority 100) [PRIMARY INGRESS / GLOBAL LEADER]
    ├── Go Operator (K8s Lease Leader)
    ├── Erlang RPC StatefulSet (Intra-POP Leader: rpc-0)
    └── workerd Pods (serving East Coast traffic + local KV/R2/D1/DO/Queues)
             ▲
             │  WAN HTTP/JSON (/rpc/v1/federation/*)
             │  Auth: X-Workerd-Federation-Token
             │  • Global Leader Heartbeat & Election + Live RTT/Clock Probes
             │  • Immutable Worker Version Replication & Parity Tracking
             │  • HLC + LWW CRDT KV Delta Push & Anti-Entropy Digest Sync
             ▼
  POP 2: pop-us-west (us-west-2, priority 90) [EDGE POP / FOLLOWER]
    ├── Go Operator (reconciles replicated WorkerVersions -> local Worker CRs!)
    ├── Erlang RPC StatefulSet (Intra-POP Leader: rpc-0)
    └── workerd Pods (automatically spawned for every globally deployed Worker!)
```

### Tier 1: Intra-POP Leader Election
- **Go Operator:** Uses Kubernetes `coordination.k8s.io/v1` `Lease` (`--leader-elect=true`) across operator replicas.
- **Erlang RPC (`workerd_rpc_leader`):** Deterministic leader election across all Erlang StatefulSet pods in the POP using `net_kernel:monitor_nodes(true)` + `pg`. Sub-second failover on pod crash/restart. Only the local POP leader runs cron schedules and participates in inter-POP federation sync.

### Tier 2: Inter-POP Global Leader Election
- The Global Leader sends periodic heartbeats (`POST /rpc/v1/federation/heartbeat`) every `syncIntervalSeconds` (default `5s`).
- If a follower POP does not receive a heartbeat within `leaseDurationSeconds` (default `15s`), it increments its monotonic `term` and runs a majority election (`POST /rpc/v1/federation/election`), preferring higher `pop.priority` (tie-broken by `pop.id`).
- You can trigger a graceful failover on demand from the Kumo Web UI (**Clusters -> Cluster Detail -> Trigger Failover**) or via `POST /api/v1/pop/failover`.

### Live Inter-Region Lag Matrix
Every federation heartbeat and sync cycle measures:
- **`rtt_ms`**: End-to-end peer HTTP round-trip latency (plus optional `SIMULATED_WAN_RTT_MS` for realistic local East ↔ West Compose testing).
- **`kv_lag_ms` & `kv_pending_keys`**: Time delta and unsynced key count between local and remote KV HLC digests.
- **`version_lag_ms` & `version_parity`**: Whether all replicated Worker versions have converged across POPs.
- **`hlc_drift_ms`**: Wall-clock offset observed between peer POPs.

Inspect live via `GET /api/v1/clusters` or `GET /api/v1/pop/lag`, or open `/clusters` in the Kumo Web UI.

### Eventually-Consistent KV (HLC + LWW CRDT)
- Every `put` and `delete` carries a Hybrid Logical Clock `{ wall_ms, logical, pop_id }`.
- Concurrent writes across POPs resolve deterministically via total order `(wall_ms, logical, pop_id)`.
- Deletes create tombstones so stale values from partitioned POPs never resurrect deleted keys.
- Eager delta push replicates writes immediately; periodic anti-entropy digest sync heals partitions automatically.

---

## 2. Running Locally (East + West Anycast OR 3-POP Cluster)

### Option A: East Coast + West Coast Anycast Stack (Recommended)

```bash
make east-west-up
make east-west-status
make east-west-verify
# Open Kumo Web UI -> Clusters & Region Lag: http://localhost:8787/clusters
make east-west-down
```

### Option B: 3-POP Federated Cluster (`pop-iad`, `pop-lhr`, `pop-nrt`)

```bash
make multi-pop-up
make multi-pop-status

# Deploy a Worker to POP 1 (pop-iad) and verify automatic replication to pop-lhr & pop-nrt:
curl -X POST http://localhost:8787/api/v1/workers \
  -H "Authorization: Bearer dev-token" \
  -H "Content-Type: application/json" \
  -d '{"name":"global-hello","code":"export default { fetch() { return new Response(\"hello global\"); } }"}'

curl -s http://localhost:8788/api/v1/pop/versions | jq
curl -s http://localhost:8789/api/v1/pop/versions | jq

# Trigger automatic Global Leader failover:
curl -X POST http://localhost:8787/api/v1/pop/failover -H "Authorization: Bearer dev-token"
sleep 2
make multi-pop-status

make multi-pop-down
```

---

## 3. Deploying Federated POPs on Kubernetes (Helm & Brand-New Azure AKS)

### Brand-New Dual-Region Azure AKS (`eastus2` + `westus2`)
Provision two brand-new ephemeral AKS clusters (never touching existing clusters or `~/.kube/config`) with real transcontinental East ↔ West federation:

```bash
make azure-east-west-up
# Inspect live WAN RTT & lag matrix at http://<EAST_API_IP>/api/v1/clusters
make azure-east-west-down
```

### Existing Multi-Region Kubernetes Clusters (Helm)
Use the pre-configured East/West Helm values in [`deploy/anycast/`](../deploy/anycast/):

```bash
# East Coast Primary Ingress (us-east-1, priority 100):
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-east-ingress.yaml

# West Coast Edge POP (us-west-2, priority 90):
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-west-edge.yaml
```

Or generate 3-POP values (`pop-iad`, `pop-lhr`, `pop-nrt`) in one command:

```bash
BASE_DOMAIN="workers.example.com" ./scripts/spin-up-pops.sh k8s-values
```
