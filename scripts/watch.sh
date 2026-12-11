#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${APP_BASE_URL:-http://localhost:8080}"
MODE="${1:---status}"

case "$MODE" in
  --pods)
    exec kubectl get pods -n "$NAMESPACE" -o wide -w
    ;;
  --nodes)
    exec kubectl get nodes -L node.kubernetes.io/instance-type,kubernetes.azure.com/mode,karpenter.sh/nodepool -w
    ;;
  --events)
    exec kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp -w
    ;;
  --probe)
    shift || true
    exec python3 "${SCRIPT_DIR}/probe.py" --url "$APP_URL" "$@"
    ;;
  --cockpit)
    shift || true
    exec python3 "${SCRIPT_DIR}/ops-dashboard.py" --url "$APP_URL" --namespace "$NAMESPACE" "$@"
    ;;
  --terminals)
    if [[ "$(uname -s)" == "Darwin" ]] && command -v osascript >/dev/null 2>&1; then
      osascript -e "tell application \"Terminal\" to do script \"cd '${REPO_ROOT}' && ./scripts/watch.sh --pods\""
      osascript -e "tell application \"Terminal\" to do script \"cd '${REPO_ROOT}' && ./scripts/watch.sh --nodes\""
      osascript -e "tell application \"Terminal\" to do script \"cd '${REPO_ROOT}' && ./scripts/watch.sh --probe\""
      echo "Launched 3 macOS Terminal windows (--pods, --nodes, --probe)."
    else
      echo "Run in separate terminals:"
      echo "  1) ./scripts/watch.sh --pods"
      echo "  2) ./scripts/watch.sh --nodes"
      echo "  3) ./scripts/watch.sh --probe"
    fi
    ;;
  --status|*)
    echo "=== Nodes ==="
    kubectl get nodes -L node.kubernetes.io/instance-type,kubernetes.azure.com/mode,karpenter.sh/nodepool
    echo ""
    echo "=== Workloads (${NAMESPACE}) ==="
    kubectl get pods,svc,pdb,pvc -n "$NAMESPACE" -o wide
    echo ""
    echo "=== Recent Namespace Events ==="
    kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp | tail -n 15
    ;;
esac

