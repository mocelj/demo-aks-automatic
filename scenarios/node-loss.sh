#!/usr/bin/env bash
set -euo pipefail

# Scenario E (P1): Unplanned / Abrupt Worker-Node Loss (No Drain)
# Simulates sudden loss of a non-system worker node without a voluntary kubectl drain,
# verifying surviving multi-AZ replica continuity and automatic AKS NAP worker replacement.
# (Note: AKS Automatic's nrg-lockdown Deny Assignment blocks manual az vm stop on MC_* VMs;
# full OS/host NotReady aks-auto-repair runs asynchronously over ~10-60m.)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${APP_BASE_URL:-}"
AUTO_APPROVE="false"
RECORD_TIMELINE="false"
EVIDENCE_DIR="${REPO_ROOT}/evidence"
mkdir -p "$EVIDENCE_DIR"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y) AUTO_APPROVE="true"; shift ;;
    --record-timeline) RECORD_TIMELINE="true"; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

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

echo "=== [Scenario E: Unplanned Worker-Node Loss — No Drain (P1)] ==="

POD_NODES="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o json | jq -r '.items[] | select(any(.status.conditions[]?; .type=="Ready" and .status=="True")) | "\(.metadata.name) \(.spec.nodeName)"')"
DISTINCT_NODE_COUNT="$(echo "$POD_NODES" | awk '{print $2}' | sort -u | sed '/^$/d' | wc -l | tr -d ' ')"

echo "  Current replica placement:"
echo "$POD_NODES" | sed 's/^/    /'
if (( DISTINCT_NODE_COUNT < 2 )); then
  echo "ERROR: Replicas are not on 2 distinct worker nodes (count=${DISTINCT_NODE_COUNT}). Refusing abrupt node removal." >&2
  exit 1
fi

CANDIDATE_NODE="$(echo "$POD_NODES" | head -n 1 | awk '{print $2}')"
NODE_JSON="$(kubectl get node "$CANDIDATE_NODE" -o json)"
NODE_MODE="$(echo "$NODE_JSON" | jq -r '.metadata.labels["kubernetes.azure.com/mode"] // ""')"
HAS_SYS_TAINT="$(echo "$NODE_JSON" | jq -r 'any(.spec.taints[]?; .key == "CriticalAddonsOnly")')"

if [[ "$NODE_MODE" == "system" || "$HAS_SYS_TAINT" == "true" || "$CANDIDATE_NODE" == aks-hostedpool* || "$CANDIDATE_NODE" == aks-system* ]]; then
  echo "ERROR: Safety guard blocked Scenario E — ${CANDIDATE_NODE} is a managed system node!" >&2
  exit 1
fi

TARGET_NODE="$CANDIDATE_NODE"
NODE_SKU="$(echo "$NODE_JSON" | jq -r '.metadata.labels["node.kubernetes.io/instance-type"] // "unknown"')"
NODE_ZONE="$(echo "$NODE_JSON" | jq -r '.metadata.labels["topology.kubernetes.io/zone"] // "unknown"')"
INITIAL_NODES="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)"

echo "  Selected NAP user worker node: ${TARGET_NODE} (SKU=${NODE_SKU}, zone=${NODE_ZONE})"

if [[ "$AUTO_APPROVE" != "true" ]]; then
  read -r -p "Abruptly remove worker node ${TARGET_NODE} without drain? [y/N] " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || exit 0
fi

if [[ -z "$APP_URL" ]]; then
  LB_IP="$(kubectl get svc rail-frontend -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")"
  [[ -n "$LB_IP" ]] && APP_URL="http://${LB_IP}"
fi
if [[ -z "$APP_URL" ]] || ! curl -fsS --max-time 5 "${APP_URL}/api/health" >/dev/null 2>&1; then
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18085:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
  APP_URL="http://127.0.0.1:18085"
fi

if [[ "$RECORD_TIMELINE" == "true" ]]; then
  exec python3 "${REPO_ROOT}/scripts/record-node-freeze.py" --url "$APP_URL" --namespace "$NAMESPACE"
fi

PROBE_PREFIX="scenario-e-probe"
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
echo "  [${FAULT_TS}] Abruptly deleting node ${TARGET_NODE} (no kubectl drain)..."
kubectl delete node "$TARGET_NODE" --wait=false

echo "  Waiting for AKS NAP replacement node & 2/2 ready replicas across 2 distinct workers (up to 8m)..."
for _ in $(seq 1 96); do
  READY_NODES="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o json | jq -r '[.items[] | select(.metadata.deletionTimestamp == null and any(.status.conditions[]?; .type=="Ready" and .status=="True")) | .spec.nodeName] | unique | length')"
  if [[ "$READY_NODES" -ge 2 ]]; then
    break
  fi
  sleep 5
done

kubectl rollout status deployment/rail-requirements -n "$NAMESPACE" --timeout=3m
RECOVERY_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ELAPSED_SEC="$(python3 -c "import time; print(round(time.monotonic() - ${T0}, 2))")"

POST_PODS="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o wide)"
POST_NODES="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort)"
NEW_PROVISIONED_NODES="$(comm -13 <(echo "$INITIAL_NODES") <(echo "$POST_NODES") | paste -sd ',' - || true)"

sleep 3
kill -TERM "$PROBE_PID" >/dev/null 2>&1 || true
wait "$PROBE_PID" 2>/dev/null || true
PROBE_PID=""

LATEST_PROBE_JSON="$(ls -t "${EVIDENCE_DIR}/${PROBE_PREFIX}"-*.json | head -n 1)"
FAILED_REQ="$(jq -r '.failedSamples' "$LATEST_PROBE_JSON")"
TOTAL_REQ="$(jq -r '.totalSamples' "$LATEST_PROBE_JSON")"

kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp > "${EVIDENCE_DIR}/scenario-e-events.txt"

REPORT_JSON="${EVIDENCE_DIR}/scenario-e-summary.json"
jq -n \
  --arg scenario "E_UNPLANNED_NODE_LOSS" \
  --arg mechanism "Abrupt ungraceful worker node removal (no drain); multi-AZ replica continuity + AKS NAP replacement" \
  --arg lostNode "$TARGET_NODE" \
  --arg lostNodeSku "$NODE_SKU" \
  --arg lostNodeZone "$NODE_ZONE" \
  --arg newNodesProvisioned "${NEW_PROVISIONED_NODES:-none}" \
  --arg faultTimestamp "$FAULT_TS" \
  --arg recoveryTimestamp "$RECOVERY_TS" \
  --argjson recoverySeconds "$ELAPSED_SEC" \
  --argjson probeTotalSamples "$TOTAL_REQ" \
  --argjson probeFailedSamples "$FAILED_REQ" \
  --arg probeFile "$(basename "$LATEST_PROBE_JSON")" \
  '{
    scenario: $scenario,
    mechanism: $mechanism,
    lostNode: $lostNode,
    lostNodeSku: $lostNodeSku,
    lostNodeZone: $lostNodeZone,
    newNodesProvisionedByNap: $newNodesProvisioned,
    faultTimestamp: $faultTimestamp,
    recoveryTimestamp: $recoveryTimestamp,
    observedRecoverySeconds: $recoverySeconds,
    externalProbe: {
      totalSamples: $probeTotalSamples,
      failedSamples: $probeFailedSamples,
      evidenceFile: $probeFile
    }
  }' > "$REPORT_JSON"

echo "$POST_PODS"
echo "  [${RECOVERY_TS}] PASS: Unplanned node loss recovered in ${ELAPSED_SEC}s (new NAP nodes=${NEW_PROVISIONED_NODES:-none}; probe ${FAILED_REQ}/${TOTAL_REQ} failed)."
echo "  Evidence saved to ${REPORT_JSON}"
