#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

SUBSCRIPTION="${AZURE_SUBSCRIPTION:-}"
RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"
CLUSTER_NAME="${AKS_CLUSTER_NAME:-railaksdemo-aks}"
CONFIRM_RG=""
WAIT_DELETE="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --confirm-delete) CONFIRM_RG="$2"; shift 2 ;;
    --wait) WAIT_DELETE="true"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$SUBSCRIPTION" ]] && az account set --subscription "$SUBSCRIPTION"
ACTIVE_SUB="$(az account show --query name -o tsv 2>/dev/null)"

echo "=== [cleanup] Target Resource Group Deletion ==="
echo "  Subscription   : ${ACTIVE_SUB}"
echo "  Resource Group : ${RESOURCE_GROUP}"

if [[ "$CONFIRM_RG" != "$RESOURCE_GROUP" ]]; then
  read -r -p "Type the exact resource group name '${RESOURCE_GROUP}' to confirm permanent deletion: " typed
  if [[ "$typed" != "$RESOURCE_GROUP" ]]; then
    echo "Confirmation did not match '${RESOURCE_GROUP}'. Aborting without changes." >&2
    exit 1
  fi
fi

if [[ "$(az group exists --name "$RESOURCE_GROUP" 2>/dev/null)" != "true" ]]; then
  echo "Resource group '${RESOURCE_GROUP}' does not exist; nothing to delete."
  exit 0
fi

DELETE_ARGS=(group delete --name "$RESOURCE_GROUP" --yes)
if [[ "$WAIT_DELETE" != "true" ]]; then
  DELETE_ARGS+=(--no-wait)
fi

az "${DELETE_ARGS[@]}"
kubectl config delete-context "$CLUSTER_NAME" >/dev/null 2>&1 || true
kubectl config delete-cluster "$CLUSTER_NAME" >/dev/null 2>&1 || true

echo "=== [cleanup] Deletion initiated for resource group '${RESOURCE_GROUP}' ==="

