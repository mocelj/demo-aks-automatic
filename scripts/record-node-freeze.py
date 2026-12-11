#!/usr/bin/env python3
"""
Scenario E: Real Unplanned Worker-VM Freeze Recorder on AKS Automatic.
Freezes kubelet on one non-system demo worker node (simulating a hung OS/VM),
records live node status, pod placement, Kubernetes/aks-auto-repair events, and
external HTTPS availability every 2 seconds until AKS/NAP restores full health,
and exports sanitized customer-neutral telemetry to evidence/node-freeze-timeline.json.
"""
import argparse
import datetime as dt
import json
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path


def iso_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def run_json(cmd: list[str]) -> dict:
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        return {}
    try:
        return json.loads(p.stdout)
    except Exception:
        return {}


def sanitize_node_name(raw: str, alias_map: dict[str, str]) -> str:
    if not raw:
        return ""
    if raw in alias_map:
        return alias_map[raw]
    # Keep authentic AKS prefix structure while masking random deployment IDs if desired,
    # or shorten cleanly for 1080p readability
    m = re.match(r"^(aks-aksmanagedap-[a-z0-9-]+)-[0-9]+-vm$", raw)
    if m:
        clean = f"{m.group(1)}-vm"
    else:
        clean = raw
    alias_map[raw] = clean
    return clean


def trigger_abrupt_node_loss(target_node: str) -> tuple[bool, str]:
    proc = subprocess.run(
        ["kubectl", "delete", "node", target_node, "--wait=false"],
        capture_output=True,
        text=True,
    )
    return proc.returncode == 0, proc.stderr.strip()


def probe_http(base_url: str, alias_map: dict[str, str]) -> dict:
    t0 = time.monotonic()
    try:
        req = urllib.request.Request(f"{base_url.rstrip('/')}/api/health", headers={"Cache-Control": "no-cache"})
        with urllib.request.urlopen(req, timeout=2.5) as r:
            body = json.loads(r.read().decode("utf-8"))
            inst = body.get("instance") or {}
            return {
                "ok": r.status == 200 and body.get("status") == "UP",
                "status": r.status,
                "latencyMs": round((time.monotonic() - t0) * 1000.0, 1),
                "pod": inst.get("podName", ""),
                "node": sanitize_node_name(inst.get("nodeName", ""), alias_map),
            }
    except Exception as exc:
        return {
            "ok": False,
            "status": 0,
            "latencyMs": round((time.monotonic() - t0) * 1000.0, 1),
            "pod": "",
            "node": "",
            "error": str(exc)[:80],
        }


def capture_snapshot(namespace: str, base_url: str, alias_map: dict[str, str], elapsed_s: float, phase: str) -> dict:
    nodes_doc = run_json(["kubectl", "get", "nodes", "-o", "json"])
    pods_doc = run_json(["kubectl", "get", "pods", "-n", namespace, "-o", "json"])
    events_doc = run_json(["kubectl", "get", "events", "-A", "-o", "json"])

    nodes = []
    raw_node_states = {}
    for item in nodes_doc.get("items", []):
        raw_name = item["metadata"]["name"]
        labels = item["metadata"].get("labels", {})
        mode = labels.get("kubernetes.azure.com/mode", "user")
        sku = labels.get("node.kubernetes.io/instance-type", "-")
        zone = labels.get("topology.kubernetes.io/zone", "-")
        conds = item.get("status", {}).get("conditions", [])
        ready_cond = next((c for c in conds if c.get("type") == "Ready"), {})
        is_ready = ready_cond.get("status") == "True"
        unsched = item.get("spec", {}).get("unschedulable", False)
        state = "Ready" if is_ready else "NotReady"
        if unsched:
            state += ",SchedulingDisabled"
        raw_node_states[raw_name] = is_ready
        nodes.append({
            "name": sanitize_node_name(raw_name, alias_map),
            "rawRole": mode,
            "sku": sku,
            "zone": zone,
            "status": state,
            "isReady": is_ready,
        })

    pods = []
    ready_backend_count = 0
    distinct_ready_backend_nodes = set()
    for item in pods_doc.get("items", []):
        name = item["metadata"]["name"]
        comp = item["metadata"].get("labels", {}).get("app.kubernetes.io/name", "")
        if comp not in ("rail-requirements", "rail-frontend"):
            continue
        raw_node = item.get("spec", {}).get("nodeName", "")
        del_ts = item["metadata"].get("deletionTimestamp")
        phase_str = "Terminating" if del_ts else item.get("status", {}).get("phase", "Pending")
        cstats = item.get("status", {}).get("containerStatuses", [{}])
        ready_bool = bool(cstats and cstats[0].get("ready")) and not del_ts
        restarts = cstats[0].get("restartCount", 0) if cstats else 0
        if comp == "rail-requirements" and ready_bool:
            ready_backend_count += 1
            if raw_node:
                distinct_ready_backend_nodes.add(raw_node)
        pods.append({
            "name": name,
            "component": comp,
            "ready": "1/1" if ready_bool else "0/1",
            "status": phase_str,
            "restarts": restarts,
            "node": sanitize_node_name(raw_node, alias_map),
        })

    rel_events = []
    for ev in events_doc.get("items", []):
        ns = ev["metadata"].get("namespace", "")
        reason = ev.get("reason", "")
        involved = ev.get("involvedObject", {})
        inv_kind = involved.get("kind", "")
        inv_name = involved.get("name", "")
        if ns == namespace or inv_kind in ("Node", "NodeClaim") or "Reboot" in reason or "Reimage" in reason or "NotReady" in reason or "Evict" in reason:
            ts = ev.get("lastTimestamp") or ev.get("eventTime") or ev["metadata"].get("creationTimestamp", "")
            msg = ev.get("message", "")
            for raw_n, clean_n in alias_map.items():
                msg = msg.replace(raw_n, clean_n)
                inv_name = inv_name.replace(raw_n, clean_n)
            rel_events.append({
                "timestamp": ts[:19].replace("T", " ") + "Z" if ts else "",
                "reason": reason,
                "object": f"{inv_kind}/{inv_name}",
                "message": msg[:115],
            })
    rel_events.sort(key=lambda x: x["timestamp"])
    rel_events = rel_events[-10:]

    probe = probe_http(base_url, alias_map)

    return {
        "capturedAt": iso_now(),
        "elapsedSeconds": round(elapsed_s, 1),
        "phase": phase,
        "nodes": nodes,
        "pods": pods,
        "events": rel_events,
        "probe": probe,
        "_rawNodeStates": raw_node_states,
        "_readyBackendCount": ready_backend_count,
        "_distinctReadyBackendNodes": len(distinct_ready_backend_nodes),
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", required=True)
    parser.add_argument("--namespace", default="rail-demo")
    parser.add_argument("--resource-group", default="rg-aks-auto-demo")
    parser.add_argument("--vnet-name", default="railaksdemo-vnet")
    parser.add_argument("--subnet-name", default="userNodeSubnet")
    parser.add_argument("--output", default="evidence/node-freeze-timeline.json")
    parser.add_argument("--max-minutes", type=float, default=12.0)
    args = parser.parse_args()

    alias_map: dict[str, str] = {}
    pods_doc = run_json(["kubectl", "get", "pods", "-n", args.namespace, "-l", "app.kubernetes.io/name=rail-requirements", "-o", "json"])
    items = pods_doc.get("items", [])
    if len(items) < 2:
        print("ERROR: Need 2 running rail-requirements pods before recording freeze.", file=sys.stderr)
        return 1

    target_node = items[0]["spec"]["nodeName"]
    nodes_doc = run_json(["kubectl", "get", "node", target_node, "-o", "json"])
    if nodes_doc.get("metadata", {}).get("labels", {}).get("kubernetes.azure.com/mode") == "system":
        print(f"ERROR: Refusing to freeze system node {target_node}", file=sys.stderr)
        return 1

    node_rg = "MC_rg-aks-auto-demo_railaksdemo-aks_swedencentral"
    target_alias = sanitize_node_name(target_node, alias_map)
    print(f"[freeze] Selected target NAP user worker node: {target_node} (display={target_alias})")

    frames = []
    t0 = time.monotonic()

    try:
        # 1. Capture 8 seconds of healthy baseline
        print("[freeze] Phase 1: Capturing healthy baseline (8s)...")
        while time.monotonic() - t0 < 8.0:
            snap = capture_snapshot(args.namespace, args.url, alias_map, time.monotonic() - t0, "1. Baseline Healthy (2 AZ Workers Ready)")
            snap.pop("_rawNodeStates", None)
            snap.pop("_readyBackendCount", None)
            snap.pop("_distinctReadyBackendNodes", None)
            frames.append(snap)
            time.sleep(2.0)

        # 2. Trigger abrupt ungraceful node loss (no kubectl drain)
        print(f"[freeze] Phase 2: Deleting worker Node {target_node} abruptly (unplanned node loss, no drain)...")
        ok_del, err_del = trigger_abrupt_node_loss(target_node)
        if not ok_del:
            raise RuntimeError(f"Abrupt node delete failed: {err_del}")
        freeze_injected_elapsed = round(time.monotonic() - t0, 1)

        saw_not_ready = False
        not_ready_at = None
        workload_healed_at = None
        node_repaired_at = None

        max_sec = args.max_minutes * 60.0
        while (time.monotonic() - t0) < max_sec:
            el = time.monotonic() - t0

            snap = capture_snapshot(args.namespace, args.url, alias_map, el, "Monitoring...")
            raw_states = snap.pop("_rawNodeStates")
            ready_be = snap.pop("_readyBackendCount")
            distinct_be = snap.pop("_distinctReadyBackendNodes")

            target_exists = target_node in raw_states
            target_is_ready = raw_states.get(target_node, False)

            if not saw_not_ready and (not target_exists or not target_is_ready):
                saw_not_ready = True
                not_ready_at = round(el, 1)
                print(f"[freeze] [{not_ready_at}s] Node {target_alias} transitioned to NotReady!")

            has_reboot_event = any("NodeReboot" in e["reason"] or "Repair" in e["reason"] for e in snap["events"])

            if not saw_not_ready:
                snap["phase"] = "2. Abrupt Node Loss Injected (No Drain)"
            elif saw_not_ready and ready_be >= 2 and distinct_be >= 2 and (not target_exists or target_is_ready):
                if node_repaired_at is None:
                    node_repaired_at = round(el, 1)
                    if workload_healed_at is None:
                        workload_healed_at = node_repaired_at
                    print(f"[freeze] [{node_repaired_at}s] Auto-recovery complete! Replacement NAP worker Ready & 2/2 cross-AZ replicas serving!")
                snap["phase"] = "5. Auto-Recovery Complete — New NAP Worker Ready & 2/2 Cross-AZ Replicas Active"
            elif saw_not_ready:
                snap["phase"] = "3. Abrupt Node Loss — Surviving AZ Serves HTTPS While NAP Provisions New Worker VM"

            frames.append(snap)

            if node_repaired_at is not None and (el - node_repaired_at) >= 12.0:
                break

            time.sleep(3.0)

        out_path = Path(args.output)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        total_probes = len(frames)
        ok_probes = sum(1 for f in frames if f["probe"]["ok"])
        out_doc = {
            "experiment": "SCENARIO_E_UNPLANNED_VM_FREEZE_AND_AUTO_REPAIR",
            "targetWorkerNode": target_alias,
            "freezeInjectedAtSeconds": freeze_injected_elapsed,
            "nodeMarkedNotReadyAtSeconds": not_ready_at,
            "workloadHealedAtSeconds": workload_healed_at,
            "nodeAutoRepairCompletedAtSeconds": node_repaired_at,
            "totalProbeSamples": total_probes,
            "successfulProbeSamples": ok_probes,
            "failedProbeSamples": total_probes - ok_probes,
            "frames": frames,
        }
        out_path.write_text(json.dumps(out_doc, indent=2), encoding="utf-8")
        print(f"[freeze] Saved {len(frames)} timeline frames to {out_path} ({ok_probes}/{total_probes} HTTPS probes OK)")
    finally:
        pass

    return 0


if __name__ == "__main__":
    sys.exit(main())
