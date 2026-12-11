#!/usr/bin/env bash
set -euo pipefail

# Scenario D (P1): Node Auto-Provisioning (NAP / Karpenter) Scale-Out on Pending Pod Demand
# Deploys rail-batch-processor requesting resource capacity beyond existing worker headroom,
# observes NodeClaim + Azure VM provisioning + VM SKU selection, and cleans up batch pods.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"
ACR_LOGIN_SERVER="${ACR_LOGIN_SERVER:-}"
APP_VERSION="${APP_VERSION:-1.0.0}"
EVIDENCE_DIR="${REPO_ROOT}/evidence"
mkdir -p "$EVIDENCE_DIR"

echo "=== [Scenario D: NAP Demand-Driven Node Provisioning (P1)] ==="
echo "Mechanism under test: AKS Node Auto-Provisioning (Karpenter) reacting to Pending pod requests."

echo "=== Pre-test cluster nodes & VM SKUs ==="
kubectl get nodes -L node.kubernetes.io/instance-type,kubernetes.azure.com/mode,karpenter.sh/nodepool
INITIAL_NODES_JSON="$(kubectl get nodes -o json)"
INITIAL_NODE_NAMES="$(echo "$INITIAL_NODES_JSON" | jq -r '.items[].metadata.name' | sort)"

# Compute total allocatable vCPUs on non-system worker nodes so batch demand exceeds existing headroom
USER_ALLOC_MILLICORES="$(echo "$INITIAL_NODES_JSON" | jq '[.items[] | select((.metadata.labels["kubernetes.azure.com/mode"] // "") != "system") | select((any(.spec.taints[]?; .key == "CriticalAddonsOnly")) | not) | .status.allocatable.cpu | if endswith("m") then (rtrimstr("m") | tonumber) else ((tonumber) * 1000) end] | add // 0')"
BATCH_REPLICAS=3
if (( USER_ALLOC_MILLICORES >= 5500 )); then
  # Ensure total batch CPU request (N * 2000m) exceeds free headroom on existing user nodes
  BATCH_REPLICAS=$(( (USER_ALLOC_MILLICORES / 2000) + 2 ))
  if (( BATCH_REPLICAS > 8 )); then
    BATCH_REPLICAS=8
  fi
fi

echo "  Existing user-node allocatable CPU: ${USER_ALLOC_MILLICORES}m"
echo "  Deploying rail-batch-processor: ${BATCH_REPLICAS} replicas x (2000m CPU, 4Gi memory)"

BACKEND_IMAGE="$(kubectl get deploy rail-requirements -n "$NAMESPACE" -o jsonpath='{.spec.template.spec.containers[0].image}')"

START_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
T0="$(python3 -c 'import time; print(time.monotonic())')"

cat <<EOF | kubectl apply -n "$NAMESPACE" -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rail-batch-processor
  labels:
    app.kubernetes.io/name: rail-batch-processor
    app.kubernetes.io/component: batch
    app.kubernetes.io/part-of: aks-demo
spec:
  replicas: ${BATCH_REPLICAS}
  selector:
    matchLabels:
      app.kubernetes.io/name: rail-batch-processor
      app.kubernetes.io/component: batch
  template:
    metadata:
      labels:
        app: rail-batch-processor
        app.kubernetes.io/name: rail-batch-processor
        app.kubernetes.io/component: batch
    spec:
      terminationGracePeriodSeconds: 5
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: rail-batch-processor
      containers:
        - name: batch-worker
          image: "${BACKEND_IMAGE}"
          imagePullPolicy: IfNotPresent
          command:
            - /bin/sh
            - -c
            - "trap 'exit 0' TERM INT; while true; do sleep 5; done"
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop:
                - ALL
          readinessProbe:
            exec:
              command: ["/bin/sh", "-c", "true"]
            periodSeconds: 10
          livenessProbe:
            exec:
              command: ["/bin/sh", "-c", "true"]
            periodSeconds: 15
          resources:
            requests:
              cpu: "2000m"
              memory: 4Gi
            limits:
              cpu: "2000m"
              memory: 4Gi
EOF

OBSERVED_PENDING="false"
for _ in $(seq 1 15); do
  PENDING_COUNT="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-batch-processor --no-headers 2>/dev/null | awk '$3=="Pending"{c++} END{print c+0}')"
  if (( PENDING_COUNT > 0 )); then
    OBSERVED_PENDING="true"
    echo "  Observed ${PENDING_COUNT} Pending batch pod(s); waiting for NAP NodeClaim & VM provisioning..."
    break
  fi
  sleep 1
done

kubectl get nodeclaims -o wide 2>/dev/null || true

echo "=== Waiting up to 10m for NAP worker provisioning and batch rollout ==="
kubectl rollout status deployment/rail-batch-processor -n "$NAMESPACE" --timeout=10m

READY_TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ELAPSED_SEC="$(python3 -c "import time; print(round(time.monotonic() - ${T0}, 2))")"

echo "=== Post-scale-out nodes & selected Azure VM SKUs ==="
kubectl get nodes -L node.kubernetes.io/instance-type,kubernetes.azure.com/mode,karpenter.sh/nodepool | tee "${EVIDENCE_DIR}/scenario-d-nodes.txt"
kubectl get nodeclaims -o wide > "${EVIDENCE_DIR}/scenario-d-nodeclaims.txt" 2>/dev/null || true

POST_NODES_JSON="$(kubectl get nodes -o json)"
POST_NODE_NAMES="$(echo "$POST_NODES_JSON" | jq -r '.items[].metadata.name' | sort)"
NEW_NODE_LIST="$(comm -13 <(echo "$INITIAL_NODE_NAMES") <(echo "$POST_NODE_NAMES") || true)"

NEW_NODES_DETAIL="[]"
if [[ -n "$NEW_NODE_LIST" ]]; then
  NEW_NODES_DETAIL="$(echo "$POST_NODES_JSON" | jq --arg names "$NEW_NODE_LIST" '
    ($names | split("\n") | map(select(length > 0))) as $nlist |
    [.items[] | select(.metadata.name as $n | $nlist | index($n)) | {
      name: .metadata.name,
      instanceType: (.metadata.labels["node.kubernetes.io/instance-type"] // "unknown"),
      nodePool: (.metadata.labels["karpenter.sh/nodepool"] // "default"),
      zone: (.metadata.labels["topology.kubernetes.io/zone"] // "n/a")
    }]
  ')"
fi

echo "=== Cleaning up rail-batch-processor (NAP will consolidate idle capacity per disruption policy) ==="
kubectl delete deployment rail-batch-processor -n "$NAMESPACE" --ignore-not-found

REPORT_JSON="${EVIDENCE_DIR}/scenario-d-summary.json"
jq -n \
  --arg scenario "D_NAP_DEMAND_SCALE_OUT" \
  --arg mechanism "AKS Node Auto-Provisioning (Karpenter) reacting to Pending CPU/memory requests" \
  --argjson batchReplicas "$BATCH_REPLICAS" \
  --arg perReplicaRequest "2000m CPU, 4Gi memory" \
  --argjson observedPendingPods "$OBSERVED_PENDING" \
  --arg startedAt "$START_TS" \
  --arg readyAt "$READY_TS" \
  --argjson scaleOutDurationSeconds "$ELAPSED_SEC" \
  --argjson newNodes "$NEW_NODES_DETAIL" \
  '{
    scenario: $scenario,
    mechanism: $mechanism,
    batchReplicas: $batchReplicas,
    perReplicaRequest: $perReplicaRequest,
    observedPendingPods: $observedPendingPods,
    startedAt: $startedAt,
    readyAt: $readyAt,
    observedScaleOutSeconds: $scaleOutDurationSeconds,
    provisionedWorkerNodes: $newNodes,
    consolidationNote: "Batch deployment removed; NAP consolidates underutilized nodes asynchronously according to NodePool disruption policy."
  }' > "$REPORT_JSON"

echo "  [${READY_TS}] PASS: Batch scale-out (${BATCH_REPLICAS} replicas) scheduled in ${ELAPSED_SEC}s."
echo "  Provisioned nodes: $(echo "$NEW_NODES_DETAIL" | jq -c '.')"
echo "  Evidence saved to ${REPORT_JSON}"

