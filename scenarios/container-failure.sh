#!/usr/bin/env bash
set -euo pipefail

# Scenario A (P0): JVM Process Termination Inside Container
# Demonstrates kubelet container restart within the SAME pod while surviving replica serves traffic.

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

echo "=== [Scenario A: Container Process Failure (P0)] ==="
echo "Mechanism under test: Kubernetes kubelet container restart policy (same Pod object)."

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
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18081:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
  APP_URL="http://127.0.0.1:18081"
fi

TARGET_POD="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o jsonpath='{.items[0].metadata.name}')"
TARGET_NODE="$(kubectl get pod "$TARGET_POD" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}')"
INITIAL_RESTARTS="$(kubectl get pod "$TARGET_POD" -n "$NAMESPACE" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
INITIAL_UID="$(kubectl get pod "$TARGET_POD" -n "$NAMESPACE" -o jsonpath='{.metadata.uid}')"

echo "  Target pod        : ${TARGET_POD} (uid=${INITIAL_UID})"
echo "  Worker node       : ${TARGET_NODE}"
echo "  Initial restarts  : ${INITIAL_RESTARTS}"
echo "  External probe URL: ${APP_URL}"

PROBE_PREFIX="scenario-a-probe"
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
echo "  [${FAULT_TS}] Terminating PID 1 (Java process) inside ${TARGET_POD}..."
kubectl exec -n "$NAMESPACE" "$TARGET_POD" -c backend -- /bin/sh -c "kill -TERM 1" || true

EXPECTED_RESTARTS=$(( INITIAL_RESTARTS + 1 ))
RECOVERED="false"
for _ in $(seq 1 180); do
  CUR_RESTARTS="$(kubectl get pod "$TARGET_POD" -n "$NAMESPACE" -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo "$INITIAL_RESTARTS")"
  CUR_READY="$(kubectl get pod "$TARGET_POD" -n "$NAMESPACE" -o jsonpath='{.status.containerStatuses[0].ready}' 2>/dev/null || echo "false")"
  DEPLOY_READY="$(kubectl get deploy rail-requirements -n "$NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo "0")"
  if (( CUR_RESTARTS >= EXPECTED_RESTARTS )) && [[ "$CUR_READY" == "true" && "$DEPLOY_READY" == "2" ]]; then
    RECOVERED="true"
    break
  fi
  sleep 1
done

RECOVERY_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ELAPSED_SEC="$(python3 -c "import time; print(round(time.monotonic() - ${T0}, 2))")"
FINAL_RESTARTS="$(kubectl get pod "$TARGET_POD" -n "$NAMESPACE" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
FINAL_UID="$(kubectl get pod "$TARGET_POD" -n "$NAMESPACE" -o jsonpath='{.metadata.uid}')"

sleep 3
kill -TERM "$PROBE_PID" >/dev/null 2>&1 || true
wait "$PROBE_PID" 2>/dev/null || true
PROBE_PID=""

if [[ "$RECOVERED" != "true" ]]; then
  echo "ERROR: Container did not return to Ready within 180s." >&2
  exit 1
fi

LATEST_PROBE_JSON="$(ls -t "${EVIDENCE_DIR}/${PROBE_PREFIX}"-*.json | head -n 1)"
FAILED_REQ="$(jq -r '.failedSamples' "$LATEST_PROBE_JSON")"
TOTAL_REQ="$(jq -r '.totalSamples' "$LATEST_PROBE_JSON")"

kubectl describe pod "$TARGET_POD" -n "$NAMESPACE" > "${EVIDENCE_DIR}/scenario-a-describe-pod.txt"
kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp > "${EVIDENCE_DIR}/scenario-a-events.txt"

REPORT_JSON="${EVIDENCE_DIR}/scenario-a-summary.json"
jq -n \
  --arg scenario "A_CONTAINER_PROCESS_KILL" \
  --arg mechanism "Kubernetes kubelet container restart within existing Pod" \
  --arg targetPod "$TARGET_POD" \
  --arg targetNode "$TARGET_NODE" \
  --arg podUidBefore "$INITIAL_UID" \
  --arg podUidAfter "$FINAL_UID" \
  --argjson samePodObject "$([[ "$INITIAL_UID" == "$FINAL_UID" ]] && echo true || echo false)" \
  --argjson restartsBefore "$INITIAL_RESTARTS" \
  --argjson restartsAfter "$FINAL_RESTARTS" \
  --arg faultTimestamp "$FAULT_TS" \
  --arg recoveryTimestamp "$RECOVERY_TS" \
  --argjson recoveryDurationSeconds "$ELAPSED_SEC" \
  --argjson probeTotalSamples "$TOTAL_REQ" \
  --argjson probeFailedSamples "$FAILED_REQ" \
  --arg probeFile "$(basename "$LATEST_PROBE_JSON")" \
  '{
    scenario: $scenario,
    mechanism: $mechanism,
    targetPod: $targetPod,
    targetNode: $targetNode,
    podUidBefore: $podUidBefore,
    podUidAfter: $podUidAfter,
    samePodObject: $samePodObject,
    restartsBefore: $restartsBefore,
    restartsAfter: $restartsAfter,
    faultTimestamp: $faultTimestamp,
    recoveryTimestamp: $recoveryTimestamp,
    observedRecoverySeconds: $recoveryDurationSeconds,
    externalProbe: {
      totalSamples: $probeTotalSamples,
      failedSamples: $probeFailedSamples,
      evidenceFile: $probeFile
    }
  }' > "$REPORT_JSON"

echo "  [${RECOVERY_TS}] PASS: Same pod ${TARGET_POD} recovered in ${ELAPSED_SEC}s (restarts ${INITIAL_RESTARTS} -> ${FINAL_RESTARTS}, probe ${FAILED_REQ}/${TOTAL_REQ} failed)."
echo "  Evidence saved to ${REPORT_JSON}"

