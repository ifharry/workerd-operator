# Multi-POP Architecture, Automated Leader Election & Federation

`workerd-operator` treats each Kubernetes cluster as an independent **Point of Presence (POP)** and lets multiple POPs federate cleanly over WAN HTTP/JSON with:

- **Two-tier automated leader election** (intra-POP within each cluster + inter-POP Global Leader across clusters with automatic failover).
- **Shared Worker Version replication** — deploy a Worker with `wrangler deploy` to *any* POP and every peer POP automatically reconciles local `workerd` pods!
- **Eventually-consistent Global KV** — Hybrid Logical Clocks (HLC) + Last-Write-Wins (LWW) CRDT + tombstones + periodic anti-entropy digest sync so KV writes converge cleanly even across network partitions!

---

## 1. How It Works

```text
  POP 1: pop-east (us-east, priority 100) [GLOBAL LEADER]
    ├── Go Operator (K8s Lease Leader)
    ├── Erlang RPC StatefulSet (Intra-POP Leader: rpc-0)
    └── workerd Pods (serving local traffic + local KV/bindings)
             ▲
             │  WAN HTTP/JSON (/rpc/v1/federation/*)
             │  Auth: X-Workerd-Federation-Token
             │  • Global Leader Heartbeat & Election
             │  • Immutable Worker Version Replication
             │  • HLC + LWW CRDT KV Push & Anti-Entropy Sync
             ▼
  POP 2: pop-west (us-west, priority 90) [FOLLOWER]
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
- You can also trigger a graceful failover on demand from the Web UI (**Multi-POP -> Trigger Failover**) or via `POST /api/v1/pop/failover`.

### Eventually-Consistent KV (HLC + LWW CRDT)
- Every `put` and `delete` carries a Hybrid Logical Clock `{ wall_ms, logical, pop_id }`.
- Concurrent writes across POPs resolve deterministically via total order `(wall_ms, logical, pop_id)`.
- Deletes create tombstones so stale values from partitioned POPs never resurrect deleted keys.
- Eager delta push replicates writes immediately; periodic anti-entropy digest sync heals partitions automatically.

---

## 2. Testing a Live 3-POP Cluster Locally (One Command!)

Spin up three complete federated POPs (`pop-iad` on `:8787`, `pop-lhr` on `:8788`, `pop-nrt` on `:8789`) on your laptop:

```bash
make multi-pop-up
# (equivalent to: ./scripts/spin-up-pops.sh up)
```

Inspect all three POPs:

```bash
make multi-pop-status
```

Test global Worker replication, KV convergence, and automatic leader failover:

```bash
# 1. Deploy a Worker to POP 1 (pop-iad)
curl -X POST http://localhost:8787/api/v1/workers \
  -H "Authorization: Bearer dev-token" \
  -H "Content-Type: application/json" \
  -d '{"name":"global-hello","code":"export default { fetch() { return new Response(\"hello global\"); } }"}'

# 2. Verify it automatically replicated to POP 2 (pop-lhr) and POP 3 (pop-nrt)!
curl -s http://localhost:8788/api/v1/pop/versions | jq
curl -s http://localhost:8789/api/v1/pop/versions | jq

# 3. Trigger automatic Global Leader failover (or stop rpc-iad!)
curl -X POST http://localhost:8787/api/v1/pop/failover -H "Authorization: Bearer dev-token"
sleep 2
make multi-pop-status
```

Tear down:

```bash
make multi-pop-down
```

---

## 3. Deploying Federated POPs on Kubernetes (Helm)

Generate ready-to-apply Helm values for 3 Kubernetes clusters (`pop-iad`, `pop-lhr`, `pop-nrt`) in one command:

```bash
BASE_DOMAIN="workers.example.com" ./scripts/spin-up-pops.sh k8s-values
```

Or install POP 1 (`us-east`) manually:

```bash
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  --set pop.id=pop-east \
  --set pop.region=us-east \
  --set pop.priority=100 \
  --set pop.publicURL="https://east.workers.example.com" \
  --set federation.enabled=true \
  --set federation.sharedSecret="my-shared-federation-secret" \
  --set 'federation.peers[0].id=pop-west' \
  --set 'federation.peers[0].region=us-west' \
  --set 'federation.peers[0].endpoint=https://west-rpc.workers.example.com' \
  --set 'federation.peers[0].priority=90'
```

Install POP 2 (`us-west`) pointing back at POP 1, and monitor both POPs live in the **Multi-POP** tab of the Web UI!
