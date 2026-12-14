#!/usr/bin/env python3
"""
Live Local Operator Telemetry Cockpit for AKS Automatic Resilience Demo.
Serves http://127.0.0.1:8090 combining:
  - Live Multi-AZ Pod -> Private DNS -> PostgreSQL Primary/Standby & Azure Files topology map
  - Live `kubectl get nodes` table
  - Live `kubectl get pods` table
  - Continuous External HTTPS Availability Probe (1.5s interval)
  - Live Kubernetes & PostgreSQL HA event stream
"""
import argparse
import datetime as dt
import json
import os
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


STATE_LOCK = threading.Lock()
STATE: dict = {
    "updatedAt": "",
    "targetUrl": "",
    "nodes": [],
    "pods": [],
    "events": [],
    "probes": [],
    "podColorOrder": [],
    "podDbEndpoints": {},
    "postgres": {
        "server": "",
        "state": "Loading...",
        "haMode": "ZoneRedundant",
        "haState": "Loading...",
        "primaryZone": "1",
        "standbyZone": "2",
    },
}


def iso_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def run_json(cmd: list[str], timeout: float = 8.0) -> dict:
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        if p.returncode == 0 and p.stdout.strip():
            return json.loads(p.stdout)
    except Exception:
        pass
    return {}


def probe_loop(base_url: str) -> None:
    url = f"{base_url.rstrip('/')}/api/health"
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
            req = urllib.request.Request(url, headers={"Cache-Control": "no-cache"})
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

        sleep_s = max(0.2, 1.5 - (time.monotonic() - t0))
        time.sleep(sleep_s)


def k8s_loop(namespace: str) -> None:
    while True:
        nodes_doc = run_json(["kubectl", "get", "nodes", "-o", "json"], timeout=10.0)
        pods_doc = run_json(["kubectl", "get", "pods", "-n", namespace, "-o", "json"], timeout=10.0)
        events_doc = run_json(["kubectl", "get", "events", "-n", namespace, "-o", "json"], timeout=10.0)

        nodes = []
        for item in nodes_doc.get("items", []):
            labels = item["metadata"].get("labels", {})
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
        for item in pods_doc.get("items", []):
            comp = item["metadata"].get("labels", {}).get("app.kubernetes.io/name", "")
            del_ts = item["metadata"].get("deletionTimestamp")
            phase_str = "Terminating" if del_ts else item.get("status", {}).get("phase", "Pending")
            cstats = item.get("status", {}).get("containerStatuses", [{}])
            ready_bool = bool(cstats and cstats[0].get("ready")) and not del_ts
            restarts = cstats[0].get("restartCount", 0) if cstats else 0
            pods.append({
                "name": item["metadata"]["name"],
                "component": comp,
                "ready": "1/1" if ready_bool else "0/1",
                "status": phase_str,
                "restarts": restarts,
                "node": item.get("spec", {}).get("nodeName", "-"),
                "ip": item.get("status", {}).get("podIP", "-"),
            })

        events = []
        for ev in events_doc.get("items", []):
            ns = ev["metadata"].get("namespace", "")
            rsn = ev.get("reason", "")
            inv = ev.get("involvedObject", {})
            kind = inv.get("kind", "")
            if ns == namespace or kind in ("Node", "NodeClaim") or any(k in rsn for k in ("Reboot", "NotReady", "Evict")):
                ts = ev.get("lastTimestamp") or ev.get("eventTime") or ev["metadata"].get("creationTimestamp", "")
                events.append({
                    "timestamp": ts[:19].replace("T", " ") + "Z" if ts else "",
                    "reason": rsn,
                    "object": f"{kind}/{inv.get('name', '')}",
                    "message": ev.get("message", "")[:120],
                })
        events.sort(key=lambda x: x["timestamp"], reverse=True)

        with STATE_LOCK:
            if nodes:
                STATE["nodes"] = nodes
            if pods:
                STATE["pods"] = pods
            STATE["events"] = events[:14]

        time.sleep(2.5)


def pg_loop(rg: str, pg_server: str) -> None:
    if not pg_server:
        return
    while True:
        doc = run_json([
            "az", "postgres", "flexible-server", "show",
            "-g", rg, "-n", pg_server, "-o", "json",
        ], timeout=12.0)
        if doc:
            ha = doc.get("highAvailability") or {}
            with STATE_LOCK:
                STATE["postgres"] = {
                    "server": pg_server,
                    "state": doc.get("state", "Unknown"),
                    "haMode": ha.get("mode", "ZoneRedundant"),
                    "haState": ha.get("state", "Unknown"),
                    "primaryZone": str(doc.get("availabilityZone") or "1"),
                    "standbyZone": str(ha.get("standbyAvailabilityZone") or "-"),
                }
        time.sleep(6.0)


HTML_PAGE = r"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>AKS Automatic — Live Operator Resilience Cockpit</title>
<style>
  :root {
    --bg: #0b1220;
    --card: #162032;
    --card-dark: #0f172a;
    --border: #334155;
    --text: #f8fafc;
    --muted: #94a3b8;
    --ok: #22c55e;
    --warn: #f59e0b;
    --err: #ef4444;
    --blue: #38bdf8;
    --purple: #a855f7;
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
    font-size: 0.76rem;
    font-weight: 700;
    border: 1px solid transparent;
  }
  .pill-ok { background: rgba(34,197,94,0.16); color: #4ade80; border-color: rgba(34,197,94,0.4); }
  .pill-warn { background: rgba(245,158,11,0.18); color: #fbbf24; border-color: rgba(245,158,11,0.45); }
  .pill-err { background: rgba(239,68,68,0.2); color: #f87171; border-color: rgba(239,68,68,0.45); }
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
  @keyframes flowDash {
    to { stroke-dashoffset: -28; }
  }
  .flow-active {
    stroke-dasharray: 8 6;
    animation: flowDash 0.9s linear infinite;
  }
</style>
</head>
<body>
  <div class="header">
    <div>
      <h1>AKS Automatic — Live Operator Resilience &amp; Multi-Zone DB Cockpit</h1>
      <div class="sub" id="target-sub">Connecting to local kubectl + Azure PostgreSQL HA + external HTTPS probe...</div>
    </div>
    <div style="display:flex;gap:8px;align-items:center;">
      <span id="overall-pill" class="pill pill-ok">LIVE TELEMETRY</span>
      <span id="pg-pill" class="pill pill-ok">PG Zone: —</span>
    </div>
  </div>

  <!-- Live Multi-AZ Pod -> PostgreSQL Zone Failover & Azure Files Topology -->
  <div class="card">
    <div class="card-title">
      <span>Live Multi-Zone Data-Plane Connection Map (Pods &rarr; Private DNS &rarr; PostgreSQL Primary/Standby &amp; Azure Files)</span>
      <span style="font-size:0.75rem;color:var(--muted);" id="dns-endpoint-label">Observed PostgreSQL Endpoint: —</span>
    </div>
    <div id="topo-container"></div>
  </div>

  <div class="grid">
    <div class="card">
      <div class="card-title"><span>1. Kubernetes Nodes (kubectl get nodes)</span><span id="node-count" style="color:var(--muted);font-size:0.75rem;"></span></div>
      <table>
        <thead><tr><th>Node</th><th>Role</th><th>SKU</th><th>Zone</th><th>Status</th></tr></thead>
        <tbody id="nodes-body"></tbody>
      </table>
    </div>

    <div class="card">
      <div class="card-title"><span>2. External Desktop HTTPS Probe (1.5s Interval)</span><span id="probe-stats" style="color:var(--muted);font-size:0.75rem;"></span></div>
      <div id="probe-latest" style="font-size:0.8rem;font-family:ui-monospace,monospace;color:#cbd5e1;"></div>
      <div class="bars" id="probe-bars"></div>
      <div id="probe-legend" style="margin-top:9px;font-size:0.75rem;color:var(--muted);line-height:1.5;"></div>
    </div>

    <div class="card">
      <div class="card-title"><span>3. Application Replicas (rail-demo)</span><span id="pod-count" style="color:var(--muted);font-size:0.75rem;"></span></div>
      <table>
        <thead><tr><th>Pod</th><th>Ready</th><th>Status</th><th>Restarts</th><th>Node</th><th>Observed DB IP</th></tr></thead>
        <tbody id="pods-body"></tbody>
      </table>
    </div>

    <div class="card">
      <div class="card-title"><span>4. Live Cluster &amp; Recovery Events</span><span style="color:var(--muted);font-size:0.75rem;">Newest first</span></div>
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
  const z2Role = !z1IsPri ? 'ACTIVE PRIMARY (Read/Write)' : (stbZone === '2' ? 'SYNC HOT-STANDBY' : 'STANDBY');

  return `
  <svg viewBox="0 0 1240 265" style="width:100%;height:auto;display:block;">
    <!-- Pod 1 -->
    <rect x="16" y="30" width="300" height="84" rx="8" fill="#0f172a" stroke="#38bdf8" stroke-width="1.8"/>
    <text x="30" y="53" fill="#7dd3fc" font-size="13" font-weight="700">${p1.name.slice(0, 32)}</text>
    <text x="30" y="73" fill="#cbd5e1" font-size="11.5" font-family="monospace">Ready=${p1.ready} | Restarts=${p1.restarts}</text>
    <text x="30" y="94" fill="#4ade80" font-size="11.5" font-family="monospace">HikariCP &rarr; DB IP: ${ep1}</text>

    <!-- Pod 2 -->
    <rect x="16" y="148" width="300" height="84" rx="8" fill="#0f172a" stroke="#38bdf8" stroke-width="1.8"/>
    <text x="30" y="171" fill="#7dd3fc" font-size="13" font-weight="700">${p2.name.slice(0, 32)}</text>
    <text x="30" y="191" fill="#cbd5e1" font-size="11.5" font-family="monospace">Ready=${p2.ready} | Restarts=${p2.restarts}</text>
    <text x="30" y="212" fill="#4ade80" font-size="11.5" font-family="monospace">HikariCP &rarr; DB IP: ${ep2}</text>

    <!-- Private DNS Hub -->
    <rect x="415" y="76" width="245" height="108" rx="10" fill="#172554" stroke="#60a5fa" stroke-width="1.8"/>
    <text x="537" y="102" text-anchor="middle" fill="#f8fafc" font-size="13" font-weight="700">Azure Private DNS + JVM (TTL=5s)</text>
    <text x="537" y="124" text-anchor="middle" fill="#93c5fd" font-size="11" font-family="monospace">*.postgres.database.azure.com</text>
    <text x="537" y="146" text-anchor="middle" fill="${lineColor}" font-size="12" font-weight="700" font-family="monospace">A &rarr; ${activeEp} (Zone ${priZone})</text>
    <text x="537" y="168" text-anchor="middle" fill="#cbd5e1" font-size="10.5">Liveness decoupled &rarr; 0 pod restarts</text>

    <!--PostgreSQL Zone 1-->
    <rect x="760" y="24" width="250" height="102" rx="9" fill="#0f172a" stroke="${z1Border}" stroke-width="${z1IsPri ? 2.6 : 1.5}"/>
    <text x="776" y="48" fill="#f8fafc" font-size="13" font-weight="700">PostgreSQL — Availability Zone 1</text>
    <text x="776" y="70" fill="${z1IsPri ? '#4ade80' : '#93c5fd'}" font-size="11.5" font-weight="700">${z1Role}</text>
    <text x="776" y="92" fill="#cbd5e1" font-size="11" font-family="monospace">${z1IsPri ? 'Serving JDBC (' + activeEp + ')' : 'Sync WAL Replication'}</text>
    <text x="776" y="111" fill="#94a3b8" font-size="10.5">HA State: ${pg.haState}</text>

    <!--PostgreSQL Zone 2-->
    <rect x="760" y="144" width="250" height="102" rx="9" fill="#0f172a" stroke="${z2Border}" stroke-width="${!z1IsPri ? 2.6 : 1.5}"/>
    <text x="776" y="168" fill="#f8fafc" font-size="13" font-weight="700">PostgreSQL — Availability Zone ${priZone !== '1' ? priZone : (stbZone !== '-' ? stbZone : '2')}</text>
    <text x="776" y="190" fill="${!z1IsPri ? '#4ade80' : '#93c5fd'}" font-size="11.5" font-weight="700">${z2Role}</text>
    <text x="776" y="212" fill="#cbd5e1" font-size="11" font-family="monospace">${!z1IsPri ? 'Serving JDBC (' + activeEp + ')' : 'Sync WAL Replication'}</text>
    <text x="776" y="231" fill="#94a3b8" font-size="10.5">RPO = 0 (Synchronous)</text>

    <!-- Azure Files Multi-Zone Box -->
    <rect x="1032" y="54" width="194" height="156" rx="9" fill="#0f172a" stroke="#14b8a6" stroke-width="1.8"/>
    <text x="1046" y="80" fill="#5eead4" font-size="12.5" font-weight="700">Azure Files NFS v4.1</text>
    <text x="1046" y="100" fill="#cbd5e1" font-size="11">Shared RWX CSI Mount</text>
    <text x="1046" y="120" fill="#94a3b8" font-size="10.5">• Single Private Endpoint IP</text>
    <text x="1046" y="138" fill="#94a3b8" font-size="10.5">• TLS Encryption-in-Transit</text>
    <text x="1046" y="156" fill="#94a3b8" font-size="10.5">• ZRS multi-zone fabric</text>
    <text x="1046" y="174" fill="#5eead4" font-size="10.5" font-weight="700">• No zone switchover needed</text>

    <!-- Animated Connection Lines -->
    <path d="M 316 72 L 415 118" fill="none" stroke="${lineColor}" stroke-width="2.8" class="flow-active"/>
    <path d="M 316 190 L 415 144" fill="none" stroke="${lineColor}" stroke-width="2.8" class="flow-active"/>
    <path d="M 660 130 L 760 ${targetY}" fill="none" stroke="${lineColor}" stroke-width="3.2" class="flow-active"/>
    <!-- Sync Replication Line between Zone 1 & Zone 2 -->
    <line x1="885" y1="126" x2="885" y2="144" stroke="#38bdf8" stroke-width="2" stroke-dasharray="4 3"/>
  </svg>`;
}

async function refresh() {
  try {
    const res = await fetch('/api/telemetry', { cache: 'no-store' });
    const data = await res.json();

    document.getElementById('target-sub').textContent =
      `Target: ${data.targetUrl}  •  Updated: ${data.updatedAt}`;

    const pg = data.postgres || {};
    const pgPill = document.getElementById('pg-pill');
    pgPill.textContent = `PG Primary: Zone ${pg.primaryZone} | Standby: Zone ${pg.standbyZone} (${pg.haState})`;
    pgPill.className = 'pill ' + (pg.haState === 'Healthy' ? 'pill-ok' : 'pill-warn');

    document.getElementById('topo-container').innerHTML = renderTopology(data);

    // Nodes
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

    // Pods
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

    // Probes
    const probes = data.probes || [];
    const okCnt = probes.filter(s => s.ok).length;
    document.getElementById('probe-stats').textContent = `${okCnt}/${probes.length} HTTP 200`;
    const last = probes[probes.length - 1];
    if (last) {
      document.getElementById('probe-latest').textContent =
        `Latest: HTTP ${last.status} (${last.latencyMs} ms) -> pod=${last.pod || '-'} | db=${last.dbStatus} (${last.dbEndpoint || '-'})`;
      const overall = document.getElementById('overall-pill');
      overall.textContent = last.ok ? 'APP & DB HEALTHY (200 OK)' : 'DEGRADED / FAILOVER IN PROGRESS';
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

    // Events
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


class CockpitHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args) -> None:
        return

    def do_GET(self) -> None:
        if self.path.startswith("/api/telemetry"):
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
    parser = argparse.ArgumentParser(description="Live local Operator Telemetry Cockpit")
    parser.add_argument("--url", default=os.environ.get("APP_BASE_URL", "http://localhost:8080"))
    parser.add_argument("--namespace", default=os.environ.get("K8S_NAMESPACE", "rail-demo"))
    parser.add_argument("--resource-group", default=os.environ.get("AZURE_RESOURCE_GROUP", "rg-aks-auto-demo"))
    parser.add_argument("--pg-server", default="")
    parser.add_argument("--port", type=int, default=8090)
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    env_local = repo_root / ".env.local"
    env_vars: dict[str, str] = {}
    if env_local.exists():
        for line in env_local.read_text(encoding="utf-8").splitlines():
            if "=" in line and not line.startswith("#"):
                k, v = line.split("=", 1)
                env_vars[k.strip()] = v.strip().strip('"')

    target_url = args.url if args.url != "http://localhost:8080" else env_vars.get("APP_BASE_URL", args.url)
    pg_fqdn = env_vars.get("POSTGRES_FQDN", "")
    pg_server = args.pg_server or (pg_fqdn.split(".")[0] if pg_fqdn else "")
    rg = env_vars.get("AZURE_RESOURCE_GROUP", args.resource_group)

    STATE["targetUrl"] = target_url

    threading.Thread(target=probe_loop, args=(target_url,), daemon=True).start()
    threading.Thread(target=k8s_loop, args=(args.namespace,), daemon=True).start()
    threading.Thread(target=pg_loop, args=(rg, pg_server), daemon=True).start()

    srv = ThreadingHTTPServer(("127.0.0.1", args.port), CockpitHandler)
    print(f"[cockpit] Live Operator Cockpit listening at http://127.0.0.1:{args.port} (target={target_url}, pg={pg_server})")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
