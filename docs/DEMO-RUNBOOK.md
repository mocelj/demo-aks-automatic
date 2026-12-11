# Operator Demo Runbook (15–20 Minutes)

## Pre-Demo Verification Checklist (T-15 min)

1. Verify Azure context and cluster health:
   ```bash
   ./scripts/reset-demo.sh
   ./scripts/validate.sh
   ```
2. Open three live observation terminals (on macOS, `./scripts/watch.sh --terminals` opens all three automatically):
   - **Terminal 1 (Pods):** `./scripts/watch.sh --pods`
   - **Terminal 2 (Nodes & VM SKUs):** `./scripts/watch.sh --nodes`
   - **Terminal 3 (External Desktop HTTP Probe):** `./scripts/watch.sh --probe`
3. Open the **Rail Requirements Manager** browser UI (`APP_BASE_URL` printed in `.env.local`, or `kubectl port-forward -n rail-demo svc/rail-frontend 8080:80` -> `http://localhost:8080`).

---

## Live Demonstration Script

### 0–3 min: Baseline Architecture & Live Telemetry
- Explain that **Rail Requirements Manager** models a stateful enterprise engineering-requirements application tier on **AKS Automatic** (it is an architectural simulator, not third-party commercial software).
- Point out the top **Instance Telemetry Ribbon**:
  - Active responding pod name, worker node name, JVM `instanceId`, process start time, PostgreSQL latency, and shared `RWX` volume status.
  - Show the **Client HTTP Availability Sampler** cycling across the two active backend pods on separate worker nodes.
- Click `RAIL-001` (`Emergency braking validation`) to show seeded rail safety requirements.

### 3–6 min: Scenario A — Container Process Failure (P0)
- **Run:**
  ```bash
  ./scenarios/container-failure.sh
  ```
- **Observe:**
  - PID 1 (`java`) terminates inside one backend container.
  - In Terminal 1, the **Pod name stays identical** while `RESTARTS` increments (`0 -> 1`).
  - Traffic is served by the second ready replica while the restarted JVM warms up and passes its startup/readiness probes.
  - Once ready, the UI ribbon shows the **same pod name** with a **new `jvm-...` instance ID** and fresh uptime.
- **Key message:** This is node-local `kubelet` container restart + readiness gating.

### 6–9 min: Scenario B — Pod Deletion & ReplicaSet Reconciliation (P0) + Scenario F Persistence
- **Run:**
  ```bash
  ./scenarios/persistence-check.sh
  ```
  *(Or run `./scenarios/pod-failure.sh` followed by uploading/verifying an attachment in the UI.)*
- **Observe:**
  - Requirement `RAIL-005` and a text artifact are written to private PostgreSQL and the `10 GiB` Azure Files `ReadWriteMany` share, recording its `SHA-256` digest.
  - The pod that handled the upload is deleted (`kubectl delete pod`).
  - `ReplicaSet` immediately creates a new pod while the surviving pod serves requests.
  - Click **Verify SHA-256 Now** in the UI (or inspect script output) to prove byte-identical `SHA-256` retrieval from the surviving/replacement pods.
- **Key message:** Standard Kubernetes `ReplicaSet` reconciliation recovers stateless compute; data durability comes from externalized PostgreSQL and Azure Files.

### 9–14 min: Scenario C — Controlled Worker-Node Drain (P1)
- **Run:**
  ```bash
  ./scenarios/node-drain.sh --yes
  ```
- **Observe:**
  - Script verifies cross-node replica placement, `PodDisruptionBudget` (`minAvailable: 1`), and confirms the target node is a **user worker node** (never a managed system node).
  - `kubectl drain` cordons the node (`SchedulingDisabled`) and evicts pods while respecting `PDB`.
  - Evicted pod reschedules onto available worker capacity (or triggers NAP if cluster headroom is full).
- **Key message:** Be explicit — **`kubectl drain` is a voluntary planned maintenance operation**, *not* an unplanned VM crash or an AKS Node Auto-Repair test.

### 14–17 min: Scenario D — Demand-Driven NAP Scale-Out (P1)
- **Run:**
  ```bash
  ./scenarios/nap-scale-out.sh
  ```
- **Observe:**
  - Deploys `rail-batch-processor` (`2 vCPU / 4 GiB` per pod) exceeding free worker node capacity.
  - Pods enter `Pending`; AKS Node Auto-Provisioning (Karpenter) creates `NodeClaim` objects, selects an optimal Azure VM SKU (`node.kubernetes.io/instance-type` in Terminal 2), joins the node, and schedules the batch pods.
  - Script removes `rail-batch-processor`; explain that NAP consolidates underutilized nodes asynchronously per NodePool disruption policy.

### 17–20 min: Telemetry Export & Architectural Boundaries
- Open `evidence/scenario-*-summary.json` (or click **Export CSV / JSON** in the UI) to show measured fault timestamps, recovery durations, and sampled HTTP results.
- Summarize the **Operational Responsibility Matrix**:
  - Sampled HTTP probes (`1.0s`–`1.5s`) measure user-visible availability windows; `0` failed samples does **not** equal a mathematical zero-downtime guarantee.
  - Unplanned **AKS Node Auto-Repair** (reboot -> reimage -> redeploy over ~10–60 minutes) is distinct from `kubectl drain` and `NAP`.
  - Production commercial application adoption still requires vendor validation of multi-replica active-active support, session affinity, shared filesystem locking semantics, and database HA/backup RPO/RTO.

---

## Fallback Playbook
- If public LoadBalancer ingress is restricted on a corporate network, start `kubectl port-forward -n rail-demo svc/rail-frontend 8080:80` and run the exact same UI and scenarios against `http://127.0.0.1:8080`.
- If Azure PostgreSQL maintenance occurs before a session, `./scripts/deploy-app.sh --mode p0` switches cleanly to P0 in-memory mode so Scenarios A, B, C, and D still run live.
- Do not live-debug cloud capacity delays past the timebox; show pre-captured `evidence/*.json` and `docs/VALIDATION-RESULTS.md`.

