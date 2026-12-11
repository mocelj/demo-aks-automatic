# Troubleshooting

## 1. Azure CLI Authentication & Conditional Access on macOS
- **Symptom:** `az login --use-device-code` fails with *"requires the device requesting access to be managed"*, or `az` prompts repeatedly.
- **Cause:** Device-code flow cannot pass macOS Intune / Company Portal device-compliance claims.
- **Fix:** Enable the macOS Enterprise SSO broker in Azure CLI:
  ```bash
  az config set core.enable_broker_on_mac=true
  az account get-access-token --query expiresOn -o tsv
  ```

## 2. `kubectl` Prompts for Interactive Device Login
- **Symptom:** Running `kubectl get nodes` prints a device-login prompt and blocks scripts.
- **Fix:** Convert `kubeconfig` to use the active Azure CLI token non-interactively:
  ```bash
  az aks get-credentials --resource-group rg-aks-auto-demo --name railaksdemo-aks --overwrite-existing
  kubelogin convert-kubeconfig -l azurecli
  ```

## 3. AKS Automatic Deployment Safeguards Rejections
AKS Automatic enforces **Deployment Safeguards** (`Enforce` mode) and **Baseline Pod Security Standards** by default:
- **Disallowed `:latest` tag:** Always pass an explicit semantic tag (`--version 1.0.0`), never `latest`.
- **Missing probes or resource requests:** Every container must define both `livenessProbe` and `readinessProbe`, plus CPU `>= 100m` and memory `>= 100Mi`.
- **Legacy in-tree storage provisioner:** Use `file.csi.azure.com` (`azurefile-csi` or static CSI PV), never `kubernetes.io/azure-file`.

## 4. `kubectl drain` Blocked During Scenario C
- **Symptom:** `Cannot evict pod as it would violate the pod's disruption budget`.
- **Cause:** `rail-requirements-pdb` requires `minAvailable: 1`. If the second replica is not yet `Ready` on another worker node, Kubernetes blocks eviction to protect availability.
- **Fix:** Check `kubectl get pods -n rail-demo -o wide` and `kubectl get nodeclaims`. Wait until `2/2` replicas are `Ready` on distinct nodes before draining.

## 5. Azure Files Mount Error (`mount error(13): Permission denied`) Under `allowSharedKeyAccess: false`
- **Symptom:** SMB static or dynamic Azure Files mounts fail with `mount error(13): Permission denied` in subscriptions where Azure Policy enforces `allowSharedKeyAccess: false`.
- **Fix:** Use **Azure Files NFS v4.1** (`Premium_LRS` `FileStorage`, `enabledProtocols: 'NFS'`, `encryptInTransit: "true"`, `mountPermissions: "0777"`) over a VNet Private Endpoint — configured by default in `infrastructure/storage.bicep` and `helm/aks-demo/templates/pvc.yaml` with zero Storage Account keys required.

## 6. Desktop Cannot Reach LoadBalancer IP
- **Symptom:** `curl http://<EXTERNAL-IP>/api/health` times out after switching Wi-Fi/VPN.
- **Cause:** `scripts/deploy-app.sh` locks `loadBalancerSourceRanges` to the operator's public `/32` IPv4 at deploy time.
- **Fix:** Re-run `./scripts/deploy-app.sh` to refresh your current `/32` IP, or use local port-forwarding:
  ```bash
  kubectl port-forward -n rail-demo svc/rail-frontend 8080:80
  ```

