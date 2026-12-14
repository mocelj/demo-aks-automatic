# Costs & Resource Sizing

## Approved Target Sizing (`swedencentral`)

Estimates below reflect standard pay-as-you-go list pricing in **Sweden Central** (`USD`, approximate). Actual internal/enterprise billing depends on subscription agreement.

| Component | SKU / Configuration | Est. Hourly | Est. Daily (24h) | Est. Monthly (730h) |
|---|---|---:|---:|---:|
| **AKS Automatic Control Plane** | Standard tier (uptime SLA) | $0.10 | $2.40 | ~$73 |
| **Managed System Node Pool** | AKS Automatic hosted/managed system capacity | ~$0.10–$0.20 | ~$2.40–$4.80 | ~$73–$146 |
| **NAP Application Worker Nodes** | ~2x `Standard_D2ads_v5` / `Standard_D2s_v5` baseline (for cross-node spread) | ~$0.20–$0.24 | ~$4.80–$5.80 | ~$146–$175 |
| **NAP Scale-Out Burst (Scenario D)** | +1–2x `D4`/`D8` v5 nodes for ~10 minutes during demo | <$0.15/run | <$0.15/run | On-demand only |
| **PostgreSQL Flexible Server (HA)** | `GeneralPurpose` `Standard_D2s_v3` + `ZoneRedundant` HA (primary + sync standby, 32 GiB) | ~$0.35 | ~$8.40 | ~$255 |
| **Azure Storage + Azure Files** | `Premium_LRS` `FileStorage` (`100 GiB` NFS v4.1 EiT share + 1 Private Endpoint) | ~$0.03 | ~$0.75 | ~$23 |
| **Azure Container Registry** | `Basic` SKU | ~$0.007 | ~$0.17 | ~$5 |
| **Networking (LB / Public IP / DNS)** | Standard Load Balancer + 2 Private DNS Zones | ~$0.04 | ~$0.95 | ~$28 |
| **Managed Prometheus + Managed Grafana** *(when `--enable-monitoring` enabled)* | Azure Monitor Workspace + Azure Managed Grafana (`Standard`, 2 instance units + active user) + Log Analytics | ~$0.09 | ~$2.20 | ~$65 |
| **Total (Core + Managed Grafana)** | | **~$0.92–$1.05/hr** | **~$22–$25/day** | **~$665–$765/mo** |

*Note: Passing `--enable-monitoring` to `scripts/deploy-infra.sh` provisions Log Analytics, Azure Monitor Managed Prometheus, and Azure Managed Grafana (`Standard`). Omit `--enable-monitoring` if Managed Grafana is not needed (`enableMonitoring=false` default in Bicep).*

## Ongoing Cost Controls

1. **Short-Lived Demo Lifecycle:** Provision the day before or morning of the rehearsal/demo and tear down immediately afterward. A 4-hour rehearsal/demo session costs **under $4 USD**.
2. **Pause User Worker Compute Between Rehearsals (`scripts/cluster-power.sh`):** Because Azure `az aks stop` is not supported on Node Auto-Provisioning (NAP) clusters, run `./scripts/cluster-power.sh --stop` between sessions to scale workloads to `0` so NAP automatically terminates all user worker VMs (`0` user worker compute cost), then run `./scripts/cluster-power.sh --start` (~90s) before presenting. (You can also run `az postgres flexible-server stop` to pause PostgreSQL compute for up to 7 days when idle.)
3. **Automatic Batch Cleanup:** `scenarios/nap-scale-out.sh` and `scripts/reset-demo.sh` delete `rail-batch-processor` immediately after verifying scale-out so NAP consolidates burst worker nodes.
4. **Complete Teardown:** Run `./scripts/cleanup.sh --resource-group rg-aks-auto-demo` to delete the entire resource group (`rg-aks-auto-demo`) and all associated compute, disks, LoadBalancers, PostgreSQL, Storage, and ACR resources. Verify deletion with `az group exists --name rg-aks-auto-demo`.

