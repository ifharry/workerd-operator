# Multi-POP Federation & Leader Election

`workerd-operator` treats each Kubernetes cluster as an autonomous **Point of Presence (POP)**. Multiple POPs federate over authenticated WAN HTTP/JSON (`/rpc/v1/federation/*`, header `X-Workerd-Federation-Token`) with:

- **Two-tier automated leader election** (intra-POP within each cluster + inter-POP Global Leader across clusters)
- **Live inter-region lag monitoring** (network RTT, KV CRDT lag, Worker version lag & parity, and HLC clock drift)
- **Shared Worker Version replication** (deploy once to any POP; every peer POP reconciles local `workerd` pods)
- **Eventually-consistent Global KV** (Hybrid Logical Clocks + Last-Write-Wins CRDT + 24h delete tombstones + anti-entropy digest sync)

---

## Topology

```text
  POP 1: pop-us-east (us-east-1, priority 100) [PRIMARY INGRESS / GLOBAL LEADER]
    ├── Go Operator (K8s Lease Leader)
    ├── Erlang RPC StatefulSet (Intra-POP Leader: rpc-0)
    └── workerd Pods (local KV / R2 / D1 / DO / Queues)
             ▲
             │  WAN HTTP/JSON (/rpc/v1/federation/*)
             │  Auth: X-Workerd-Federation-Token
             │  • Global Leader Heartbeat, Election & RTT/Clock Probes
             │  • Immutable WorkerVersion + Domain/Route Replication
             │  • HLC + LWW CRDT KV Delta Push & Anti-Entropy Digest Sync
             ▼
  POP 2: pop-us-west (us-west-2, priority 90) [EDGE POP / FOLLOWER]
    ├── Go Operator (reconciles replicated WorkerVersions -> local Worker CRs)
    ├── Erlang RPC StatefulSet (Intra-POP Leader: rpc-0)
    └── workerd Pods (automatically reconciled for every deployed Worker)
```

---

## Two-Tier Automated Leader Election

### Tier 1: Intra-POP Leader Election (Inside Each Cluster)

- **Go Operator (`--leader-elect=true`):** Uses a POP-scoped Kubernetes `coordination.k8s.io/v1` `Lease` (`workerd-operator-<pop-id>-leader` in `OPERATOR_NAMESPACE`) so multiple operator replicas fail over cleanly.
- **Erlang RPC (`workerd_rpc_leader`):** Monitors all StatefulSet pods in the POP via `net_kernel:monitor_nodes(true)` and `pg` (`{workerd_rpc_pg, pop_leaders}`). Deterministically elects the lowest-lexicographic active node with a monotonic `local_term` and sub-second failover on `nodedown`.
- Only the local POP leader runs Cron Triggers, Durable Object alarm dispatch, Queue consumer batches, outbound WAN federation sync, and inter-POP Global Leader election—eliminating duplicate execution across replicas.

### Tier 2: Inter-POP Global Leader Election (Across Clusters)

- The Global Leader sends heartbeats (`POST /rpc/v1/federation/heartbeat`) every `syncIntervalSeconds` (default `5s`).
- Followers renew `lease_expires_at_ms = now + leaseDurationSeconds` (default `15s`).
- If the Global Leader becomes unreachable and the lease expires, a follower increments its monotonic `term` and runs a majority election (`POST /rpc/v1/federation/election`), preferring higher `pop.priority` (tie-broken lexicographically by `pop.id`).
- Trigger a graceful failover on demand via **Web UI → Clusters → POP Detail → Trigger Failover**, gRPC-Web `ClusterService/TriggerFailover`, or `POST /api/v1/pop/failover`.

---

## Shared Worker Version Replication

When a Worker is deployed via `wrangler deploy`, the Web UI, or `WorkerService/DeployWorker` to **any** POP:

1. `workerd-api` publishes an immutable `WorkerVersion` envelope (`script_name`, `version_id`, `modules`, `bindings`, `crons`, `origin_pop`, `hlc`, `deleted`) via `version.publish`.
2. `workerd_rpc_federation` stores the version in ETS, pushes it immediately to all peer POPs (`POST /rpc/v1/federation/versions/replicate`), and reconciles missed versions via periodic digest anti-entropy (`POST /rpc/v1/federation/versions/sync`).
3. On each peer POP, the leader-elected Go Operator's `FederationSync` runnable polls `version.list_replicated` every `FEDERATION_SYNC_INTERVAL_SEC` (default `5s`), creates or updates the local bundle `ConfigMap` and `Worker` CR idempotently by `version_id`, and honors deletion tombstones (`deleted: true`).
4. Custom Domains and wildcard Custom Routes replicate alongside Worker versions using HLC LWW CRDTs (`/rpc/v1/federation/routing/{replicate,sync}`).

---

## Eventually-Consistent Global KV (HLC + LWW CRDT)

- Every KV `put`, `delete`, and `incr` ticks a **Hybrid Logical Clock (HLC)** `{ wall_ms, logical, pop_id }`.
- Concurrent writes across POPs resolve deterministically via total order `(wall_ms, logical, pop_id)`—commutative, associative, and idempotent.
- Deletions write **24-hour tombstones** so deleted keys never resurrect when a partitioned POP reconnects.
- Mutations trigger eager batched delta pushes (`/rpc/v1/federation/kv/replicate`), while periodic anti-entropy digest sync (`/rpc/v1/federation/kv/sync`) heals network partitions automatically.
- Works identically on both `KV_BACKEND=ets` and `KV_BACKEND=redis`.

---

## Live Inter-Region Lag Matrix

Every federation cycle measures and exposes:
- **`rtt_ms`**: Peer HTTP round-trip latency (plus optional `SIMULATED_WAN_RTT_MS` for local testing)
- **`kv_lag_ms` & `kv_pending_keys`**: Delta and pending key count between local and peer KV HLC digests
- **`version_lag_ms`, `missing_versions`, & `version_parity`**: Worker version convergence across POPs
- **`hlc_drift_ms`**: Wall-clock offset between peer POPs

Query the lag matrix via gRPC-Web or REST:

```bash
curl -sS -X POST http://localhost:8787/grpc/workerd.v1.ClusterService/GetLagMatrix \
  -H "Content-Type: application/json" -d '{}' | jq

# Or full multi-cluster aggregation:
curl -s http://localhost:8787/api/v1/clusters | jq
```

---

## Running Multi-POP Locally & on Kubernetes

### Local 2-Coast Stack (East + West)

```bash
make east-west-up
make east-west-status
make east-west-verify
make east-west-down
```

### Local 3-POP Federated Cluster (`pop-iad`, `pop-lhr`, `pop-nrt`)

```bash
make multi-pop-up
make multi-pop-status

# Trigger Global Leader failover on pop-iad:
curl -X POST http://localhost:8787/api/v1/pop/failover -H "Authorization: Bearer dev-token"

make multi-pop-down
```

### Kubernetes Multi-POP Helm Deployment

Generate 3-POP Helm value files or install the pre-built East/West overlays:

```bash
# Pre-built East + West overlays:
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-east-ingress.yaml

helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-west-edge.yaml

# Or generate 3-POP Helm values (pop-iad, pop-lhr, pop-nrt):
BASE_DOMAIN="workers.example.com" ./scripts/spin-up-pops.sh k8s-values
```
