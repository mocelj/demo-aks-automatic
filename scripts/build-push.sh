#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

ACR_NAME="${ACR_NAME:-}"
APP_VERSION="${APP_VERSION:-1.0.0}"
SUBSCRIPTION="${AZURE_SUBSCRIPTION:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --acr-name) ACR_NAME="$2"; shift 2 ;;
    --version) APP_VERSION="$2"; shift 2 ;;
    --subscription) SUBSCRIPTION="$2"; shift 2 ;;
    *) echo "Unknown argument: $1" >&2; exit 1 ;;
  esac
done

if [[ -z "$ACR_NAME" ]]; then
  echo "ERROR: ACR_NAME is not set. Run scripts/deploy-infra.sh first or pass --acr-name." >&2
  exit 1
fi

if [[ "$APP_VERSION" == "latest" ]]; then
  echo "ERROR: 'latest' image tag is disallowed by AKS Automatic Deployment Safeguards. Specify an explicit version (e.g. 1.0.0)." >&2
  exit 1
fi

[[ -n "$SUBSCRIPTION" ]] && az account set --subscription "$SUBSCRIPTION"

echo "=== [build-push] Building linux/amd64 rail-backend:${APP_VERSION} in ACR ${ACR_NAME} ==="
az acr build \
  --registry "$ACR_NAME" \
  --image "rail-backend:${APP_VERSION}" \
  --platform linux/amd64 \
  --file "${REPO_ROOT}/application/Dockerfile.backend" \
  "${REPO_ROOT}/application/backend" \
  --only-show-errors

echo "=== [build-push] Building linux/amd64 rail-frontend:${APP_VERSION} in ACR ${ACR_NAME} ==="
az acr build \
  --registry "$ACR_NAME" \
  --image "rail-frontend:${APP_VERSION}" \
  --platform linux/amd64 \
  --file "${REPO_ROOT}/application/Dockerfile.frontend" \
  "${REPO_ROOT}/application/frontend" \
  --only-show-errors

echo "=== [build-push] Building linux/amd64 rail-cockpit:${APP_VERSION} in ACR ${ACR_NAME} ==="
az acr build \
  --registry "$ACR_NAME" \
  --image "rail-cockpit:${APP_VERSION}" \
  --platform linux/amd64 \
  --file "${REPO_ROOT}/application/Dockerfile.cockpit" \
  "${REPO_ROOT}/application/cockpit" \
  --only-show-errors

echo "=== [build-push] Verifying repository tags in ${ACR_NAME} ==="
az acr repository show-tags --name "$ACR_NAME" --repository rail-backend -o table 2>/dev/null
az acr repository show-tags --name "$ACR_NAME" --repository rail-frontend -o table 2>/dev/null
az acr repository show-tags --name "$ACR_NAME" --repository rail-cockpit -o table 2>/dev/null
echo "=== [build-push] COMPLETE ==="

