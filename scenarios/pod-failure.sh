#!/usr/bin/env bash
set -euo pipefail

# Scenario B (P0): Pod Deletion & ReplicaSet Reconciliation
# Demonstrates standard Kubernetes Deployment/ReplicaSet replacement of a deleted Pod.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${APP_BASE_URL:-}"
EVIDENCE_DIR="${REPO_ROOT}/evidence"
mkdir -p "$EVIDENCE_DIR"

PF_PID=""
PROBE_PID=""
cleanup() {
  if [[ -n "$PROBE_PID" ]]; then
    kill -TERM "$PROBE_PID" >/dev/null 2>&1 || true
    wait "$PROBE_PID" 2>/dev/null || true
  fi
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "=== [Scenario B: Pod Deletion & ReplicaSet Recovery (P0)] ==="
echo "Mechanism under test: Standard Kubernetes ReplicaSet control-loop reconciliation."

READY="$(kubectl get deploy rail-requirements -n "$NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")"
if [[ "$READY" != "2" ]]; then
  echo "ERROR: Precondition failed — expected 2/2 ready replicas, got ${READY}" >&2
  exit 1
fi

if [[ -z "$APP_URL" ]]; then
  LB_IP="$(kubectl get svc rail-frontend -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")"
  [[ -n "$LB_IP" ]] && APP_URL="http://${LB_IP}"
fi
if [[ -z "$APP_URL" ]] || ! curl -fsS --max-time 5 "${APP_URL}/api/health" >/dev/null 2>&1; then
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18082:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
  APP_URL="http://127.0.0.1:18082"
fi

INITIAL_PODS="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)"
TARGET_POD="$(echo "$INITIAL_PODS" | head -n 1)"
SURVIVING_POD="$(echo "$INITIAL_PODS" | tail -n 1)"

echo "  Deleted target pod: ${TARGET_POD}"
echo "  Surviving pod     : ${SURVIVING_POD}"

PROBE_PREFIX="scenario-b-probe"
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
echo "  [${FAULT_TS}] Deleting pod ${TARGET_POD}..."
kubectl delete pod "$TARGET_POD" -n "$NAMESPACE" --wait=false >/dev/null

REPLACEMENT_POD=""
RECOVERED="false"
for _ in $(seq 1 180); do
  CURRENT_READY_PODS="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o json | jq -r '.items[] | select(.metadata.deletionTimestamp == null) | select(any(.status.conditions[]?; .type=="Ready" and .status=="True")) | .metadata.name' | sort)"
  READY_COUNT="$(echo "$CURRENT_READY_PODS" | sed '/^$/d' | wc -l | tr -d ' ')"
  NEW_POD="$(comm -13 <(echo "$INITIAL_PODS") <(echo "$CURRENT_READY_PODS") | head -n 1 || true)"
  if [[ "$READY_COUNT" == "2" && -n "$NEW_POD" ]]; then
    REPLACEMENT_POD="$NEW_POD"
    RECOVERED="true"
    break
  fi
  sleep 1
done

RECOVERY_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ELAPSED_SEC="$(python3 -c "import time; print(round(time.monotonic() - ${T0}, 2))")"

sleep 3
kill -TERM "$PROBE_PID" >/dev/null 2>&1 || true
wait "$PROBE_PID" 2>/dev/null || true
PROBE_PID=""

if [[ "$RECOVERED" != "true" ]]; then
  echo "ERROR: ReplicaSet did not restore 2/2 Ready pods within 180s." >&2
  exit 1
fi

REPLACEMENT_NODE="$(kubectl get pod "$REPLACEMENT_POD" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}')"
REQ_COUNT="$(curl -fsSL --max-time 10 "${APP_URL}/api/requirements" | jq 'length')"
LATEST_PROBE_JSON="$(ls -t "${EVIDENCE_DIR}/${PROBE_PREFIX}"-*.json | head -n 1)"
FAILED_REQ="$(jq -r '.failedSamples' "$LATEST_PROBE_JSON")"
TOTAL_REQ="$(jq -r '.totalSamples' "$LATEST_PROBE_JSON")"

kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp > "${EVIDENCE_DIR}/scenario-b-events.txt"

REPORT_JSON="${EVIDENCE_DIR}/scenario-b-summary.json"
jq -n \
  --arg scenario "B_POD_DELETION" \
  --arg mechanism "Standard Kubernetes ReplicaSet reconciliation" \
  --arg deletedPod "$TARGET_POD" \
  --arg survivingPod "$SURVIVING_POD" \
  --arg replacementPod "$REPLACEMENT_POD" \
  --arg replacementNode "$REPLACEMENT_NODE" \
  --arg faultTimestamp "$FAULT_TS" \
  --arg recoveryTimestamp "$RECOVERY_TS" \
  --argjson recoveryDurationSeconds "$ELAPSED_SEC" \
  --argjson requirementsAccessibleCount "$REQ_COUNT" \
  --argjson probeTotalSamples "$TOTAL_REQ" \
  --argjson probeFailedSamples "$FAILED_REQ" \
  --arg probeFile "$(basename "$LATEST_PROBE_JSON")" \
  '{
    scenario: $scenario,
    mechanism: $mechanism,
    deletedPod: $deletedPod,
    survivingPod: $survivingPod,
    replacementPod: $replacementPod,
    replacementNode: $replacementNode,
    faultTimestamp: $faultTimestamp,
    recoveryTimestamp: $recoveryTimestamp,
    observedRecoverySeconds: $recoveryDurationSeconds,
    requirementsAccessibleCount: $requirementsAccessibleCount,
    externalProbe: {
      totalSamples: $probeTotalSamples,
      failedSamples: $probeFailedSamples,
      evidenceFile: $probeFile
    }
  }' > "$REPORT_JSON"

echo "  [${RECOVERY_TS}] PASS: Replacement pod ${REPLACEMENT_POD} Ready on ${REPLACEMENT_NODE} in ${ELAPSED_SEC}s (probe ${FAILED_REQ}/${TOTAL_REQ} failed)."
echo "  Evidence saved to ${REPORT_JSON}"

