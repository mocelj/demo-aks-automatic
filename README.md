# AKS Automatic Resilience & Persistence Demo — Rail Requirements Manager

A customer-neutral reference implementation and live demonstration of **Azure Kubernetes Service (AKS) Automatic** application-tier self-healing, demand-driven Node Auto-Provisioning (NAP), and stateful persistence for a rail safety & signalling requirements workload.

## What This Repository Demonstrates

1. **Container Process Recovery (P0):** Terminating the Java PID 1 process triggers an in-place `kubelet` container restart inside the **same Pod** (`restartCount` increments, pod UID unchanged, JVM `instanceId` rotates) while the surviving replica serves traffic.
2. **Pod Deletion & Reconciliation (P0):** Deleting a Pod triggers standard Kubernetes `ReplicaSet` reconciliation to schedule a replacement Pod while active replicas maintain service.
3. **Controlled Worker-Node Drain (P1):** Draining a demo worker node demonstrates planned voluntary maintenance governed by `PodDisruptionBudget` (`minAvailable: 1`) and cross-node `topologySpreadConstraints` — explicitly distinguished from unplanned node failure.
4. **Demand-Driven Node Auto-Provisioning (P1):** Deploying CPU/memory-intensive `rail-batch-processor` replicas causes Pending pods to trigger AKS NAP (Karpenter) `NodeClaim` creation and automatic Azure VM SKU selection.
5. **Stateful Persistence Across Pod Replacement (P1):** Requirements metadata in **Azure Database for PostgreSQL Flexible Server** (private VNet access) and uploaded specification files on **Azure Files CSI (`ReadWriteMany` NFS v4.1 with TLS encryption-in-transit over Private Endpoint, shared keys disabled)** survive pod replacement with verified `SHA-256` integrity.
6. **Independent End-to-End Availability Measurement:** An external desktop probe (`scripts/probe.py`) samples HTTP responses every `1.0s` from outside the cluster and exports structured JSON/CSV timelines without conflating sampled HTTP success with a zero-downtime guarantee.

## Architecture

![AKS Automatic Resilience & Stateful Persistence Architecture](docs/assets/architecture.svg)

> **Presenter Guide:** See **[docs/DEMO-WALKTHROUGH.md](docs/DEMO-WALKTHROUGH.md)** for the step-by-step live walkthrough, screen layout, talking points, and key messages to land at each stage.

## Repository Layout

```text
application/
  backend/                 Java 21 + Spring Boot 3.4 + JPA + Flyway + Actuator + JUnit tests
  frontend/                React 18 + TypeScript + Vite + Vitest suite + Nginx reverse proxy
  cockpit/                 Hosted read-only SRE Operator Cockpit (/cockpit/ via K8s RBAC + IMDS)
  Dockerfile.backend       Multi-stage non-root (UID 10001) container build
  Dockerfile.frontend      Multi-stage non-root (UID 101) container build
  Dockerfile.cockpit       Non-root (UID 10001) read-only SRE Cockpit container build
  docker-compose.yml       Local full-stack environment (PostgreSQL 16 + backend + frontend)
infrastructure/
  main.bicep               Orchestrates network, ACR, AKS Automatic, PostgreSQL, and Storage
  network.bicep            Custom VNet (172.19.0.0/16), 5 subnets, UAMI + Network Contributor
  acr.bicep                Azure Container Registry (admin disabled, kubelet AcrPull)
  aks-automatic.bicep      AKS Automatic + managed system pool + Entra RBAC role assignments
  postgresql.bicep         Private PostgreSQL Flexible Server + Private DNS zone
  storage.bicep            Private Storage Account + 10 GiB Azure Files share + Private Endpoint
  monitoring.bicep         Optional Log Analytics Workspace
helm/aks-demo/             AKS Automatic Safeguards-compliant Helm chart
scenarios/                 Automated resilience & persistence experiment scripts (A, B, C, D, F)
scripts/                   Prerequisites, deploy, build, watch, probe, validate, reset, cleanup
tests/                     Automated smoke, E2E, and repeatable P0 resilience suites
docs/                      Architecture, 20-min runbook, troubleshooting, security, costs, results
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
./scenarios/db-failover.sh         # Scenario G (P1): Zone-redundant PostgreSQL forced failover (RPO=0)
./scripts/reset-demo.sh            # Restore cluster to clean 2/2 baseline
```

### 4. Pause Compute (Save Cost Between Rehearsals) or Full Teardown

```bash
./scripts/cluster-power.sh --stop    # Scale to 0 so NAP removes all user worker VMs (preserves cluster & DB)
./scripts/cluster-power.sh --start   # Wake workloads (2/2 across AZs) + refresh desktop IP allowlist
./scripts/cleanup.sh --resource-group rg-aks-auto-demo   # Permanently delete all Azure resources
```

## Publication Safety

Keep all committed content suitable for public release. Never commit customer names, third-party proprietary product names, private source specifications, credentials, subscription/tenant identifiers, or unsanitized environment dumps. Local settings (`.env*`), generated credentials (`secrets/`), and raw run outputs (`evidence/`, `artifacts/`) are excluded via `.gitignore`.

