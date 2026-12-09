# Global Anycast Architecture & East/West Multi-POP Routing

`workerd-operator` supports **single-domain global Anycast routing** across multiple Kubernetes Points of Presence (POPs) — with **East Coast (`pop-us-east`, `us-east-1`)** acting as the **Primary Ingress & Control Plane** and **West Coast (`pop-us-west`, `us-west-2`)** serving West Coast Worker traffic locally as an **Edge POP** with automatic cross-coast failover.

---

## 1. Architecture Overview

```text
                           Single Global Domain
                  edge.workerd.local  /  *.edge.workerd.local
                  Anycast VIPs: 198.51.100.10, 203.0.113.10
                                     │
                 ┌───────────────────┴───────────────────┐
                 │    Anycast Edge Layer (BGP / Router)   │
                 │  • Control Plane (/client/v4, /oauth2, │
                 │    /api/v1, UI) -> East Primary Ingress│
                 │  • Workers (/w/*, <w>.edge.*) ->       │
                 │    Nearest Healthy POP (East or West)  │
                 │  • Automatic Failover if a POP drops   │
                 └─────────┬───────────────────┬─────────┘
                           │                   │
       ┌───────────────────▼──────┐     ┌──────▼───────────────────┐
       │  US East Coast (Virginia)│     │  US West Coast (Oregon)  │
       │  pop-us-east / us-east-1 │     │  pop-us-west / us-west-2 │
       │  Role: primary_ingress   │     │  Role: edge              │
       │  Leader Priority: 100    │     │  Leader Priority: 90     │
       │                          │     │                          │
       │  • api-east + Kumo UI    │◄───►│  • api-west + Kumo UI    │
       │  • rpc-east (OTP)        │ WAN │  • rpc-west (OTP)        │
       │    (HLC CRDT KV + Sync)  │ RTT │    (HLC CRDT KV + Sync)  │
       │  • redis-east / R2 / D1  │~38ms│  • redis-west / R2 / D1  │
       │  • cloudflare/workerd    │     │  • cloudflare/workerd    │
       └──────────────────────────┘     └──────────────────────────┘
```

### Key Behaviors
- **Single Domain for Everything**: Point `edge.example.com` and `*.edge.example.com` to one shared Anycast VIP (or GeoDNS record). Developers always run `wrangler login` / `wrangler deploy` against one URL, and end users always hit `<worker>.edge.example.com`.
- **East Coast Main Ingress (`primary_ingress`)**: Control-plane traffic (`/client/v4/*`, `/oauth2/*`, `/auth/*`, `/api/v1/*`, Web UI `/`) routes to East Coast by default so Wrangler deploys and OAuth logins land at the Global Leader POP with zero split-brain.
- **Geo-Local Worker Execution**: Worker data-plane traffic (`/w/:worker/*` and `Host: <worker>.edge.workerd.local`) routes to the nearest healthy POP based on BGP proximity (in production) or `X-Client-Region` / `X-Client-Coast` / `X-Anycast-POP` headers (in the local/in-cluster Anycast Router).
- **Automatic Failover**:
  - If **East Coast** goes down, the Anycast router (or BGP withdrawal + BFD in `<1s`) seamlessly fails control plane AND Worker traffic over to **West Coast**, while Erlang federation automatically promotes `pop-us-west` to Global Leader.
  - If **West Coast** goes down, West Coast Worker requests automatically fail over to **East Coast** (`X-Anycast-Failover: true`).
- **Anycast Response Headers**: Every response through `anycast-router` includes:
  - `X-Anycast-IP`: The Anycast VIP serving the request (e.g. `198.51.100.10`)
  - `X-Served-By-POP`: `pop-us-east` or `pop-us-west`
  - `X-POP-Region`: `us-east-1` or `us-west-2`
  - `X-Ingress-Role`: `primary_ingress` or `edge`
  - `X-Anycast-Failover`: `false` (normal) or `true` (failed over to backup coast)
  - `X-Edge-RTT-Ms`: Measured backend RTT in milliseconds

---

## 2. Local East + West Coast Live Stack (1 Command)

Spin up both complete POPs (`redis`, `rpc`, `api`, and real `cloudflare/workerd:1.20261207.1` running the **13-binding All-Bindings Showcase Worker**) behind the live **Anycast Global Router** on `http://localhost:8787`:

```bash
make east-west-up
```

### Ports & Endpoints
| Service | URL | Role |
| --- | --- | --- |
| **Anycast Global Router** | `http://localhost:8787/` | Single-domain entrypoint (`edge.workerd.local`), Kumo UI, Wrangler API, Geo-routed Workers |
| **Anycast Status** | `http://localhost:8787/anycast/status` | Live VIPs, POP health, RTT, traffic distribution |
| **Clusters & Lag Matrix** | `http://localhost:8787/api/v1/clusters` | East ↔ West RTT, KV CRDT lag, Worker version parity |
| **East Coast API (direct)** | `http://localhost:8788/` | `pop-us-east` (`us-east-1`, Primary Ingress) |
| **East Coast `workerd`** | `http://localhost:8080/bindings/all` | Real `cloudflare/workerd` exercising all 13 bindings |
| **West Coast API (direct)** | `http://localhost:8789/` | `pop-us-west` (`us-west-2`, Edge POP) |
| **West Coast `workerd`** | `http://localhost:8083/bindings/all` | Real `cloudflare/workerd` exercising all 13 bindings |

### Test Single-Domain Routing, All 13 Bindings, & Automatic Failover

```bash
# 1. Automated end-to-end verification (Anycast East/West routing + 13/13 bindings + KV CRDT replication)
make east-west-verify

# 2. Route to East Coast via single domain:
curl -i -H "Host: showcase.edge.workerd.local" \
        -H "X-Client-Region: us-east-1" \
        http://localhost:8787/bindings/all

# 3. Route to West Coast via the EXACT SAME domain:
curl -i -H "Host: showcase.edge.workerd.local" \
        -H "X-Client-Region: us-west-2" \
        http://localhost:8787/bindings/all

# 4. Simulate an East Coast outage and watch automatic failover to West Coast!
docker compose -f deploy/multi-pop/docker-compose.east-west.yml stop api-east workerd-east
curl -i -H "Host: showcase.edge.workerd.local" \
        -H "X-Client-Region: us-east-1" \
        http://localhost:8787/bindings/all
# -> Served by X-Served-By-POP: pop-us-west with X-Anycast-Failover: true!

# Bring East Coast back:
docker compose -f deploy/multi-pop/docker-compose.east-west.yml start api-east workerd-east

# Tear down cleanly:
make east-west-down
```

### Live All-Bindings Showcase Endpoints (`workerd-east` & `workerd-west`)
Both `workerd-east` (`:8080`) and `workerd-west` (`:8083`) run `deploy/multi-pop/workerd-all-bindings/` exercising every binding live:
- `/bindings/kv` — Replicated HLC CRDT KV backed by Redis
- `/bindings/do` — Native `workerd` Durable Object (`EdgeCounter`)
- `/bindings/r2` — R2 object `put`/`get`/`head`/`list` on filesystem backing bucket `assets-bucket`
- `/bindings/d1` — D1 SQLite `CREATE TABLE` / `INSERT` / `SELECT`
- `/bindings/queue` — Native Queue producer `send()` + consumer (`/__workerd_queue`)
- `/bindings/analytics` — Analytics Engine `writeDataPoint()`
- `/bindings/ratelimit` — Rate Limiter `limit()`
- `/bindings/hyperdrive` — Hyperdrive connection config
- `/bindings/crypto` — WebCrypto HMAC-SHA256 `cryptoKey` sign + verify
- `/bindings/wasm` — WebAssembly module `add(19, 23) === 42`
- `/bindings/assets` — Static Assets `DiskDirectory`
- `/bindings/service` — Internal Service Binding (`ECHO_SVC` -> `svc-helper`)
- `/bindings/custom` — Wrapped Proxy Custom Bindings (`custom_echo` + `custom_kv`)
- `/bindings/all` — Runs all 13 bindings and returns a unified JSON report

---

## 3. Production Kubernetes BGP Anycast (MetalLB / Cilium / ExternalDNS)

All manifests live under [`deploy/anycast/`](../deploy/anycast/):

### Option A: MetalLB BGP Anycast (Bare-Metal / Private Cloud / Equinix Metal)
```bash
# Apply on BOTH East Coast and West Coast clusters (update peerAddress / ASNs for your ToR router):
kubectl apply -f deploy/anycast/metallb-bgp-anycast.yaml
```
This configures:
- `IPAddressPool` (`workerd-anycast-vips`) holding the shared `/32` Anycast VIPs (`198.51.100.10/32`, `203.0.113.10/32`).
- `BGPPeer` + `BFDProfile` (`300ms x 3` -> sub-second failover).
- `BGPAdvertisement` matching Services with `anycast.workerd.io/enabled: "true"`.

### Option B: Cilium BGP Control Plane Anycast
```bash
# On Cilium >= 1.16 clusters with bgpControlPlane.enabled=true:
kubectl apply -f deploy/anycast/cilium-bgp-anycast.yaml
```

### Option C: Single-Domain Wildcard Ingress + ExternalDNS / Cloud GeoDNS
```bash
kubectl apply -f deploy/anycast/external-dns-geodns.yaml
```

### Installing East Coast Main Ingress & West Coast Edge POP via Helm
```bash
# East Coast cluster (Primary Ingress, priority 100):
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-east-ingress.yaml

# West Coast cluster (Edge POP, priority 90):
helm upgrade --install workerd-operator deploy/helm/workerd-operator \
  --namespace workerd-system --create-namespace \
  -f deploy/anycast/values-us-west-edge.yaml
```

---

## 4. Brand-New Dual-Region Azure AKS Provisioning (`eastus2` + `westus2`)

To test real transcontinental East ↔ West RTT, federation, and failover on **two brand-new ephemeral AKS clusters** (without ever touching pre-existing clusters or `~/.kube/config`):

```bash
# Provisions ONE tagged RG + shared ACR + TWO brand-new AKS clusters:
#   - aks-workerd-east-<id> in eastus2 (pop-us-east, primary_ingress, priority 100)
#   - aks-workerd-west-<id> in westus2 (pop-us-west, edge, priority 90)
# Writes strictly isolated kubeconfigs to /tmp/workerd-east.kubeconfig & /tmp/workerd-west.kubeconfig
make azure-east-west-up

# Tear down the entire tagged RG and verify 0 tagged resources remain:
make azure-east-west-down
```

> **Safety Rails:** `scripts/azure-east-west-up.sh` hard-refuses any context matching `az-production` or `*prod*`, refuses `~/.kube/config`, and tags every resource with `project=workerd-operator owner=harry ephemeral=true managed-by=swarm env=test`. `scripts/azure-east-west-down.sh` verifies all tags before deletion and asserts `az resource list --tag project=workerd-operator` returns `0`.
