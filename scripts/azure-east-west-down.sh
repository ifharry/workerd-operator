#!/usr/bin/env bash
set -euo pipefail

# Safely tear down the ephemeral East + West Coast AKS Resource Group created by
# scripts/azure-east-west-up.sh and verify 0 tagged resources remain.
#
# Safety guarantees:
# - Refuses any RG containing "prod".
# - Verifies ALL mandatory ephemeral swarm tags before deletion.
# - Removes only /tmp/workerd-east.kubeconfig, /tmp/workerd-west.kubeconfig, and state file.

STATE_FILE="${STATE_FILE:-/tmp/workerd-east-west-aks-state.env}"
RG_NAME="${1:-}"
EAST_KUBECONFIG="${EAST_KUBECONFIG:-/tmp/workerd-east.kubeconfig}"
WEST_KUBECONFIG="${WEST_KUBECONFIG:-/tmp/workerd-west.kubeconfig}"

if [[ -z "${RG_NAME}" && -f "${STATE_FILE}" ]]; then
  # shellcheck disable=SC1090
  source "${STATE_FILE}"
fi

if [[ -z "${RG_NAME}" ]]; then
  echo "Usage: $0 <resource-group-name>" >&2
  echo "Or run after azure-east-west-up.sh (reads ${STATE_FILE})." >&2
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

for kf in "${EAST_KUBECONFIG}" "${WEST_KUBECONFIG}"; do
  if [[ -n "${kf}" && "${kf}" == /tmp/* && -f "${kf}" ]]; then
    rm -f "${kf}"
    echo "==> Removed isolated kubeconfig: ${kf}"
  fi
done

if [[ -f "${STATE_FILE}" ]]; then
  rm -f "${STATE_FILE}"
  echo "==> Removed state file: ${STATE_FILE}"
fi

echo "==> Verifying remaining Azure resources tagged project=workerd-operator..."
REMAINING="$(az resource list --tag project=workerd-operator --query 'length(@)' -o tsv 2>/dev/null || echo "unknown")"
echo "  Remaining tagged resources: ${REMAINING}"
if [[ "${REMAINING}" != "0" ]]; then
  echo "WARNING: Expected 0 remaining resources tagged project=workerd-operator, found ${REMAINING}:" >&2
  az resource list --tag project=workerd-operator -o table >&2 || true
  exit 1
fi

echo "==> Ephemeral East + West Azure environment '${RG_NAME}' cleanly deleted (0 remaining resources)."
