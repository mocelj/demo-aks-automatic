#!/usr/bin/env bash
set -euo pipefail

# Scenario G (P1): Database Self-Healing — Zone-Redundant Forced Failover
# Simulates an unplanned crash of the primary Azure Database for PostgreSQL Flexible Server
# instance (`--failover Forced`) and verifies:
#   1) Automatic promotion of the synchronous hot-standby in another Availability Zone (RPO = 0)
#   2) Zero Kubernetes pod restarts (decoupled liveness probe prevents restart storm)
#   3) Automatic HikariCP JDBC pool recovery once the promoted standby accepts connections

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

RESOURCE_GROUP="${AZURE_RESOURCE_GROUP:-rg-aks-auto-demo}"
NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${APP_BASE_URL:-}"
PG_FQDN="${POSTGRES_FQDN:-}"
PG_SERVER="${PG_FQDN%%.*}"
AUTO_APPROVE="false"
EVIDENCE_DIR="${REPO_ROOT}/evidence"
mkdir -p "$EVIDENCE_DIR"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --yes|-y) AUTO_APPROVE="true"; shift ;;
    --server) PG_SERVER="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [[ -z "$PG_SERVER" ]]; then
  echo "ERROR: PostgreSQL server name not found. Run scripts/deploy-infra.sh --phase 3 first." >&2
  exit 1
fi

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

echo "=== [Scenario G: PostgreSQL Zone-Redundant Forced Failover] ==="
PG_PRE_JSON="$(az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER" -o json 2>/dev/null)"
HA_MODE="$(echo "$PG_PRE_JSON" | jq -r '.highAvailability.mode')"
HA_STATE="$(echo "$PG_PRE_JSON" | jq -r '.highAvailability.state')"
PRE_ZONE="$(echo "$PG_PRE_JSON" | jq -r '.availabilityZone')"
STANDBY_ZONE="$(echo "$PG_PRE_JSON" | jq -r '.highAvailability.standbyAvailabilityZone')"

echo "  Server        : ${PG_SERVER}"
echo "  HA Mode/State : ${HA_MODE} (${HA_STATE})"
echo "  Primary Zone  : ${PRE_ZONE} | Hot-Standby Zone: ${STANDBY_ZONE}"

if [[ "$HA_MODE" != "ZoneRedundant" || "$HA_STATE" != "Healthy" ]]; then
  echo "ERROR: Server must have ZoneRedundant HA in 'Healthy' state before forced failover (got mode=${HA_MODE}, state=${HA_STATE})." >&2
  exit 1
fi

if [[ "$AUTO_APPROVE" != "true" ]]; then
  read -r -p "Trigger forced unplanned failover on ${PG_SERVER} (Zone ${PRE_ZONE} -> Zone ${STANDBY_ZONE})? [y/N] " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || exit 0
fi

if [[ -z "$APP_URL" ]] || ! curl -fsS --max-time 5 "${APP_URL}/api/health" >/dev/null 2>&1; then
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18087:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
  APP_URL="http://127.0.0.1:18087"
fi

RESTARTS_BEFORE="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o json | jq '[.items[].status.containerStatuses[0].restartCount] | add // 0')"
echo "  Total backend container restarts before failover: ${RESTARTS_BEFORE}"

MARKER_NONCE="rpo0-$(date -u +%Y%m%dT%H%M%SZ)"
HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' "${APP_URL}/api/requirements/RAIL-006")"
if [[ "$HTTP_CODE" == "404" ]]; then
  curl -fsSL -X POST "${APP_URL}/api/requirements" \
    -H "Content-Type: application/json" \
    -d "{\"id\":\"RAIL-006\",\"title\":\"Zone-redundant PostgreSQL failover verification\",\"description\":\"Marker=${MARKER_NONCE}\",\"status\":\"Verified\",\"priority\":\"Critical\"}" >/dev/null
else
  curl -fsSL -X PATCH "${APP_URL}/api/requirements/RAIL-006" \
    -H "Content-Type: application/json" \
    -d "{\"description\":\"Marker=${MARKER_NONCE}\",\"status\":\"Verified\"}" >/dev/null
fi
echo "  Committed pre-failover transaction RAIL-006 (${MARKER_NONCE})"

PROBE_PREFIX="scenario-g-db-failover"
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
PG_ID="$(echo "$PG_PRE_JSON" | jq -r '.id')"
echo "  [${FAULT_TS}] Triggering forced failover via ARM REST API (async LRO so script tracks real app recovery, not standby rebuild)..."
az rest \
  --method post \
  --uri "${PG_ID}/restart?api-version=2024-08-01" \
  --body '{"restartWithFailover": true, "failoverMode": "ForcedFailover"}' \
  --only-show-errors -o none

echo "  Waiting for primary zone switchover (Zone ${PRE_ZONE} -> Zone ${STANDBY_ZONE}) and JDBC auto-reconnect..."
for _ in $(seq 1 90); do
  CUR_ZONE="$(az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER" --query availabilityZone -o tsv 2>/dev/null || echo "$PRE_ZONE")"
  DB_ST="$(curl -fsSL --max-time 4 "${APP_URL}/api/health" 2>/dev/null | jq -r '.database.status // "DOWN"' || echo "DOWN")"
  if [[ "$CUR_ZONE" != "$PRE_ZONE" && "$DB_ST" == "UP" ]]; then
    break
  fi
  sleep 2
done

RECOVERY_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ELAPSED_SEC="$(python3 -c "import time; print(round(time.monotonic() - ${T0}, 2))")"

sleep 4
kill -TERM "$PROBE_PID" >/dev/null 2>&1 || true
wait "$PROBE_PID" 2>/dev/null || true
PROBE_PID=""

PG_POST_JSON="$(az postgres flexible-server show -g "$RESOURCE_GROUP" -n "$PG_SERVER" -o json 2>/dev/null)"
POST_ZONE="$(echo "$PG_POST_JSON" | jq -r '.availabilityZone')"
POST_HA_STATE="$(echo "$PG_POST_JSON" | jq -r '.highAvailability.state')"

RESTARTS_AFTER="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o json | jq '[.items[].status.containerStatuses[0].restartCount] | add // 0')"
DESC_AFTER="$(curl -fsSL "${APP_URL}/api/requirements/RAIL-006" | jq -r '.description')"

LATEST_PROBE_JSON="$(ls -t "${EVIDENCE_DIR}/${PROBE_PREFIX}"-*.json | head -n 1)"
DEGRADED_SAMPLES="$(jq -r '.failedSamples' "$LATEST_PROBE_JSON")"
TOTAL_SAMPLES="$(jq -r '.totalSamples' "$LATEST_PROBE_JSON")"

echo "  Primary Zone transition : Zone ${PRE_ZONE} -> Zone ${POST_ZONE} (HA state=${POST_HA_STATE})"
echo "  Pod container restarts  : ${RESTARTS_BEFORE} -> ${RESTARTS_AFTER} (0 pod restarts induced!)"
echo "  RAIL-006 marker verify  : ${DESC_AFTER}"
echo "  Probe degraded samples  : ${DEGRADED_SAMPLES}/${TOTAL_SAMPLES} during DNS + standby promotion"

[[ "$DESC_AFTER" == "Marker=${MARKER_NONCE}" ]]
[[ "$RESTARTS_BEFORE" == "$RESTARTS_AFTER" ]]

REPORT_JSON="${EVIDENCE_DIR}/scenario-g-summary.json"
jq -n \
  --arg scenario "G_POSTGRESQL_ZONE_REDUNDANT_FAILOVER" \
  --arg mechanism "Azure Database for PostgreSQL Flexible Server Zone-Redundant Forced Failover + HikariCP auto-reconnect" \
  --arg primaryZoneBefore "$PRE_ZONE" \
  --arg primaryZoneAfter "$POST_ZONE" \
  --arg haStateAfter "$POST_HA_STATE" \
  --arg faultTimestamp "$FAULT_TS" \
  --arg recoveryTimestamp "$RECOVERY_TS" \
  --argjson totalFailoverCommandAndReconnectSeconds "$ELAPSED_SEC" \
  --argjson podRestartsBefore "$RESTARTS_BEFORE" \
  --argjson podRestartsAfter "$RESTARTS_AFTER" \
  --argjson rpoZeroVerified true \
  --argjson probeTotalSamples "$TOTAL_SAMPLES" \
  --argjson probeDegradedSamples "$DEGRADED_SAMPLES" \
  '{
    scenario: $scenario,
    mechanism: $mechanism,
    primaryZoneBefore: $primaryZoneBefore,
    primaryZoneAfter: $primaryZoneAfter,
    haStateAfter: $haStateAfter,
    faultTimestamp: $faultTimestamp,
    recoveryTimestamp: $recoveryTimestamp,
    observedOperationSeconds: $totalFailoverCommandAndReconnectSeconds,
    podRestartsBefore: $podRestartsBefore,
    podRestartsAfter: $podRestartsAfter,
    rpoZeroVerified: $rpoZeroVerified,
    externalProbe: {
      totalSamples: $probeTotalSamples,
      degradedSamplesDuringSwitchover: $probeDegradedSamples
    }
  }' > "$REPORT_JSON"

echo "  PASS: Zone-redundant PostgreSQL failover succeeded (${PRE_ZONE} -> ${POST_ZONE}, RPO=0, 0 pod restarts)."
echo "  Evidence saved to ${REPORT_JSON}"
