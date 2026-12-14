# Architecture

![AKS Automatic Resilience & Stateful Persistence Architecture](assets/architecture.svg)

## Overview

The **Rail Requirements Manager** simulates an enterprise requirements-management application tier hosted on **Azure Kubernetes Service (AKS) Automatic**, backed by private **Azure Database for PostgreSQL Flexible Server** and **Azure Files (`ReadWriteMany` NFS v4.1 with TLS encryption-in-transit via CSI)**.

The architecture separates stateless compute (which Kubernetes and AKS Automatic heal and scale automatically) from stateful persistence services (whose high availability, backups, and RPO/RTO are governed independently).

## Network & Infrastructure Topology (`infrastructure/`)

AKS Automatic locks down the managed `MC_*` node resource group, which prevents linking Private DNS zones to a default AKS-managed VNet. Therefore, `network.bicep` deploys a dedicated custom Virtual Network (`172.19.0.0/16`) with five subnets:

| Subnet | CIDR | Delegation / Purpose |
|---|---|---|
| `apiServerSubnet` | `172.19.0.0/28` | Delegated to `Microsoft.ContainerService/managedClusters` (API server VNet integration; public control-plane endpoint protected by Entra ID RBAC for local desktop `kubectl` access) |
| `systemNodeSubnet` | `172.19.0.64/26` | AKS Automatic managed system node pool (`hostedSystemProfile`) |
| `userNodeSubnet` | `172.19.1.0/24` | AKS Node Auto-Provisioning (NAP / Karpenter) worker nodes |
| `postgresSubnet` | `172.19.2.0/24` | Delegated to `Microsoft.DBforPostgreSQL/flexibleServers` + linked Private DNS zone |
| `privateEndpointSubnet` | `172.19.3.0/24` | Private Endpoint for Azure Storage `file` subresource + `privatelink.file.core.windows.net` |

## Workload Design (`application/` & `helm/aks-demo/`)

1. **`rail-requirements` (Backend Deployment — 2 Replicas):**
   - Java 21 + Spring Boot 3.4 + Spring Data JPA + Flyway + Actuator.
   - Runs as non-root `10001:10001` with `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, and `capabilities.drop: ["ALL"]`.
   - Exposes pod and node identity via the Kubernetes Downward API (`POD_NAME`, `NODE_NAME`) — zero Kubernetes API RBAC permissions needed by the application pod.
   - Startup probe (`30 x 3s = 90s` budget) protects JVM warm-up; liveness probe checks `livenessState` only (never fails on transient database hiccups); readiness probe checks `readinessState`.
   - Protected by `PodDisruptionBudget` (`minAvailable: 1`) and `topologySpreadConstraints` across `kubernetes.io/hostname`.
2. **`rail-frontend` (Frontend Deployment — 2 Replicas):**
   - React 18 + TypeScript + Vite SPA served by `nginxinc/nginx-unprivileged:1.27-alpine` (`101:101`) with `readOnlyRootFilesystem: true`.
   - Proxies `/api/*` and `/actuator/health/*` to `http://rail-requirements:8080`.
   - Exposed to the operator's desktop via an IP-restricted `LoadBalancer` (`loadBalancerSourceRanges: [<desktop-ip>/32]`) with `kubectl port-forward` fallback.
3. **`rail-cockpit` (Hosted SRE Operator Cockpit — `/cockpit/`):**
   - Non-root Python 3.12 (`10001:10001`, `readOnlyRootFilesystem: true`) Deployment exposed behind `rail-frontend` at `/cockpit/`.
   - Uses a least-privilege read-only Kubernetes `ServiceAccount` (`get`/`list` only on `nodes`, `pods`, and `events`) and Azure Managed Identity `Reader` via IMDS to render real-time node tiers, pod placement, and PostgreSQL `ZoneRedundant` HA state without secrets.
4. **`rail-batch-processor` (On-Demand Capacity Demand Profile):**
   - Optional Deployment (`3+` replicas requesting `2 vCPU` and `4 GiB` RAM each) applied during Scenario D to exceed free worker capacity and trigger NAP `NodeClaim` scale-out.

## SRE Operator Cockpit & AKS Automatic Node Tiers

The **SRE (Site Reliability Engineering) Operator Cockpit** (`/cockpit/` hosted on AKS, or `./scripts/watch.sh --cockpit` locally) provides the platform/infrastructure view alongside the business application:

- **Multi-Zone Data-Plane Map:** Shows both `rail-requirements` replicas, their observed connected PostgreSQL Private IP (`inet_server_addr()`), Azure Private DNS resolution (`JVM TTL = 5s`), active PostgreSQL Primary vs. Synchronous Hot-Standby Availability Zone, and the multi-zone Azure Files NFS v4.1 mount.
- **Four Live Infrastructure Panels:** Cluster Nodes, Observer HTTP Probe (`1.5s`), Application/Observer Replicas, and Namespace Events.

### Understanding the Three Node Tiers Shown in `1. Kubernetes Nodes`

| Node Name Pattern | Role | Provisioned & Billed Where | What Runs on It |
|---|---|---|---|
| **`aks-hostedpool-*-vms*`** *(3 nodes)* | `system` | **Microsoft-hosted backend subscription** (**$0 VM cost** to your subscription; consumes **0** customer vCPU quota) | Core AKS Automatic platform agents: `CoreDNS`, `konnectivity-agent`, `metrics-server`, `KEDA`, `VPA`, and `istiod` |
| **`aks-aksmanagedap-system-surge-*`** *(1+ nodes)* | `system` | **Your subscription (`NodePool: system-surge`)**, auto-scaled by NAP; tainted `CriticalAddonsOnly` | Cluster security/governance add-ons outside `hostedpool` (such as **Azure Policy** and **Gatekeeper** enforcing Deployment Safeguards) plus overflow surge capacity for system pods |
| **`aks-aksmanagedap-default-*`** *(0–N nodes)* | `user` | **Your subscription (`NodePool: default`)**, auto-provisioned & consolidated by NAP (Karpenter) | Exclusively customer application workloads (`rail-requirements`, `rail-frontend`, `rail-cockpit`, and burst `rail-batch-processor` pods); scales down to **0 VMs** when workloads scale to 0 |

## Observability: Managed Prometheus & Azure Managed Grafana (`monitoring.bicep`)

When `--enable-monitoring` is passed to `./scripts/deploy-infra.sh`, the platform provisions AKS Automatic's Azure-managed observability stack:

1. **Azure Monitor Workspace (Managed Prometheus) & `MSProm` Data Collection Rule:** `monitoring.bicep` creates the Azure Monitor Workspace, Data Collection Endpoint/Rule (`MSProm`), and Prometheus Recording Rule Groups, while `helm/aks-demo/templates/prometheus-forwarder.yaml` runs hardened non-root `kube-state-metrics`, unprivileged `node-exporter`, and `prometheus` (`--enable-feature=agent`) streaming `kubelet`/`cAdvisor`/`kube-state-metrics`/`node` series via Managed Identity (`Monitoring Metrics Publisher`, zero secrets) into Azure Monitor Workspace (18-month managed retention, no in-cluster TSDB).
2. **Azure Managed Grafana (`Standard` SKU):** Linked via `Monitoring Data Reader` on the Azure Monitor Workspace + `Monitoring Reader` at resource-group scope (`adminPrincipalId` granted `Grafana Admin`), populating both **Azure Managed Prometheus** and **Azure Monitor** prebuilt dashboards from a fresh deployment:
   - **Kubernetes / Compute Resources / Namespace (Pods)** — filter `namespace = rail-demo` to show CPU, memory, resource requests/limits, and pod lifecycle timelines during Scenarios A–D.
   - **Kubernetes / Compute Resources / Cluster & Node (Pods)** — visualize cluster CPU/memory utilization and NAP burst node join (`Standard_D4als_v6`) / consolidation during Scenario D.
   - **Kubernetes / Kubelet** — inspect running pods/containers per node across `hostedpool`, `system-surge`, and `default` NAP worker pools.
   - **Azure / Insights / PostgreSQL / Flexible Server Monitoring (V2) & Storage Accounts** — inspect `ZoneRedundant` HA state, server health, active connections, and storage throughput during Scenario G (`db-failover.sh`).
3. **Log Analytics Workspace:** Provisioned alongside Managed Prometheus for centralized diagnostics and audit retention.
4. **How `/cockpit/` and Managed Grafana Complement Each Other:**
   - **SRE Operator Cockpit (`/cockpit/`):** Sub-2-second live topology & HTTP availability view tailored for 15-minute live fault-injection demos (sticky per-pod bar colors, Multi-Zone PostgreSQL primary/standby IP map, plus a direct **`Azure Managed Grafana ↗`** button in the header).
   - **Azure Managed Grafana (`GRAFANA_ENDPOINT`):** Enterprise historical time-series retention, PromQL querying, recording/alerting rules, and multi-cluster fleet dashboards.

## Multi-Zone Database Failover & Storage Continuity

![Animated PostgreSQL Zone-Redundant Failover & Pod Reconnection](assets/db-zone-failover.svg)

- **Why PostgreSQL fails over across zones (`scenarios/db-failover.sh` & `assets/db-zone-failover-demo.mp4`):** PostgreSQL `ZoneRedundant` HA runs an active Primary VM in one Availability Zone (`172.19.2.x`) and a synchronous hot-standby VM in a second Availability Zone (`172.19.2.y`). On primary failure, Azure promotes the standby (`RPO = 0`) and updates the Private DNS `A` record. Setting `networkaddress.cache.ttl=5` in the JVM allows HikariCP to pick up the new Private IP within seconds while the decoupled `livenessProbe` keeps container `RESTARTS = 0`.
- **Why Azure Files (`Premium_ZRS`) needs no intra-region failover step:** Unlike a primary/standby database VM pair, Zone-Redundant Azure Files synchronously replicates writes across all 3 Availability Zones behind a **single zone-redundant Private Endpoint IP** — if one zone fails, surviving Azure Storage front-ends continue serving the existing NFS v4.1 mount transparently with zero DNS change or remount.

## Recovery & Scaling Mechanism Boundaries

| Event / Scenario | Responsible Control Loop | Expected Behavior | What It Does *Not* Prove |
|---|---|---|---|
| **A. JVM PID 1 Exit** | Node `kubelet` | Restarts container in-place within the **same Pod**; `restartCount` increments; surviving replica handles requests | Does not create a new Pod or test node health |
| **B. Pod Deletion** | Kubernetes `ReplicaSet` | Creates a replacement Pod and schedules it onto available capacity | Standard Kubernetes reconciliation, not AKS-specific node repair |
| **C. Worker Node Drain** | `kubectl drain` + `PDB` + `ReplicaSet` (+ `NAP` if capacity needed) | Evicts pods gracefully while keeping `>= 1` replica available (`minAvailable: 1`); reschedules onto another node | Voluntary planned maintenance — **not** an unplanned VM crash or AKS node auto-repair |
| **D. Pending Resource Demand** | AKS `NAP` (Karpenter) | Evaluates unschedulable pod requests, selects an allowed Azure VM SKU, joins worker node, schedules pods | Scale-down consolidation is asynchronous and policy-driven |
| **E. Unplanned Node Unhealthy** | Kubernetes `TaintManager` + AKS **Node Auto-Repair** / `NAP` | Surviving AZ replica serves traffic immediately; unhealthy pods evict onto healthy/NAP capacity (~5 min); AKS reboots/replaces unhealthy VM (`docs/assets/node-auto-repair-demo.mp4`) | Too long (~8–15+ min) to trigger live in a 15-min call — play the recorded time-lapse video instead |
| **F. Pod Failover with Data** | Externalized PostgreSQL + Azure Files CSI (`RWX`) | Replacement pods read identical relational rows and verify identical attachment `SHA-256` bytes | Validates stateless app failover across shared storage |
| **G. Primary Database Crash** | Azure PostgreSQL **Zone-Redundant HA** + HikariCP | Synchronous hot-standby in secondary AZ promotes automatically (`RPO = 0`); decoupled `livenessProbe` avoids pod restarts (`RESTARTS = 0`) while JDBC reconnects | Demonstrates managed data-tier HA (`scenarios/db-failover.sh`) distinct from AKS compute healing |

