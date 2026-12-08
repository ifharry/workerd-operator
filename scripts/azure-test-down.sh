#!/usr/bin/env bash
set -euo pipefail

# Safely tear down an ephemeral AKS test Resource Group created by azure-test-up.sh.
#
# Safety guarantees:
# - Verifies the target Resource Group carries ALL 4 mandatory ephemeral swarm tags
#   (project=workerd-operator, owner=harry, ephemeral=true, managed-by=swarm) before deleting.
# - Never touches `az-production` or ~/.kube/config.

STATE_FILE="/tmp/workerd-operator-aks-state.env"
RG_NAME="${1:-}"
KUBECONFIG_PATH="${KUBECONFIG_PATH:-}"

if [[ -z "${RG_NAME}" && -f "${STATE_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${STATE_FILE}"
fi

if [[ -z "${RG_NAME}" ]]; then
  echo "Usage: $0 <resource-group-name>" >&2
  echo "Or run after azure-test-up.sh (reads ${STATE_FILE})." >&2
  exit 1
fi

if [[ "${RG_NAME}" == *"prod"* ]]; then
  echo "FATAL: Refusing to delete a resource group containing 'prod': ${RG_NAME}" >&2
  exit 1
fi

echo "==> Inspecting tags on Resource Group: ${RG_NAME}"
TAG_PROJECT="$(az group show --name "${RG_NAME}" --query 'tags.project' -o tsv 2>/dev/null || true)"
TAG_OWNER="$(az group show --name "${RG_NAME}" --query 'tags.owner' -o tsv 2>/dev/null || true)"
TAG_EPHEMERAL="$(az group show --name "${RG_NAME}" --query 'tags.ephemeral' -o tsv 2>/dev/null || true)"
TAG_MANAGED="$(az group show --name "${RG_NAME}" --query 'tags."managed-by"' -o tsv 2>/dev/null || true)"

if [[ "${TAG_PROJECT}" != "workerd-operator" || "${TAG_OWNER}" != "harry" || "${TAG_EPHEMERAL}" != "true" || "${TAG_MANAGED}" != "swarm" ]]; then
  echo "FATAL: Resource Group '${RG_NAME}' is missing mandatory ephemeral tags!" >&2
  echo "  Found: project='${TAG_PROJECT}' owner='${TAG_OWNER}' ephemeral='${TAG_EPHEMERAL}' managed-by='${TAG_MANAGED}'" >&2
  echo "  Expected: project=workerd-operator owner=harry ephemeral=true managed-by=swarm" >&2
  exit 1
fi

echo "==> Verified ephemeral swarm tags on '${RG_NAME}'. Deleting Resource Group..."
az group delete --name "${RG_NAME}" --yes

if [[ -n "${KUBECONFIG_PATH}" && "${KUBECONFIG_PATH}" == /tmp/* && -f "${KUBECONFIG_PATH}" ]]; then
  rm -f "${KUBECONFIG_PATH}"
  echo "==> Removed isolated kubeconfig: ${KUBECONFIG_PATH}"
fi

if [[ -f "${STATE_FILE}" ]]; then
  rm -f "${STATE_FILE}"
  echo "==> Removed state file: ${STATE_FILE}"
fi

echo "==> Ephemeral Azure test environment '${RG_NAME}' cleanly deleted."
