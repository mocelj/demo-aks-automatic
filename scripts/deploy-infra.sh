#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [[ -f "${REPO_ROOT}/.env" ]]; then
  # shellcheck disable=SC1091
  source "${REPO_ROOT}/.env"
fi

SUBSCRIPTION="${AZURE_SUBSCRIPTION:-}"
RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"
LOCATION="${AZURE_LOCATION:-swedencentral}"
NAME_PREFIX="${NAME_PREFIX:-railaksdemo}"
PHASE="2"
ENABLE_MONITORING="false"
AUTO_APPROVE="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --location) LOCATION="$2"; shift 2 ;;
    --name-prefix) NAME_PREFIX="$2"; shift 2 ;;
    --phase) PHASE="$2"; shift 2 ;;
    --enable-monitoring) ENABLE_MONITORING="true"; shift ;;
    --yes|-y) AUTO_APPROVE="true"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [[ -n "$SUBSCRIPTION" ]]; then
  az account set --subscription "$SUBSCRIPTION"
fi

ACTIVE_SUB_NAME="$(az account show --query name -o tsv 2>/dev/null)"
ENABLE_DATA="false"
if [[ "$PHASE" == "3" || "$PHASE" == "full" ]]; then
  ENABLE_DATA="true"
fi

echo "=== [deploy-infra] Planned Azure Infrastructure Deployment ==="
echo "  Subscription        : ${ACTIVE_SUB_NAME}"
echo "  Resource Group      : ${RESOURCE_GROUP}"
echo "  Location            : ${LOCATION}"
echo "  Name Prefix         : ${NAME_PREFIX}"
echo "  Phase / Data Tier   : Phase ${PHASE} (enableDataServices=${ENABLE_DATA})"
echo "  Monitoring Add-on   : ${ENABLE_MONITORING}"

if [[ "$AUTO_APPROVE" != "true" ]]; then
  read -r -p "Proceed with Azure deployment? [y/N] " confirm
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "Deployment cancelled by operator."
    exit 0
  fi
fi

echo "=== [deploy-infra] Ensuring resource group ${RESOURCE_GROUP} exists in ${LOCATION} ==="
az group create \
  --name "$RESOURCE_GROUP" \
  --location "$LOCATION" \
  --tags project=aks-automatic-resilience-demo industry=rail environment=demo \
  -o none 2>/dev/null

ADMIN_PRINCIPAL_ID="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || echo "")"
if [[ -n "$ADMIN_PRINCIPAL_ID" ]]; then
  echo "  Resolved signed-in Entra user object ID for AKS RBAC Cluster Admin role assignment."
fi

SECRETS_DIR="${REPO_ROOT}/secrets"
mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"
DB_PASS_FILE="${SECRETS_DIR}/db-admin-password.txt"

DB_PASSWORD=""
if [[ "$ENABLE_DATA" == "true" ]]; then
  if [[ -s "$DB_PASS_FILE" ]]; then
    DB_PASSWORD="$(cat "$DB_PASS_FILE")"
  else
    DB_PASSWORD="$(python3 -c 'import secrets, string; alphabet = string.ascii_letters + string.digits; print("Rail!" + "".join(secrets.choice(alphabet) for _ in range(24)) + "9a")')"
    printf '%s' "$DB_PASSWORD" > "$DB_PASS_FILE"
    chmod 600 "$DB_PASS_FILE"
  fi
fi

DEPLOY_NAME="rail-aks-auto-phase-${PHASE}-$(date -u +%Y%m%d%H%M%S)"
echo "=== [deploy-infra] Running Bicep deployment (${DEPLOY_NAME}) ==="

az deployment group create \
  --name "$DEPLOY_NAME" \
  --resource-group "$RESOURCE_GROUP" \
  --template-file "${REPO_ROOT}/infrastructure/main.bicep" \
  --parameters \
    location="$LOCATION" \
    namePrefix="$NAME_PREFIX" \
    adminPrincipalId="$ADMIN_PRINCIPAL_ID" \
    enableDataServices="$ENABLE_DATA" \
    enableMonitoring="$ENABLE_MONITORING" \
    dbAdminPassword="$DB_PASSWORD" \
  -o none

echo "=== [deploy-infra] Fetching non-secret deployment outputs ==="
OUTPUTS_JSON="$(az deployment group show --name "$DEPLOY_NAME" --resource-group "$RESOURCE_GROUP" --query properties.outputs -o json 2>/dev/null)"

CLUSTER_NAME="$(echo "$OUTPUTS_JSON" | jq -r '.clusterName.value')"
CLUSTER_SKU="$(echo "$OUTPUTS_JSON" | jq -r '.clusterSkuName.value')"
ACR_NAME="$(echo "$OUTPUTS_JSON" | jq -r '.acrName.value')"
ACR_LOGIN_SERVER="$(echo "$OUTPUTS_JSON" | jq -r '.acrLoginServer.value')"
VNET_NAME="$(echo "$OUTPUTS_JSON" | jq -r '.vnetName.value')"
PG_FQDN="$(echo "$OUTPUTS_JSON" | jq -r '.postgresServerFqdn.value // empty')"
PG_DB="$(echo "$OUTPUTS_JSON" | jq -r '.postgresDatabaseName.value // empty')"
ST_ACCOUNT="$(echo "$OUTPUTS_JSON" | jq -r '.storageAccountName.value // empty')"
ST_SHARE="$(echo "$OUTPUTS_JSON" | jq -r '.storageShareName.value // empty')"
AMW_ID="$(echo "$OUTPUTS_JSON" | jq -r '.monitorWorkspaceId.value // empty')"
PROM_INGEST_URL="$(echo "$OUTPUTS_JSON" | jq -r '.prometheusIngestionUrl.value // empty')"
GRAFANA_ID="$(echo "$OUTPUTS_JSON" | jq -r '.grafanaId.value // empty')"
GRAFANA_URL="$(echo "$OUTPUTS_JSON" | jq -r '.grafanaEndpoint.value // empty')"

if [[ "$ENABLE_MONITORING" == "true" && -n "$AMW_ID" && -n "$GRAFANA_ID" ]]; then
  echo "=== [deploy-infra] Syncing Prebuilt Managed Prometheus Dashboards in Grafana ==="
  az extension add --name amg --only-show-errors 2>/dev/null || true
  az grafana integration monitor add \
    --resource-group "$RESOURCE_GROUP" \
    --name "$(basename "$GRAFANA_ID")" \
    --monitor-name "$(basename "$AMW_ID")" \
    --monitor-rg-name "$RESOURCE_GROUP" \
    --skip-role-assignments true \
    --only-show-errors -o none 2>/dev/null || true
fi

EXISTING_APP_URL="$(grep '^APP_BASE_URL=' "${REPO_ROOT}/.env.local" 2>/dev/null | cut -d= -f2- | tr -d '"' || echo "")"
cat > "${REPO_ROOT}/.env.local" <<EOF
AZURE_RESOURCE_GROUP="${RESOURCE_GROUP}"
AZURE_LOCATION="${LOCATION}"
NAME_PREFIX="${NAME_PREFIX}"
AKS_CLUSTER_NAME="${CLUSTER_NAME}"
AKS_SKU_NAME="${CLUSTER_SKU}"
ACR_NAME="${ACR_NAME}"
ACR_LOGIN_SERVER="${ACR_LOGIN_SERVER}"
VNET_NAME="${VNET_NAME}"
POSTGRES_FQDN="${PG_FQDN}"
POSTGRES_DB="${PG_DB}"
STORAGE_ACCOUNT_NAME="${ST_ACCOUNT}"
STORAGE_SHARE_NAME="${ST_SHARE}"
PROMETHEUS_INGESTION_URL="${PROM_INGEST_URL}"
GRAFANA_ENDPOINT="${GRAFANA_URL}"
EOF
[[ -n "$EXISTING_APP_URL" ]] && echo "APP_BASE_URL=\"${EXISTING_APP_URL}\"" >> "${REPO_ROOT}/.env.local"

echo "  AKS Cluster         : ${CLUSTER_NAME} (SKU=${CLUSTER_SKU})"
echo "  ACR                 : ${ACR_LOGIN_SERVER}"
echo "  VNet                : ${VNET_NAME}"
[[ -n "$PG_FQDN" ]] && echo "  PostgreSQL FQDN     : ${PG_FQDN}"
[[ -n "$ST_ACCOUNT" ]] && echo "  Storage Account     : ${ST_ACCOUNT} (share=${ST_SHARE})"
[[ -n "$GRAFANA_URL" ]] && echo "  Managed Grafana URL : ${GRAFANA_URL}"

echo "=== [deploy-infra] Configuring local kubeconfig for desktop access ==="
az aks get-credentials \
  --resource-group "$RESOURCE_GROUP" \
  --name "$CLUSTER_NAME" \
  --overwrite-existing >/dev/null
kubelogin convert-kubeconfig -l azurecli

echo "=== [deploy-infra] Infrastructure deployment COMPLETE ==="

