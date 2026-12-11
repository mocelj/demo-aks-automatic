#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"

echo "=== [reset-demo] Uncordoning any cordoned user worker nodes ==="
CORDONED_NODES="$(kubectl get nodes -o json | jq -r '.items[] | select(.spec.unschedulable == true) | .metadata.name')"
if [[ -n "$CORDONED_NODES" ]]; then
  while IFS= read -r node; do
    [[ -z "$node" ]] && continue
    echo "  Uncordoning node: ${node}"
    kubectl uncordon "$node"
  done <<< "$CORDONED_NODES"
else
  echo "  No cordoned nodes found."
fi

echo "=== [reset-demo] Removing temporary NAP batch workload if present ==="
kubectl delete deployment rail-batch-processor -n "$NAMESPACE" --ignore-not-found

echo "=== [reset-demo] Ensuring 2/2 replicas Ready for rail-requirements & rail-frontend ==="
kubectl scale deployment rail-requirements -n "$NAMESPACE" --replicas=2
kubectl scale deployment rail-frontend -n "$NAMESPACE" --replicas=2
kubectl rollout status deployment/rail-requirements -n "$NAMESPACE" --timeout=5m
kubectl rollout status deployment/rail-frontend -n "$NAMESPACE" --timeout=5m

kubectl get pods -n "$NAMESPACE" -o wide
echo "=== [reset-demo] Demo environment restored to steady state ==="

