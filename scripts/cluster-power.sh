#!/usr/bin/env bash
set -euo pipefail

# Pause or resume demo compute costs without deleting the cluster or data tier.
# Note: Azure `az aks stop` is not supported on Node Auto-Provisioning (NAP) clusters.
# When `az aks stop` is declined by ARM, `--stop` scales application Deployments to 0
# replicas so AKS NAP automatically consolidates and removes all user worker VMs.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"
CLUSTER_NAME="${AKS_CLUSTER_NAME:-railaksdemo-aks}"
NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
ACTION="${1:---status}"

case "$ACTION" in
  --stop)
    echo "=== [cluster-power] Attempting az aks stop on ${CLUSTER_NAME} ==="
    if az aks stop --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" --only-show-errors 2>/dev/null; then
      echo "=== [cluster-power] Cluster ${CLUSTER_NAME} stopped via Azure control plane ==="
      exit 0
    fi

    echo "  Note: Direct 'az aks stop' is unsupported on AKS Automatic / NAP clusters."
    echo "=== [cluster-power] Scaling ${NAMESPACE} workloads to 0 replicas so NAP deallocates all user worker VMs ==="
    kubectl delete deployment rail-batch-processor -n "$NAMESPACE" --ignore-not-found >/dev/null 2>&1 || true
    kubectl scale deployment rail-requirements rail-frontend -n "$NAMESPACE" --replicas=0
    kubectl scale deployment rail-cockpit rail-ksm rail-prom-agent -n "$NAMESPACE" --replicas=0 2>/dev/null || true
    echo "  Workloads scaled to 0/0. Waiting up to 3m to observe NAP worker node consolidation..."
    for _ in $(seq 1 36); do
      USER_NODES="$(kubectl get nodes -o json | jq '[.items[] | select((.metadata.labels["kubernetes.azure.com/mode"] // "user") != "system")] | length')"
      if [[ "$USER_NODES" == "0" ]]; then
        echo "   NAP consolidated user worker nodes down to 0 active VMs!"
        break
      fi
      sleep 5
    done
    kubectl get nodes -L node.kubernetes.io/instance-type,kubernetes.azure.com/mode
    echo "=== [cluster-power] Compute hibernated (resume anytime with: ./scripts/cluster-power.sh --start) ==="
    ;;

  --start)
    POWER_CODE="$(az aks show --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" --query powerState.code -o tsv 2>/dev/null || echo "Running")"
    if [[ "$POWER_CODE" != "Running" ]]; then
      echo "=== [cluster-power] Starting stopped AKS cluster ${CLUSTER_NAME} ==="
      az aks start --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" --only-show-errors
    fi

    echo "=== [cluster-power] Restoring 2/2 replicas & refreshing desktop IP allowlist ==="
    "${SCRIPT_DIR}/deploy-app.sh" --mode full
    "${SCRIPT_DIR}/validate.sh"
    echo "=== [cluster-power] Demo environment is live and ready ==="
    ;;

  --status|*)
    POWER_CODE="$(az aks show --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" --query powerState.code -o tsv 2>/dev/null || echo "Unknown")"
    echo "AKS powerState: ${POWER_CODE}"
    kubectl get nodes -L node.kubernetes.io/instance-type,kubernetes.azure.com/mode
    kubectl get deploy,pods -n "$NAMESPACE" -o wide
    ;;
esac
