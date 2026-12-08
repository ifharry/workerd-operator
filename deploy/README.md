# `deploy/` — Kubernetes Manifests, CRDs, Helm Chart & Dockerfiles

Contains:
- `crds/` — OpenAPI v3 validated CRD YAMLs for `workers.workerd.io`, `custombindings.workerd.io`, `workerdclusters.workerd.io`
- `manifests/` — Namespace (`workerd-system`), RBAC, Deployments, Services, and default `CustomBinding` CRs
- `helm/workerd-operator/` — Helm chart for Kubernetes / AKS deployment
- `docker/` — Multi-stage Dockerfiles (`Dockerfile.rpc`, `Dockerfile.operator`, `Dockerfile.api`)
- `docker-compose.yml` — Local dev stack

Contracts: see `../docs/PROTOCOL.md` and `../docs/ARCHITECTURE.md`.
