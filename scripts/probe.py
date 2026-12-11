#!/usr/bin/env python3
"""
Independent external HTTP availability probe for the Rail Requirements Manager demo.
Runs from the operator's local desktop (outside the cluster) to measure true end-to-end
HTTP availability, latency, responding pod/node/instance transitions, and outage windows.
"""
import argparse
import csv
import datetime as dt
import json
import os
import signal
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path


def iso_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"


def main() -> int:
    parser = argparse.ArgumentParser(description="External HTTP availability probe")
    parser.add_argument("--url", default=os.environ.get("APP_BASE_URL", "http://localhost:8080"), help="Base URL of application")
    parser.add_argument("--interval", type=float, default=1.0, help="Probe interval in seconds (default: 1.0)")
    parser.add_argument("--timeout", type=float, default=2.5, help="Per-request timeout in seconds (default: 2.5)")
    parser.add_argument("--duration", type=float, default=0.0, help="Stop after N seconds (0 = run until SIGINT/SIGTERM)")
    parser.add_argument("--label", default="external-desktop-probe", help="Probe location label")
    parser.add_argument("--output-dir", default="evidence", help="Directory for JSON/CSV exports")
    parser.add_argument("--prefix", default="availability-probe", help="Output filename prefix")
    parser.add_argument("--quiet", action="store_true", help="Suppress per-sample stdout lines")
    args = parser.parse_args()

    base_url = args.url.rstrip("/")
    health_url = f"{base_url}/api/health"
    out_dir = Path(args.output_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    run_stamp = dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    json_path = out_dir / f"{args.prefix}-{run_stamp}.json"
    csv_path = out_dir / f"{args.prefix}-{run_stamp}.csv"

    stop_requested = False

    def handle_sig(_signum, _frame):
        nonlocal stop_requested
        stop_requested = True

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    samples = []
    transitions = []
    outage_windows = []
    current_outage_start = None
    current_outage_failures = 0
    pod_last_instance = {}
    last_responding_pod = None

    started_at = iso_now()
    t_start = time.monotonic()

    if not args.quiet:
        print(f"[probe] Starting {args.label} -> {health_url} (interval={args.interval}s, timeout={args.timeout}s)")

    while not stop_requested:
        if args.duration > 0 and (time.monotonic() - t_start) >= args.duration:
            break

        sample_ts = iso_now()
        req_t0 = time.monotonic()
        ok = False
        status_code = 0
        pod_name = ""
        node_name = ""
        instance_id = ""
        db_status = ""
        fs_status = ""
        error_msg = ""

        try:
            req = urllib.request.Request(health_url, headers={"Accept": "application/json", "Cache-Control": "no-cache"})
            with urllib.request.urlopen(req, timeout=args.timeout) as resp:
                status_code = resp.getcode()
                raw = resp.read().decode("utf-8", errors="replace")
                payload = json.loads(raw)
                inst = payload.get("instance") or {}
                pod_name = inst.get("podName") or resp.headers.get("X-Responding-Pod", "")
                node_name = inst.get("nodeName") or resp.headers.get("X-Responding-Node", "")
                instance_id = inst.get("instanceId") or resp.headers.get("X-Instance-Id", "")
                db_status = (payload.get("database") or {}).get("status", "")
                fs_status = (payload.get("fileStorage") or {}).get("status", "")
                ok = (200 <= status_code < 300) and payload.get("status") == "UP"
                if not ok and not error_msg:
                    error_msg = f"health_status={payload.get('status')}"
        except urllib.error.HTTPError as he:
            status_code = he.code
            error_msg = f"HTTP {he.code}"
        except Exception as exc:
            error_msg = str(exc)

        latency_ms = round((time.monotonic() - req_t0) * 1000.0, 1)

        if ok:
            if current_outage_start is not None:
                outage_windows.append({
                    "startedAt": current_outage_start["ts"],
                    "recoveredAt": sample_ts,
                    "durationSeconds": round(time.monotonic() - current_outage_start["mono"], 2),
                    "failedSamples": current_outage_failures,
                    "note": "Sampled outage window; sub-interval gaps may exist",
                })
                current_outage_start = None
                current_outage_failures = 0

            prev_inst = pod_last_instance.get(pod_name)
            if prev_inst and instance_id and prev_inst != instance_id:
                transitions.append({
                    "timestamp": sample_ts,
                    "type": "SAME_POD_JVM_RESTART_OBSERVED",
                    "podName": pod_name,
                    "nodeName": node_name,
                    "previousInstanceId": prev_inst,
                    "newInstanceId": instance_id,
                })
            if pod_name and instance_id:
                pod_last_instance[pod_name] = instance_id

            if last_responding_pod and pod_name and last_responding_pod != pod_name:
                transitions.append({
                    "timestamp": sample_ts,
                    "type": "RESPONDING_POD_SWITCHED",
                    "fromPod": last_responding_pod,
                    "toPod": pod_name,
                    "toNode": node_name,
                })
            if pod_name:
                last_responding_pod = pod_name
        else:
            if current_outage_start is None:
                current_outage_start = {"ts": sample_ts, "mono": time.monotonic()}
                current_outage_failures = 1
            else:
                current_outage_failures += 1

        record = {
            "timestamp": sample_ts,
            "probeType": args.label,
            "ok": ok,
            "statusCode": status_code,
            "latencyMs": latency_ms,
            "podName": pod_name,
            "nodeName": node_name,
            "instanceId": instance_id,
            "dbStatus": db_status,
            "fileStorageStatus": fs_status,
            "error": error_msg,
        }
        samples.append(record)

        if not args.quiet:
            state_str = "OK  " if ok else "FAIL"
            print(
                f"[{sample_ts}] {state_str} code={status_code} latency={latency_ms:6.1f}ms "
                f"pod={pod_name or '-'} node={node_name or '-'} jvm={instance_id or '-'} {error_msg}"
            )
            sys.stdout.flush()

        elapsed = time.monotonic() - req_t0
        sleep_for = max(0.0, args.interval - elapsed)
        if sleep_for > 0 and not stop_requested:
            time.sleep(sleep_for)

    if current_outage_start is not None:
        outage_windows.append({
            "startedAt": current_outage_start["ts"],
            "recoveredAt": None,
            "durationSeconds": round(time.monotonic() - current_outage_start["mono"], 2),
            "failedSamples": current_outage_failures,
            "note": "Probe stopped before recovery observed",
        })

    ended_at = iso_now()
    total = len(samples)
    ok_count = sum(1 for s in samples if s["ok"])
    fail_count = total - ok_count
    distinct_pods = sorted({s["podName"] for s in samples if s["podName"]})
    distinct_nodes = sorted({s["nodeName"] for s in samples if s["nodeName"]})

    summary = {
        "probeType": args.label,
        "targetUrl": health_url,
        "intervalSeconds": args.interval,
        "startedAt": started_at,
        "endedAt": ended_at,
        "totalSamples": total,
        "successfulSamples": ok_count,
        "failedSamples": fail_count,
        "observedSuccessRatioPct": round((ok_count / total) * 100.0, 2) if total else 0.0,
        "distinctRespondingPods": distinct_pods,
        "distinctRespondingNodes": distinct_nodes,
        "outageWindows": outage_windows,
        "instanceTransitions": transitions,
        "caveat": "Sampled HTTP probe at fixed interval; 0 failed samples does not guarantee zero sub-interval downtime.",
        "samples": samples,
    }

    with open(json_path, "w", encoding="utf-8") as jf:
        json.dump(summary, jf, indent=2)

    fieldnames = [
        "timestamp", "probeType", "ok", "statusCode", "latencyMs",
        "podName", "nodeName", "instanceId", "dbStatus", "fileStorageStatus", "error"
    ]
    with open(csv_path, "w", newline="", encoding="utf-8") as cf:
        writer = csv.DictWriter(cf, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(samples)

    print(f"[probe] Summary: {ok_count}/{total} OK ({fail_count} failed), pods={distinct_pods}, outages={len(outage_windows)}")
    print(f"[probe] Exported JSON: {json_path}")
    print(f"[probe] Exported CSV : {csv_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
