#!/usr/bin/env bash
set -euo pipefail

# Scenario C (P1): Controlled Worker-Node Drain
# IMPORTANT: Voluntary planned disruption governed by PodDisruptionBudget — NOT an unplanned
# node failure or AKS node auto-repair test.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${APP_BASE_URL:-}"
AUTO_APPROVE="false"
EVIDENCE_DIR="${REPO_ROOT}/evidence"
mkdir -p "$EVIDENCE_DIR"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y) AUTO_APPROVE="true"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

PF_PID=""
PROBE_PID=""
TARGET_NODE=""
cleanup() {
  if [[ -n "$PROBE_PID" ]]; then
    kill -TERM "$PROBE_PID" >/dev/null 2>&1 || true
    wait "$PROBE_PID" 2>/dev/null || true
  fi
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" >/dev/null 2>&1 || true
  fi
  if [[ -n "$TARGET_NODE" ]] && kubectl get node "$TARGET_NODE" >/dev/null 2>&1; then
    UNSCHED="$(kubectl get node "$TARGET_NODE" -o jsonpath='{.spec.unschedulable}' 2>/dev/null || echo "")"
    if [[ "$UNSCHED" == "true" ]]; then
      echo "  [cleanup] Uncordoning ${TARGET_NODE}..."
      kubectl uncordon "$TARGET_NODE" >/dev/null 2>&1 || true
    fi
  fi
}
trap cleanup EXIT

echo "=== [Scenario C: Controlled Worker-Node Drain (P1)] ==="
echo "NOTE: Planned voluntary disruption (kubectl drain) — NOT an unplanned AKS node auto-repair test."

PDB_MIN="$(kubectl get pdb rail-requirements-pdb -n "$NAMESPACE" -o jsonpath='{.spec.minAvailable}' 2>/dev/null || echo "0")"
if [[ "$PDB_MIN" != "1" ]]; then
  echo "ERROR: Expected PodDisruptionBudget minAvailable=1 before draining, got '${PDB_MIN}'" >&2
  exit 1
fi

POD_NODES="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o json | jq -r '.items[] | select(any(.status.conditions[]?; .type=="Ready" and .status=="True")) | "\(.metadata.name) \(.spec.nodeName)"')"
DISTINCT_NODE_COUNT="$(echo "$POD_NODES" | awk '{print $2}' | sort -u | sed '/^$/d' | wc -l | tr -d ' ')"

echo "  Current replica placement:"
echo "$POD_NODES" | sed 's/^/    /'
if (( DISTINCT_NODE_COUNT < 2 )); then
  echo "ERROR: Replicas are not on 2 distinct worker nodes (count=${DISTINCT_NODE_COUNT}). Refusing node drain." >&2
  exit 1
fi

CANDIDATE_NODE="$(echo "$POD_NODES" | head -n 1 | awk '{print $2}')"
NODE_JSON="$(kubectl get node "$CANDIDATE_NODE" -o json)"
NODE_MODE="$(echo "$NODE_JSON" | jq -r '.metadata.labels["kubernetes.azure.com/mode"] // ""')"
HAS_SYS_TAINT="$(echo "$NODE_JSON" | jq -r 'any(.spec.taints[]?; .key == "CriticalAddonsOnly")')"

if [[ "$NODE_MODE" == "system" || "$HAS_SYS_TAINT" == "true" || "$CANDIDATE_NODE" == aks-hostedpool* || "$CANDIDATE_NODE" == aks-system* ]]; then
  echo "ERROR: Safety guard blocked drain — ${CANDIDATE_NODE} is a managed system node!" >&2
  exit 1
fi

TARGET_NODE="$CANDIDATE_NODE"
NODE_SKU="$(echo "$NODE_JSON" | jq -r '.metadata.labels["node.kubernetes.io/instance-type"] // "unknown"')"
INITIAL_NODES="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)"

echo "  Selected NAP user worker node: ${TARGET_NODE} (SKU=${NODE_SKU})"

if [[ "$AUTO_APPROVE" != "true" ]]; then
  read -r -p "Drain demo worker node ${TARGET_NODE}? [y/N] " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || { TARGET_NODE=""; exit 0; }
fi

if [[ -z "$APP_URL" ]]; then
  LB_IP="$(kubectl get svc rail-frontend -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")"
  [[ -n "$LB_IP" ]] && APP_URL="http://${LB_IP}"
fi
if [[ -z "$APP_URL" ]] || ! curl -fsS --max-time 5 "${APP_URL}/api/health" >/dev/null 2>&1; then
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18083:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
  APP_URL="http://127.0.0.1:18083"
fi

PROBE_PREFIX="scenario-c-probe"
python3 "${REPO_ROOT}/scripts/probe.py" \
  --url "$APP_URL" \
  --interval 1.0 \
  --output-dir "$EVIDENCE_DIR" \
  --prefix "$PROBE_PREFIX" \
  --quiet &
PROBE_PID=$!
sleep 3

FAULT_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
T0="$(python3 -c 'import time; print(time.monotonic())')"
echo "  [${FAULT_TS}] Running kubectl drain ${TARGET_NODE}..."
kubectl drain "$TARGET_NODE" \
  --ignore-daemonsets \
  --delete-emptydir-data \
  --timeout=10m

kubectl rollout status deployment/rail-requirements -n "$NAMESPACE" --timeout=8m
RECOVERY_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ELAPSED_SEC="$(python3 -c "import time; print(round(time.monotonic() - ${T0}, 2))")"

POST_DRAIN_PODS="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o wide)"
POST_NODES="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)"
NEW_PROVISIONED_NODES="$(comm -13 <(echo "$INITIAL_NODES") <(echo "$POST_NODES") | paste -sd ',' - || true)"

sleep 3
kill -TERM "$PROBE_PID" >/dev/null 2>&1 || true
wait "$PROBE_PID" 2>/dev/null || true
PROBE_PID=""

NODE_RESTORE_NOTE=""
if kubectl get node "$TARGET_NODE" >/dev/null 2>&1; then
  kubectl uncordon "$TARGET_NODE"
  NODE_RESTORE_NOTE="Uncordoned ${TARGET_NODE}"
else
  NODE_RESTORE_NOTE="NAP reclaimed ${TARGET_NODE} during drain"
fi
DRAINED_NODE_NAME="$TARGET_NODE"
TARGET_NODE=""

LATEST_PROBE_JSON="$(ls -t "${EVIDENCE_DIR}/${PROBE_PREFIX}"-*.json | head -n 1)"
FAILED_REQ="$(jq -r '.failedSamples' "$LATEST_PROBE_JSON")"
TOTAL_REQ="$(jq -r '.totalSamples' "$LATEST_PROBE_JSON")"

kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp > "${EVIDENCE_DIR}/scenario-c-events.txt"

REPORT_JSON="${EVIDENCE_DIR}/scenario-c-summary.json"
jq -n \
  --arg scenario "C_CONTROLLED_NODE_DRAIN" \
  --arg mechanism "Voluntary Kubernetes node drain respecting PodDisruptionBudget (not unplanned node auto-repair)" \
  --arg drainedNode "$DRAINED_NODE_NAME" \
  --arg drainedNodeSku "$NODE_SKU" \
  --arg newNodesProvisioned "${NEW_PROVISIONED_NODES:-none}" \
  --arg restoreOutcome "$NODE_RESTORE_NOTE" \
  --arg faultTimestamp "$FAULT_TS" \
  --arg recoveryTimestamp "$RECOVERY_TS" \
  --argjson drainAndRescheduleSeconds "$ELAPSED_SEC" \
  --argjson probeTotalSamples "$TOTAL_REQ" \
  --argjson probeFailedSamples "$FAILED_REQ" \
  --arg probeFile "$(basename "$LATEST_PROBE_JSON")" \
  '{
    scenario: $scenario,
    mechanism: $mechanism,
    drainedNode: $drainedNode,
    drainedNodeSku: $drainedNodeSku,
    newNodesProvisionedByNap: $newNodesProvisioned,
    restoreOutcome: $restoreOutcome,
    faultTimestamp: $faultTimestamp,
    recoveryTimestamp: $recoveryTimestamp,
    observedDrainAndRecoverySeconds: $drainAndRescheduleSeconds,
    externalProbe: {
      totalSamples: $probeTotalSamples,
      failedSamples: $probeFailedSamples,
      evidenceFile: $probeFile
    }
  }' > "$REPORT_JSON"

echo "$POST_DRAIN_PODS"
echo "  [${RECOVERY_TS}] PASS: Drain & workload relocation completed in ${ELAPSED_SEC}s (${NODE_RESTORE_NOTE}; new NAP nodes=${NEW_PROVISIONED_NODES:-none}; probe ${FAILED_REQ}/${TOTAL_REQ} failed)."
echo "  Evidence saved to ${REPORT_JSON}"

