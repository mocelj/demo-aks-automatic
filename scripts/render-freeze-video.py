#!/usr/bin/env python3
"""
Renders a crisp 1920x1080 30fps H.264 MP4 presentation video from real captured
unplanned node-freeze telemetry (`evidence/node-freeze-timeline.json`).
"""
import argparse
import json
import subprocess
import sys
import tempfile
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont


W, H = 1920, 1080
FPS = 30


def load_font(size: int, mono: bool = False, bold: bool = False) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    candidates = []
    if mono:
        candidates = [
            "/System/Library/Fonts/Menlo.ttc",
            "/System/Library/Fonts/SFNSMono.ttf",
            "/Library/Fonts/Courier New.ttf",
        ]
    elif bold:
        candidates = [
            "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
            "/System/Library/Fonts/HelveticaNeue.ttc",
            "/System/Library/Fonts/Helvetica.ttc",
        ]
    else:
        candidates = [
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/HelveticaNeue.ttc",
            "/System/Library/Fonts/Helvetica.ttc",
        ]
    for c in candidates:
        if Path(c).exists():
            try:
                return ImageFont.truetype(c, size=size)
            except Exception:
                pass
    return ImageFont.load_default()


def fmt_mmss(sec: float) -> str:
    s = int(round(sec))
    return f"T+{s // 60:02d}:{s % 60:02d}"


def draw_frame(frame: dict, probe_history: list[dict], speed_badge: str, fonts: dict, summary_meta: dict) -> Image.Image:
    img = Image.new("RGB", (W, H), (11, 18, 32))
    d = ImageDraw.Draw(img)

    # Top Header Bar
    d.rounded_rectangle((24, 20, W - 24, 118), radius=14, fill=(19, 32, 58), outline=(37, 99, 235), width=2)
    d.text((48, 36), "AKS Automatic — Unplanned Worker Node Loss & Auto-Recovery (Live Recording)", font=fonts["h1"], fill=(248, 250, 252))
    phase = frame["phase"]
    phase_color = (56, 189, 248)
    if "NotReady" in phase or "Freeze" in phase:
        phase_color = (251, 191, 36)
    if "Completed" in phase or "Replaced" in phase or "Baseline" in phase:
        phase_color = (74, 222, 128)
    d.text((48, 76), f"Current Stage:  {phase}", font=fonts["sub_bold"], fill=phase_color)

    # Timer + Speed Badge on Right of Header
    timer_text = fmt_mmss(frame["elapsedSeconds"])
    d.rounded_rectangle((W - 390, 34, W - 210, 104), radius=10, fill=(15, 23, 42), outline=(71, 85, 105), width=2)
    d.text((W - 368, 48), timer_text, font=fonts["timer"], fill=(248, 250, 252))

    badge_fill = (124, 58, 237) if speed_badge != "1x LIVE" else (2, 132, 199)
    d.rounded_rectangle((W - 196, 44, W - 44, 94), radius=8, fill=badge_fill)
    d.text((W - 178, 57), speed_badge, font=fonts["badge"], fill=(255, 255, 255))

    # 4 Quadrant Cards
    # Q1: Top-Left — Cluster Worker & System Nodes
    d.rounded_rectangle((24, 136, 980, 560), radius=12, fill=(22, 32, 50), outline=(51, 65, 85), width=2)
    d.text((44, 152), "1. Kubernetes Nodes  (kubectl get nodes -L instance-type,zone)", font=fonts["card_title"], fill=(125, 211, 252))
    d.text((44, 190), f"{'NODE NAME':<38} {'ROLE':<8} {'SKU':<19} {'ZONE':<17} {'STATUS'}", font=fonts["mono_sm"], fill=(148, 163, 184))
    d.line((44, 214, 960, 214), fill=(51, 65, 85), width=1)

    y = 224
    for n in frame["nodes"][:8]:
        is_ready = n["isReady"]
        st_color = (74, 222, 128) if is_ready else (248, 113, 113)
        if not is_ready:
            d.rounded_rectangle((38, y - 3, 964, y + 26), radius=5, fill=(69, 18, 28))
        row = f"{n['name'][:37]:<38} {n['rawRole']:<8} {n['sku'][:18]:<19} {n['zone'][-16:]:<17} {n['status']}"
        d.text((44, y), row, font=fonts["mono_sm"], fill=st_color if not is_ready else (226, 232, 240))
        y += 36

    # Q2: Bottom-Left — Application Pods in rail-demo
    d.rounded_rectangle((24, 578, 980, 976), radius=12, fill=(22, 32, 50), outline=(51, 65, 85), width=2)
    d.text((44, 594), "2. Application Replicas  (kubectl get pods -n rail-demo -o wide)", font=fonts["card_title"], fill=(125, 211, 252))
    d.text((44, 632), f"{'POD NAME':<36} {'READY':<7} {'STATUS':<16} {'RESTARTS':<9} {'WORKER NODE'}", font=fonts["mono_sm"], fill=(148, 163, 184))
    d.line((44, 656, 960, 656), fill=(51, 65, 85), width=1)

    y = 668
    for p in frame["pods"][:7]:
        p_ok = p["ready"] == "1/1" and p["status"] == "Running"
        p_col = (226, 232, 240) if p_ok else (251, 191, 36)
        row = f"{p['name'][:35]:<36} {p['ready']:<7} {p['status'][:15]:<16} {str(p['restarts']):<9} {p['node'][:26]}"
        d.text((44, y), row, font=fonts["mono_sm"], fill=p_col)
        y += 38

    # Q3: Top-Right — External HTTPS Availability Probe
    d.rounded_rectangle((1000, 136, W - 24, 560), radius=12, fill=(22, 32, 50), outline=(51, 65, 85), width=2)
    d.text((1020, 152), "3. External Desktop HTTPS Probe  (User-Visible Availability)", font=fonts["card_title"], fill=(74, 222, 128))

    ok_cnt = sum(1 for s in probe_history if s["ok"])
    tot_cnt = len(probe_history)
    fail_cnt = tot_cnt - ok_cnt
    cur_p = frame["probe"]
    d.text(
        (1020, 190),
        f"Cumulative Checks: {ok_cnt}/{tot_cnt} HTTP 200 OK  ({fail_cnt} failed)   |   Latest Latency: {cur_p['latencyMs']} ms",
        font=fonts["body_bold"],
        fill=(248, 250, 252),
    )
    d.text(
        (1020, 222),
        f"Responding Replica: {cur_p['pod'] or 'retrying...'}   on   {cur_p['node'] or '-'}",
        font=fonts["mono_sm"],
        fill=(56, 189, 248) if cur_p["ok"] else (248, 113, 113),
    )

    # Sparkline / Bar Strip
    chart_left, chart_top, chart_right, chart_bottom = 1020, 270, W - 48, 470
    d.rounded_rectangle((chart_left, chart_top, chart_right, chart_bottom), radius=8, fill=(15, 23, 42), outline=(51, 65, 85), width=1)
    recent = probe_history[-72:]
    known_pods = sorted({s["pod"] for s in probe_history if s["pod"]})
    pod_palette = [(34, 197, 94), (56, 189, 248), (168, 85, 247), (20, 184, 166)]
    if recent:
        slot_w = (chart_right - chart_left - 24) / 72.0
        for idx, s in enumerate(recent):
            bx0 = chart_left + 12 + idx * slot_w
            bx1 = bx0 + max(4.0, slot_w - 3.0)
            if s["ok"]:
                p_idx = known_pods.index(s["pod"]) if s["pod"] in known_pods else 0
                col = pod_palette[p_idx % len(pod_palette)]
                bh = min(170, max(36, int(s["latencyMs"] * 1.4)))
            else:
                col = (239, 68, 68)
                bh = 175
            d.rectangle((bx0, chart_bottom - 12 - bh, bx1, chart_bottom - 12), fill=col)

    # Legend for pod colors
    lx = 1020
    for idx, kp in enumerate(known_pods[:3]):
        col = pod_palette[idx % len(pod_palette)]
        d.ellipse((lx, 492, lx + 16, 508), fill=col)
        d.text((lx + 24, 490), kp, font=fonts["mono_xs"], fill=(203, 213, 225))
        lx += 290

    d.text(
        (1020, 524),
        "Surviving replica in healthy AZ serves HTTPS requests continuously while frozen worker is repaired.",
        font=fonts["small"],
        fill=(148, 163, 184),
    )

    # Q4: Bottom-Right — Live Kubernetes & Auto-Repair Events
    d.rounded_rectangle((1000, 578, W - 24, 976), radius=12, fill=(22, 32, 50), outline=(51, 65, 85), width=2)
    d.text((1020, 594), "4. Kubernetes & AKS Auto-Repair Events", font=fonts["card_title"], fill=(251, 191, 36))

    ey = 636
    for ev in frame["events"][-8:]:
        rsn = ev["reason"]
        ecol = (226, 232, 240)
        if "NotReady" in rsn or "Unhealthy" in rsn or "Failed" in rsn:
            ecol = (248, 113, 113)
        elif "Reboot" in rsn or "Evict" in rsn or "Delete" in rsn:
            ecol = (251, 191, 36)
        elif "Ready" in rsn or "Started" in rsn or "Scheduled" in rsn:
            ecol = (74, 222, 128)
        line = f"{ev['timestamp'][-9:]}  {rsn:<18} {ev['message'][:56]}"
        d.text((1020, ey), line, font=fonts["mono_xs"], fill=ecol)
        ey += 38

    # Bottom Callout Bar
    d.rounded_rectangle((24, 992, W - 24, 1060), radius=10, fill=(15, 23, 42), outline=(56, 189, 248), width=1)
    target_n = summary_meta.get("targetWorkerNode", "worker-node")
    d.text(
        (44, 1014),
        f"Target Frozen Node: {target_n}   •   Architecture takeaway: Pod anti-affinity + multi-AZ replicas protect users immediately; AKS/NAP heals the underlying VM asynchronously.",
        font=fonts["body"],
        fill=(226, 232, 240),
    )

    return img


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", default="evidence/node-freeze-timeline.json")
    parser.add_argument("--output", default="docs/assets/node-auto-repair-demo.mp4")
    args = parser.parse_args()

    data = json.loads(Path(args.input).read_text(encoding="utf-8"))
    frames = data["frames"]
    if not frames:
        print("ERROR: No frames in timeline JSON", file=sys.stderr)
        return 1

    fonts = {
        "h1": load_font(27, bold=True),
        "sub_bold": load_font(20, bold=True),
        "timer": load_font(32, mono=True),
        "badge": load_font(20, bold=True),
        "card_title": load_font(21, bold=True),
        "body_bold": load_font(18, bold=True),
        "body": load_font(18),
        "small": load_font(15),
        "mono_sm": load_font(15, mono=True),
        "mono_xs": load_font(13, mono=True),
    }

    out_mp4 = Path(args.output)
    out_mp4.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as td:
        td_path = Path(td)
        png_idx = 0

        # Intro Hold (2.0s = 60 video frames on frame 0)
        probe_hist = []
        prev_phase = ""
        for i, fr in enumerate(frames):
            probe_hist.append(fr["probe"])
            cur_phase = fr["phase"]
            is_transition = (cur_phase != prev_phase) or (i < 4) or (i >= len(frames) - 5)

            if is_transition:
                hold_video_frames = 65  # ~2.2s hold on phase transitions for presenter narration
                speed_label = "1x LIVE"
            else:
                hold_video_frames = 30  # ~1.0s per 5s sample (~5x smooth playback)
                speed_label = "5x PACE"

            prev_phase = cur_phase
            rendered = draw_frame(fr, probe_hist, speed_label, fonts, data)
            for _ in range(hold_video_frames):
                rendered.save(td_path / f"frame_{png_idx:05d}.png")
                png_idx += 1

        # Hold final recovered state for 4.5s (135 frames) so viewers can read final numbers
        final_img = draw_frame(frames[-1], probe_hist, "COMPLETE", fonts, data)
        for _ in range(135):
            final_img.save(td_path / f"frame_{png_idx:05d}.png")
            png_idx += 1

        print(f"[video] Rendered {png_idx} PNG frames ({round(png_idx / FPS, 1)}s @ {FPS}fps); encoding H.264 MP4...")
        subprocess.run([
            "ffmpeg", "-y",
            "-framerate", str(FPS),
            "-i", str(td_path / "frame_%05d.png"),
            "-c:v", "libx264",
            "-preset", "medium",
            "-crf", "21",
            "-pix_fmt", "yuv420p",
            "-movflags", "+faststart",
            str(out_mp4),
        ], check=True, capture_output=True)

    size_mb = round(out_mp4.stat().st_size / (1024 * 1024), 2)
    print(f"[video] SUCCESS: Wrote {out_mp4} ({size_mb} MB, {round(png_idx / FPS, 1)}s duration)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
