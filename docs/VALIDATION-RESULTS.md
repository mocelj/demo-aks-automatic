# Live Validation Results (`swedencentral`)

**Validation Date:** 2026-12-11  
**Target Region:** `swedencentral`  
**Cluster Mode:** AKS Automatic (`sku.name=Automatic`, `sku.tier=Standard`, Kubernetes `v1.36.6`, Azure Linux 3.0)  
**Application Version:** `1.0.0` (`2` backend replicas + `2` frontend replicas across distinct worker nodes)

---

## Measured Scenario Timings & Telemetry

All availability probe measurements below were captured from an **independent external desktop client** (`scripts/probe.py`, `1.0s` polling interval) over the IP-restricted LoadBalancer endpoint.

| Scenario | Fault / Trigger | Responsible Mechanism | Observed Recovery Duration | External HTTP Probe (`1.0s` interval) | Key Evidence Verified |
|---|---|---|---:|---|---|
| **A — Container Failure (P0, Pass 1)** | `kill -TERM 1` inside backend container | Node `kubelet` in-place restart | **20.27 s** | `28 / 28` HTTP 200 (`0` failed) | Same Pod UID retained; `restartCount` `0 -> 1`; JVM `instanceId` rotated |
| **A — Container Failure (P0, Pass 2)** | `kill -TERM 1` inside backend container | Node `kubelet` in-place restart | **20.38 s** | `29 / 29` HTTP 200 (`0` failed) | Repeatability confirmed after `reset-demo.sh` |
| **B — Pod Deletion (P0, Pass 1)** | `kubectl delete pod` | Kubernetes `ReplicaSet` reconciliation | **19.60 s** | `26 / 26` HTTP 200 (`0` failed) | New Pod created and scheduled; surviving replica served traffic |
| **B — Pod Deletion (P0, Pass 2)** | `kubectl delete pod` | Kubernetes `ReplicaSet` reconciliation | **18.75 s** | `25 / 25` HTTP 200 (`0` failed) | Repeatability confirmed after `reset-demo.sh` |
| **C — Controlled Node Drain (P1)** | `kubectl drain <worker-node>` | Voluntary eviction + `PDB (minAvailable=1)` + `NAP` | **135.65 s** | `144 / 144` HTTP 200 (`0` failed) | Drained `Standard_D4als_v6` worker reclaimed by NAP; new `Standard_D4als_v6` worker provisioned to satisfy strict cross-node `DoNotSchedule` spread |
| **D — Demand Scale-Out (P1)** | `5 x (2 vCPU, 4 GiB)` batch pods (`3` `Pending`) | AKS `NAP` (Karpenter `NodeClaim`) | **89.11 s** | N/A (background capacity burst) | `3` new `Standard_D4als_v6` VMs provisioned across `swedencentral-1` & `swedencentral-2`; automatically consolidated back to `2` baseline workers ~3 min after batch removal |
| **E — Abrupt Worker Node Loss (Recorded)** | Ungraceful `kubectl delete node <worker>` (no `drain`) | Multi-AZ replica + AKS `NAP` replacement (`docs/assets/node-auto-repair-demo.mp4`) | **117.40 s** | `21 / 21` HTTP 200 (`0` failed) | Surviving AZ worker served 100% of HTTPS checks while NAP provisioned a replacement `Standard_D4als_v6` worker and restored `2/2` cross-AZ spread |
| **F — Persistence Check (P1)** | Create `RAIL-005` + upload file, then delete handling pod | Private PostgreSQL 16 + Azure Files NFS v4.1 EiT (`RWX`) | **~20 s** | Verified cross-pod read | Upload handled by pod on node A; post-delete download served by surviving pod on node B with identical `SHA-256` (`99a8d0feddd6...`) |
| **G — Database Forced Failover (P1)** | Forced primary DB crash (`ForcedFailover`, `Zone 2 -> Zone 1`) | Azure PostgreSQL **Zone-Redundant HA** + HikariCP | **~46 s** DB switchover | `46` degraded DB checks during DNS flip; **`0 -> 0` pod restarts** | Synchronous standby in Zone 1 promoted with **`RPO = 0`** (`RAIL-006` verified); decoupled `livenessProbe` prevented Kubernetes pod-restart storm |

> **Measurement Caveat:** `0` failed probe samples at a `1.0s` polling interval demonstrates high request continuity across redundant replicas and `PodDisruptionBudget` enforcement, **not** a mathematical guarantee of zero sub-second packet/connection drops.

---

## Acceptance Criteria Matrix (`A01`–`A13`)

| ID | Criterion | Status | Verification Summary |
|---|---|---|---|
| **A01** | AKS mode | **PASS** | `az aks show` confirmed `sku.name=Automatic`, `nodeProvisioningProfile.mode=Auto`, managed system pools active |
| **A02** | Deploy | **PASS** | `2/2` `rail-requirements` and `2/2` `rail-frontend` `Ready`; web dashboard + REST API verified |
| **A03** | Container kill | **PASS** | In-pod container restart verified across 3 live runs (`19.22s`, `20.27s`, `20.38s`) |
| **A04** | Pod delete | **PASS** | ReplicaSet pod replacement verified across 3 live runs (`20.09s`, `19.60s`, `18.75s`) |
| **A05** | Placement | **PASS** | `topologySpreadConstraints` (`DoNotSchedule`) placed replicas on `2` distinct `Standard_D4als_v6` worker nodes |
| **A06** | Node drain | **PASS** | Voluntary worker drain completed in `135.65s` respecting `PDB`; system nodes guarded against drain |
| **A07** | NAP | **PASS** | Pending batch pods triggered `3` `NodeClaim`s (`Standard_D4als_v6`) in `89.11s` + verified automatic scale-down consolidation |
| **A08** | DB persistence & HA | **PASS** | `RAIL-001`..`RAIL-006` persisted in private PostgreSQL Flexible Server (`Standard_D2s_v3` `ZoneRedundant` HA); forced cross-zone failover verified `RPO = 0` and `0` pod restarts |
| **A09** | File persistence | **PASS** | Attachment `SHA-256` matched byte-for-byte across pod replacement over private Azure Files NFS v4.1 (`encryptInTransit: true`) |
| **A10** | Observability | **PASS** | Timestamped JSON and CSV probe timelines + Kubernetes event logs exported under `evidence/` |
| **A11** | Security | **PASS** | Non-root (`10001`/`101`), `readOnlyRootFilesystem: true`, `allowSharedKeyAccess: false`, private data endpoints, no public fault API, zero committed secrets |
| **A12** | Repeatability | **PASS** | `tests/resilience/run-p0-suite.sh 2` passed `2/2` consecutive passes cleanly after reset |
| **A13** | Cleanup | **PASS** | `scripts/cleanup.sh` enforces exact resource-group confirmation before deleting demo resources |

---

## Key Platform Learnings Observed on Live Azure

1. **Shared Key Disabled Policy -> Azure Files NFS v4.1 EiT:** Tenant security governance enforced `allowSharedKeyAccess: false` on Storage Accounts, causing SMB NTLMv2 mounts to return `mount error(13): Permission denied`. Switching to **Azure Files NFS v4.1 (`Premium_LRS` `FileStorage`) with `encryptInTransit: "true"`** over a VNet Private Endpoint eliminated storage keys completely while preserving TLS encryption in transit.
2. **Strict Topology Spread + Node Drain Triggers Automatic NAP Replacement:** With `whenUnsatisfiable: DoNotSchedule` across `kubernetes.io/hostname`, draining 1 of 2 worker nodes causes the evicted replica to remain `Pending` briefly rather than co-locating on the surviving node — which automatically triggers AKS NAP to provision a fresh worker node in another zone and reclaim the drained node.
3. **Node Resource Group Lockdown (`nrg-lockdown`) Protects Managed Worker VMs:** Attempting `az vm stop` directly on a worker VM in `MC_*` is blocked by AKS Automatic's built-in Azure Deny Assignment (`DenyAssignmentAuthorizationFailed`) even for Subscription Owners — preventing accidental manual VM power-offs in production.
4. **Decoupled Liveness Probe Prevents Restart Storms During Database Failover:** During forced PostgreSQL `ZoneRedundant` failover (`Zone 2 -> Zone 1`), database connectivity paused for ~46 seconds while Private DNS and standby promotion completed; because `livenessProbe` checks only JVM `livenessState`, Kubernetes triggered `0` container restarts and HikariCP reconnected automatically.

