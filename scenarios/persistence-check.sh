#!/usr/bin/env bash
set -euo pipefail

# Scenario F (P1): Application-Tier Persistence Across Pod Replacement
# Creates/verifies RAIL-005 + uploads attachment to Azure Files RWX share + PostgreSQL,
# deletes the handling pod, and verifies exact SHA-256 byte integrity after recovery.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${APP_BASE_URL:-}"
EVIDENCE_DIR="${REPO_ROOT}/evidence"
mkdir -p "$EVIDENCE_DIR"

PF_PID=""
TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

echo "=== [Scenario F: PostgreSQL & Azure Files RWX Persistence Check (P1)] ==="
echo "Scope note: Validates stateless compute replacement backed by PostgreSQL + Azure Files RWX (not DB DR)."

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

HEALTH_JSON="$(curl -fsSL --max-time 10 "${APP_URL}/api/health")"
DB_MODE="$(echo "$HEALTH_JSON" | jq -r '.database.mode')"
echo "  Storage mode reported by /api/health: ${DB_MODE}"

REQ_ID="RAIL-005"
HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' "${APP_URL}/api/requirements/${REQ_ID}")"
if [[ "$HTTP_CODE" == "404" ]]; then
  echo "  Creating requirement ${REQ_ID}..."
  curl -fsSL -X POST "${APP_URL}/api/requirements" \
    -H "Content-Type: application/json" \
    -d '{"id":"RAIL-005","title":"Axle counter telemetry persistence across pod failover","description":"Verify requirement metadata in PostgreSQL and attachment bytes on Azure Files RWX survive pod replacement.","status":"In Review","priority":"Critical"}' >/dev/null
else
  echo "  Requirement ${REQ_ID} already present; updating timestamp via PATCH..."
  curl -fsSL -X PATCH "${APP_URL}/api/requirements/${REQ_ID}" \
    -H "Content-Type: application/json" \
    -d '{"status":"Verified"}' >/dev/null
fi

PAYLOAD_FILE="${TMP_DIR}/rail-005-evidence.txt"
cat > "$PAYLOAD_FILE" <<EOF
Rail Signalling & Braking Persistence Verification Artifact
Requirement: ${REQ_ID}
GeneratedAt: $(date -u +%Y-%m-%dT%H:%M:%SZ)
Nonce: $(python3 -c 'import uuid; print(uuid.uuid4())')
EOF
EXPECTED_SHA="$(shasum -a 256 "$PAYLOAD_FILE" | awk '{print $1}')"

HEADER_FILE="${TMP_DIR}/upload-headers.txt"
UPLOAD_JSON="$(curl -fsSL -D "$HEADER_FILE" -X POST "${APP_URL}/api/requirements/${REQ_ID}/attachments" \
  -F "file=@${PAYLOAD_FILE};type=text/plain")"

ATT_ID="$(echo "$UPLOAD_JSON" | jq -r '.id')"
STORED_SHA="$(echo "$UPLOAD_JSON" | jq -r '.checksumSha256')"
UPLOAD_POD="$(awk 'tolower($1)=="x-responding-pod:" {gsub("\r",""); print $2}' "$HEADER_FILE" | tail -n 1)"

if [[ -z "$UPLOAD_POD" ]]; then
  UPLOAD_POD="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o jsonpath='{.items[0].metadata.name}')"
fi

echo "  Uploaded attachment id=${ATT_ID} via pod=${UPLOAD_POD}"
echo "  Original SHA-256      =${EXPECTED_SHA}"
[[ "$STORED_SHA" == "$EXPECTED_SHA" ]]

echo "  Deleting pod ${UPLOAD_POD} to force cross-pod persistence read..."
kubectl delete pod "$UPLOAD_POD" -n "$NAMESPACE" --wait=false >/dev/null
kubectl rollout status deployment/rail-requirements -n "$NAMESPACE" --timeout=5m

if [[ -n "$PF_PID" ]]; then
  kill "$PF_PID" >/dev/null 2>&1 || true
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18085:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
fi

DL_HEADERS="${TMP_DIR}/dl-headers.txt"
DL_FILE="${TMP_DIR}/downloaded-evidence.txt"
curl -fsSL -D "$DL_HEADERS" "${APP_URL}/api/attachments/${ATT_ID}" -o "$DL_FILE"
ACTUAL_SHA="$(shasum -a 256 "$DL_FILE" | awk '{print $1}')"
SERVING_POD="$(awk 'tolower($1)=="x-responding-pod:" {gsub("\r",""); print $2}' "$DL_HEADERS" | tail -n 1)"

REQ_CHECK="$(curl -fsSL "${APP_URL}/api/requirements/${REQ_ID}")"
REQ_TITLE="$(echo "$REQ_CHECK" | jq -r '.title')"

echo "  Retrieved requirement : ${REQ_ID} (${REQ_TITLE})"
echo "  Downloaded from pod   : ${SERVING_POD:-unknown}"
echo "  Post-recovery SHA-256 : ${ACTUAL_SHA}"

if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
  echo "FAIL: Checksum mismatch! expected=${EXPECTED_SHA} actual=${ACTUAL_SHA}" >&2
  exit 1
fi

REPORT_JSON="${EVIDENCE_DIR}/scenario-f-summary.json"
jq -n \
  --arg scenario "F_PERSISTENCE_ACROSS_POD_REPLACEMENT" \
  --arg requirementId "$REQ_ID" \
  --arg attachmentId "$ATT_ID" \
  --arg databaseMode "$DB_MODE" \
  --arg uploadPod "$UPLOAD_POD" \
  --arg downloadPod "${SERVING_POD:-unknown}" \
  --arg sha256Before "$EXPECTED_SHA" \
  --arg sha256After "$ACTUAL_SHA" \
  --argjson checksumMatched true \
  '{
    scenario: $scenario,
    requirementId: $requirementId,
    attachmentId: $attachmentId,
    databaseMode: $databaseMode,
    uploadHandledByPod: $uploadPod,
    downloadServedByPod: $downloadPod,
    sha256Before: $sha256Before,
    sha256After: $sha256After,
    checksumMatched: $checksumMatched,
    scopeBoundary: "Validates stateless application recovery with externalized PostgreSQL + Azure Files RWX; database HA/backup/DR is separate."
  }' > "$REPORT_JSON"

echo "  PASS: ${REQ_ID} metadata and attachment bytes verified intact (SHA-256 match)."
echo "  Evidence saved to ${REPORT_JSON}"

