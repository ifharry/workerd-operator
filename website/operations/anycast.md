# Global Anycast Routing

`workerd-operator` supports **single-domain global Anycast routing** across regional POPs:
- **East Coast (`pop-us-east`, `us-east-1`, `role: primary_ingress`)** serves as the Primary Ingress for control-plane operations (Wrangler deploys, gRPC-Web, OAuth logins, Web UI) and serves East Coast Worker traffic locally.
- **West Coast (`pop-us-west`, `us-west-2`, `role: edge`)** serves West Coast Worker traffic locally and acts as a hot failover target for both Worker data plane and control plane if East Coast becomes unreachable.

---

## Architecture

```text
                           Single Global Domain
                  edge.workerd.local  /  *.edge.workerd.local
                  Anycast VIPs: 198.51.100.10, 203.0.113.10
                                     │
                 ┌───────────────────┴───────────────────┐
                 │    Anycast Edge Layer (BGP / Router)   │
                 │  • Control Plane (/client/v4, /grpc,   │
                 │    /oauth2, /api/v1, UI) -> East POP   │
                 │  • Workers (/w/*, custom domains &     │
                 │    routes) -> Nearest Healthy POP      │
                 │  • Automatic Cross-Coast Failover      │
                 └─────────┬───────────────────┬─────────┘
                           │                   │
       ┌───────────────────▼──────┐     ┌──────▼───────────────────┐
       │  US East Coast (Virginia)│     │  US West Coast (Oregon)  │
       │  pop-us-east / us-east-1 │     │  pop-us-west / us-west-2 │
       │  Role: primary_ingress   │     │  Role: edge              │
       │  Priority: 100           │◄───►│  Priority: 90            │
       │  api + rpc + workerd     │ WAN │  api + rpc + workerd     │
       └──────────────────────────┘     └──────────────────────────┘
```

### Routing Rules (`cmd/anycast-router`)

1. **Control Plane (`/client/v4/*`, `/grpc/*`, `/oauth2/*`, `/auth/*`, `/api/v1/*`, `/ws/*`, Web UI `/`):** Routed to the `primary_ingress` POP by default, failing over automatically to the lowest-RTT healthy POP if Primary Ingress is down.
2. **Worker Data Plane (Custom Domains, Wildcard Custom Routes, `<worker>.<ANYCAST_DOMAIN>`, `/w/:worker/*`):** Routed to the nearest healthy POP in order:
   1. Explicit `X-Anycast-POP` header or `?pop=` query override
   2. `X-Client-Region` / `X-Client-Coast` geo-affinity
   3. Client IP CIDR affinity (`X-Forwarded-For` / `RemoteAddr`)
   4. Lowest measured RTT healthy POP
3. **Active Health Checks:** Probes every POP's `/api/v1/health` and `workerd` listener every `2000ms` (`ANYCAST_HEALTH_INTERVAL_MS`), plus immediate on-the-fly transport failover if an upstream drops mid-request.

### Response Telemetry Headers

Every response served through `anycast-router` includes:

| Header | Example | Meaning |
| --- | --- | --- |
| `X-Anycast-IP` | `198.51.100.10` | Advertised Anycast VIP handling the request |
| `X-Served-By-POP` | `pop-us-west` | POP that executed the request |
| `X-POP-Region` | `us-west-2` | Region of the serving POP |
| `X-Ingress-Role` | `edge` | `primary_ingress` or `edge` |
| `X-Anycast-Failover` | `false` / `true` | `true` when traffic failed over to a backup coast |
| `X-Edge-RTT-Ms` | `3` | Measured upstream backend latency in ms |

---

## Local East + West Stack & Failover Demo

Spin up the complete local East + West stack (`deploy/multi-pop/docker-compose.east-west.yml`):

```bash
make east-west-up
make east-west-verify
```

Route to East Coast vs West Coast using the exact same domain:

```bash
# East Coast
curl -i -H "Host: showcase.edge.workerd.local" \
        -H "X-Client-Region: us-east-1" \
        http://localhost:8787/bindings/all

# West Coast
curl -i -H "Host: showcase.edge.workerd.local" \
        -H "X-Client-Region: us-west-2" \
        http://localhost:8787/bindings/all
```

Simulate an East Coast outage and observe automatic failover to West Coast:

```bash
docker compose -f deploy/multi-pop/docker-compose.east-west.yml stop api-east workerd-east

curl -i -H "Host: showcase.edge.workerd.local" \
        -H "X-Client-Region: us-east-1" \
        http://localhost:8787/bindings/all
# -> X-Served-By-POP: pop-us-west, X-Anycast-Failover: true

# Restore East Coast:
docker compose -f deploy/multi-pop/docker-compose.east-west.yml start api-east workerd-east
```

Inspect live Anycast status at `GET http://localhost:8787/anycast/status` or via gRPC-Web `ClusterService/GetAnycastStatus`.

---

## Production Kubernetes BGP Anycast Manifests

Production-ready manifests are provided in `deploy/anycast/`:

### MetalLB BGP + BFD Anycast (Bare-Metal / Private Cloud)

```bash
kubectl apply -f deploy/anycast/metallb-bgp-anycast.yaml
```

Configures:
- `IPAddressPool` (`workerd-anycast-vips`) advertising shared `/32` VIPs (`198.51.100.10/32`, `203.0.113.10/32`)
- `BGPPeer` + `BFDProfile` (`300ms x 3` for sub-second BGP withdrawal on POP outage)
- `BGPAdvertisement` matching Services labeled `anycast.workerd.io/enabled: "true"`

### Cilium BGP Control Plane Anycast

For clusters running Cilium >= 1.16 with `bgpControlPlane.enabled=true`:

```bash
kubectl apply -f deploy/anycast/cilium-bgp-anycast.yaml
```

### ExternalDNS & Cloud GeoDNS Wildcard Ingress

For managed cloud clusters (AKS, EKS, GKE) without bare-metal BGP peering:

```bash
kubectl apply -f deploy/anycast/external-dns-geodns.yaml
```

Pair with the pre-configured East Coast Primary Ingress (`deploy/anycast/values-us-east-ingress.yaml`) and West Coast Edge POP (`deploy/anycast/values-us-west-edge.yaml`) Helm value files.
