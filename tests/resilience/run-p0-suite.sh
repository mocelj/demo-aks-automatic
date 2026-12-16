#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

PASSES="${1:-1}"

for run in $(seq 1 "$PASSES"); do
  echo "============================================================"
  echo "=== [resilience] Starting Core Compute Resilience Suite Pass ${run}/${PASSES} ==="
  echo "============================================================"
  "${REPO_ROOT}/scripts/reset-demo.sh"
  "${REPO_ROOT}/scenarios/container-failure.sh"
  "${REPO_ROOT}/scenarios/pod-failure.sh"
  "${REPO_ROOT}/scripts/reset-demo.sh"
done

echo "=== [resilience] PASS: Completed ${PASSES}/${PASSES} resilience pass(es) ==="
