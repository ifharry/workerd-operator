#!/usr/bin/env bash
set -euo pipefail

# Provision TWO BRAND-NEW ephemeral Azure Kubernetes Service (AKS) clusters in a
# single tagged Resource Group (one East Coast in `eastus2` as Primary Ingress,
# one West Coast in `westus2` as Edge POP), build & push images to a shared ACR,
# deploy workerd-operator via Helm to both clusters, and wire real transcontinental
# East <-> West federation + Anycast ingress!
#
# Safety guarantees:
# - NEVER touches any pre-existing cluster (explicitly refuses `az-production`, `*prod*`, or ~/.kube/config).
# - Writes strictly isolated kubeconfigs to /tmp/workerd-east.kubeconfig and /tmp/workerd-west.kubeconfig.
# - Tags every Azure resource with:
#     project=workerd-operator owner=harry ephemeral=true managed-by=swarm env=test

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

RUN_SUFFIX="${RUN_SUFFIX:-$(date +%m%d%H%M)}"
EAST_LOCATION="${EAST_LOCATION:-eastus2}"
WEST_LOCATION="${WEST_LOCATION:-westus2}"
RG_NAME="${RG_NAME:-rg-workerd-ew-${RUN_SUFFIX}}"
ACR_NAME="${ACR_NAME:-acrworkerdew${RUN_SUFFIX}}"
AKS_EAST_NAME="${AKS_EAST_NAME:-aks-workerd-east-${RUN_SUFFIX}}"
AKS_WEST_NAME="${AKS_WEST_NAME:-aks-workerd-west-${RUN_SUFFIX}}"
NODE_COUNT="${NODE_COUNT:-1}"
NODE_VM_SIZE="${NODE_VM_SIZE:-Standard_D2s_v3}"
IMAGE_TAG="${IMAGE_TAG:-ew-${RUN_SUFFIX}}"
NAMESPACE="${NAMESPACE:-workerd-system}"

EAST_KUBECONFIG="${EAST_KUBECONFIG:-/tmp/workerd-east.kubeconfig}"
WEST_KUBECONFIG="${WEST_KUBECONFIG:-/tmp/workerd-west.kubeconfig}"
STATE_FILE="${STATE_FILE:-/tmp/workerd-east-west-aks-state.env}"

API_TOKEN="${API_TOKEN:-workerd-ew-token-${RUN_SUFFIX}}"
RPC_AUTH_TOKEN="${RPC_AUTH_TOKEN:-workerd-ew-rpc-${RUN_SUFFIX}}"
FEDERATION_SECRET="${FEDERATION_SECRET:-workerd-ew-fed-${RUN_SUFFIX}}"
SINGLE_DOMAIN="${SINGLE_DOMAIN:-edge.workerd.local}"
BRAND_NAME="${BRAND_NAME:-Workerd Cloud}"

MANDATORY_TAGS=(
  "project=workerd-operator"
  "owner=harry"
  "ephemeral=true"
  "managed-by=swarm"
  "env=test"
)

guard_kube_context() {
  local kubeconfig_file="$1"
  local expected_ctx="$2"
  if [[ "${kubeconfig_file}" == "${HOME}/.kube/config" || "${kubeconfig_file}" != /tmp/* ]]; then
    echo "FATAL: Refusing non-isolated kubeconfig path: '${kubeconfig_file}'" >&2
    exit 1
  fi
  local ctx
  ctx="$(KUBECONFIG="${kubeconfig_file}" kubectl config current-context)"
  if [[ -z "${ctx}" || "${ctx}" == *"az-production"* || "${ctx}" == *"prod"* ]]; then
    echo "FATAL: Refusing to operate on forbidden/production kube context: '${ctx}'" >&2
    exit 1
  fi
  if [[ "${ctx}" != "${expected_ctx}" ]]; then
    echo "FATAL: Expected kube context '${expected_ctx}', got '${ctx}'. Aborting." >&2
    exit 1
  fi
}

wait_for_lb_ip() {
  local kubeconfig_file="$1"
  local svc_name="$2"
  local ip=""
  for _ in $(seq 1 40); do
    ip="$(KUBECONFIG="${kubeconfig_file}" kubectl -n "${NAMESPACE}" get svc "${svc_name}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [[ -n "${ip}" ]]; then
      echo "${ip}"
      return 0
    fi
    sleep 5
  done
  echo ""
  return 1
}

if [[ "${KUBECONFIG:-}" == "${HOME}/.kube/config" ]]; then
  echo "FATAL: Unset KUBECONFIG pointing to ~/.kube/config before running this script." >&2
  exit 1
fi

echo "==> Checking Azure CLI subscription (read-only)..."
az account show --query '{subscription:name, id:id, state:state}' -o table

echo "==> Creating ephemeral Resource Group '${RG_NAME}' in ${EAST_LOCATION}..."
az group create \
  --name "${RG_NAME}" \
  --location "${EAST_LOCATION}" \
  --tags "${MANDATORY_TAGS[@]}" \
  -o table

echo "==> Creating shared ephemeral ACR '${ACR_NAME}'..."
az acr create \
  --resource-group "${RG_NAME}" \
  --name "${ACR_NAME}" \
  --sku Basic \
  --location "${EAST_LOCATION}" \
  --tags "${MANDATORY_TAGS[@]}" \
  -o table

ACR_LOGIN_SERVER="$(az acr show --resource-group "${RG_NAME}" --name "${ACR_NAME}" --query loginServer -o tsv)"
echo "==> ACR Login Server: ${ACR_LOGIN_SERVER}"

echo "==> Provisioning BRAND-NEW East Coast AKS (${AKS_EAST_NAME} in ${EAST_LOCATION}) & West Coast AKS (${AKS_WEST_NAME} in ${WEST_LOCATION}) in parallel..."
# Note: Azure CLI rejects `--attach-acr` combined with `--no-wait` when managed identity is enabled,
# so we run the two `az aks create --attach-acr` calls concurrently as background shell jobs.
az aks create \
  --resource-group "${RG_NAME}" \
  --name "${AKS_EAST_NAME}" \
  --location "${EAST_LOCATION}" \
  --node-count "${NODE_COUNT}" \
  --node-vm-size "${NODE_VM_SIZE}" \
  --generate-ssh-keys \
  --attach-acr "${ACR_NAME}" \
  --tags "${MANDATORY_TAGS[@]}" coast=east pop=pop-us-east role=primary_ingress \
  -o none &
EAST_AKS_PID=$!

az aks create \
  --resource-group "${RG_NAME}" \
  --name "${AKS_WEST_NAME}" \
  --location "${WEST_LOCATION}" \
  --node-count "${NODE_COUNT}" \
  --node-vm-size "${NODE_VM_SIZE}" \
  --generate-ssh-keys \
  --attach-acr "${ACR_NAME}" \
  --tags "${MANDATORY_TAGS[@]}" coast=west pop=pop-us-west role=edge \
  -o none &
WEST_AKS_PID=$!

echo "==> Building & pushing container images to ${ACR_LOGIN_SERVER} while AKS clusters provision..."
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

docker build -f "${REPO_ROOT}/deploy/docker/Dockerfile.anycast" \
  -t "${ACR_LOGIN_SERVER}/workerd-operator/anycast-router:${IMAGE_TAG}" "${REPO_ROOT}"
docker push "${ACR_LOGIN_SERVER}/workerd-operator/anycast-router:${IMAGE_TAG}"

echo "==> Waiting for both brand-new AKS clusters to finish provisioning..."
wait "${EAST_AKS_PID}"
wait "${WEST_AKS_PID}"

echo "==> Fetching isolated kubeconfigs (${EAST_KUBECONFIG}, ${WEST_KUBECONFIG})..."
rm -f "${EAST_KUBECONFIG}" "${WEST_KUBECONFIG}"
az aks get-credentials --resource-group "${RG_NAME}" --name "${AKS_EAST_NAME}" --file "${EAST_KUBECONFIG}" --overwrite-existing
az aks get-credentials --resource-group "${RG_NAME}" --name "${AKS_WEST_NAME}" --file "${WEST_KUBECONFIG}" --overwrite-existing
chmod 600 "${EAST_KUBECONFIG}" "${WEST_KUBECONFIG}"

guard_kube_context "${EAST_KUBECONFIG}" "${AKS_EAST_NAME}"
guard_kube_context "${WEST_KUBECONFIG}" "${AKS_WEST_NAME}"
echo "==> Verified isolated kube contexts: ${AKS_EAST_NAME} & ${AKS_WEST_NAME}"

COMMON_HELM_ARGS=(
  --namespace "${NAMESPACE}"
  --create-namespace
  --set global.imagePullPolicy=Always
  --set rpc.replicas=2
  --set rpc.image.repository="${ACR_LOGIN_SERVER}/workerd-operator/rpc"
  --set rpc.image.tag="${IMAGE_TAG}"
  --set operator.image.repository="${ACR_LOGIN_SERVER}/workerd-operator/operator"
  --set operator.image.tag="${IMAGE_TAG}"
  --set api.image.repository="${ACR_LOGIN_SERVER}/workerd-operator/api"
  --set api.image.tag="${IMAGE_TAG}"
  --set auth.apiToken="${API_TOKEN}"
  --set auth.rpcAuthToken="${RPC_AUTH_TOKEN}"
  --set federation.enabled=true
  --set federation.sharedSecret="${FEDERATION_SECRET}"
  --set branding.companyName="${BRAND_NAME}"
  --set branding.primaryDomain="${SINGLE_DOMAIN}"
  --set anycast.enabled=true
  --set anycast.singleDomain="${SINGLE_DOMAIN}"
  --set rpc.federationService.type=LoadBalancer
)

echo "==> Step 1/2: Installing workerd-operator on East Coast (${AKS_EAST_NAME}) & West Coast (${AKS_WEST_NAME})..."
KUBECONFIG="${EAST_KUBECONFIG}" helm upgrade --install workerd-operator "${REPO_ROOT}/deploy/helm/workerd-operator" \
  -f "${REPO_ROOT}/deploy/anycast/values-us-east-ingress.yaml" \
  "${COMMON_HELM_ARGS[@]}" \
  --set pop.id=pop-us-east \
  --set pop.region="${EAST_LOCATION}" \
  --set pop.coast=east \
  --set pop.priority=100 \
  --set anycast.role=primary_ingress \
  --wait --timeout 5m

KUBECONFIG="${WEST_KUBECONFIG}" helm upgrade --install workerd-operator "${REPO_ROOT}/deploy/helm/workerd-operator" \
  -f "${REPO_ROOT}/deploy/anycast/values-us-west-edge.yaml" \
  "${COMMON_HELM_ARGS[@]}" \
  --set pop.id=pop-us-west \
  --set pop.region="${WEST_LOCATION}" \
  --set pop.coast=west \
  --set pop.priority=90 \
  --set anycast.role=edge \
  --wait --timeout 5m

echo "==> Waiting for Azure LoadBalancer IPs on both coasts..."
EAST_API_IP="$(wait_for_lb_ip "${EAST_KUBECONFIG}" "workerd-operator-api")"
WEST_API_IP="$(wait_for_lb_ip "${WEST_KUBECONFIG}" "workerd-operator-api")"
EAST_RPC_IP="$(wait_for_lb_ip "${EAST_KUBECONFIG}" "workerd-operator-rpc-federation")"
WEST_RPC_IP="$(wait_for_lb_ip "${WEST_KUBECONFIG}" "workerd-operator-rpc-federation")"

echo "  East Coast API LB: http://${EAST_API_IP}  | Federation RPC LB: http://${EAST_RPC_IP}:8081"
echo "  West Coast API LB: http://${WEST_API_IP}  | Federation RPC LB: http://${WEST_RPC_IP}:8081"

echo "==> Step 2/2: Wiring live transcontinental East <-> West Federation Peers & Cluster APIs..."
guard_kube_context "${EAST_KUBECONFIG}" "${AKS_EAST_NAME}"
KUBECONFIG="${EAST_KUBECONFIG}" helm upgrade workerd-operator "${REPO_ROOT}/deploy/helm/workerd-operator" \
  --namespace "${NAMESPACE}" \
  --reuse-values \
  --set api.publicBaseURL="http://${EAST_API_IP}" \
  --set pop.publicURL="http://${EAST_API_IP}" \
  --set "anycast.vips={${EAST_API_IP},${WEST_API_IP}}" \
  --set "api.clusterPeerAPIs=pop-us-west=http://${WEST_API_IP}" \
  --set "federation.peers[0].id=pop-us-west" \
  --set "federation.peers[0].region=${WEST_LOCATION}" \
  --set "federation.peers[0].endpoint=http://${WEST_RPC_IP}:8081" \
  --set "federation.peers[0].priority=90" \
  --wait --timeout 3m

guard_kube_context "${WEST_KUBECONFIG}" "${AKS_WEST_NAME}"
KUBECONFIG="${WEST_KUBECONFIG}" helm upgrade workerd-operator "${REPO_ROOT}/deploy/helm/workerd-operator" \
  --namespace "${NAMESPACE}" \
  --reuse-values \
  --set api.publicBaseURL="http://${EAST_API_IP}" \
  --set pop.publicURL="http://${WEST_API_IP}" \
  --set "anycast.vips={${EAST_API_IP},${WEST_API_IP}}" \
  --set "api.clusterPeerAPIs=pop-us-east=http://${EAST_API_IP}" \
  --set "federation.peers[0].id=pop-us-east" \
  --set "federation.peers[0].region=${EAST_LOCATION}" \
  --set "federation.peers[0].endpoint=http://${EAST_RPC_IP}:8081" \
  --set "federation.peers[0].priority=100" \
  --wait --timeout 3m

cat > "${STATE_FILE}" <<EOF
RG_NAME=${RG_NAME}
ACR_NAME=${ACR_NAME}
ACR_LOGIN_SERVER=${ACR_LOGIN_SERVER}
AKS_EAST_NAME=${AKS_EAST_NAME}
AKS_WEST_NAME=${AKS_WEST_NAME}
EAST_LOCATION=${EAST_LOCATION}
WEST_LOCATION=${WEST_LOCATION}
EAST_KUBECONFIG=${EAST_KUBECONFIG}
WEST_KUBECONFIG=${WEST_KUBECONFIG}
NAMESPACE=${NAMESPACE}
EAST_API_IP=${EAST_API_IP}
WEST_API_IP=${WEST_API_IP}
EAST_RPC_IP=${EAST_RPC_IP}
WEST_RPC_IP=${WEST_RPC_IP}
API_TOKEN=${API_TOKEN}
EOF

echo ""
echo "========================================================================="
echo "Brand-New East Coast (${EAST_LOCATION}) + West Coast (${WEST_LOCATION}) AKS POPs READY!"
echo "State saved to: ${STATE_FILE}"
echo "-------------------------------------------------------------------------"
echo "  East Coast Primary Ingress (pop-us-east): http://${EAST_API_IP}/"
echo "  West Coast Edge POP        (pop-us-west): http://${WEST_API_IP}/"
echo "  Clusters & Live WAN RTT Matrix:           http://${EAST_API_IP}/api/v1/clusters"
echo ""
echo "  Isolated Kubeconfigs:"
echo "    East: KUBECONFIG=${EAST_KUBECONFIG} kubectl -n ${NAMESPACE} get pods"
echo "    West: KUBECONFIG=${WEST_KUBECONFIG} kubectl -n ${NAMESPACE} get pods"
echo ""
echo "  Teardown (deletes entire tagged RG & verifies 0 remaining resources):"
echo "    ${REPO_ROOT}/scripts/azure-east-west-down.sh ${RG_NAME}"
echo "========================================================================="
