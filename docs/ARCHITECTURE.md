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
3. **`rail-batch-processor` (On-Demand Capacity Demand Profile):**
   - Optional Deployment (`3+` replicas requesting `2 vCPU` and `4 GiB` RAM each) applied during Scenario D to exceed free worker capacity and trigger NAP `NodeClaim` scale-out.

## Recovery & Scaling Mechanism Boundaries

| Event / Scenario | Responsible Control Loop | Expected Behavior | What It Does *Not* Prove |
|---|---|---|---|
| **A. JVM PID 1 Exit** | Node `kubelet` | Restarts container in-place within the **same Pod**; `restartCount` increments; surviving replica handles requests | Does not create a new Pod or test node health |
| **B. Pod Deletion** | Kubernetes `ReplicaSet` | Creates a replacement Pod and schedules it onto available capacity | Standard Kubernetes reconciliation, not AKS-specific node repair |
| **C. Worker Node Drain** | `kubectl drain` + `PDB` + `ReplicaSet` (+ `NAP` if capacity needed) | Evicts pods gracefully while keeping `>= 1` replica available (`minAvailable: 1`); reschedules onto another node | Voluntary planned maintenance — **not** an unplanned VM crash or AKS node auto-repair |
| **D. Pending Resource Demand** | AKS `NAP` (Karpenter) | Evaluates unschedulable pod requests, selects an allowed Azure VM SKU, joins worker node, schedules pods | Scale-down consolidation is asynchronous and policy-driven |
| **E. Unplanned Node Unhealthy** | AKS **Node Auto-Repair** | Platform detects `NotReady`/VM health failure and executes reboot -> reimage -> redeploy sequence (can take ~10–60 min) | Should be shown via official docs or pre-recorded isolated run, not a live 15-min slot |
| **F. Pod Failover with Data** | Externalized PostgreSQL + Azure Files CSI (`RWX`) | Replacement pods read identical relational rows and verify identical attachment `SHA-256` bytes | Validates stateless app failover, **not** database HA failover or backup/DR |

