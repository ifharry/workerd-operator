# Production Kubernetes Anycast & Single-Domain Manifests

This directory contains production-ready Kubernetes manifests and Helm values for running a **single-domain East Coast + West Coast Anycast `workerd-operator` deployment**:

| File | Purpose |
| --- | --- |
| `metallb-bgp-anycast.yaml` | MetalLB `IPAddressPool`, `BGPPeer`, `BFDProfile`, and `BGPAdvertisement` announcing shared `/32` Anycast VIPs (`198.51.100.10`, `203.0.113.10`) with fast BFD failover. |
| `cilium-bgp-anycast.yaml` | Cilium BGP Control Plane (`CiliumLoadBalancerIPPool`, `CiliumBGPClusterConfig`, `CiliumBGPPeerConfig`, `CiliumBGPAdvertisement`) for native eBPF + BGP Anycast. |
| `external-dns-geodns.yaml` | ExternalDNS & wildcard TLS Ingress (`edge.example.com` + `*.edge.example.com`) for BGP Anycast DNS or Cloud GeoDNS/Latency-Based routing. |
| `values-us-east-ingress.yaml` | Helm values for **East Coast Main Ingress** (`pop-us-east`, `us-east-1`, `primary_ingress`, priority `100`). |
| `values-us-west-edge.yaml` | Helm values for **West Coast Edge POP** (`pop-us-west`, `us-west-2`, `edge`, priority `90`). |

See [docs/ANYCAST.md](../../docs/ANYCAST.md) for architecture diagrams, failover walkthroughs, local Compose testing (`make east-west-up`), and brand-new dual-region Azure AKS provisioning (`make azure-east-west-up`).
