# AKS Automatic Resilience & Persistence Workbook

A hands-on engineering workbook and fault-injection lab for evaluating **Azure Kubernetes Service (AKS) Automatic** application-tier recovery, demand-driven Node Auto-Provisioning (NAP), and stateful persistence across **Azure Database for PostgreSQL Flexible Server** and **Azure Files NFS v4.1**.

The repository uses a sample **Rail Requirements Manager** workload (Java 21 / Spring Boot 3.4 + React 18) together with repeatable fault-injection scripts and external HTTP probes so practitioners can observe how each recovery layer behaves — and measure its exact boundaries — on a live cluster.

## Lab Exercises Covered

1. **In-Pod Process Crash (`Scenario A`):** Terminating PID 1 (`java`) triggers a node-local `kubelet` restart inside the **same Pod** (`restartCount` increments, pod UID unchanged, JVM `instanceId` rotates) while the second replica serves requests.
2. **Pod Deletion & Reconciliation (`Scenario B`):** Deleting a Pod triggers Kubernetes `ReplicaSet` scheduling of a replacement Pod while active replicas maintain availability.
3. **Controlled Worker-Node Drain (`Scenario C`):** Draining a worker node exercises voluntary maintenance governed by `PodDisruptionBudget` (`minAvailable: 1`) and cross-node `topologySpreadConstraints` — explicitly distinguished from unplanned node failure.
4. **Demand-Driven Node Auto-Provisioning (`Scenario D`):** Scheduling CPU/memory-intensive batch pods exceeds existing node headroom, triggering AKS NAP (Karpenter) `NodeClaim` provisioning, VM SKU selection, and subsequent scale-down consolidation.
5. **Unplanned Worker-Node Loss (`Scenario E`):** Ungraceful worker removal illustrates multi-AZ replica continuity alongside asynchronous NAP capacity replacement (and its distinction from the slower OS/host `aks-auto-repair` loop).
6. **Stateful Persistence Across Pod Replacement (`Scenario F`):** Relational records in private **PostgreSQL Flexible Server** and uploaded files on **Azure Files CSI (`ReadWriteMany` NFS v4.1 with TLS encryption-in-transit over Private Endpoint, shared keys disabled)** survive pod replacement with verified `SHA-256` integrity.
7. **Zone-Redundant Database Failover (`Scenario G`):** Forcing a primary PostgreSQL crash promotes the synchronous standby in a secondary Availability Zone (`RPO = 0`) while decoupled Kubernetes liveness probes prevent cascading pod restarts (`RESTARTS = 0`).

## Architecture

![AKS Automatic Resilience & Stateful Persistence Architecture](docs/assets/architecture.svg)

> **Step-by-Step Workbook:** Start with **[docs/WORKBOOK.md](docs/WORKBOOK.md)** for the guided lab exercises, expected telemetry in the SRE Cockpit and Managed Grafana, and architectural scope boundaries (or **[docs/RUNBOOK.md](docs/RUNBOOK.md)** for the compact CLI checklist).

## Repository Layout

```text
application/
  backend/                 Java 21 + Spring Boot 3.4 + JPA + Flyway + Actuator + JUnit tests
  frontend/                React 18 + TypeScript + Vite + Vitest suite + Nginx reverse proxy
  cockpit/                 Read-only SRE Operator Cockpit (/cockpit/ via K8s RBAC + IMDS)
  Dockerfile.backend       Multi-stage non-root (UID 10001) container build
  Dockerfile.frontend      Multi-stage non-root (UID 101) container build
  Dockerfile.cockpit       Non-root (UID 10001) read-only SRE Cockpit container build
  docker-compose.yml       Local full-stack environment (PostgreSQL 16 + backend + frontend)
infrastructure/
  main.bicep               Orchestrates network, ACR, AKS Automatic, PostgreSQL, Storage, Monitoring
  network.bicep            Custom VNet (172.19.0.0/16), 5 subnets, UAMI + Network Contributor
  acr.bicep                Azure Container Registry (admin disabled, kubelet AcrPull)
  aks-automatic.bicep      AKS Automatic + managed system pool + Entra RBAC role assignments
  postgresql.bicep         Private PostgreSQL Flexible Server (ZoneRedundant HA) + Private DNS
  storage.bicep            Private Storage Account + 100 GiB Azure Files NFS v4.1 + Private Endpoint
  monitoring.bicep         Managed Prometheus, MSProm DCR/recording rules, Managed Grafana, Log Analytics
helm/aks-demo/             AKS Automatic Safeguards-compliant Helm chart + Prometheus agent
scenarios/                 Automated fault-injection & persistence scripts (Scenarios A–G)
scripts/                   Prerequisites, deploy, build, watch, probe, validate, pause/resume, cleanup
tests/                     Automated smoke, E2E, and repeatable resilience suites
docs/                      Workbook guide, architecture, quick runbook, security, costs, measured results
```

## Quickstart

### 1. Local Development (Docker Compose)

```bash
docker compose -f application/docker-compose.yml up -d --build
./tests/smoke/smoke-test.sh http://localhost:3000
docker compose -f application/docker-compose.yml down -v
```

### 2. Azure Deployment (`swedencentral` Default)

```bash
# 1. Check CLI tools, Azure auth, providers, and regional vCPU quotas
./scripts/prerequisites.sh --location swedencentral --resource-group rg-aks-auto-demo

# 2. Deploy Phase 2 core infrastructure (Custom VNet + ACR + AKS Automatic)
./scripts/deploy-infra.sh --location swedencentral --resource-group rg-aks-auto-demo --phase 2

# 3. Build and push versioned linux/amd64 images to ACR
./scripts/build-push.sh --version 1.0.0

# 4. Provision Phase 3 private data tier (+ optional Managed Prometheus & Managed Grafana)
./scripts/deploy-infra.sh --location swedencentral --resource-group rg-aks-auto-demo --phase 3 --enable-monitoring

# 5. Deploy Helm release with secrets, probes, PDB, and desktop IP restriction
./scripts/deploy-app.sh --mode full

# 6. Validate cluster mode, pod placement, security posture, and HTTP smoke checks
./scripts/validate.sh
```

### 3. Run Resilience Scenarios & Live Cockpit

```bash
./scripts/watch.sh --cockpit       # Launch live browser Operator Cockpit at http://127.0.0.1:8090
./scenarios/container-failure.sh   # Scenario A (P0): JVM PID 1 termination & in-pod restart
./scenarios/pod-failure.sh         # Scenario B (P0): Pod deletion & ReplicaSet replacement
./scenarios/persistence-check.sh   # Scenario F (P1): DB + Azure Files SHA-256 survival
./scenarios/node-drain.sh          # Scenario C (P1): Controlled worker-node drain (voluntary)
./scenarios/nap-scale-out.sh       # Scenario D (P1): Demand-driven NAP worker VM scale-out
./scenarios/node-loss.sh           # Scenario E (P1): Abrupt worker-node loss (no drain) & NAP replacement
./scenarios/db-failover.sh         # Scenario G (P1): Zone-redundant PostgreSQL forced failover (RPO=0)
./scripts/reset-demo.sh            # Restore cluster to clean 2/2 baseline
```

### 4. Pause Compute Between Lab Sessions or Tear Down

```bash
./scripts/cluster-power.sh --stop    # Scale to 0 so NAP removes all user worker VMs (preserves cluster & DB)
./scripts/cluster-power.sh --start   # Wake workloads (2/2 across AZs) + refresh desktop IP allowlist
./scripts/cleanup.sh --resource-group rg-aks-auto-demo   # Permanently delete all Azure resources
```

## Configuration & Secret Hygiene

Local environment overrides (`.env`, `.env.local`), generated credentials and TLS material (`secrets/`), and raw probe logs (`evidence/`, `artifacts/`) are gitignored by default. Copy `.env.example` to `.env` if you want to customize region, resource group, or naming prefixes locally.

## License

This project is released under the [MIT License](LICENSE).

