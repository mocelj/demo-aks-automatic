# Presenter Walkthrough & Key Messages Guide (15–20 Minutes)

This guide is designed for the presenter delivering the live **AKS Automatic Resilience & Persistence** demonstration. For each stage, it pairs **exact actions**, **what the audience sees**, and the **core architectural messages to land** (plus guardrails on what *not* to overclaim).

---

## Recommended Screen Layout (Before Starting)

Arrange your screen so the audience can see both **user-visible behavior** and **platform reconciliation** simultaneously:

- **Left 60% of screen — Safari:** Open your HTTPS demo URL (`APP_BASE_URL` from `.env.local`) showing the **Rail Requirements Manager** with a valid TLS padlock.
- **Right 40% of screen — Hosted SRE Operator Cockpit (`/cockpit/`) + Azure Managed Grafana Tab:**
  - **Tab 1 — Hosted SRE Operator Cockpit (`/cockpit/` on Azure):** Click **`SRE Operator Cockpit ->`** in the top-right header of the main portal (opens `<APP_BASE_URL>/cockpit/`) for real-time 1.5s fault-injection visibility: Multi-Zone Pod -> Private DNS -> PostgreSQL connection map, sticky per-pod HTTP availability bars, `Nodes`, `Pods`, and `Namespace Events`.
  - **Tab 2 — Azure Managed Grafana (`GRAFANA_ENDPOINT` from `.env.local`):** Keep **Dashboards -> Azure Managed Prometheus -> `Kubernetes / Compute Resources / Namespace (Pods)`** (`namespace = rail-demo`), **`Kubernetes / Compute Resources / Cluster`**, and **Dashboards -> Azure Monitor -> `Azure / Insights / PostgreSQL / Flexible Server Monitoring (V2)`** open so you can pivot immediately to built-in compute and data-tier observability.
  - **Or classic 3 Terminal panes** (`./scripts/watch.sh --terminals`):
    1. **Pods watch:** `./scripts/watch.sh --pods`
    2. **Nodes & VM SKUs watch:** `./scripts/watch.sh --nodes`
    3. **External Desktop HTTP Probe:** `./scripts/watch.sh --probe`

Run a quick pre-flight 5 minutes before presenting:
```bash
./scripts/reset-demo.sh
./scripts/validate.sh
```

---

## Step 0 — Framing & Architecture Baseline (Minutes 0–3)

### What to Do
1. Point to the architecture diagram (`docs/assets/architecture.svg`) or `README.md`.
2. In Safari, highlight the **Top Instance Telemetry Ribbon** (Responding Pod, Worker Node, JVM Instance ID, Database `postgres ~1 ms`, Shared Volume `RWX ~24 ms`).
3. Point to the **Client HTTP Availability Sampler** bar chart alternating between green and blue bars.
4. Click `RAIL-001` (*Emergency braking validation*) and `RAIL-002` (*Signalling interface compatibility*).

### What the Audience Sees
- Two distinct pod colors alternating smoothly in the browser availability chart.
- Two `rail-requirements` replicas running on **two separate `Standard_D4als_v6` worker nodes** in different Availability Zones, while AKS system components run isolated on managed system nodes.

### Messages to Land
- *"This simulator models a stateful enterprise requirements-management application tier running on **AKS Automatic** — stateless Java 21 compute replicas in front of private **Azure Database for PostgreSQL** and shared **Azure Files NFS v4.1** storage."*
- *"Notice we didn't hand-craft node pools, CNI policies, or Pod Security admission rules: **AKS Automatic** enforces Deployment Safeguards, Baseline/Restricted Pod Security, Cilium networking, and Node Auto-Provisioning out of the box."*
- *"Throughout the demo, we separate **observed user-visible availability** (measured from outside the cluster) from **internal Kubernetes recovery events**."*

---

## Step 1 — Scenario A: In-Pod JVM Process Crash (Minutes 3–6)

### What to Do
Run in your command terminal:
```bash
./scenarios/container-failure.sh
```

### What the Audience Sees
- **Pods terminal:** The target pod name **does not change**, its `STATUS` briefly cycles, and `RESTARTS` increments from `0` to `1`.
- **Browser & External Probe:** Requests immediately route exclusively to the surviving replica on the other worker node (`0` failed 1-second probe checks in validated runs).
- ** ~20 seconds later:** The restarted JVM passes its Spring Boot startup/readiness probes and rejoins rotation — same `podName`, **new `jvm-...` Instance ID** and reset uptime in the top ribbon.

### Messages to Land
- *"This is **Level 1 self-healing — node-local `kubelet` recovery**. Kubernetes didn't even need to reschedule a new Pod or touch Azure compute; `kubelet` restarted the crashed JVM inside the existing Pod sandbox in ~20 seconds."*
- *"Why didn't users see errors while Java warmed up? Two things worked together: **two active replicas** and **decoupled startup/readiness/liveness probes** so traffic only hits a JVM once Spring Boot is genuinely ready."*
- ** Precision guardrail:** *"Our external probe samples every 1.0 second — `0` failed samples demonstrates strong request continuity, though we never claim mathematical zero sub-millisecond packet loss if a socket was mid-flight when PID 1 died."*

---

## Step 2 — Scenario B & F: Pod Deletion + Stateful Persistence Proof (Minutes 6–10)

### What to Do
1. Run the combined persistence + pod-deletion scenario:
   ```bash
   ./scenarios/persistence-check.sh
   ```
   *(Or create a requirement + upload a `.txt`/`.pdf` file live in Safari, note the `Responding Pod`, and run `./scenarios/pod-failure.sh`.)*
2. In Safari, click **`RAIL-005`** in the table, then click **`Verify SHA-256 Now`** on `rail-005-evidence.txt`.

### What the Audience Sees
- Requirement `RAIL-005` and its file attachment are written through Pod A and hashed (`SHA-256`).
- Pod A is deleted (`Terminating`); Kubernetes `ReplicaSet` immediately creates a brand-new Pod (`ContainerCreating -> Running` in ~19s) while Pod B serves traffic uninterrupted.
- Clicking **Verify SHA-256 Now** downloads the file through the surviving/replacement pod and displays a green **`MATCH`** badge proving byte-for-byte integrity.

### Messages to Land
- *"This is **Level 2 self-healing — Kubernetes `ReplicaSet` reconciliation**. Pods are disposable cattle; when one disappears, the control plane converges back to `2/2` automatically."*
- *"Self-healing compute only helps if state lives outside the Pod: relational metadata sits in **private PostgreSQL Flexible Server**, and attachment bytes live on **Azure Files NFS v4.1 with TLS encryption-in-transit** over a Private Endpoint — with Storage Account shared keys completely disabled (`allowSharedKeyAccess: false`)."*
- ** Precision guardrail:** *"Be clear on architectural boundaries: AKS self-healing recovers the **application compute tier**. Database high availability (zone-redundant HA), backups, and storage RPO/RTO are configured and governed at the Azure data layer."*

---

## Step 3 — Scenario C: Controlled Worker-Node Drain (Minutes 10–14)

### What to Do
Run:
```bash
./scenarios/node-drain.sh --yes
```

### What the Audience Sees
- The script first verifies `PodDisruptionBudget` (`minAvailable: 1`), confirms the two replicas are on **distinct worker nodes**, and blocks execution if a managed system node were ever targeted.
- **Nodes terminal:** One user worker node transitions to `Ready,SchedulingDisabled`.
- **Pods terminal:** One backend replica is evicted while `PodDisruptionBudget` guarantees the second replica stays untouched and serving (`144/144` HTTP 200 checks observed).
- Because strict `topologySpreadConstraints` (`DoNotSchedule`) require replicas on distinct hosts, **AKS Node Auto-Provisioning (NAP)** automatically provisions a fresh replacement `Standard_D4als_v6` worker in ~2 minutes and reclaims the empty drained node!

### Messages to Land
- *"Here we simulate **planned infrastructure maintenance** — OS patching, Kubernetes upgrades, or node replacement."*
- *"Notice how three safeguards cooperate: **`topologySpreadConstraints`** prevented both replicas from sitting on the same VM, **`PodDisruptionBudget (minAvailable: 1)`** forbids evicting both pods at once, and **AKS NAP** automatically stood up clean replacement capacity so strict cross-node anti-affinity stayed intact."*
- ** Precision guardrail (Crucial):** *"Let's be 100% transparent: **`kubectl drain` is a voluntary, planned disruption** — it is **not** an unplanned VM crash or an **AKS Node Auto-Repair** test. Real unplanned node auto-repair (when a VM goes unhealthy) is a separate AKS platform loop (reboot -> reimage -> redeploy) that runs asynchronously over ~10–60 minutes, while Kubernetes reschedules pods onto healthy capacity in the meantime."*

### Optional Clip Right After Step 3 — Scenario E Video: Unplanned Worker Node Loss (`docs/assets/node-auto-repair-demo.mp4`)
- **What to Do:** Play **`docs/assets/node-auto-repair-demo.mp4`** (`37s` 1080p recording captured on this live cluster).
- **What the Audience Sees:** One worker node is removed abruptly without a prior `kubectl drain` -> the surviving replica in the other Availability Zone serves **100% of external HTTPS checks (`21/21` HTTP 200)** -> AKS Node Auto-Provisioning automatically stands up a replacement `Standard_D4als_v6` worker VM and restores `2/2` cross-AZ spread in **`117.4s`**.
- **Messages to Land:**
  - *"First, AKS Automatic's `nrg-lockdown` Deny Assignment prevents even Subscription Owners from accidentally running `az vm stop` on managed worker VMs."*
  - *"Second, when an unplanned node failure occurs, multi-AZ replicas keep users online immediately while NAP replaces lost capacity in ~2 minutes (and for underlying OS/host hangs >5 minutes, `aks-auto-repair` runs `reboot -> reimage -> redeploy` asynchronously in the background)."*

---

## Step 3b (Optional Live ~90s or Pre-Recorded Video) — Scenario G: Database Self-Healing (`ZoneRedundant` Forced Failover)

![Animated PostgreSQL Zone-Redundant Failover](assets/db-zone-failover.svg)

### What to Do
- **Live (~60–90s):** Run `./scenarios/db-failover.sh --yes` while watching `http://127.0.0.1:8090` (Live Operator Cockpit), **or**
- **Pre-recorded (`25s` 1080p MP4):** Play **`docs/assets/db-zone-failover-demo.mp4`**.

### What the Audience Sees
- Commits `RAIL-006` right before triggering **`ForcedFailover`** (simulating a sudden crash of the primary PostgreSQL VM in Zone 1).
- Azure promotes the synchronous hot-standby in Zone 2 (`RPO = 0`) and flips the Private DNS `A` record (`172.19.2.5 -> 172.19.2.4`).
- In the Live Cockpit & top ribbon, **both Java pods' observed `serverEndpoint` IPs switch from `172.19.2.5` to `172.19.2.4`** (`JVM DNS TTL = 5s` + HikariCP socket replacement) while **`RESTARTS = 0`** because `livenessProbe` is decoupled from database health!
- **Why Azure Files doesn't fail over here:** Point out the teal Azure Files box — in production with `Premium_ZRS`, Azure Files synchronously writes across all 3 Availability Zones behind a single Private Endpoint IP, so a single-zone outage requires **zero** file-share switchover, DNS change, or remount.

### Messages to Land
- *"AKS heals stateless compute; **managed database HA heals stateful data**."*
- *"Notice `RESTARTS = 0` on both Java pods: because we never tie Kubernetes **liveness** to database connectivity, a 45-second database failover never triggers a cascading pod-restart storm — HikariCP simply reconnects once the standby promotes."*

---

## Step 4 — Scenario D: Demand-Driven NAP Scale-Out & Consolidation (Minutes 14–18)

### What to Do
Run:
```bash
./scenarios/nap-scale-out.sh
```

### What the Audience Sees
- Deploys `rail-batch-processor` (`5` replicas × `2 vCPU / 4 GiB` RAM), exceeding free headroom on the two existing worker nodes.
- **Pods terminal:** `3` batch pods immediately show `Pending`.
- **Nodes terminal:** Within seconds, Karpenter creates `NodeClaim`s, selects optimal **`Standard_D4als_v6`** VMs across Availability Zones, boots and joins **3 new worker nodes** in ~90 seconds, and transitions all `5/5` batch pods to `Running`.
- Once verified, the script deletes `rail-batch-processor` — within ~3 minutes, AKS NAP automatically consolidates and removes the 3 idle burst VMs.

### Messages to Land
- *"With traditional cluster autoscalers, platform teams had to pre-define rigid node pools for every VM shape. With **AKS Automatic Node Auto-Provisioning (Karpenter)**, the cluster inspects actual `Pending` CPU, memory, and zone constraints and picks the right Azure VM SKU on the fly."*
- *"Just as important for FinOps: when burst demand finishes, NAP automatically consolidates underutilized nodes back down according to your disruption policy — without manual node-pool babysitting."*

---

## Step 5 — Closing Summary & Production Readiness Discussion (Minutes 18–20)

### What to Do
- Click **Export CSV** or **Export JSON** in the browser sampler (or show `docs/VALIDATION-RESULTS.md`) to highlight auditable, timestamped evidence.
- Close on the **Responsibility & Production Adoption Checklist**.

### Closing Messages to Land
1. **What AKS Automatic Eliminates:** Manual node-pool sizing, OS image patching toil, baseline Pod Security wiring, CNI/overlay plumbing, and container/pod/node lifecycle glue.
2. **What Application & Platform Architects Still Own Together:**
   - **Vendor topology validation:** Before lifting a commercial enterprise application into multi-replica Kubernetes, validate with the software vendor whether active-active clustering, sticky sessions, distributed caches, and `ReadWriteMany` POSIX/NFS file locking are supported and certified.
   - **Data-tier RPO/RTO:** Configure PostgreSQL Zone-Redundant HA, point-in-time restore retention, and geo-redundancy independently of compute self-healing.
   - **Database engine parity:** When development/test and production target different database engines, include an explicit pre-production compatibility and performance validation stage.

---

## Quick Q&A Cheat-Sheet for Audience Questions

| Question | Crisp, Accurate Answer |
|---|---|
| *"Did we have zero downtime?"* | *"Our external 1-second HTTP probe recorded `0` failed checks across container kill, pod delete, and node drain because traffic shifted to the surviving replica. However, sampling every 1s doesn't prove zero sub-second resets for an in-flight request — always size probes, graceful shutdown (`terminationGracePeriodSeconds`), and client retries for real traffic."* |
| *"What happens if an Azure availability zone goes down?"* | *"Our `topologySpreadConstraints` placed the two replicas on worker nodes in separate Sweden Central Availability Zones, so the surviving zone's replica continues serving — provided PostgreSQL HA and `Premium_ZRS` Azure Files are also configured for zone redundancy in production."* |
| *"Why NFS v4.1 instead of SMB for Azure Files?"* | *"Enterprise security policy disables Storage Account shared keys (`allowSharedKeyAccess: false`). Azure Files NFS v4.1 with `encryptInTransit: true` over a Private Endpoint gives us `ReadWriteMany` POSIX shares with TLS in transit and zero shared keys anywhere in Kubernetes."* |
| *"What happens if the database goes down briefly — will Kubernetes restart all our Java pods?"* | *"No — we deliberately separated **liveness** (`livenessState` only) from database health so a transient database blip never triggers a cascading pod-restart storm."* |
| *"What are the `aks-hostedpool` and `system-surge` nodes in the SRE Cockpit?"* | *"`aks-hostedpool-*` are **Microsoft-hosted** managed system nodes (**$0 VM charge** and **0 vCPU quota** in your subscription) running CoreDNS, Konnectivity, KEDA, and VPA. `aks-aksmanagedap-system-surge-*` is a NAP-managed `system` pool in your subscription hosting **Azure Policy / Gatekeeper** (Deployment Safeguards) and system overflow (`CriticalAddonsOnly` taint). Only `aks-aksmanagedap-default-*` (`user`) nodes run application pods — and they consolidate to `0` VMs when idle."* |
| *"Do we have to build our own monitoring cockpit in production?"* | *"No — `/cockpit/` is a demo lens so you can see 1-second HTTP failovers and database zone switches on one screen. Out of the box, **AKS Automatic** wires directly into **Azure Monitor Managed Prometheus** and **Azure Managed Grafana** (switch to your open Grafana tab showing `Kubernetes / Compute Resources / Namespace (Pods)` for `rail-demo`) with zero in-cluster Prometheus storage to manage."* |
