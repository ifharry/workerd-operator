#!/usr/bin/env bash
set -euo pipefail

# One-command Multi-POP orchestrator for workerd-operator.
#
# Usage:
#   ./scripts/spin-up-pops.sh up                  # Spin up 3 federated POPs locally (pop-iad, pop-lhr, pop-nrt)
#   ./scripts/spin-up-pops.sh status              # Print live federation & leader status for all 3 local POPs
#   ./scripts/spin-up-pops.sh down                # Tear down the 3 local POPs cleanly
#   ./scripts/spin-up-pops.sh k8s-values [dir]    # Generate ready-to-apply Helm values for 3 real K8s POP clusters

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMPOSE_FILE="${REPO_ROOT}/deploy/multi-pop/docker-compose.multi-pop.yml"

CMD="${1:-up}"

case "${CMD}" in
  up)
    echo "==> Spinning up 3 federated POPs (pop-iad :8787, pop-lhr :8788, pop-nrt :8789)..."
    docker compose -f "${COMPOSE_FILE}" up -d --build
    echo "==> Waiting for POP API endpoints..."
    for port in 8787 8788 8789; do
      for _ in $(seq 1 30); do
        if curl -fsS "http://127.0.0.1:${port}/api/v1/health" >/dev/null 2>&1; then
          break
        fi
        sleep 1
      done
    done
    echo ""
    echo "3-POP Federated Cluster is READY!"
    echo "  POP 1 (pop-iad / us-east, priority 100):      http://localhost:8787/"
    echo "  POP 2 (pop-lhr / eu-west, priority 90):       http://localhost:8788/"
    echo "  POP 3 (pop-nrt / ap-northeast, priority 80):  http://localhost:8789/"
    echo ""
    echo "Check live leader election & federation status:"
    echo "  ./scripts/spin-up-pops.sh status"
    ;;

  status)
    for entry in "pop-iad:8787" "pop-lhr:8788" "pop-nrt:8789"; do
      name="${entry%%:*}"
      port="${entry##*:}"
      echo "=== ${name} (http://127.0.0.1:${port}) ==="
      curl -fsS "http://127.0.0.1:${port}/api/v1/pop/status" 2>/dev/null || echo '{"error":"unreachable"}'
      echo ""
    done
    ;;

  down)
    echo "==> Tearing down 3-POP local cluster..."
    docker compose -f "${COMPOSE_FILE}" down -v
    echo "==> Cleanly stopped."
    ;;

  k8s-values)
    OUT_DIR="${2:-${REPO_ROOT}/deploy/multi-pop/generated}"
    DOMAIN="${BASE_DOMAIN:-workers.example.com}"
    FED_SECRET="${FEDERATION_SECRET:-$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)}"
    mkdir -p "${OUT_DIR}"

    cat > "${OUT_DIR}/values-pop-iad.yaml" <<EOF
pop:
  id: pop-iad
  region: us-east
  priority: 100
  publicURL: "https://iad.${DOMAIN}"
rpc:
  replicas: 2
operator:
  replicas: 2
  leaderElection:
    enabled: true
api:
  publicBaseURL: "https://iad.${DOMAIN}"
federation:
  enabled: true
  sharedSecret: "${FED_SECRET}"
  syncIntervalSeconds: 5
  leaseDurationSeconds: 15
  peers:
    - id: pop-lhr
      region: eu-west
      endpoint: "https://lhr-rpc.${DOMAIN}"
      priority: 90
    - id: pop-nrt
      region: ap-northeast
      endpoint: "https://nrt-rpc.${DOMAIN}"
      priority: 80
EOF

    cat > "${OUT_DIR}/values-pop-lhr.yaml" <<EOF
pop:
  id: pop-lhr
  region: eu-west
  priority: 90
  publicURL: "https://lhr.${DOMAIN}"
rpc:
  replicas: 2
operator:
  replicas: 2
  leaderElection:
    enabled: true
api:
  publicBaseURL: "https://lhr.${DOMAIN}"
federation:
  enabled: true
  sharedSecret: "${FED_SECRET}"
  syncIntervalSeconds: 5
  leaseDurationSeconds: 15
  peers:
    - id: pop-iad
      region: us-east
      endpoint: "https://iad-rpc.${DOMAIN}"
      priority: 100
    - id: pop-nrt
      region: ap-northeast
      endpoint: "https://nrt-rpc.${DOMAIN}"
      priority: 80
EOF

    cat > "${OUT_DIR}/values-pop-nrt.yaml" <<EOF
pop:
  id: pop-nrt
  region: ap-northeast
  priority: 80
  publicURL: "https://nrt.${DOMAIN}"
rpc:
  replicas: 2
operator:
  replicas: 2
  leaderElection:
    enabled: true
api:
  publicBaseURL: "https://nrt.${DOMAIN}"
federation:
  enabled: true
  sharedSecret: "${FED_SECRET}"
  syncIntervalSeconds: 5
  leaseDurationSeconds: 15
  peers:
    - id: pop-iad
      region: us-east
      endpoint: "https://iad-rpc.${DOMAIN}"
      priority: 100
    - id: pop-lhr
      region: eu-west
      endpoint: "https://lhr-rpc.${DOMAIN}"
      priority: 90
EOF

    echo "==> Generated 3-POP Kubernetes Helm values in ${OUT_DIR}/:"
    ls -1 "${OUT_DIR}"/values-pop-*.yaml
    echo ""
    echo "Deploy to each Kubernetes cluster:"
    echo "  helm upgrade --install workerd-operator deploy/helm/workerd-operator -n workerd-system --create-namespace --kube-context <iad-ctx> -f ${OUT_DIR}/values-pop-iad.yaml"
    echo "  helm upgrade --install workerd-operator deploy/helm/workerd-operator -n workerd-system --create-namespace --kube-context <lhr-ctx> -f ${OUT_DIR}/values-pop-lhr.yaml"
    echo "  helm upgrade --install workerd-operator deploy/helm/workerd-operator -n workerd-system --create-namespace --kube-context <nrt-ctx> -f ${OUT_DIR}/values-pop-nrt.yaml"
    ;;

  *)
    echo "Usage: $0 {up|status|down|k8s-values [out-dir]}" >&2
    exit 1
    ;;
esac
