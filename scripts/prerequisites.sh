#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -f "${REPO_ROOT}/.env" ]]; then
  # shellcheck disable=SC1091
  source "${REPO_ROOT}/.env"
fi

SUBSCRIPTION="${AZURE_SUBSCRIPTION:-}"
LOCATION="${AZURE_LOCATION:-swedencentral}"
RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    --location) LOCATION="$2"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

echo "=== [prerequisites] Checking local CLI dependencies ==="
REQUIRED_CMDS=(az kubectl helm kubelogin jq curl python3 shasum)
for cmd in "${REQUIRED_CMDS[@]}"; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Missing required CLI tool: $cmd" >&2
    exit 1
  fi
  echo "  [OK] $cmd ($(command -v "$cmd"))"
done

echo "=== [prerequisites] Checking Azure CLI version (>= 2.86.0 required for AKS Automatic) ==="
AZ_VER="$(az version --query '"azure-cli"' -o tsv 2>/dev/null)"
echo "  Azure CLI version: ${AZ_VER}"
az bicep version

echo "=== [prerequisites] Verifying Azure authentication & subscription context ==="
if [[ -n "$SUBSCRIPTION" ]]; then
  az account set --subscription "$SUBSCRIPTION"
fi

ACTIVE_SUB_NAME="$(az account show --query name -o tsv 2>/dev/null)"
ACTIVE_STATE="$(az account show --query state -o tsv 2>/dev/null)"
echo "  Active subscription name : ${ACTIVE_SUB_NAME}"
echo "  Subscription state       : ${ACTIVE_STATE}"
echo "  Target resource group    : ${RESOURCE_GROUP}"
echo "  Target Azure region      : ${LOCATION}"

if [[ "$ACTIVE_STATE" != "Enabled" ]]; then
  echo "ERROR: Active Azure subscription is not Enabled." >&2
  exit 1
fi

echo "=== [prerequisites] Checking required Azure resource providers ==="
PROVIDERS=(
  Microsoft.ContainerService
  Microsoft.ContainerRegistry
  Microsoft.DBforPostgreSQL
  Microsoft.Storage
  Microsoft.Network
  Microsoft.ManagedIdentity
  Microsoft.Monitor
  Microsoft.Dashboard
  Microsoft.Insights
  Microsoft.AlertsManagement
  Microsoft.OperationalInsights
)
for rp in "${PROVIDERS[@]}"; do
  STATE="$(az provider show --namespace "$rp" --query registrationState -o tsv 2>/dev/null || echo "Unknown")"
  echo "  Provider ${rp}: ${STATE}"
  if [[ "$STATE" != "Registered" ]]; then
    echo "ERROR: Resource provider ${rp} is not Registered (state=${STATE})." >&2
    exit 1
  fi
done

echo "=== [prerequisites] Checking standard VM vCPU quota in ${LOCATION} ==="
az vm list-usage --location "$LOCATION" \
  --query "[?contains(name.value, 'DADSv5') || contains(name.value, 'DSv5') || contains(name.value, 'DDSv5')].{Family:name.localizedValue, Current:currentValue, Limit:limit}" \
  -o table 2>/dev/null

echo "=== [prerequisites] All prerequisite checks PASSED ==="

