#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

[[ -f "${REPO_ROOT}/.env" ]] && source "${REPO_ROOT}/.env"
[[ -f "${REPO_ROOT}/.env.local" ]] && source "${REPO_ROOT}/.env.local"

NAMESPACE="${K8S_NAMESPACE:-rail-demo}"

echo "=== [reset-demo] Uncordoning any cordoned user worker nodes ==="
CORDONED_NODES="$(kubectl get nodes -o json | jq -r '.items[] | select(.spec.unschedulable == true) | .metadata.name')"
if [[ -n "$CORDONED_NODES" ]]; then
  while IFS= read -r node; do
    [[ -z "$node" ]] && continue
    echo "  Uncordoning node: ${node}"
    kubectl uncordon "$node"
  done <<< "$CORDONED_NODES"
else
  echo "  No cordoned nodes found."
fi

echo "=== [reset-demo] Removing temporary NAP batch workload if present ==="
kubectl delete deployment rail-batch-processor -n "$NAMESPACE" --ignore-not-found

echo "=== [reset-demo] Ensuring 2/2 replicas Ready for rail-requirements & rail-frontend ==="
kubectl scale deployment rail-requirements -n "$NAMESPACE" --replicas=2
kubectl scale deployment rail-frontend -n "$NAMESPACE" --replicas=2
kubectl scale deployment rail-cockpit -n "$NAMESPACE" --replicas=1 2>/dev/null || true
kubectl rollout status deployment/rail-requirements -n "$NAMESPACE" --timeout=5m
kubectl rollout status deployment/rail-frontend -n "$NAMESPACE" --timeout=5m

# Roll any backend pod that has accumulated container restarts > 0 back to a clean 0-restart baseline
NONZERO_RESTARTS="$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=rail-requirements -o json | jq '[.items[].status.containerStatuses[]?.restartCount // 0 | select(. > 0)] | length')"
if [[ "$NONZERO_RESTARTS" != "0" ]]; then
  echo "=== [reset-demo] Rolling rail-requirements to reset container restart counters to 0 ==="
  kubectl rollout restart deployment/rail-requirements -n "$NAMESPACE"
  kubectl rollout status deployment/rail-requirements -n "$NAMESPACE" --timeout=5m
fi

echo "=== [reset-demo] Resetting database & shared attachments to clean RAIL-001..RAIL-004 baseline ==="
[[ -d "/opt/homebrew/opt/openjdk@21/bin" ]] && export PATH="/opt/homebrew/opt/openjdk@21/bin:$PATH"
kubectl exec -n "$NAMESPACE" deployment/rail-requirements -- sh -c 'rm -rf /app/attachments/* 2>/dev/null || true'
if command -v javac >/dev/null 2>&1; then
  TMP_JAVA="$(mktemp -d)"
  cat > "${TMP_JAVA}/ResetDb.java" <<'EOF'
import java.io.*;
import java.net.*;
import java.nio.file.*;
import java.sql.*;
import java.util.*;
import java.util.zip.*;

public class ResetDb {
  public static void main(String[] args) throws Exception {
    String url = System.getenv("DB_URL");
    if (url == null || url.isBlank()) return;
    Path pgJar = Path.of("/tmp/resetdb/pg.jar");
    try (ZipFile zf = new ZipFile("/app/app.jar")) {
      var entry = zf.stream()
          .filter(e -> e.getName().startsWith("BOOT-INF/lib/postgresql-") && e.getName().endsWith(".jar"))
          .findFirst().orElseThrow();
      try (InputStream in = zf.getInputStream(entry)) {
        Files.copy(in, pgJar, StandardCopyOption.REPLACE_EXISTING);
      }
    }
    try (URLClassLoader cl = new URLClassLoader(new URL[]{pgJar.toUri().toURL()})) {
      Driver d = (Driver) Class.forName("org.postgresql.Driver", true, cl).getDeclaredConstructor().newInstance();
      Properties props = new Properties();
      props.setProperty("user", System.getenv("DB_USERNAME"));
      props.setProperty("password", System.getenv("DB_PASSWORD"));
      try (Connection c = d.connect(url, props);
           Statement s = c.createStatement()) {
        s.executeUpdate("DELETE FROM requirements WHERE id NOT IN ('RAIL-001','RAIL-002','RAIL-003','RAIL-004')");
        s.executeUpdate("DELETE FROM attachments");
        s.executeUpdate("UPDATE requirements SET status='Approved', priority='Critical' WHERE id='RAIL-001'");
        s.executeUpdate("UPDATE requirements SET status='In Review', priority='High' WHERE id='RAIL-002'");
        s.executeUpdate("UPDATE requirements SET status='Open', priority='Critical' WHERE id='RAIL-003'");
        s.executeUpdate("UPDATE requirements SET status='Approved', priority='Medium' WHERE id='RAIL-004'");
        s.executeUpdate("DELETE FROM demo_events");
      }
    }
  }
}
EOF
  javac --release 21 "${TMP_JAVA}/ResetDb.java"
  CLASS_B64="$(base64 < "${TMP_JAVA}/ResetDb.class" | tr -d '\n')"
  rm -rf "$TMP_JAVA"
  kubectl exec -n "$NAMESPACE" deployment/rail-requirements -- sh -e -c "
    mkdir -p /tmp/resetdb
    printf '%s' '${CLASS_B64}' | base64 -d > /tmp/resetdb/ResetDb.class
    java -cp /tmp/resetdb ResetDb
    rm -rf /tmp/resetdb
  "
fi

if kubectl get deployment rail-cockpit -n "$NAMESPACE" >/dev/null 2>&1; then
  echo "=== [reset-demo] Refreshing SRE Operator Cockpit probe history ==="
  kubectl rollout restart deployment/rail-cockpit -n "$NAMESPACE"
  kubectl rollout status deployment/rail-cockpit -n "$NAMESPACE" --timeout=3m
fi

kubectl get pods -n "$NAMESPACE" -o wide
echo "=== [reset-demo] Demo environment restored to steady state ==="

