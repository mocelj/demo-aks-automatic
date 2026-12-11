#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${1:-${APP_BASE_URL:-http://localhost:3000}}"
BASE_URL="${BASE_URL%/}"

echo "[smoke] Testing endpoint: ${BASE_URL}"

for cmd in curl jq shasum; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "[smoke] ERROR: Missing required command '$cmd'" >&2
    exit 1
  fi
done

echo "[smoke] 1/6 Checking UI index..."
UI_HTML="$(curl -fsSL --max-time 10 "${BASE_URL}/")"
echo "$UI_HTML" | grep -q "Rail Requirements Manager"

echo "[smoke] 2/6 Checking /api/instance..."
INSTANCE_JSON="$(curl -fsSL --max-time 10 "${BASE_URL}/api/instance")"
POD_NAME="$(echo "$INSTANCE_JSON" | jq -r '.podName')"
NODE_NAME="$(echo "$INSTANCE_JSON" | jq -r '.nodeName')"
INST_ID="$(echo "$INSTANCE_JSON" | jq -r '.instanceId')"
echo "[smoke]   pod=${POD_NAME} node=${NODE_NAME} instance=${INST_ID}"
[[ -n "$POD_NAME" && "$POD_NAME" != "null" ]]

echo "[smoke] 3/6 Checking /api/health..."
HEALTH_JSON="$(curl -fsSL --max-time 10 "${BASE_URL}/api/health")"
STATUS="$(echo "$HEALTH_JSON" | jq -r '.status')"
DB_STATUS="$(echo "$HEALTH_JSON" | jq -r '.database.status')"
DB_MODE="$(echo "$HEALTH_JSON" | jq -r '.database.mode')"
FS_STATUS="$(echo "$HEALTH_JSON" | jq -r '.fileStorage.status')"
echo "[smoke]   overall=${STATUS} db=${DB_STATUS} (mode=${DB_MODE}) fileStorage=${FS_STATUS}"
[[ "$STATUS" == "UP" && "$DB_STATUS" == "UP" && "$FS_STATUS" == "UP" ]]

echo "[smoke] 4/6 Checking baseline seeded requirements..."
REQS_JSON="$(curl -fsSL --max-time 10 "${BASE_URL}/api/requirements")"
REQ_COUNT="$(echo "$REQS_JSON" | jq 'length')"
echo "[smoke]   requirements count=${REQ_COUNT}"
(( REQ_COUNT >= 4 ))
for seed_id in RAIL-001 RAIL-002 RAIL-003 RAIL-004; do
  echo "$REQS_JSON" | jq -e ".[] | select(.id == \"${seed_id}\")" >/dev/null
done

echo "[smoke] 5/6 Verifying create + patch + attachment SHA-256 round-trip..."
if [[ "$DB_MODE" == "inmemory" ]]; then
  echo "[smoke]   Skipping multi-request stateful mutation check in P0 'inmemory' fallback mode (per-pod H2 is isolated across replicas)."
else
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  TEST_ID="RAIL-$(printf '%04d' $(( 9000 + RANDOM % 999 )))"

  CREATE_RESP="$(curl -fsSL --max-time 10 -X POST "${BASE_URL}/api/requirements" \
    -H "Content-Type: application/json" \
    -d "{\"id\":\"${TEST_ID}\",\"title\":\"Automated smoke verification ${TEST_ID}\",\"description\":\"End-to-end smoke check\",\"status\":\"Open\",\"priority\":\"High\"}")"
  [[ "$(echo "$CREATE_RESP" | jq -r '.id')" == "$TEST_ID" ]]

  PATCH_RESP="$(curl -fsSL --max-time 10 -X PATCH "${BASE_URL}/api/requirements/${TEST_ID}" \
    -H "Content-Type: application/json" \
    -d '{"status":"Verified","priority":"Critical"}')"
  [[ "$(echo "$PATCH_RESP" | jq -r '.status')" == "Verified" ]]

  SAMPLE_FILE="${TMP_DIR}/trackside-telemetry.txt"
  printf 'Rail smoke payload %s @ %s\n' "$TEST_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$SAMPLE_FILE"
  EXPECTED_SHA="$(shasum -a 256 "$SAMPLE_FILE" | awk '{print $1}')"

  UPLOAD_RESP="$(curl -fsSL --max-time 15 -X POST "${BASE_URL}/api/requirements/${TEST_ID}/attachments" \
    -F "file=@${SAMPLE_FILE};type=text/plain")"
  ATT_ID="$(echo "$UPLOAD_RESP" | jq -r '.id')"
  UPLOADED_SHA="$(echo "$UPLOAD_RESP" | jq -r '.checksumSha256')"
  [[ "$UPLOADED_SHA" == "$EXPECTED_SHA" ]]

  DOWNLOADED_FILE="${TMP_DIR}/downloaded.txt"
  curl -fsSL --max-time 15 "${BASE_URL}/api/attachments/${ATT_ID}" -o "$DOWNLOADED_FILE"
  ACTUAL_SHA="$(shasum -a 256 "$DOWNLOADED_FILE" | awk '{print $1}')"
  echo "[smoke]   expected sha256=${EXPECTED_SHA}"
  echo "[smoke]   actual   sha256=${ACTUAL_SHA}"
  [[ "$ACTUAL_SHA" == "$EXPECTED_SHA" ]]
fi

echo "[smoke] 6/6 Checking /api/demo/events..."
EVENTS_COUNT="$(curl -fsSL --max-time 10 "${BASE_URL}/api/demo/events" | jq 'length')"
echo "[smoke]   events count=${EVENTS_COUNT}"
(( EVENTS_COUNT >= 1 ))

echo "[smoke] PASS: All 6 checks succeeded against ${BASE_URL}"
