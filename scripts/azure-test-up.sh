#!/usr/bin/env bash
set -euo pipefail

# Provision an ephemeral Azure Kubernetes Service (AKS) + ACR test environment
# for workerd-operator, build & push container images, and install the Helm chart.
#
# Safety guarantees:
# - Tags every Azure resource with mandatory ephemeral swarm tags.
# - Writes kubeconfig to an isolated temp file (never mutates ~/.kube/config).
# - Hard-refuses to execute kubectl/helm against the `az-production` context.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

AZ_LOCATION="${AZ_LOCATION:-eastus2}"
RUN_SUFFIX="${RUN_SUFFIX:-$(date +%m%d%H%M)}"
RG_NAME="${RG_NAME:-rg-workerd-op-test-${RUN_SUFFIX}}"
AKS_NAME="${AKS_NAME:-aks-workerd-op-${RUN_SUFFIX}}"
ACR_NAME="${ACR_NAME:-acrworkerdop${RUN_SUFFIX}}"
NODE_COUNT="${NODE_COUNT:-2}"
NODE_VM_SIZE="${NODE_VM_SIZE:-Standard_B2s}"
IMAGE_TAG="${IMAGE_TAG:-test-${RUN_SUFFIX}}"
KUBECONFIG_PATH="${KUBECONFIG_PATH:-/tmp/workerd-operator-aks-${RUN_SUFFIX}.kubeconfig}"
NAMESPACE="${NAMESPACE:-workerd-system}"
API_TOKEN="${API_TOKEN:-workerd-aks-token-${RUN_SUFFIX}}"
RPC_AUTH_TOKEN="${RPC_AUTH_TOKEN:-workerd-rpc-token-${RUN_SUFFIX}}"

MANDATORY_TAGS=(
  "project=workerd-operator"
  "owner=harry"
  "ephemeral=true"
  "managed-by=swarm"
  "env=test"
)

guard_not_production() {
  local ctx="${1:-}"
  if [[ -z "${ctx}" || "${ctx}" == *"az-production"* || "${ctx}" == *"prod"* ]]; then
    echo "FATAL: Refusing to operate on forbidden/production kube context: '${ctx}'" >&2
    exit 1
  fi
  if [[ "${ctx}" != "${AKS_NAME}" ]]; then
    echo "FATAL: Expected kube context '${AKS_NAME}', got '${ctx}'. Aborting for safety." >&2
    exit 1
  fi
}

echo "==> Checking Azure CLI authentication (read-only)..."
az account show --query '{subscription:name, id:id, state:state}' -o table

# Refuse if default kubectl context is being accidentally relied upon
if [[ "${KUBECONFIG:-}" == "${HOME}/.kube/config" ]]; then
  echo "FATAL: KUBECONFIG points to default ~/.kube/config. Unset KUBECONFIG or let this script manage an isolated file." >&2
  exit 1
fi

echo "==> Creating ephemeral Resource Group: ${RG_NAME} in ${AZ_LOCATION}"
az group create \
  --name "${RG_NAME}" \
  --location "${AZ_LOCATION}" \
  --tags "${MANDATORY_TAGS[@]}" \
  -o table

echo "==> Creating ephemeral Azure Container Registry: ${ACR_NAME}"
az acr create \
  --resource-group "${RG_NAME}" \
  --name "${ACR_NAME}" \
  --sku Basic \
  --location "${AZ_LOCATION}" \
  --tags "${MANDATORY_TAGS[@]}" \
  -o table

ACR_LOGIN_SERVER="$(az acr show --resource-group "${RG_NAME}" --name "${ACR_NAME}" --query loginServer -o tsv)"
echo "==> ACR Login Server: ${ACR_LOGIN_SERVER}"

echo "==> Creating ephemeral AKS cluster: ${AKS_NAME} (${NODE_COUNT}x ${NODE_VM_SIZE})"
az aks create \
  --resource-group "${RG_NAME}" \
  --name "${AKS_NAME}" \
  --location "${AZ_LOCATION}" \
  --node-count "${NODE_COUNT}" \
  --node-vm-size "${NODE_VM_SIZE}" \
  --generate-ssh-keys \
  --attach-acr "${ACR_NAME}" \
  --tags "${MANDATORY_TAGS[@]}" \
  -o table

echo "==> Fetching AKS credentials into isolated kubeconfig: ${KUBECONFIG_PATH}"
rm -f "${KUBECONFIG_PATH}"
az aks get-credentials \
  --resource-group "${RG_NAME}" \
  --name "${AKS_NAME}" \
  --file "${KUBECONFIG_PATH}" \
  --overwrite-existing
chmod 600 "${KUBECONFIG_PATH}"

export KUBECONFIG="${KUBECONFIG_PATH}"
CURRENT_CTX="$(kubectl config current-context)"
guard_not_production "${CURRENT_CTX}"
echo "==> Verified isolated kube context: ${CURRENT_CTX}"

echo "==> Logging into ACR and building/pushing images (${IMAGE_TAG})..."
az acr login --name "${ACR_NAME}"

docker build -f "${REPO_ROOT}/deploy/docker/Dockerfile.rpc" \
  -t "${ACR_LOGIN_SERVER}/workerd-operator/rpc:${IMAGE_TAG}" "${REPO_ROOT}"
docker push "${ACR_LOGIN_SERVER}/workerd-operator/rpc:${IMAGE_TAG}"

docker build -f "${REPO_ROOT}/deploy/docker/Dockerfile.operator" \
  -t "${ACR_LOGIN_SERVER}/workerd-operator/operator:${IMAGE_TAG}" "${REPO_ROOT}"
docker push "${ACR_LOGIN_SERVER}/workerd-operator/operator:${IMAGE_TAG}"

docker build -f "${REPO_ROOT}/deploy/docker/Dockerfile.api" \
  -t "${ACR_LOGIN_SERVER}/workerd-operator/api:${IMAGE_TAG}" "${REPO_ROOT}"
docker push "${ACR_LOGIN_SERVER}/workerd-operator/api:${IMAGE_TAG}"

echo "==> Installing workerd-operator via Helm into namespace ${NAMESPACE}..."
guard_not_production "$(kubectl config current-context)"

helm upgrade --install workerd-operator "${REPO_ROOT}/deploy/helm/workerd-operator" \
  --namespace "${NAMESPACE}" \
  --create-namespace \
  --set global.imagePullPolicy=Always \
  --set rpc.image.repository="${ACR_LOGIN_SERVER}/workerd-operator/rpc" \
  --set rpc.image.tag="${IMAGE_TAG}" \
  --set operator.image.repository="${ACR_LOGIN_SERVER}/workerd-operator/operator" \
  --set operator.image.tag="${IMAGE_TAG}" \
  --set api.image.repository="${ACR_LOGIN_SERVER}/workerd-operator/api" \
  --set api.image.tag="${IMAGE_TAG}" \
  --set auth.apiToken="${API_TOKEN}" \
  --set auth.rpcAuthToken="${RPC_AUTH_TOKEN}" \
  --wait --timeout 5m

echo "==> Waiting for LoadBalancer IP..."
EXTERNAL_IP=""
for _ in $(seq 1 30); do
  EXTERNAL_IP="$(kubectl -n "${NAMESPACE}" get svc workerd-operator-api -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  if [[ -n "${EXTERNAL_IP}" ]]; then
    break
  fi
  sleep 5
done

if [[ -n "${EXTERNAL_IP}" ]]; then
  echo "==> Updating publicBaseURL to http://${EXTERNAL_IP}"
  helm upgrade workerd-operator "${REPO_ROOT}/deploy/helm/workerd-operator" \
    --namespace "${NAMESPACE}" \
    --reuse-values \
    --set api.publicBaseURL="http://${EXTERNAL_IP}" \
    --wait --timeout 2m
fi

STATE_FILE="/tmp/workerd-operator-aks-state.env"
cat > "${STATE_FILE}" <<EOF
RG_NAME=${RG_NAME}
AKS_NAME=${AKS_NAME}
ACR_NAME=${ACR_NAME}
ACR_LOGIN_SERVER=${ACR_LOGIN_SERVER}
KUBECONFIG_PATH=${KUBECONFIG_PATH}
NAMESPACE=${NAMESPACE}
EXTERNAL_IP=${EXTERNAL_IP}
API_TOKEN=${API_TOKEN}
EOF

echo ""
echo "=================================================================="
echo "Ephemeral AKS test cluster is READY!"
echo "State saved to: ${STATE_FILE}"
echo "------------------------------------------------------------------"
echo "export KUBECONFIG=\"${KUBECONFIG_PATH}\""
if [[ -n "${EXTERNAL_IP}" ]]; then
  echo "export CLOUDFLARE_API_BASE_URL=\"http://${EXTERNAL_IP}/client/v4\""
  echo "Web UI: http://${EXTERNAL_IP}/"
fi
echo "export CLOUDFLARE_API_TOKEN=\"${API_TOKEN}\""
echo "export CLOUDFLARE_ACCOUNT_ID=\"default\""
echo "export WRANGLER_SEND_METRICS=false"
echo "export WRANGLER_DISABLE_EXPERIMENTAL_WARNING=1"
echo ""
echo "Teardown when finished:"
echo "  ${REPO_ROOT}/scripts/azure-test-down.sh ${RG_NAME}"
echo "=================================================================="
