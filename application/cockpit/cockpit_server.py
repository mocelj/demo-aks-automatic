#!/usr/bin/env python3
"""
Hosted AKS Automatic Operator Resilience Cockpit.
Runs inside AKS as a non-root, read-only container:
  - Queries Kubernetes API (`nodes`, `pods`, `events`) via mounted ServiceAccount token
  - Queries PostgreSQL Flexible Server HA zone status via Azure Managed Identity (IMDS)
  - Samples `/api/health` on `rail-frontend` every 1.5s (clearly labeled as In-Cluster Observer)
"""
import datetime as dt
import json
import os
import ssl
import threading
import time
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

SA_TOKEN_PATH = Path("/var/run/secrets/kubernetes.io/serviceaccount/token")
SA_CA_PATH = Path("/var/run/secrets/kubernetes.io/serviceaccount/ca.crt")

NAMESPACE = os.environ.get("POD_NAMESPACE", "rail-demo")
PROBE_TARGET_URL = os.environ.get("PROBE_TARGET_URL", f"http://rail-frontend.{NAMESPACE}.svc.cluster.local:80")
PG_RESOURCE_ID = os.environ.get("PG_RESOURCE_ID", "")
KUBELET_CLIENT_ID = os.environ.get("KUBELET_CLIENT_ID", "")
GRAFANA_URL = os.environ.get("GRAFANA_URL", "").strip()
PORT = int(os.environ.get("PORT", "8090"))

STATE_LOCK = threading.Lock()
STATE: dict = {
    "updatedAt": "",
    "probeMode": "in-cluster-observer",
    "targetUrl": PROBE_TARGET_URL,
    "grafanaUrl": GRAFANA_URL,
    "nodes": [],
    "pods": [],
    "events": [],
    "probes": [],
    "podColorOrder": [],
    "podDbEndpoints": {},
    "postgres": {
        "server": PG_RESOURCE_ID.rsplit("/", 1)[-1] if PG_RESOURCE_ID else "postgresql",
        "state": "Ready",
        "haMode": "ZoneRedundant",
        "haState": "Observing...",
        "primaryZone": "—",
        "standbyZone": "—",
    },
}


def iso_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def k8s_get(path: str) -> dict:
    host = os.environ.get("KUBERNETES_SERVICE_HOST", "kubernetes.default.svc")
    port = os.environ.get("KUBERNETES_SERVICE_PORT", "443")
    token = SA_TOKEN_PATH.read_text(encoding="utf-8").strip()
    ctx = ssl.create_default_context(cafile=str(SA_CA_PATH))
    req = urllib.request.Request(
        f"https://{host}:{port}{path}",
        headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=6.0, context=ctx) as resp:
        return json.loads(resp.read().decode("utf-8"))


def probe_loop() -> None:
    health_url = f"{PROBE_TARGET_URL.rstrip('/')}/api/health"
    while True:
        t0 = time.monotonic()
        ts = iso_now()
        sample = {
            "timestamp": ts,
            "ok": False,
            "status": 0,
            "latencyMs": 0.0,
            "pod": "",
            "node": "",
            "dbStatus": "DOWN",
            "dbEndpoint": "",
            "dbStartedAt": "",
            "fsStatus": "",
        }
        try:
            req = urllib.request.Request(health_url, headers={"Cache-Control": "no-cache"})
            with urllib.request.urlopen(req, timeout=2.5) as r:
                raw = json.loads(r.read().decode("utf-8"))
                inst = raw.get("instance") or {}
                db = raw.get("database") or {}
                fs = raw.get("fileStorage") or {}
                sample.update({
                    "ok": r.status == 200 and raw.get("status") == "UP",
                    "status": r.status,
                    "pod": inst.get("podName", ""),
                    "node": inst.get("nodeName", ""),
                    "dbStatus": db.get("status", "DOWN"),
                    "dbEndpoint": db.get("serverEndpoint") or "",
                    "dbStartedAt": db.get("serverStartedAt") or "",
                    "fsStatus": fs.get("status", ""),
                })
        except Exception as exc:
            sample["error"] = str(exc)[:80]

        sample["latencyMs"] = round((time.monotonic() - t0) * 1000.0, 1)

        with STATE_LOCK:
            STATE["probes"] = (STATE["probes"] + [sample])[-80:]
            if sample["pod"] and sample["pod"] not in STATE["podColorOrder"]:
                STATE["podColorOrder"].append(sample["pod"])
            if sample["pod"] and sample["dbEndpoint"]:
                STATE["podDbEndpoints"][sample["pod"]] = {
                    "endpoint": sample["dbEndpoint"],
                    "startedAt": sample["dbStartedAt"],
                    "dbStatus": sample["dbStatus"],
                    "seenAt": ts,
                }
            elif sample["pod"] and sample["dbStatus"] == "DOWN":
                prev = STATE["podDbEndpoints"].get(sample["pod"], {})
                STATE["podDbEndpoints"][sample["pod"]] = {
                    "endpoint": prev.get("endpoint", ""),
                    "startedAt": prev.get("startedAt", ""),
                    "dbStatus": "DOWN",
                    "seenAt": ts,
                }
            STATE["updatedAt"] = ts

        time.sleep(max(0.2, 1.5 - (time.monotonic() - t0)))


def k8s_loop() -> None:
    while True:
        try:
            nodes_doc = k8s_get("/api/v1/nodes")
            pods_doc = k8s_get(f"/api/v1/namespaces/{NAMESPACE}/pods")
            events_doc = k8s_get(f"/api/v1/namespaces/{NAMESPACE}/events")

            nodes = []
            for item in nodes_doc.get("items", []):
                labels = item.get("metadata", {}).get("labels", {})
                conds = item.get("status", {}).get("conditions", [])
                ready_c = next((c for c in conds if c.get("type") == "Ready"), {})
                is_ready = ready_c.get("status") == "True"
                unsched = item.get("spec", {}).get("unschedulable", False)
                st = "Ready" if is_ready else "NotReady"
                if unsched:
                    st += ",Cordoned"
                nodes.append({
                    "name": item["metadata"]["name"],
                    "role": labels.get("kubernetes.azure.com/mode", "user"),
                    "sku": labels.get("node.kubernetes.io/instance-type", "-"),
                    "zone": labels.get("topology.kubernetes.io/zone", "-"),
                    "status": st,
                    "isReady": is_ready,
                })

            pods = []
            active_pod_names = set()
            for item in pods_doc.get("items", []):
                name = item["metadata"]["name"]
                active_pod_names.add(name)
                comp = item.get("metadata", {}).get("labels", {}).get("app.kubernetes.io/name", "")
                del_ts = item.get("metadata", {}).get("deletionTimestamp")
                phase_str = "Terminating" if del_ts else item.get("status", {}).get("phase", "Pending")
                cstats = item.get("status", {}).get("containerStatuses", [{}])
                ready_bool = bool(cstats and cstats[0].get("ready")) and not del_ts
                restarts = cstats[0].get("restartCount", 0) if cstats else 0
                pods.append({
                    "name": name,
                    "component": comp,
                    "ready": "1/1" if ready_bool else "0/1",
                    "status": phase_str,
                    "restarts": restarts,
                    "node": item.get("spec", {}).get("nodeName", "-"),
                })

            events = []
            for ev in events_doc.get("items", []):
                rsn = ev.get("reason", "")
                inv = ev.get("involvedObject", {})
                ts = ev.get("lastTimestamp") or ev.get("eventTime") or ev.get("metadata", {}).get("creationTimestamp", "")
                events.append({
                    "timestamp": ts[:19].replace("T", " ") + "Z" if ts else "",
                    "reason": rsn,
                    "object": f"{inv.get('kind', '')}/{inv.get('name', '')}",
                    "message": ev.get("message", "")[:120],
                })
            events.sort(key=lambda x: x["timestamp"], reverse=True)

            with STATE_LOCK:
                STATE["nodes"] = nodes
                STATE["pods"] = pods
                STATE["events"] = events[:14]
                for stale in [k for k in STATE["podDbEndpoints"] if k not in active_pod_names]:
                    STATE["podDbEndpoints"].pop(stale, None)
        except Exception:
            pass

        time.sleep(2.5)


def fetch_imds_arm_token() -> str:
    params = {
        "api-version": "2018-02-01",
        "resource": "https://management.azure.com/",
    }
    if KUBELET_CLIENT_ID:
        params["client_id"] = KUBELET_CLIENT_ID
    url = "http://169.254.169.254/metadata/identity/oauth2/token?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"Metadata": "true"})
    with urllib.request.urlopen(req, timeout=4.0) as r:
        return json.loads(r.read().decode("utf-8"))["access_token"]


def pg_arm_loop() -> None:
    if not PG_RESOURCE_ID:
        return
    arm_url = f"https://management.azure.com{PG_RESOURCE_ID}?api-version=2024-08-01"
    while True:
        try:
            token = fetch_imds_arm_token()
            req = urllib.request.Request(
                arm_url,
                headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
            )
            with urllib.request.urlopen(req, timeout=8.0) as r:
                doc = json.loads(r.read().decode("utf-8"))
                props = doc.get("properties") or {}
                ha = props.get("highAvailability") or {}
                with STATE_LOCK:
                    STATE["postgres"] = {
                        "server": doc.get("name", ""),
                        "state": props.get("state", "Ready"),
                        "haMode": ha.get("mode", "ZoneRedundant"),
                        "haState": ha.get("state", "Healthy"),
                        "primaryZone": str(props.get("availabilityZone") or "1"),
                        "standbyZone": str(ha.get("standbyAvailabilityZone") or "-"),
                    }
        except Exception:
            pass
        time.sleep(8.0)


HTML_PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>AKS Automatic — Hosted SRE Operator Cockpit</title>
<style>
  :root {
    --bg: #0b1220;
    --card: #162032;
    --card-dark: #0f172a;
    --border: #334155;
    --text: #f8fafc;
    --muted: #94a3b8;
    --blue: #38bdf8;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    background: var(--bg);
    color: var(--text);
    font-family: Inter, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
    padding: 14px 18px 28px;
  }
  .header {
    display: flex;
    justify-content: space-between;
    align-items: center;
    background: linear-gradient(90deg, #0f172a 0%, #172554 100%);
    border: 1px solid #2563eb;
    border-radius: 12px;
    padding: 12px 18px;
    margin-bottom: 14px;
    flex-wrap: wrap;
    gap: 10px;
  }
  .header h1 { margin: 0; font-size: 1.2rem; }
  .sub { font-size: 0.8rem; color: var(--muted); margin-top: 2px; }
  .pill {
    padding: 4px 10px;
    border-radius: 999px;
    font-size: 0.75rem;
    font-weight: 700;
    border: 1px solid transparent;
    text-decoration: none;
  }
  .pill-ok { background: rgba(34,197,94,0.16); color: #4ade80; border-color: rgba(34,197,94,0.4); }
  .pill-warn { background: rgba(245,158,11,0.18); color: #fbbf24; border-color: rgba(245,158,11,0.45); }
  .pill-link { background: rgba(56,189,248,0.16); color: #7dd3fc; border-color: rgba(56,189,248,0.4); }
  .card {
    background: var(--card);
    border: 1px solid var(--border);
    border-radius: 10px;
    padding: 12px 14px;
  }
  .card-title {
    margin: 0 0 8px;
    font-size: 0.92rem;
    font-weight: 700;
    color: var(--blue);
    display: flex;
    justify-content: space-between;
    align-items: center;
  }
  .grid {
    display: grid;
    grid-template-columns: 1fr 1fr;
    gap: 14px;
    margin-top: 14px;
  }
  @media (max-width: 1100px) { .grid { grid-template-columns: 1fr; } }
  table { width: 100%; border-collapse: collapse; font-size: 0.78rem; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  th, td { text-align: left; padding: 6px 8px; border-bottom: 1px solid rgba(51,65,85,0.7); }
  th { color: var(--muted); font-size: 0.7rem; text-transform: uppercase; }
  .ok { color: #4ade80; font-weight: 600; }
  .warn { color: #fbbf24; font-weight: 600; }
  .err { color: #f87171; font-weight: 700; }
  .bars {
    display: flex;
    align-items: flex-end;
    gap: 3px;
    height: 92px;
    background: var(--card-dark);
    border: 1px solid var(--border);
    border-radius: 8px;
    padding: 8px;
    margin-top: 8px;
  }
  .bar { flex: 1; min-width: 5px; border-radius: 2px; }
  @keyframes flowDash { to { stroke-dashoffset: -28; } }
  .flow-active { stroke-dasharray: 8 6; animation: flowDash 0.9s linear infinite; }
</style>
</head>
<body>
  <div class="header">
    <div>
      <h1>AKS Automatic — Hosted SRE / Platform Operator Cockpit</h1>
      <div class="sub" id="target-sub">Read-only in-cluster observer (ServiceAccount + Managed Identity Reader)</div>
    </div>
    <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;">
      <a href="/" class="pill pill-link">&larr; Back to Business App</a>
      <a id="grafana-link" href="#" target="_blank" rel="noopener noreferrer" class="pill pill-link" style="display:none;background:rgba(249,115,22,0.18);color:#fdba74;border-color:rgba(249,115,22,0.48);">Azure Managed Grafana &nearr;</a>
      <button type="button" onclick="const g=document.getElementById('cockpit-guide');g.style.display=g.style.display==='none'?'block':'none';" class="pill pill-link" style="cursor:pointer;background:rgba(168,85,247,0.18);color:#d8b4fe;border-color:rgba(168,85,247,0.45);">? Node Tiers &amp; Cockpit Guide</button>
      <span id="overall-pill" class="pill pill-ok">IN-CLUSTER OBSERVER</span>
      <span id="pg-pill" class="pill pill-ok">PG Zone: —</span>
    </div>
  </div>

  <div id="cockpit-guide" class="card" style="display:none;margin-bottom:14px;border-color:#7c3aed;background:#131c31;">
    <div class="card-title" style="color:#d8b4fe;">
      <span>SRE Operator Cockpit &amp; AKS Automatic Node Tiers Reference</span>
      <button type="button" onclick="document.getElementById('cockpit-guide').style.display='none';" style="background:none;border:none;color:#94a3b8;cursor:pointer;font-size:0.85rem;">Close &times;</button>
    </div>
    <div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(280px,1fr));gap:12px;font-size:0.8rem;line-height:1.45;color:#cbd5e1;">
      <div style="background:#0f172a;padding:10px 12px;border-radius:8px;border:1px solid #334155;">
        <strong style="color:#38bdf8;">1. aks-hostedpool-*-vms* (system)</strong><br/>
        <strong>Microsoft-hosted Managed System Pool</strong> — runs in Microsoft's backend subscription (<strong>$0 VM cost</strong> and <strong>0 vCPU quota</strong> in your subscription). Hosts CoreDNS, Konnectivity, Metrics Server, KEDA, VPA, and Istio control plane.
      </div>
      <div style="background:#0f172a;padding:10px 12px;border-radius:8px;border:1px solid #334155;">
        <strong style="color:#fbbf24;">2. aks-aksmanagedap-system-surge-* (system)</strong><br/>
        <strong>NAP System-Surge &amp; Add-on Pool</strong> — NAP-managed system VM in your subscription tainted <code>CriticalAddonsOnly</code>. Hosts cluster governance add-ons outside <code>hostedpool</code> (<strong>Azure Policy &amp; Gatekeeper</strong> enforcing Deployment Safeguards) plus system pod overflow.
      </div>
      <div style="background:#0f172a;padding:10px 12px;border-radius:8px;border:1px solid #334155;">
        <strong style="color:#4ade80;">3. aks-aksmanagedap-default-* (user)</strong><br/>
        <strong>NAP Application Worker Pool</strong> — provisioned dynamically by Karpenter (<code>NodePool: default</code>) exclusively for your workloads (<code>rail-demo</code>). Scales out on Pending pod demand and consolidates down to <strong>0 VMs</strong> when workloads scale to 0.
      </div>
    </div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>Live Multi-Zone Data-Plane Connection Map (Pods &rarr; Private DNS &rarr; PostgreSQL Primary/Standby &amp; Azure Files)</span>
      <span style="font-size:0.75rem;color:var(--muted);" id="dns-endpoint-label">Observed PostgreSQL Endpoint: —</span>
    </div>
    <div id="topo-container"></div>
  </div>

  <div class="grid">
    <div class="card">
      <div class="card-title"><span>1. Kubernetes Nodes (Live Cluster API)</span><span id="node-count" style="color:var(--muted);font-size:0.75rem;"></span></div>
      <table>
        <thead><tr><th>Node</th><th>Role</th><th>SKU</th><th>Zone</th><th>Status</th></tr></thead>
        <tbody id="nodes-body"></tbody>
      </table>
    </div>

    <div class="card">
      <div class="card-title"><span>2. In-Cluster Observer HTTP Probe (1.5s Interval)</span><span id="probe-stats" style="color:var(--muted);font-size:0.75rem;"></span></div>
      <div id="probe-latest" style="font-size:0.8rem;font-family:ui-monospace,monospace;color:#cbd5e1;"></div>
      <div class="bars" id="probe-bars"></div>
      <div id="probe-legend" style="margin-top:9px;font-size:0.75rem;color:var(--muted);line-height:1.5;"></div>
    </div>

    <div class="card">
      <div class="card-title"><span>3. Application &amp; Observer Replicas (rail-demo)</span><span id="pod-count" style="color:var(--muted);font-size:0.75rem;"></span></div>
      <table>
        <thead><tr><th>Pod</th><th>Ready</th><th>Status</th><th>Restarts</th><th>Node</th><th>Observed DB IP</th></tr></thead>
        <tbody id="pods-body"></tbody>
      </table>
    </div>

    <div class="card">
      <div class="card-title"><span>4. Live Namespace Events (rail-demo)</span><span style="color:var(--muted);font-size:0.75rem;">Newest first</span></div>
      <table>
        <thead><tr><th>UTC</th><th>Reason</th><th>Object</th><th>Message</th></tr></thead>
        <tbody id="events-body"></tbody>
      </table>
    </div>
  </div>

<script>
const POD_PALETTE = [
  { hex: '#22c55e', name: 'Green' },
  { hex: '#38bdf8', name: 'Blue' },
  { hex: '#a855f7', name: 'Purple' },
  { hex: '#f59e0b', name: 'Amber' },
  { hex: '#14b8a6', name: 'Teal' },
  { hex: '#ec4899', name: 'Pink' },
];
const STICKY_POD_ORDER = [];

function registerPodColor(podName) {
  if (podName && !STICKY_POD_ORDER.includes(podName)) {
    STICKY_POD_ORDER.push(podName);
  }
}

function colorEntryForPod(podName) {
  registerPodColor(podName);
  const idx = STICKY_POD_ORDER.indexOf(podName);
  return POD_PALETTE[(idx >= 0 ? idx : 0) % POD_PALETTE.length];
}

function renderTopology(data) {
  const pg = data.postgres || {};
  const backendPods = (data.pods || []).filter(p => p.component === 'rail-requirements').slice(0, 2);
  const p1 = backendPods[0] || { name: 'rail-requirements-1', node: '-', restarts: 0, ready: '0/1' };
  const p2 = backendPods[1] || { name: 'rail-requirements-2', node: '-', restarts: 0, ready: '0/1' };

  const epMap = data.podDbEndpoints || {};
  const ep1 = (epMap[p1.name] || {}).endpoint || '—';
  const ep2 = (epMap[p2.name] || {}).endpoint || '—';
  const dbDown = ((data.probes || []).slice(-1)[0] || {}).dbStatus === 'DOWN';

  const priZone = String(pg.primaryZone || '1');
  const stbZone = String(pg.standbyZone || (priZone === '1' ? '2' : '1'));
  const activeEp = ep1 !== '—' ? ep1 : ep2;
  document.getElementById('dns-endpoint-label').textContent =
    `Private DNS Active A-Record IP: ${activeEp} | Primary=Zone ${priZone}, Standby=Zone ${stbZone} (${pg.haState})`;

  const z1IsPri = priZone === '1';
  const targetY = z1IsPri ? 82 : 196;
  const lineColor = dbDown ? '#f59e0b' : '#22c55e';
  const z1Border = z1IsPri ? '#22c55e' : '#38bdf8';
  const z2Border = !z1IsPri ? '#22c55e' : '#38bdf8';
  const z1Role = z1IsPri ? 'ACTIVE PRIMARY (Read/Write)' : (stbZone === '1' ? 'SYNC HOT-STANDBY' : 'STANDBY');
  const z2Role = !z1IsPri ? 'ACTIVE PRIMARY (Read/Write)' : 'SYNC HOT-STANDBY';

  return `
  <svg viewBox="0 0 1240 265" style="width:100%;height:auto;display:block;">
    <rect x="16" y="30" width="300" height="84" rx="8" fill="#0f172a" stroke="#38bdf8" stroke-width="1.8"/>
    <text x="30" y="53" fill="#7dd3fc" font-size="13" font-weight="700">${p1.name.slice(0, 32)}</text>
    <text x="30" y="73" fill="#cbd5e1" font-size="11.5" font-family="monospace">Ready=${p1.ready} | Restarts=${p1.restarts}</text>
    <text x="30" y="94" fill="#4ade80" font-size="11.5" font-family="monospace">HikariCP &rarr; DB IP: ${ep1}</text>

    <rect x="16" y="148" width="300" height="84" rx="8" fill="#0f172a" stroke="#38bdf8" stroke-width="1.8"/>
    <text x="30" y="171" fill="#7dd3fc" font-size="13" font-weight="700">${p2.name.slice(0, 32)}</text>
    <text x="30" y="191" fill="#cbd5e1" font-size="11.5" font-family="monospace">Ready=${p2.ready} | Restarts=${p2.restarts}</text>
    <text x="30" y="212" fill="#4ade80" font-size="11.5" font-family="monospace">HikariCP &rarr; DB IP: ${ep2}</text>

    <rect x="415" y="76" width="245" height="108" rx="10" fill="#172554" stroke="#60a5fa" stroke-width="1.8"/>
    <text x="537" y="102" text-anchor="middle" fill="#f8fafc" font-size="13" font-weight="700">Azure Private DNS + JVM (TTL=5s)</text>
    <text x="537" y="124" text-anchor="middle" fill="#93c5fd" font-size="11" font-family="monospace">*.postgres.database.azure.com</text>
    <text x="537" y="146" text-anchor="middle" fill="${lineColor}" font-size="12" font-weight="700" font-family="monospace">A &rarr; ${activeEp} (Zone ${priZone})</text>
    <text x="537" y="168" text-anchor="middle" fill="#cbd5e1" font-size="10.5">Liveness decoupled &rarr; 0 pod restarts</text>

    <rect x="760" y="24" width="250" height="102" rx="9" fill="#0f172a" stroke="${z1Border}" stroke-width="${z1IsPri ? 2.6 : 1.5}"/>
    <text x="776" y="48" fill="#f8fafc" font-size="13" font-weight="700">PostgreSQL — Availability Zone 1</text>
    <text x="776" y="70" fill="${z1IsPri ? '#4ade80' : '#93c5fd'}" font-size="11.5" font-weight="700">${z1Role}</text>
    <text x="776" y="92" fill="#cbd5e1" font-size="11" font-family="monospace">${z1IsPri ? 'Serving JDBC (' + activeEp + ')' : 'Sync WAL Replication'}</text>
    <text x="776" y="111" fill="#94a3b8" font-size="10.5">HA State: ${pg.haState}</text>

    <rect x="760" y="144" width="250" height="102" rx="9" fill="#0f172a" stroke="${z2Border}" stroke-width="${!z1IsPri ? 2.6 : 1.5}"/>
    <text x="776" y="168" fill="#f8fafc" font-size="13" font-weight="700">PostgreSQL — Availability Zone ${priZone !== '1' ? priZone : (stbZone !== '-' ? stbZone : '2')}</text>
    <text x="776" y="190" fill="${!z1IsPri ? '#4ade80' : '#93c5fd'}" font-size="11.5" font-weight="700">${z2Role}</text>
    <text x="776" y="212" fill="#cbd5e1" font-size="11" font-family="monospace">${!z1IsPri ? 'Serving JDBC (' + activeEp + ')' : 'Sync WAL Replication'}</text>
    <text x="776" y="231" fill="#94a3b8" font-size="10.5">RPO = 0 (Synchronous)</text>

    <rect x="1032" y="54" width="194" height="156" rx="9" fill="#0f172a" stroke="#14b8a6" stroke-width="1.8"/>
    <text x="1046" y="80" fill="#5eead4" font-size="12.5" font-weight="700">Azure Files NFS v4.1</text>
    <text x="1046" y="100" fill="#cbd5e1" font-size="11">Shared RWX CSI Mount</text>
    <text x="1046" y="120" fill="#94a3b8" font-size="10.5">• Single Private Endpoint IP</text>
    <text x="1046" y="138" fill="#94a3b8" font-size="10.5">• TLS Encryption-in-Transit</text>
    <text x="1046" y="156" fill="#94a3b8" font-size="10.5">• ZRS multi-zone fabric</text>
    <text x="1046" y="174" fill="#5eead4" font-size="10.5" font-weight="700">• No zone switchover needed</text>

    <path d="M 316 72 L 415 118" fill="none" stroke="${lineColor}" stroke-width="2.8" class="flow-active"/>
    <path d="M 316 190 L 415 144" fill="none" stroke="${lineColor}" stroke-width="2.8" class="flow-active"/>
    <path d="M 660 130 L 760 ${targetY}" fill="none" stroke="${lineColor}" stroke-width="3.2" class="flow-active"/>
    <line x1="885" y1="126" x2="885" y2="144" stroke="#38bdf8" stroke-width="2" stroke-dasharray="4 3"/>
  </svg>`;
}

async function refresh() {
  try {
    const base = window.location.pathname.endsWith('/') ? window.location.pathname : window.location.pathname + '/';
    const res = await fetch(base + 'api/telemetry', { cache: 'no-store' });
    const data = await res.json();

    document.getElementById('target-sub').textContent =
      `Probe Mode: ${data.probeMode}  •  Updated: ${data.updatedAt}  (For external desktop probing, run ./scripts/watch.sh --probe)`;

    const pg = data.postgres || {};
    const gfLink = document.getElementById('grafana-link');
    if (gfLink && data.grafanaUrl && /^https:\/\//i.test(data.grafanaUrl)) {
      gfLink.href = data.grafanaUrl;
      gfLink.style.display = 'inline-block';
    }
    const pgPill = document.getElementById('pg-pill');
    pgPill.textContent = `PG Primary: Zone ${pg.primaryZone} | Standby: Zone ${pg.standbyZone} (${pg.haState})`;
    pgPill.className = 'pill ' + (pg.haState === 'Healthy' ? 'pill-ok' : 'pill-warn');

    document.getElementById('topo-container').innerHTML = renderTopology(data);

    const nodes = data.nodes || [];
    document.getElementById('node-count').textContent = `${nodes.length} total`;
    document.getElementById('nodes-body').innerHTML = nodes.map(n => `
      <tr>
        <td>${n.name}</td>
        <td>${n.role}</td>
        <td>${n.sku}</td>
        <td>${n.zone}</td>
        <td class="${n.isReady ? 'ok' : 'err'}">${n.status}</td>
      </tr>`).join('');

    const pods = data.pods || [];
    const epMap = data.podDbEndpoints || {};
    document.getElementById('pod-count').textContent = `${pods.length} pods`;
    document.getElementById('pods-body').innerHTML = pods.map(p => {
      const ep = (epMap[p.name] || {}).endpoint || (p.component === 'rail-requirements' ? 'sampling...' : 'n/a');
      const ok = p.ready === '1/1' && p.status === 'Running';
      return `
      <tr>
        <td>${p.name}</td>
        <td class="${ok ? 'ok' : 'warn'}">${p.ready}</td>
        <td>${p.status}</td>
        <td>${p.restarts}</td>
        <td>${p.node}</td>
        <td class="ok">${ep}</td>
      </tr>`;
    }).join('');

    const probes = data.probes || [];
    const okCnt = probes.filter(s => s.ok).length;
    document.getElementById('probe-stats').textContent = `${okCnt}/${probes.length} HTTP 200`;
    const last = probes[probes.length - 1];
    if (last) {
      document.getElementById('probe-latest').textContent =
        `Latest: HTTP ${last.status} (${last.latencyMs} ms) -> pod=${last.pod || '-'} | db=${last.dbStatus} (${last.dbEndpoint || '-'})`;
      const overall = document.getElementById('overall-pill');
      overall.textContent = last.ok ? 'IN-CLUSTER OBSERVER: 200 OK' : 'IN-CLUSTER OBSERVER: DEGRADED';
      overall.className = 'pill ' + (last.ok ? 'pill-ok' : 'pill-warn');
    }
    for (const p of (data.podColorOrder || [])) registerPodColor(p);
    const recentProbes = probes.slice(-64);
    for (const s of recentProbes) registerPodColor(s.pod);

    document.getElementById('probe-bars').innerHTML = recentProbes.map(s => {
      const entry = colorEntryForPod(s.pod);
      const col = s.ok ? entry.hex : '#ef4444';
      const h = s.ok ? Math.min(100, Math.max(25, Math.round(s.latencyMs * 1.5))) : 100;
      return `<div class="bar" style="height:${h}%;background:${col}" title="${s.timestamp} | ${s.latencyMs}ms | pod=${s.pod} (${entry.name}) | db=${s.dbEndpoint}"></div>`;
    }).join('');

    const activeBackendSet = new Set(pods.filter(p => p.component === 'rail-requirements' && p.status === 'Running').map(p => p.name));
    const visiblePodSet = new Set(recentProbes.filter(s => s.pod).map(s => s.pod));
    for (const ap of activeBackendSet) {
      registerPodColor(ap);
      visiblePodSet.add(ap);
    }
    const orderedLegendPods = STICKY_POD_ORDER.filter(p => visiblePodSet.has(p));

    const podSwatches = [
      ...orderedLegendPods.map(p => {
        const entry = colorEntryForPod(p);
        const stateNote = activeBackendSet.size > 0 && !activeBackendSet.has(p) ? 'replaced' : 'HTTP 200 OK';
        return { col: entry.hex, label: `${entry.name} = ${p} (${stateNote})` };
      }),
      { col: '#ef4444', label: 'Red = Error / Degraded (Timeout, HTTP 5xx, or DB Down)' },
    ];
    document.getElementById('probe-legend').innerHTML = `
      <div style="display:flex;gap:14px;flex-wrap:wrap;align-items:center;font-family:ui-monospace,monospace;color:#cbd5e1;">
        ${podSwatches.map(sw => `
          <span style="display:inline-flex;align-items:center;gap:6px;">
            <span style="width:10px;height:10px;border-radius:2px;background:${sw.col};display:inline-block;"></span>
            ${sw.label}
          </span>`).join('')}
      </div>
      <div style="margin-top:4px;color:#94a3b8;">
        Alternating <strong>green</strong> and <strong>blue</strong> bars show Kubernetes load-balancing healthy responses across distinct backend pods (bar height = latency); a <strong>red</strong> full-height bar marks a failed or degraded probe check.
      </div>`;

    document.getElementById('events-body').innerHTML = (data.events || []).slice(0, 8).map(e => `
      <tr>
        <td>${e.timestamp.slice(11)}</td>
        <td class="${e.reason.includes('NotReady') || e.reason.includes('Failed') ? 'err' : 'warn'}">${e.reason}</td>
        <td>${e.object.slice(0, 28)}</td>
        <td>${e.message.slice(0, 68)}</td>
      </tr>`).join('');
  } catch (e) {
    console.error(e);
  }
}

refresh();
setInterval(refresh, 1500);
</script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args) -> None:
        return

    def do_GET(self) -> None:
        if self.path == "/healthz":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(b"ok\n")
            return

        if self.path.endswith("/api/telemetry") or "/api/telemetry?" in self.path:
            with STATE_LOCK:
                body = json.dumps(STATE).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            return

        body = HTML_PAGE.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(body)


def main() -> int:
    threading.Thread(target=probe_loop, daemon=True).start()
    threading.Thread(target=k8s_loop, daemon=True).start()
    threading.Thread(target=pg_arm_loop, daemon=True).start()
    srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    print(f"[cockpit] Hosted SRE Cockpit listening on :{PORT}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    raise SystemExit(main())
