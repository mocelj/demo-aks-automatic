# Hands-On Resilience Workbook & Scenario Guide

This workbook walks step-by-step through evaluating **AKS Automatic** compute self-healing, demand-driven Node Auto-Provisioning (NAP), and stateful data-tier failover. Each lab exercise pairs **exact commands**, **expected telemetry**, and **architectural scope boundaries** (including what each experiment does *not* prove).

---

## Workspace Layout (Before Running Exercises)

To observe **client-perceived availability** alongside **cluster reconciliation** simultaneously, open two views side by side:

- **Left pane — Browser (`APP_BASE_URL` from `.env.local`):** Open the **Rail Requirements Manager** web UI over HTTPS.
- **Right pane — SRE Operator Cockpit + Azure Managed Grafana (or CLI watches):**
  - **Tab 1 — Hosted SRE Operator Cockpit (`<APP_BASE_URL>/cockpit/`):** Click **`SRE Operator Cockpit ->`** in the top-right header of the web UI to inspect the live Multi-Zone Pod -> Private DNS -> PostgreSQL connection map, sticky per-pod HTTP availability bars, `Nodes`, `Pods`, and `Namespace Events`. *(Alternatively run `./scripts/watch.sh --cockpit` locally for a desktop-originated HTTP probe.)*
  - **Tab 2 — Azure Managed Grafana (`GRAFANA_ENDPOINT` from `.env.local`):** Open **Dashboards -> Azure Managed Prometheus -> `Kubernetes / Compute Resources / Namespace (Pods)`** (`namespace = rail-demo`), **`Kubernetes / Compute Resources / Cluster`**, and **Dashboards -> Azure Monitor -> `Azure / Insights / PostgreSQL / Flexible Server Monitoring (V2)`** (`Last 15 minutes`, `10s` refresh).
  - **Optional CLI Terminal Watches (`./scripts/watch.sh --terminals`):**
    1. **Pods:** `./scripts/watch.sh --pods`
    2. **Nodes & VM SKUs:** `./scripts/watch.sh --nodes`
    3. **External Desktop HTTP Probe:** `./scripts/watch.sh --probe`

Reset to a clean `2/2` baseline before starting:
```bash
./scripts/reset-demo.sh
./scripts/validate.sh
```

---

## Exercise 0 — Architecture & Telemetry Baseline

### Procedure
1. Review the topology diagram (`docs/assets/architecture.svg`).
2. In the web UI, inspect the **Top Instance Telemetry Ribbon** (Responding Pod, Worker Node, JVM Instance ID, Database `postgres ~1 ms`, Shared Volume `RWX`).
3. Observe the **Client HTTP Availability Sampler** alternating between green and blue bars.
4. Select `RAIL-001` (*Emergency braking validation*) and `RAIL-002` (*Signalling interface compatibility*).

### Expected Telemetry
- Two distinct pod colors alternate across consecutive HTTP samples, confirming requests are load-balanced across two active backend pods.
- Both `rail-requirements` replicas run on **separate `Standard_D4als_v6` worker nodes** across Availability Zones, while AKS platform components run on isolated system nodes (`aks-hostedpool-*` and `system-surge`).

### Architectural Notes
- The workload separates **stateless Java 21 compute replicas** from **private Azure Database for PostgreSQL** and **Azure Files NFS v4.1** storage.
- **AKS Automatic** enforces Deployment Safeguards, Pod Security Standards, Cilium overlay networking, and Node Auto-Provisioning by default without manual node-pool definitions.
- Throughout these exercises, keep **externally sampled HTTP availability** separate from **internal Kubernetes recovery duration**.

---

## Exercise 1 — Scenario A: In-Pod JVM Process Crash

### Procedure
```bash
./scenarios/container-failure.sh
```

### Expected Telemetry
- **Pods view:** The target pod name **remains unchanged**, its status briefly cycles, and `RESTARTS` increments (`0 -> 1`).
- **HTTP probe & UI:** Traffic shifts to the surviving replica on the second worker node (`0` failed 1.0s external probe samples in baseline runs).
- **Grafana (`Namespace (Pods)`):** The crashed pod's memory working set drops to `0` and rebounds while CPU spikes for ~15–20s during Spring Boot startup.
- **~20 seconds later:** Once startup and readiness probes pass, the pod rejoins Service endpoints — keeping the same `podName` with a **new `jvm-...` Instance ID** and reset uptime.

### Architectural Notes & Scope Boundaries
- **Control loop tested:** Node-local **`kubelet` container restart** inside an existing Pod sandbox — no `ReplicaSet` scheduling or VM provisioning is involved.
- **Why traffic stays healthy during JVM warm-up:** Two active replicas combined with **decoupled `startupProbe` / `readinessProbe` / `livenessProbe`** keep traffic off the restarting container until Spring Boot is ready.
- **Measurement boundary:** A `1.0s` polling probe confirms request continuity across sampling intervals, not mathematical zero sub-second resets for an in-flight TCP request at the instant PID 1 exits.

---

## Exercise 2 — Scenario B & F: Pod Deletion & Stateful Persistence

### Procedure
1. Run the combined persistence + pod-replacement check:
   ```bash
   ./scenarios/persistence-check.sh
   ```
   *(Or create a requirement + upload a `.txt`/`.pdf` attachment in the UI, note the `Responding Pod`, and run `./scenarios/pod-failure.sh`.)*
2. Select **`RAIL-005`** in the UI and click **`Verify SHA-256 Now`** on `rail-005-evidence.txt`.

### Expected Telemetry
- `RAIL-005` metadata and its attachment file are written via Pod A along with an initial `SHA-256` digest.
- Pod A is deleted (`Terminating`); the `ReplicaSet` controller immediately creates a replacement pod (`Running` in ~19s) while Pod B serves all requests (retaining its sticky bar color in the probe chart until the replacement pod joins with a new color).
- Clicking **Verify SHA-256 Now** downloads the attachment via the surviving/replacement pod and confirms a byte-identical **`MATCH`**.

### Architectural Notes & Scope Boundaries
- **Control loop tested:** Standard Kubernetes **`ReplicaSet` reconciliation** paired with externalized state.
- **Storage posture:** Relational state resides in private **PostgreSQL Flexible Server**, and shared files reside on **Azure Files NFS v4.1 with TLS encryption-in-transit (`encryptInTransit: true`)** over a Private Endpoint with Storage Account shared keys disabled (`allowSharedKeyAccess: false`).
- **Scope boundary:** Kubernetes self-healing recovers only stateless compute; database HA, point-in-time backups, and storage RPO/RTO are governed independently at the Azure data layer.

---

## Exercise 3 — Scenario C: Controlled Worker-Node Drain (Planned Maintenance)

### Procedure
```bash
./scenarios/node-drain.sh --yes
```

### Expected Telemetry
- Pre-checks confirm `PodDisruptionBudget` (`minAvailable: 1`), verify replicas sit on **distinct worker nodes**, and refuse to drain `system` nodes.
- **Nodes view:** One user worker transitions to `Ready,SchedulingDisabled`.
- **Pods view:** One backend replica is evicted while `PodDisruptionBudget` keeps the second replica running (`144/144` HTTP 200 checks in reference runs).
- Because strict `topologySpreadConstraints` (`whenUnsatisfiable: DoNotSchedule`) forbid co-locating both replicas on the remaining node, **AKS Node Auto-Provisioning (NAP)** provisions a fresh `Standard_D4als_v6` worker in ~2 minutes and consolidates the drained node.

### Architectural Notes & Scope Boundaries
- **Control loop tested:** Voluntary eviction (`kubectl drain`) coordinated with **`PodDisruptionBudget`**, **`topologySpreadConstraints`**, and **AKS NAP**.
- **Critical distinction:** **`kubectl drain` is a planned, voluntary maintenance operation** — it does **not** test unplanned VM failure or **AKS Node Auto-Repair**. Real AKS Node Auto-Repair (`reboot -> reimage -> redeploy` when a node stays `NotReady` >5 minutes) runs asynchronously over ~10–60 minutes.

### Scenario E — Unplanned Worker-Node Loss (`./scenarios/node-loss.sh` or `docs/assets/node-auto-repair-demo.mp4`)
- **Live (~2 min):** Run `./scenarios/node-loss.sh --yes` (or `--record-timeline` to also capture frame telemetry via `scripts/record-node-freeze.py`), **or** play **`docs/assets/node-auto-repair-demo.mp4`** (`37s`).
- Because full OS/host `NotReady` auto-repair takes 10+ minutes (and AKS Automatic's `nrg-lockdown` Deny Assignment blocks manual `az vm stop` on `MC_*` VMs even for Subscription Owners), `./scenarios/node-loss.sh` executes an abrupt ungraceful `kubectl delete node` without prior drain: the surviving AZ replica serves `21/21` HTTPS checks while NAP provisions replacement `Standard_D4als_v6` capacity in `117.4s`.

---

## Exercise 4 — Scenario G: Zone-Redundant PostgreSQL Failover

![Animated PostgreSQL Zone-Redundant Failover](assets/db-zone-failover.svg)

### Procedure
- **Live (~60–90s):** Run `./scenarios/db-failover.sh --yes` while watching `/cockpit/` and Managed Grafana (**`PostgreSQL Flexible Server Monitoring (V2)`**), **or**
- **Reference video (`25s`):** View **`docs/assets/db-zone-failover-demo.mp4`**.

### Expected Telemetry
- `RAIL-006` is committed immediately prior to triggering **`ForcedFailover`** on the primary PostgreSQL instance.
- Azure promotes the synchronous hot-standby in the secondary Availability Zone (`RPO = 0`) and updates the Private DNS `A` record (`172.19.2.x -> 172.19.2.y`).
- In `/cockpit/` and the UI ribbon, both Java pods switch their observed `serverEndpoint` IP within seconds (`networkaddress.cache.ttl=5` + HikariCP connection replacement) while **`RESTARTS = 0`** across both pods.

### Architectural Notes & Scope Boundaries
- **Why `RESTARTS = 0`:** Kubernetes `livenessProbe` checks only JVM `livenessState` (never database reachability), preventing a ~45s database failover from triggering a pod-restart storm.
- **Why Azure Files requires no intra-region zone switchover:** With `Premium_ZRS`, Azure Files replicates synchronously across 3 Availability Zones behind a single Private Endpoint IP, so single-zone loss requires no DNS flip or NFS remount.

---

## Exercise 5 — Scenario D: Demand-Driven NAP Scale-Out & Consolidation

### Procedure
```bash
./scenarios/nap-scale-out.sh
```

### Expected Telemetry
- Deploys `rail-batch-processor` (`5` replicas × `2 vCPU / 4 GiB` RAM), exceeding free headroom on the two baseline workers.
- **Pods view:** `3` batch pods enter `Pending`.
- **Nodes & Grafana (`Cluster` / `Kubelet`):** Karpenter creates `NodeClaim`s, selects **`Standard_D4als_v6`** VMs across Availability Zones, joins **3 new worker nodes** in ~90s (`Kubelet` running nodes `6 -> 9`), and transitions all `5/5` batch pods to `Running`.
- After the script deletes `rail-batch-processor`, NAP consolidates the 3 idle burst VMs back down after ~3 minutes (`9 -> 6`).

### Architectural Notes
- Rather than scaling fixed-shape VM Scale Set node pools, **AKS NAP (Karpenter)** evaluates aggregate `Pending` pod CPU, memory, and topology constraints directly to select an eligible VM SKU, and reclaims underutilized nodes automatically when burst demand ends.

---

## Production Adoption Checklist

When applying these patterns to real stateful or commercial off-the-shelf workloads:

1. **Application clustering semantics:** Verify whether the target software supports active-active multi-replica concurrency, requires session affinity, or relies on distributed caches.
2. **Shared filesystem locking:** Confirm POSIX/NFSv4.1 file-locking compatibility (`ReadWriteMany`) with the application vendor under concurrent pod access.
3. **Data-tier RPO/RTO & DR:** Configure PostgreSQL Zone-Redundant HA, point-in-time restore retention, and cross-region disaster recovery independently of Kubernetes compute healing.
4. **Database engine parity:** When lower environments and production use different relational database engines, include explicit SQL/driver compatibility and load validation prior to cutover.

---

## Architectural FAQ & Edge Cases

| Question | Technical Explanation |
|---|---|
| **Does `0` failed probe checks mean mathematically zero downtime?** | No. Sampling every `1.0s`–`1.5s` demonstrates strong continuity across replicas, but an in-flight socket on a killed process can still reset sub-second. Production clients and ingress layers should configure graceful shutdown (`terminationGracePeriodSeconds`), connection draining, and idempotent retries. |
| **What happens if an entire Availability Zone fails?** | `topologySpreadConstraints` distribute replicas across Sweden Central Availability Zones so surviving-zone pods continue serving — provided PostgreSQL (`ZoneRedundant` HA) and Azure Files (`Premium_ZRS` in production) are also zone-redundant. |
| **Why Azure Files NFS v4.1 instead of SMB?** | Many Azure tenants enforce `allowSharedKeyAccess: false` via Azure Policy, which blocks NTLMv2 storage-key SMB mounts. Azure Files NFS v4.1 with `encryptInTransit: true` over a Private Endpoint provides `ReadWriteMany` POSIX storage with TLS in transit and zero shared keys. |
| **Why don't Java pods restart when PostgreSQL fails over?** | `livenessProbe` is intentionally scoped to `/actuator/health/liveness` (JVM liveness only), decoupled from database health, avoiding cascading restarts during transient DB switchovers. |
| **What are the `aks-hostedpool` and `system-surge` nodes?** | `aks-hostedpool-*` are Microsoft-hosted system nodes (**$0 VM cost** and **0 vCPU quota** in your subscription) running CoreDNS, Konnectivity, KEDA, and VPA. `aks-aksmanagedap-system-surge-*` is a NAP-managed `system` node (`CriticalAddonsOnly` taint) in your subscription hosting Azure Policy / Gatekeeper (Deployment Safeguards) and system overflow. `aks-aksmanagedap-default-*` (`user`) nodes run application pods and consolidate to `0` VMs when idle. |
| **How do `/cockpit/` and Azure Managed Grafana differ?** | `/cockpit/` provides a high-frequency (`1.5s`) single-screen view of HTTP probe failover and PostgreSQL zone/IP transitions during live fault injection. **Azure Managed Grafana** + **Managed Prometheus** provide 18-month historical TSDB retention, PromQL recording/alerting rules, and prebuilt Kubernetes + PostgreSQL Flexible Server dashboards. |
