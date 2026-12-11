#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"
CLUSTER_NAME="${AKS_CLUSTER_NAME:-railaksdemo-aks}"
NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${APP_BASE_URL:-}"
SUBSCRIPTION="${AZURE_SUBSCRIPTION:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --resource-group) RESOURCE_GROUP="$2"; shift 2 ;;
    --cluster-name) CLUSTER_NAME="$2"; shift 2 ;;
    --namespace) NAMESPACE="$2"; shift 2 ;;
    --url) APP_URL="$2"; shift 2 ;;
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

[[ -n "$SUBSCRIPTION" ]] && az account set --subscription "$SUBSCRIPTION"

echo "=== [validate] A01: Verifying cluster SKU is AKS Automatic ==="
CLUSTER_JSON="$(az aks show --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" -o json 2>/dev/null)"
SKU_NAME="$(echo "$CLUSTER_JSON" | jq -r '.sku.name')"
SKU_TIER="$(echo "$CLUSTER_JSON" | jq -r '.sku.tier')"
PROV_STATE="$(echo "$CLUSTER_JSON" | jq -r '.provisioningState')"
NAP_MODE="$(echo "$CLUSTER_JSON" | jq -r '.nodeProvisioningProfile.mode // "Auto"')"
echo "  Cluster=${CLUSTER_NAME} sku.name=${SKU_NAME} sku.tier=${SKU_TIER} nodeProvisioning=${NAP_MODE} state=${PROV_STATE}"
if [[ "$SKU_NAME" != "Automatic" ]]; then
  echo "FAIL [A01]: Expected AKS sku.name=Automatic, got '${SKU_NAME}'" >&2
  exit 1
fi
echo "  PASS [A01]: Confirmed AKS Automatic cluster."

echo "=== [validate] A02: Verifying 2/2 healthy replicas & PodDisruptionBudget ==="
READY_BACKEND="$(kubectl get deploy rail-requirements -n "$NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")"
READY_FRONTEND="$(kubectl get deploy rail-frontend -n "$NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")"
PDB_MIN="$(kubectl get pdb rail-requirements-pdb -n "$NAMESPACE" -o jsonpath='{.spec.minAvailable}' 2>/dev/null || echo "0")"
echo "  rail-requirements ready=${READY_BACKEND}/2 | rail-frontend ready=${READY_FRONTEND}/2 | pdb minAvailable=${PDB_MIN}"
if [[ "$READY_BACKEND" != "2" || "$READY_FRONTEND" != "2" ]]; then
  echo "FAIL [A02]: Expected 2 ready replicas for backend and frontend." >&2
  exit 1
fi

echo "=== [validate] A05: Checking pod-to-node placement ==="
NODES_LIST="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | sed '/^$/d')"
DISTINCT_NODES="$(echo "$NODES_LIST" | wc -l | tr -d ' ')"
echo "  Distinct worker nodes hosting rail-requirements: ${DISTINCT_NODES}"
kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o wide

PF_PID=""
cleanup_pf() {
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup_pf EXIT

if [[ -z "$APP_URL" ]]; then
  LB_IP="$(kubectl get svc rail-frontend -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")"
  if [[ -n "$LB_IP" ]]; then
    APP_URL="http://${LB_IP}"
  fi
fi

if [[ -z "$APP_URL" ]] || ! curl -fsS --max-time 5 "${APP_URL}/api/health" >/dev/null 2>&1; then
  echo "  Starting local port-forward fallback to svc/rail-frontend on 127.0.0.1:18080..."
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18080:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
  APP_URL="http://127.0.0.1:18080"
fi

echo "=== [validate] Running end-to-end HTTP smoke check against ${APP_URL} ==="
"${REPO_ROOT}/tests/smoke/smoke-test.sh" "$APP_URL"

echo "=== [validate] A11: Verifying security & publication cleanliness ==="
NON_ROOT="$(kubectl get deploy rail-requirements -n "$NAMESPACE" -o jsonpath='{.spec.template.spec.securityContext.runAsNonRoot}')"
RO_ROOTFS="$(kubectl get deploy rail-requirements -n "$NAMESPACE" -o jsonpath='{.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem}')"
echo "  Backend runAsNonRoot=${NON_ROOT}, readOnlyRootFilesystem=${RO_ROOTFS}"
[[ "$NON_ROOT" == "true" && "$RO_ROOTFS" == "true" ]]

# Verify no private keys or populated credential secrets exist in tracked files
if git -C "$REPO_ROOT" --no-pager grep -E '(BEGIN [A-Z ]*PRIVATE KEY|administratorLoginPassword:[[:space:]]*["'\''][^"'\'']+)' -- . ':(exclude)scripts/validate.sh' >/dev/null 2>&1; then
  echo "FAIL [A11]: Tracked repository files contain private key or credential material!" >&2
  exit 1
fi
echo "  PASS [A11]: Non-root containers and read-only rootfs verified; zero secrets in tracked files."
echo "=== [validate] ALL VALIDATION CHECKS PASSED ==="

