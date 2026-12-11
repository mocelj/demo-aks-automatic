# Security

## Security Controls Implemented

1. **Zero Hardcoded or Committed Secrets:**
   - Database administrator passwords are generated locally with cryptographic randomness into gitignored `secrets/db-admin-password.txt` (`chmod 600`) and injected into Kubernetes Secret `rail-db-secret` at deploy time.
   - Storage Account Shared Key authentication is completely disabled (`allowSharedKeyAccess: false`); Azure Files mounts over **NFS v4.1 with TLS encryption-in-transit (`encryptInTransit: "true"`)** via a VNet Private Endpoint — zero storage account keys exist in Kubernetes Secrets or on disk.
   - `/api/health` and `/api/instance` expose operational status and latency without leaking JDBC URLs, usernames, connection strings, or account names.

2. **Container & Pod Hardening (Restricted PSS Compatible):**
   - `rail-requirements` runs as UID/GID `10001`; `rail-frontend` runs as UID/GID `101` (`runAsNonRoot: true`).
   - `readOnlyRootFilesystem: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, and `seccompProfile.type: RuntimeDefault` across all application and batch containers.
   - Explicit CPU and memory requests/limits and pinned container image tags (`1.0.0`).

3. **Identity & Registry Security:**
   - ACR admin account is disabled (`adminUserEnabled: false`).
   - AKS pulls images exclusively via managed `kubeletidentity` granted least-privilege `AcrPull`.
   - Cluster access uses Microsoft Entra ID RBAC (`Azure Kubernetes Service RBAC Cluster Admin` + `kubelogin`), with local accounts disabled by AKS Automatic defaults.

4. **Network Isolation:**
   - **PostgreSQL Flexible Server** runs inside a VNet-delegated private subnet (`172.19.2.0/24`) with TLS enforced (`sslmode=require`) and Private DNS — no public database endpoint.
   - **Azure Storage Account** disables public network access (`publicNetworkAccess: 'Disabled'`, `minimumTlsVersion: 'TLS1_2'`, `allowBlobPublicAccess: false`) and is reachable only through a VNet Private Endpoint (`172.19.3.0/24`).
   - **Desktop Application Access (HTTPS/TLS):** `scripts/deploy-app.sh` attaches an Azure Public IP DNS label (`<prefix>.<region>.cloudapp.azure.com`), obtains a publicly trusted **Let's Encrypt TLSv1.2/TLSv1.3 certificate** via `scripts/provision-tls.py` (stored only in Kubernetes Secret `rail-tls-secret` and gitignored `secrets/tls/`), enforces `HTTP 301 -> HTTPS` + HSTS, and locks `loadBalancerSourceRanges` to the operator's `/32` public IPv4 address.
   - **No Public Fault-Injection Endpoint:** Process termination in Scenario A uses authenticated `kubectl exec` by a cluster admin — no HTTP kill/debug route exists in the web application.

5. **Upload Input Validation & Publication Hygiene:**
   - Multipart uploads enforce a `10 MiB` cap, extension allowlisting, filename sanitization, path-traversal prevention (`normalize()` + base-directory prefix check), and atomic temp-file promotion with orphan cleanup.
   - `scripts/validate.sh` scans tracked files to block customer names, vendor names, and user/subscription identifiers before commit.

