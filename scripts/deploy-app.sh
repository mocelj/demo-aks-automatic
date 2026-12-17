#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
BACKEND_VERSION="${BACKEND_VERSION:-${APP_VERSION:-1.0.1}}"
FRONTEND_VERSION="${FRONTEND_VERSION:-1.0.4}"
COCKPIT_VERSION="${COCKPIT_VERSION:-1.0.4}"
ACR_LOGIN_SERVER="${ACR_LOGIN_SERVER:-}"
RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"
LOCATION="${AZURE_LOCATION:-swedencentral}"
SUBSCRIPTION="${AZURE_SUBSCRIPTION:-}"
MODE="auto"
EXPOSE_MODE="loadbalancer"
ENABLE_TLS="true"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace) NAMESPACE="$2"; shift 2 ;;
    --version) BACKEND_VERSION="$2"; FRONTEND_VERSION="$2"; shift 2 ;;
    --backend-version) BACKEND_VERSION="$2"; shift 2 ;;
    --frontend-version) FRONTEND_VERSION="$2"; shift 2 ;;
    --registry) ACR_LOGIN_SERVER="$2"; shift 2 ;;
    --mode) MODE="$2"; shift 2 ;; # minimal | full | auto (legacy alias: p0)
    --expose) EXPOSE_MODE="$2"; shift 2 ;; # loadbalancer | clusterip
    --no-tls) ENABLE_TLS="false"; shift ;;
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
  --set "backend.image.tag=${BACKEND_VERSION}"
  --set "frontend.image.tag=${FRONTEND_VERSION}"
  --set "cockpit.image.tag=${COCKPIT_VERSION}"
)

if [[ -n "${GRAFANA_ENDPOINT:-}" ]]; then
  HELM_ARGS+=(--set "cockpit.grafanaUrl=${GRAFANA_ENDPOINT}")
fi

UNIQUE_SUFFIX="${ACR_NAME#railaksdemoacr}"
if [[ -z "$UNIQUE_SUFFIX" || "$UNIQUE_SUFFIX" == "${ACR_NAME:-}" ]]; then
  UNIQUE_SUFFIX="demo"
fi
DNS_LABEL="railaksdemo-${UNIQUE_SUFFIX}"
PUBLIC_FQDN="${DNS_LABEL}.${LOCATION}.cloudapp.azure.com"

if [[ "$EXPOSE_MODE" == "loadbalancer" ]]; then
  CLIENT_IP="$(curl -fsS --max-time 5 https://api.ipify.org || echo "")"
  HELM_ARGS+=(
    --set "frontend.service.type=LoadBalancer"
    --set "frontend.service.dnsLabel=${DNS_LABEL}"
  )
  if [[ -n "$CLIENT_IP" ]]; then
    echo "  Restricting LoadBalancer inbound access to operator desktop IP: ${CLIENT_IP}/32"
    HELM_ARGS+=(--set "frontend.service.loadBalancerSourceRanges[0]=${CLIENT_IP}/32")
  fi
else
  ENABLE_TLS="false"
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

  PG_SERVER_NAME="${POSTGRES_FQDN%%.*}"
  PG_RES_ID="$(az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER_NAME" --query id -o tsv 2>/dev/null || echo "")"
  KUBELET_CLIENT_ID="$(az aks show -g "$RESOURCE_GROUP" -n "${AKS_CLUSTER_NAME:-railaksdemo-aks}" --query identityProfile.kubeletidentity.clientId -o tsv 2>/dev/null || echo "")"
  KUBELET_OBJ_ID="$(az aks show -g "$RESOURCE_GROUP" -n "${AKS_CLUSTER_NAME:-railaksdemo-aks}" --query identityProfile.kubeletidentity.objectId -o tsv 2>/dev/null || echo "")"

  if [[ -n "$PG_RES_ID" && -n "$KUBELET_OBJ_ID" ]]; then
    az role assignment create \
      --role "Reader" \
      --scope "$PG_RES_ID" \
      --assignee-object-id "$KUBELET_OBJ_ID" \
      --assignee-principal-type ServicePrincipal \
      --only-show-errors -o none 2>/dev/null || true
    HELM_ARGS+=(
      --set "cockpit.pgResourceId=${PG_RES_ID}"
      --set "cockpit.kubeletClientId=${KUBELET_CLIENT_ID}"
    )

    if [[ -n "${GRAFANA_ENDPOINT:-}" ]]; then
      DCR_NAME="MSProm-${LOCATION}-${AKS_CLUSTER_NAME:-railaksdemo-aks}"
      DCR_RES_ID="$(az monitor data-collection rule show -g "$RESOURCE_GROUP" -n "$DCR_NAME" --query id -o tsv 2>/dev/null || echo "")"
      AKS_RES_ID="$(az aks show -g "$RESOURCE_GROUP" -n "${AKS_CLUSTER_NAME:-railaksdemo-aks}" --query id -o tsv 2>/dev/null || echo "")"
      PROM_INGEST_URL="${PROMETHEUS_INGESTION_URL:-}"
      if [[ -z "$PROM_INGEST_URL" && -n "$DCR_RES_ID" ]]; then
        DCR_IMM_ID="$(az monitor data-collection rule show -g "$RESOURCE_GROUP" -n "$DCR_NAME" --query immutableId -o tsv 2>/dev/null || echo "")"
        DCE_METRICS_URL="$(az monitor data-collection endpoint show -g "$RESOURCE_GROUP" -n "$DCR_NAME" --query metricsIngestion.endpoint -o tsv 2>/dev/null || echo "")"
        if [[ -n "$DCR_IMM_ID" && -n "$DCE_METRICS_URL" ]]; then
          PROM_INGEST_URL="${DCE_METRICS_URL}/dataCollectionRules/${DCR_IMM_ID}/streams/Microsoft-PrometheusMetrics/api/v1/write?api-version=2023-04-24"
        fi
      fi
      if [[ -n "$DCR_RES_ID" ]]; then
        HAS_MMP="$(az role assignment list --scope "$DCR_RES_ID" --assignee "$KUBELET_OBJ_ID" --query "[?roleDefinitionName=='Monitoring Metrics Publisher'] | length(@)" -o tsv 2>/dev/null || echo "0")"
        if [[ "$HAS_MMP" == "0" ]]; then
          az role assignment create \
            --role "Monitoring Metrics Publisher" \
            --scope "$DCR_RES_ID" \
            --assignee-object-id "$KUBELET_OBJ_ID" \
            --assignee-principal-type ServicePrincipal \
            --only-show-errors -o none 2>/dev/null || true
        fi
      fi
      if [[ -n "$PROM_INGEST_URL" ]]; then
        HELM_ARGS+=(
          --set "monitoring.enabled=true"
          --set "monitoring.clusterName=${AKS_CLUSTER_NAME:-railaksdemo-aks}"
          --set "monitoring.clusterResourceId=${AKS_RES_ID}"
          --set-string "monitoring.ingestionUrl=${PROM_INGEST_URL}"
          --set "monitoring.kubeletClientId=${KUBELET_CLIENT_ID}"
        )
      fi
    fi
  fi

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
  echo "=== [deploy-app] Deploying stateless minimal mode (in-memory H2 + ephemeral volume, 2 replicas) ==="
  HELM_ARGS+=(
    --set "database.enabled=false"
    --set "persistence.enabled=false"
    --set "backend.topologySpread.whenUnsatisfiable=ScheduleAnyway"
  )
fi

if [[ "$ENABLE_TLS" == "true" && "$EXPOSE_MODE" == "loadbalancer" ]]; then
  # Ensure LoadBalancer Service exists with DNS label before running ACME HTTP-01 challenge
  if ! kubectl get svc rail-frontend -n "$NAMESPACE" >/dev/null 2>&1; then
    echo "=== [deploy-app] Bootstrapping LoadBalancer DNS label ${PUBLIC_FQDN} before TLS issuance ==="
    helm "${HELM_ARGS[@]}" --set "frontend.tls.enabled=false" --wait --timeout 10m
  else
    kubectl annotate svc rail-frontend -n "$NAMESPACE" "service.beta.kubernetes.io/azure-dns-label-name=${DNS_LABEL}" --overwrite >/dev/null
  fi

  echo "=== [deploy-app] Provisioning/verifying Let's Encrypt TLS certificate for ${PUBLIC_FQDN} ==="
  python3 "${SCRIPT_DIR}/provision-tls.py" \
    --host "$PUBLIC_FQDN" \
    --namespace "$NAMESPACE" \
    --secret-name "rail-tls-secret" \
    --lb-service "rail-frontend" \
    --solver-image "${ACR_LOGIN_SERVER}/rail-frontend:${FRONTEND_VERSION}" \
    --secrets-dir "${REPO_ROOT}/secrets/tls"

  HELM_ARGS+=(--set "frontend.tls.enabled=true")
else
  HELM_ARGS+=(--set "frontend.tls.enabled=false")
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
  if [[ "$ENABLE_TLS" == "true" ]]; then
    EFFECTIVE_URL="https://${PUBLIC_FQDN}"
  else
    EFFECTIVE_URL="http://${LB_IP}"
  fi

  # Handle split-tunnel VPNs where Azure traffic exits via a different /32 IP than api.ipify.org
  if [[ -n "${CLIENT_IP:-}" ]] && ! curl -fsS --max-time 6 "${EFFECTIVE_URL}/api/health" >/dev/null 2>&1; then
    echo "  Detecting split-tunnel VPN egress IP for Azure LoadBalancer..."
    kubectl patch svc rail-frontend -n "$NAMESPACE" --type=json -p='[{"op":"remove","path":"/spec/loadBalancerSourceRanges"}]' >/dev/null 2>&1 || true
    for _ in $(seq 1 12); do
      curl -fsS --max-time 3 "${EFFECTIVE_URL}/api/health" >/dev/null 2>&1 && break
      sleep 2
    done
    TUNNEL_IP="$(kubectl logs -n "$NAMESPACE" -l app.kubernetes.io/name=rail-frontend --tail=25 2>/dev/null | awk '/\/api\/health/ {print $1}' | grep -vE '^(10\.|172\.(1[6-9]|2[0-9]|3[0-1])\.|192\.168\.|127\.)' | tail -n 1 || true)"
    if [[ -n "$TUNNEL_IP" && "$TUNNEL_IP" != "$CLIENT_IP" ]]; then
      echo "  Allowlisting both direct (${CLIENT_IP}/32) and split-tunnel (${TUNNEL_IP}/32) egress IPs..."
      kubectl patch svc rail-frontend -n "$NAMESPACE" --type=merge -p "{\"spec\":{\"loadBalancerSourceRanges\":[\"${CLIENT_IP}/32\",\"${TUNNEL_IP}/32\"]}}" >/dev/null
    else
      kubectl patch svc rail-frontend -n "$NAMESPACE" --type=merge -p "{\"spec\":{\"loadBalancerSourceRanges\":[\"${CLIENT_IP}/32\"]}}" >/dev/null
    fi
  fi

  echo "  Desktop URL (IP-restricted LoadBalancer): ${EFFECTIVE_URL}"
  python3 -c "
p = '${REPO_ROOT}/.env.local'
lines = [l for l in open(p) if not l.startswith('APP_BASE_URL=')] if __import__('os').path.exists(p) else []
lines.append('APP_BASE_URL=\"${EFFECTIVE_URL}\"\n')
open(p, 'w').writelines(lines)
"
else
  echo "  ClusterIP mode active — access locally with: kubectl port-forward -n ${NAMESPACE} svc/rail-frontend 8080:80"
fi
echo "=== [deploy-app] COMPLETE ==="

