#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_VERSION="${APP_VERSION:-1.0.0}"
ACR_LOGIN_SERVER="${ACR_LOGIN_SERVER:-}"
RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"
SUBSCRIPTION="${AZURE_SUBSCRIPTION:-}"
MODE="auto"
EXPOSE_MODE="loadbalancer"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace) NAMESPACE="$2"; shift 2 ;;
    --version) APP_VERSION="$2"; shift 2 ;;
    --registry) ACR_LOGIN_SERVER="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;; # p0 | full | auto
    --expose) EXPOSE_MODE="$2"; shift 2 ;; # loadbalancer | clusterip
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$SUBSCRIPTION" ]] && az account set --subscription "$SUBSCRIPTION"

if [[ -z "$ACR_LOGIN_SERVER" ]]; then
  echo "ERROR: ACR_LOGIN_SERVER is not set. Run scripts/deploy-infra.sh first or pass --registry." >&2
  exit 1
fi

USE_DATA="false"
if [[ "$MODE" == "full" ]]; then
  USE_DATA="true"
elif [[ "$MODE" == "auto" && -n "${POSTGRES_FQDN:-}" && -n "${STORAGE_ACCOUNT_NAME:-}" ]]; then
  USE_DATA="true"
fi

echo "=== [deploy-app] Preparing namespace ${NAMESPACE} ==="
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

HELM_ARGS=(
  upgrade --install aks-demo "${REPO_ROOT}/helm/aks-demo"
  --namespace "$NAMESPACE"
  --set "imageRegistry=${ACR_LOGIN_SERVER}"
  --set "backend.image.tag=${APP_VERSION}"
  --set "frontend.image.tag=${APP_VERSION}"
)

if [[ "$EXPOSE_MODE" == "loadbalancer" ]]; then
  CLIENT_IP="$(curl -fsS --max-time 5 https://api.ipify.org || echo "")"
  HELM_ARGS+=(--set "frontend.service.type=LoadBalancer")
  if [[ -n "$CLIENT_IP" ]]; then
    echo "  Restricting LoadBalancer inbound access to operator desktop IP: ${CLIENT_IP}/32"
    HELM_ARGS+=(--set "frontend.service.loadBalancerSourceRanges[0]=${CLIENT_IP}/32")
  fi
else
  HELM_ARGS+=(--set "frontend.service.type=ClusterIP")
fi

if [[ "$USE_DATA" == "true" ]]; then
  echo "=== [deploy-app] Configuring Kubernetes Secrets for private PostgreSQL & Azure Files CSI ==="
  DB_PASS_FILE="${REPO_ROOT}/secrets/db-admin-password.txt"
  if [[ ! -s "$DB_PASS_FILE" ]]; then
    echo "ERROR: Missing database password file at ${DB_PASS_FILE}" >&2
    exit 1
  fi
  DB_PASS="$(cat "$DB_PASS_FILE")"
  DB_USER="${DB_ADMIN_USERNAME:-raildemoadmin}"
  DB_NAME="${POSTGRES_DB:-raildemo}"
  DB_URL="jdbc:postgresql://${POSTGRES_FQDN}:5432/${DB_NAME}?sslmode=require"

  kubectl create secret generic rail-db-secret \
    --namespace "$NAMESPACE" \
    --from-literal="DB_URL=${DB_URL}" \
    --from-literal="DB_USERNAME=${DB_USER}" \
    --from-literal="DB_PASSWORD=${DB_PASS}" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null

  HELM_ARGS+=(
    -f "${REPO_ROOT}/helm/aks-demo/values-demo.yaml"
    --set "persistence.protocol=nfs"
    --set "persistence.encryptInTransit=true"
    --set "persistence.createStorageClass=false"
    --set "persistence.storageClassName=azurefile-csi-premium"
    --set "persistence.staticShare.enabled=true"
    --set "persistence.staticShare.resourceGroup=${RESOURCE_GROUP}"
    --set "persistence.staticShare.storageAccount=${STORAGE_ACCOUNT_NAME}"
    --set "persistence.staticShare.shareName=${STORAGE_SHARE_NAME:-rail-attachments}"
    --set "persistence.staticShare.secretName="
  )
  if [[ -n "${CLIENT_IP:-}" && "$EXPOSE_MODE" == "loadbalancer" ]]; then
    HELM_ARGS+=(--set "frontend.service.loadBalancerSourceRanges[0]=${CLIENT_IP}/32")
  fi
else
  echo "=== [deploy-app] Deploying P0 minimal mode (in-memory H2 + ephemeral volume, 2 replicas) ==="
  HELM_ARGS+=(
    --set "database.enabled=false"
    --set "persistence.enabled=false"
    --set "backend.topologySpread.whenUnsatisfiable=ScheduleAnyway"
  )
fi

echo "=== [deploy-app] Running Helm upgrade/install (waiting for probes & NAP node provisioning) ==="
REL_STATUS="$(helm status aks-demo -n "$NAMESPACE" -o json 2>/dev/null | jq -r '.info.status // empty' || true)"
if [[ "$REL_STATUS" == "pending-install" ]]; then
  echo "  Clearing stale pending-install Helm release metadata..."
  helm uninstall aks-demo -n "$NAMESPACE" --wait
elif [[ "$REL_STATUS" == "pending-upgrade" || "$REL_STATUS" == "pending-rollback" ]]; then
  echo "  Rolling back interrupted ${REL_STATUS} Helm release..."
  helm rollback aks-demo 0 -n "$NAMESPACE" --wait || helm uninstall aks-demo -n "$NAMESPACE" --wait
fi
helm "${HELM_ARGS[@]}" --wait --timeout 10m

echo "=== [deploy-app] Current workload status in ${NAMESPACE} ==="
kubectl get pods,svc,pdb,pvc -n "$NAMESPACE" -o wide

LB_IP="$(kubectl get svc rail-frontend -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")"
if [[ -n "$LB_IP" ]]; then
  echo "  Desktop URL (IP-restricted LoadBalancer): http://${LB_IP}"
  if ! grep -q '^APP_BASE_URL=' "${REPO_ROOT}/.env.local" 2>/dev/null; then
    echo "APP_BASE_URL=\"http://${LB_IP}\"" >> "${REPO_ROOT}/.env.local"
  else
    python3 -c "
p = '${REPO_ROOT}/.env.local'
lines = [l for l in open(p) if not l.startswith('APP_BASE_URL=')]
lines.append('APP_BASE_URL=\"http://${LB_IP}\"\n')
open(p, 'w').writelines(lines)
"
  fi
else
  echo "  ClusterIP mode active — access locally with: kubectl port-forward -n ${NAMESPACE} svc/rail-frontend 8080:80"
fi
echo "=== [deploy-app] COMPLETE ==="

