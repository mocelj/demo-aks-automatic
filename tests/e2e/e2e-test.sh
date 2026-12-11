#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
APP_URL="${1:-${APP_BASE_URL:-}}"

PF_PID=""
TMP_DIR="$(mktemp -d)"
cleanup() {
  rm -rf "$TMP_DIR"
  if [[ -n "$PF_PID" ]]; then
    kill "$PF_PID" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [[ -z "$APP_URL" ]]; then
  LB_IP="$(kubectl get svc rail-frontend -n "$NAMESPACE" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || echo "")"
  [[ -n "$LB_IP" ]] && APP_URL="http://${LB_IP}"
fi
if [[ -z "$APP_URL" ]] || ! curl -fsS --max-time 5 "${APP_URL}/api/health" >/dev/null 2>&1; then
  kubectl port-forward -n "$NAMESPACE" svc/rail-frontend 18086:80 >/dev/null 2>&1 &
  PF_PID=$!
  sleep 3
  APP_URL="http://127.0.0.1:18086"
fi

echo "=== [e2e] Running baseline smoke suite against ${APP_URL} ==="
"${REPO_ROOT}/tests/smoke/smoke-test.sh" "$APP_URL"

echo "=== [e2e] Verifying negative security/validation cases ==="
BAD_FILE="${TMP_DIR}/payload.exe"
printf 'MZ' > "$BAD_FILE"
BAD_STATUS="$(curl -s -o /dev/null -w '%{http_code}' -X POST "${APP_URL}/api/requirements/RAIL-001/attachments" -F "file=@${BAD_FILE}")"
echo "  Disallowed .exe upload returned HTTP ${BAD_STATUS}"
[[ "$BAD_STATUS" == "400" ]]

NOT_FOUND_STATUS="$(curl -s -o /dev/null -w '%{http_code}' "${APP_URL}/api/requirements/RAIL-999999")"
echo "  Missing requirement lookup returned HTTP ${NOT_FOUND_STATUS}"
[[ "$NOT_FOUND_STATUS" == "404" ]]

echo "=== [e2e] Sampling 12 requests to observe active backend instances ==="
SEEN_PODS_FILE="${TMP_DIR}/pods.txt"
for _ in $(seq 1 12); do
  curl -fsSL "${APP_URL}/api/instance" | jq -r '.podName' >> "$SEEN_PODS_FILE"
done
echo "  Observed pod distribution:"
sort "$SEEN_PODS_FILE" | uniq -c | sed 's/^/    /'

echo "=== [e2e] PASS: All E2E checks succeeded ==="
