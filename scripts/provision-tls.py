#!/usr/bin/env python3
"""
Automated Let's Encrypt ACME v2 HTTP-01 TLS certificate provisioner for AKS Ingress.
Uses only Python 3 standard library + `openssl` + `kubectl` (no pip packages required).
Stores keys/certificates solely in gitignored `secrets/tls/` and Kubernetes Secret `rail-tls-secret`.
"""
import argparse
import base64
import hashlib
import json
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

LE_PROD_DIR = "https://acme-v02.api.letsencrypt.org/directory"
LE_STAGING_DIR = "https://acme-staging-v02.api.letsencrypt.org/directory"


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def run_cmd(cmd: list[str], input_bytes: bytes | None = None) -> bytes:
    proc = subprocess.run(cmd, input=input_bytes, capture_output=True)
    if proc.returncode != 0:
        raise RuntimeError(f"Command {' '.join(cmd[:4])} failed: {proc.stderr.decode('utf-8', 'replace')}")
    return proc.stdout


def load_or_create_rsa_key(key_path: Path) -> None:
    if not key_path.exists():
        key_path.parent.mkdir(parents=True, exist_ok=True)
        run_cmd(["openssl", "genrsa", "-out", str(key_path), "2048"])
        key_path.chmod(0o600)


def rsa_jwk(key_path: Path) -> dict[str, str]:
    out = run_cmd(["openssl", "rsa", "-in", str(key_path), "-noout", "-modulus"]).decode("ascii").strip()
    if not out.startswith("Modulus="):
        raise RuntimeError(f"Unexpected openssl modulus output: {out}")
    mod_hex = out.split("=", 1)[1].strip()
    if len(mod_hex) % 2 == 1:
        mod_hex = "0" + mod_hex
    mod_bytes = bytes.fromhex(mod_hex).lstrip(b"\x00")
    return {"e": "AQAB", "kty": "RSA", "n": b64u(mod_bytes)}


def sign_rs256(key_path: Path, signing_input: bytes) -> str:
    sig = run_cmd(["openssl", "dgst", "-sha256", "-sign", str(key_path)], input_bytes=signing_input)
    return b64u(sig)


class AcmeClient:
    def __init__(self, directory_url: str, account_key: Path):
        self.directory_url = directory_url
        self.account_key = account_key
        self.jwk = rsa_jwk(account_key)
        jwk_json = json.dumps(self.jwk, sort_keys=True, separators=(",", ":")).encode("utf-8")
        self.thumbprint = b64u(hashlib.sha256(jwk_json).digest())
        with urllib.request.urlopen(directory_url, timeout=15) as r:
            self.directory = json.loads(r.read().decode("utf-8"))
        self.nonce: str | None = None
        self.kid: str | None = None

    def _get_nonce(self) -> str:
        if self.nonce:
            n, self.nonce = self.nonce, None
            return n
        req = urllib.request.Request(self.directory["newNonce"], method="HEAD")
        with urllib.request.urlopen(req, timeout=15) as r:
            return r.headers["Replay-Nonce"]

    def post(self, url: str, payload: dict | None) -> tuple[int, dict | bytes, object]:
        protected: dict[str, object] = {"alg": "RS256", "nonce": self._get_nonce(), "url": url}
        if self.kid:
            protected["kid"] = self.kid
        else:
            protected["jwk"] = self.jwk

        protected_b64 = b64u(json.dumps(protected, separators=(",", ":")).encode("utf-8"))
        payload_b64 = "" if payload is None else b64u(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
        sig_b64 = sign_rs256(self.account_key, f"{protected_b64}.{payload_b64}".encode("ascii"))

        body = json.dumps({
            "protected": protected_b64,
            "payload": payload_b64,
            "signature": sig_b64,
        }).encode("utf-8")

        req = urllib.request.Request(
            url,
            data=body,
            headers={"Content-Type": "application/jose+json", "User-Agent": "aks-demo-acme/1.0"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                self.nonce = resp.headers.get("Replay-Nonce")
                raw = resp.read()
                ctype = resp.headers.get("Content-Type", "")
                if "json" in ctype:
                    return resp.status, json.loads(raw.decode("utf-8")), resp.headers
                return resp.status, raw, resp.headers
        except urllib.error.HTTPError as he:
            self.nonce = he.headers.get("Replay-Nonce")
            err_body = he.read().decode("utf-8", "replace")
            raise RuntimeError(f"ACME POST {url} failed ({he.code}): {err_body}") from he

    def ensure_account(self) -> None:
        _, _, headers = self.post(self.directory["newAccount"], {"termsOfServiceAgreed": True})
        self.kid = headers.get("Location")
        if not self.kid:
            raise RuntimeError("ACME newAccount response missing Location header")


def cert_valid_for_host(cert_path: Path, host: str) -> bool:
    if not cert_path.exists():
        return False
    try:
        # Check cert does not expire within next 14 days (1209600 seconds) and matches host
        subprocess.run(
            ["openssl", "x509", "-in", str(cert_path), "-noout", "-checkend", "1209600"],
            check=True,
            capture_output=True,
        )
        text = run_cmd(["openssl", "x509", "-in", str(cert_path), "-noout", "-ext", "subjectAltName"]).decode("utf-8")
        return f"DNS:{host}" in text
    except Exception:
        return False


def save_and_route_lb_to_solver(namespace: str, service_name: str) -> dict:
    svc_json = json.loads(run_cmd(["kubectl", "get", "svc", service_name, "-n", namespace, "-o", "json"]).decode("utf-8"))
    orig_selector = svc_json["spec"].get("selector", {})
    orig_ranges = svc_json["spec"].get("loadBalancerSourceRanges")
    patch = {
        "spec": {
            "loadBalancerSourceRanges": None,
            "selector": {
                "app.kubernetes.io/component": None,
                "app.kubernetes.io/name": "rail-acme-solver",
            },
        }
    }
    run_cmd([
        "kubectl", "patch", "svc", service_name, "-n", namespace,
        "--type=merge", "-p", json.dumps(patch),
    ])
    return {"selector": orig_selector, "loadBalancerSourceRanges": orig_ranges}


def restore_lb_service(namespace: str, service_name: str, saved: dict | None) -> None:
    if not saved:
        return
    patch = {
        "spec": {
            "selector": saved["selector"],
            "loadBalancerSourceRanges": saved["loadBalancerSourceRanges"],
        }
    }
    subprocess.run(
        ["kubectl", "patch", "svc", service_name, "-n", namespace, "--type=merge", "-p", json.dumps(patch)],
        capture_output=True,
    )


def deploy_http01_solver(namespace: str, ingress_class: str, host: str, token: str, key_auth: str, solver_image: str, use_lb_service: bool = False) -> None:
    manifest = f"""
apiVersion: v1
kind: ConfigMap
metadata:
  name: rail-acme-challenge
  namespace: {namespace}
data:
  "{token}": "{key_auth}"
  nginx.conf: |
    server {{
      listen 8080;
      server_name _;
      location = /healthz {{
        return 200 "ok\\n";
      }}
      location /.well-known/acme-challenge/ {{
        alias /usr/share/nginx/html/.well-known/acme-challenge/;
        default_type text/plain;
      }}
    }}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: rail-acme-solver
  namespace: {namespace}
spec:
  replicas: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: rail-acme-solver
  template:
    metadata:
      labels:
        app: rail-acme-solver
        app.kubernetes.io/name: rail-acme-solver
    spec:
      securityContext:
        runAsNonRoot: true
        runAsUser: 101
        runAsGroup: 101
        seccompProfile:
          type: RuntimeDefault
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: kubernetes.io/hostname
          whenUnsatisfiable: ScheduleAnyway
          labelSelector:
            matchLabels:
              app.kubernetes.io/name: rail-acme-solver
      containers:
        - name: solver
          image: {solver_image}
          ports:
            - name: http
              containerPort: 8080
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          readinessProbe:
            httpGet:
              path: /healthz
              port: http
            periodSeconds: 2
          livenessProbe:
            httpGet:
              path: /healthz
              port: http
            periodSeconds: 5
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 200m
              memory: 256Mi
          volumeMounts:
            - name: challenge
              mountPath: /usr/share/nginx/html/.well-known/acme-challenge/{token}
              subPath: {token}
            - name: conf
              mountPath: /etc/nginx/templates/default.conf.template
              subPath: nginx.conf
            - name: confd
              mountPath: /etc/nginx/conf.d
            - name: tmp
              mountPath: /tmp
            - name: cache
              mountPath: /var/cache/nginx
            - name: run
              mountPath: /var/run
      volumes:
        - name: challenge
          configMap:
            name: rail-acme-challenge
        - name: conf
          configMap:
            name: rail-acme-challenge
        - name: confd
          emptyDir: {{}}
        - name: tmp
          emptyDir: {{}}
        - name: cache
          emptyDir: {{}}
        - name: run
          emptyDir: {{}}
"""
    if not use_lb_service:
        manifest += f"""---
apiVersion: v1
kind: Service
metadata:
  name: rail-acme-solver
  namespace: {namespace}
spec:
  ports:
    - port: 80
      targetPort: http
  selector:
    app.kubernetes.io/name: rail-acme-solver
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: rail-acme-solver
  namespace: {namespace}
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "false"
spec:
  ingressClassName: {ingress_class}
  rules:
    - host: "{host}"
      http:
        paths:
          - path: /.well-known/acme-challenge/{token}
            pathType: Exact
            backend:
              service:
                name: rail-acme-solver
                port:
                  number: 80
"""
    run_cmd(["kubectl", "apply", "-f", "-"], input_bytes=manifest.encode("utf-8"))
    run_cmd(["kubectl", "rollout", "status", "deployment/rail-acme-solver", "-n", namespace, "--timeout=3m"])


def cleanup_http01_solver(namespace: str) -> None:
    subprocess.run(
        [
            "kubectl", "delete", "-n", namespace, "--ignore-not-found",
            "ingress/rail-acme-solver", "svc/rail-acme-solver",
            "deployment/rail-acme-solver", "configmap/rail-acme-challenge",
        ],
        capture_output=True,
    )


def apply_tls_secret(namespace: str, secret_name: str, cert_path: Path, key_path: Path) -> None:
    yaml_bytes = run_cmd([
        "kubectl", "create", "secret", "tls", secret_name,
        "--namespace", namespace,
        f"--cert={cert_path}",
        f"--key={key_path}",
        "--dry-run=client", "-o", "yaml",
    ])
    run_cmd(["kubectl", "apply", "-f", "-"], input_bytes=yaml_bytes)


def main() -> int:
    parser = argparse.ArgumentParser(description="Provision Let's Encrypt TLS certificate into Kubernetes Secret")
    parser.add_argument("--host", required=True, help="FQDN to issue certificate for")
    parser.add_argument("--namespace", default="rail-demo")
    parser.add_argument("--secret-name", default="rail-tls-secret")
    parser.add_argument("--ingress-class", default="webapprouting.kubernetes.azure.com")
    parser.add_argument("--lb-service", default="", help="Existing LoadBalancer Service name to route port 80 HTTP-01 challenge through")
    parser.add_argument("--solver-image", required=True, help="Trusted ACR nginx-unprivileged image")
    parser.add_argument("--secrets-dir", default="secrets/tls")
    parser.add_argument("--staging", action="store_true", help="Use Let's Encrypt Staging CA")
    parser.add_argument("--test-account-only", action="store_true", help="Verify ACME account registration only")
    args = parser.parse_args()

    tls_dir = Path(args.secrets_dir)
    tls_dir.mkdir(parents=True, exist_ok=True)
    account_key = tls_dir / ("acme-staging-account.key" if args.staging else "acme-account.key")
    domain_key = tls_dir / f"{args.host}.key"
    domain_crt = tls_dir / f"{args.host}.crt"

    load_or_create_rsa_key(account_key)
    acme = AcmeClient(LE_STAGING_DIR if args.staging else LE_PROD_DIR, account_key)
    acme.ensure_account()
    print(f"[tls] ACME account verified ({'staging' if args.staging else 'production'}).")
    if args.test_account_only:
        return 0

    if not args.staging and cert_valid_for_host(domain_crt, args.host) and domain_key.exists():
        print(f"[tls] Reusing cached valid certificate for {args.host}")
        apply_tls_secret(args.namespace, args.secret_name, domain_crt, domain_key)
        return 0

    load_or_create_rsa_key(domain_key)

    _, order, order_headers = acme.post(
        acme.directory["newOrder"],
        {"identifiers": [{"type": "dns", "value": args.host}]},
    )
    order_url = order_headers.get("Location")
    assert isinstance(order, dict)
    authz_url = order["authorizations"][0]
    _, authz, _ = acme.post(authz_url, None)
    assert isinstance(authz, dict)

    http_chall = next(c for c in authz["challenges"] if c["type"] == "http-01")
    token = http_chall["token"]
    chall_url = http_chall["url"]
    key_auth = f"{token}.{acme.thumbprint}"

    saved_svc = None
    try:
        print(f"[tls] Deploying temporary HTTP-01 solver in {args.namespace} for {args.host}...")
        deploy_http01_solver(
            args.namespace,
            args.ingress_class,
            args.host,
            token,
            key_auth,
            args.solver_image,
            use_lb_service=bool(args.lb_service),
        )
        if args.lb_service:
            saved_svc = save_and_route_lb_to_solver(args.namespace, args.lb_service)

        probe_url = f"http://{args.host}/.well-known/acme-challenge/{token}"
        print(f"[tls] Waiting for external HTTP-01 path propagation: {probe_url}")
        verified_precheck = False
        for _ in range(45):
            try:
                with urllib.request.urlopen(probe_url, timeout=4) as r:
                    body = r.read().decode("utf-8").strip()
                    if body == key_auth:
                        verified_precheck = True
                        break
            except Exception:
                pass
            time.sleep(2)

        if not verified_precheck:
            raise RuntimeError(f"HTTP-01 precheck failed to read expected token at {probe_url}")

        print("[tls] Precheck succeeded! Triggering Let's Encrypt HTTP-01 validation...")
        acme.post(chall_url, {})

        for _ in range(30):
            _, cur_authz, _ = acme.post(authz_url, None)
            assert isinstance(cur_authz, dict)
            st = cur_authz.get("status")
            if st == "valid":
                break
            if st == "invalid":
                raise RuntimeError(f"ACME challenge marked invalid: {json.dumps(cur_authz)}")
            time.sleep(2)
        else:
            raise RuntimeError("Timed out waiting for ACME authorization to become valid")

        with tempfile.TemporaryDirectory() as td:
            csr_der_path = Path(td) / "csr.der"
            run_cmd([
                "openssl", "req", "-new",
                "-key", str(domain_key),
                "-subj", f"/CN={args.host}",
                "-addext", f"subjectAltName=DNS:{args.host}",
                "-outform", "DER",
                "-out", str(csr_der_path),
            ])
            csr_b64 = b64u(csr_der_path.read_bytes())

        acme.post(order["finalize"], {"csr": csr_b64})

        cert_url = None
        for _ in range(30):
            _, cur_order, _ = acme.post(order_url, None)
            assert isinstance(cur_order, dict)
            if cur_order.get("status") == "valid" and cur_order.get("certificate"):
                cert_url = cur_order["certificate"]
                break
            if cur_order.get("status") == "invalid":
                raise RuntimeError(f"ACME order invalid: {json.dumps(cur_order)}")
            time.sleep(2)

        if not cert_url:
            raise RuntimeError("Timed out waiting for ACME certificate URL")

        _, pem_bytes, _ = acme.post(cert_url, None)
        if isinstance(pem_bytes, dict):
            raise RuntimeError(f"Unexpected JSON instead of PEM: {pem_bytes}")

        domain_crt.write_bytes(pem_bytes)
        domain_crt.chmod(0o600)
        apply_tls_secret(args.namespace, args.secret_name, domain_crt, domain_key)
        print(f"[tls] SUCCESS: Installed trusted Let's Encrypt TLS secret '{args.secret_name}' for https://{args.host}")
    finally:
        if args.lb_service:
            restore_lb_service(args.namespace, args.lb_service, saved_svc)
        cleanup_http01_solver(args.namespace)

    return 0


if __name__ == "__main__":
    sys.exit(main())
