#!/usr/bin/env bash
set -euo pipefail

# Inspects 3-hop (PC -> Wi-Fi/UDP -> iPad/Mac) live telemetry written by a development build of 8Remote Viewer.
# A released app does not write it.
# Usage:
#   scripts/inspect-pipeline.sh [--device <id>] [--mac] [--tail <N>] [--watch] [--file <path>]

APP_ID="com.eightremote.viewer"
REL_PATH="Library/Caches/8Remote/live-pipeline-telemetry.json"
DEVICE_ID=""
USE_MAC=0
TAIL_N=30
WATCH=0
LOCAL_FILE=""

usage() {
  cat <<'EOF'
Usage: scripts/inspect-pipeline.sh [options]

Options:
  --device <id>   Paired iPad/iOS device identifier (defaults to auto-detected iPad)
  --mac           Read local macOS viewer cache instead of copying from iPad
  --tail <N>      Number of recent 1-second entries to display and summarize (default: 30)
  --watch         Refresh every 3 seconds
  --file <path>   Inspect a saved JSON telemetry file directly
  -h, --help      Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)
      [[ $# -ge 2 ]] || { echo "Missing value for --device" >&2; exit 2; }
      DEVICE_ID="$2"
      shift 2
      ;;
    --mac)
      USE_MAC=1
      shift
      ;;
    --tail)
      [[ $# -ge 2 ]] || { echo "Missing value for --tail" >&2; exit 2; }
      TAIL_N="$2"
      shift 2
      ;;
    --watch)
      WATCH=1
      shift
      ;;
    --file)
      [[ $# -ge 2 ]] || { echo "Missing value for --file" >&2; exit 2; }
      LOCAL_FILE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if ! [[ "$TAIL_N" =~ ^[0-9]+$ ]] || [[ "$TAIL_N" -lt 1 ]]; then
  echo "--tail must be a positive integer" >&2
  exit 2
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/8remote-pipeline.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

discover_ipad() {
  local devices_json="$TMP_DIR/devices.json"
  if ! xcrun devicectl list devices --json-output "$devices_json" >/dev/null 2>&1; then
    echo "Failed to list paired devices via xcrun devicectl." >&2
    return 1
  fi
  python3 - "$devices_json" <<'PY'
import json, sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)

devices = data.get("result", {}).get("devices", [])
candidates = []
for d in devices:
    hw = d.get("hardwareProperties", {}) or {}
    props = d.get("deviceProperties", {}) or {}
    conn = d.get("connectionProperties", {}) or {}
    dev_type = str(hw.get("deviceType", "")).lower()
    product = str(hw.get("productType", "")).lower()
    name = str(props.get("name", "")).lower()
    is_ipad = ("ipad" in dev_type) or product.startswith("ipad") or ("ipad" in name)
    if not is_ipad:
        continue
    identifier = d.get("identifier") or ""
    if not identifier:
        continue
    tunnel = str(conn.get("tunnelState", "")).lower()
    transport = str(conn.get("transportType", "")).lower()
    paired = str(conn.get("pairingState", "")).lower()
    score = 0
    if tunnel == "connected":
        score += 4
    elif tunnel == "available":
        score += 2
    if transport == "wired":
        score += 2
    elif transport == "localnetwork":
        score += 1
    if paired == "paired":
        score += 1
    candidates.append((score, identifier))

if not candidates:
    sys.exit(1)
candidates.sort(key=lambda item: item[0], reverse=True)
print(candidates[0][1])
PY
}

resolve_mac_file() {
  local sandbox_path="$HOME/Library/Containers/com.eightremote.viewer.mac/Data/$REL_PATH"
  local plain_path="$HOME/$REL_PATH"
  if [[ -f "$sandbox_path" ]]; then
    echo "$sandbox_path"
  elif [[ -f "$plain_path" ]]; then
    echo "$plain_path"
  else
    echo "$sandbox_path"
  fi
}

render_report() {
  local json_path="$1"
  python3 - "$json_path" "$TAIL_N" <<'PY'
import json, math, sys
from collections import Counter

path = sys.argv[1]
tail_n = int(sys.argv[2])

with open(path, "r", encoding="utf-8") as f:
    doc = json.load(f)

entries = doc.get("entries", []) or []
shown = entries[-tail_n:]

print(f"8Remote 3-Hop Pipeline Telemetry (v{doc.get('version', '?')})")
print(f"  Platform: {doc.get('platform', '?')} | Active: {doc.get('active', False)} | Elapsed: {doc.get('sessionElapsedS', 0):.1f}s")
print(f"  Updated:  {doc.get('updatedAtISO', '?')} | Samples: {doc.get('entryCount', len(entries))} (showing last {len(shown)})")

if not shown:
    print("\nNo 1-second samples recorded yet.")
    print("Connect 8Remote Viewer to Windows Host v0.1.31+ and play 20-30s, then re-run.")
    sys.exit(0)

def classify(e):
    pc = e.get("pc")
    gap = float(e.get("gapMaxMs", 0) or 0)
    g40 = int(e.get("g40", 0) or 0)
    if gap <= 40 and g40 == 0:
        return []
    if float(e.get("lateMaxMs", gap) or 0) <= 40:
        return []  # the screen stood still; no picture was late
    tags = []
    if pc:
        if float(pc.get("capMaxMs", 0) or 0) >= 25:
            tags.append("PC_CAPTURE_STALL")
        if float(pc.get("encMaxMs", 0) or 0) >= 25:
            tags.append("PC_ENCODE_STALL")
        if float(pc.get("creditWaitMaxMs", 0) or 0) >= 25:
            tags.append("PC_CREDIT_WAIT")
        if int(pc.get("noNew", 0) or 0) >= 15 and float(pc.get("fps", 0) or 0) < 45:
            tags.append("PC_NO_NEW_FRAME")
    udp_loss = int(e.get("expD", 0) or 0) + int(e.get("reoD", 0) or 0) + int(e.get("unrD", 0) or 0)
    if udp_loss > 0 or (bool(e.get("udp")) and int(e.get("kfReqD", 0) or 0) > 0):
        tags.append("WIFI_UDP_LOSS")
    if float(e.get("decMaxMs", 0) or 0) >= 25:
        tags.append("IPAD_DECODE_STALL")
    if pc and int(e.get("dropD", 0) or 0) == 0 and float(e.get("transitMaxMs", 0) or 0) >= 60 and float(pc.get("creditWaitMaxMs", 0) or 0) >= 60:
        tags.append("WIFI_RADIO_FREEZE")
    if float(e.get("transitMaxMs", 0) or 0) >= 25 or float(e.get("pingMs", 0) or 0) >= 40:
        tags.append("WIFI_TRANSIT_SPIKE")
    fps = float(e.get("fps", 0) or 0)
    disp = float(e.get("dispFps", 0) or 0)
    if disp > 0 and fps >= 20 and disp < fps * 0.7:
        tags.append("IPAD_RENDER_STALL")
    if not tags and pc and float(pc.get("hostGapMaxMs", 0) or 0) >= 40:
        tags.append("PC_SOURCE_GAP")
    if not tags:
        tags.append("OTHER_STALL")
    return tags

header = (
    "  t(s) | iFPS dFPS Mbps | dec/m gap/src trn | ping | "
    "PC fps cap/enc wait pGap noN idr/sk dg | dIDR dKF dFEC dDrop(e/r/u/o/d) | M L | Tag"
)
print("\n" + header)
print("-" * len(header))

tag_counts = Counter()
for e in shown:
    pc = e.get("pc")
    tags = classify(e)
    for t in tags:
        tag_counts[t] += 1
    if pc:
        pc_str = (
            f"{float(pc.get('fps', 0)):4.0f} "
            f"{float(pc.get('capMaxMs', 0)):4.1f}/{float(pc.get('encMaxMs', 0)):4.1f} "
            f"{float(pc.get('creditWaitMaxMs', 0)):4.0f} "
            f"{float(pc.get('hostGapMaxMs', 0)):4.0f} "
            f"{int(pc.get('noNew', 0)):3d} "
            f"{int(pc.get('idrSent', 0)):2d}/{int(pc.get('idrSkip', 0)):2d} "
            f"{int(pc.get('udpMaxDg', 0)):2d}"
        )
    else:
        pc_str = "          (no 8RTM telemetry)         "

    drop_str = (
        f"{int(e.get('idrD', 0)):3d} {int(e.get('kfReqD', 0)):3d} {int(e.get('fecD', 0)):3d} "
        f"{int(e.get('dropD', 0)):3d}({int(e.get('expD', 0))}/{int(e.get('reoD', 0))}/{int(e.get('unrD', 0))}/{int(e.get('oooD', 0))}/{int(e.get('decDropD', 0))})"
    )
    mode = "U2" if (pc and pc.get("udpV2")) else ("U" if e.get("udp") else "T")
    lock = "1" if e.get("gameLock") else "0"
    m_ev = int(e.get("mouseEvents", 0) or 0)
    tag_text = ",".join(tags) if tags else "-"
    i_fps = float(e.get("fps", 0))
    d_fps = float(e.get("dispFps", 0))
    dfps_str = "   -" if (d_fps == 0 and i_fps > 0) else f"{d_fps:4.0f}"
    print(
        f"{float(e.get('t', 0)):6.1f} | "
        f"{i_fps:4.0f} {dfps_str} {float(e.get('mbps', 0)):4.1f} | "
        f"{float(e.get('decAvgMs', 0)):3.1f}/{float(e.get('decMaxMs', 0)):3.1f} "
        f"{float(e.get('gapMaxMs', 0)):3.0f}/{float(e.get('srcGapMaxMs', 0)):3.0f} "
        f"{float(e.get('transitMaxMs', 0)):3.0f} | "
        f"{float(e.get('pingMs', 0)):4.0f} | "
        f"{pc_str} | {drop_str:<26} | {m_ev:2d}{mode:>2}{lock} | {tag_text}"
    )

def percentile(vals, pct):
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, math.ceil(len(s) * pct) - 1))
    return s[idx]

def p95(vals):
    return percentile(vals, 0.95)

def p50(vals):
    return percentile(vals, 0.50)

def avg(vals):
    return sum(vals) / len(vals) if vals else 0.0

def summarize_bucket(label, bucket):
    if not bucket:
        print(f"  {label:<14}: 0s")
        return
    gaps = [float(x.get("gapMaxMs", 0) or 0) for x in bucket]
    fps_v = [float(x.get("fps", 0) or 0) for x in bucket]
    pings = [float(x.get("pingMs", 0) or 0) for x in bucket]
    over40 = sum(1 for x in bucket if float(x.get("gapMaxMs", 0) or 0) > 40 or int(x.get("g40", 0) or 0) > 0)
    pcs = [x["pc"] for x in bucket if x.get("pc")]
    pc_tail = ""
    if pcs:
        pc_tail = (
            f" | PC capMax={avg([float(p.get('capMaxMs', 0)) for p in pcs]):.1f}ms"
            f" encMax={avg([float(p.get('encMaxMs', 0)) for p in pcs]):.1f}ms"
            f" sendMax={avg([float(p.get('sendMaxMs', 0)) for p in pcs]):.1f}ms"
            f" waitMax={avg([float(p.get('creditWaitMaxMs', 0)) for p in pcs]):.1f}ms"
        )
    print(
        f"  {label:<14}: {len(bucket):2d}s | avg iFPS={avg(fps_v):4.1f} | "
        f"gap p95={p95(gaps):4.0f}ms max={max(gaps):4.0f}ms | avg ping={avg(pings):4.1f}ms | "
        f">40ms={over40}s{pc_tail}"
    )

print("\nMouse-Idle vs Mouse-Moving:")
idle = [e for e in shown if int(e.get("mouseEvents", 0) or 0) == 0]
moving = [e for e in shown if int(e.get("mouseEvents", 0) or 0) > 0]
summarize_bucket("Mouse Idle", idle)
summarize_bucket("Mouse Moving", moving)

print("\nStall Classification (>40 ms seconds):")
if not tag_counts:
    print("  None (no >40 ms decode gaps in inspected window).")
else:
    for tag, count in tag_counts.most_common():
        print(f"  {tag:<20}: {count}")

ipad_keys = sum(int(e.get("keyEvents", 0) or 0) for e in shown)
pcs = [e["pc"] for e in shown if e.get("pc")]
pc_keys = sum(int(p.get("keysRx", 0) or 0) for p in pcs)
pc_in_err = sum(int(p.get("inErr", 0) or 0) for p in pcs)
allow_vals = [p["allowIn"] for p in pcs if "allowIn" in p and p["allowIn"] is not None]
if not allow_vals:
    allow_str = "unknown"
elif all(allow_vals):
    allow_str = "ON"
elif not any(allow_vals):
    allow_str = "OFF"
else:
    allow_str = "mixed"
print("\nKeyboard Input:")
print(f"  iPad sent={ipad_keys} | PC rx={pc_keys} | allowIn={allow_str} | SendInput err={pc_in_err}")
if allow_vals and not all(allow_vals):
    print("  Action: Allow remote input was OFF on PC — enable it in 8RemoteHost.exe.")
if pc_in_err > 0:
    print("  Action: Windows UIPI blocked SendInput — check if the game runs as Administrator.")

disp_hz_vals = [float(p["dispHz"]) for p in pcs if p.get("dispHz") is not None and float(p["dispHz"]) > 0]
if disp_hz_vals:
    vb_vals = [bool(p.get("vblankLock", False)) for p in pcs if p.get("dispHz") is not None and float(p["dispHz"]) > 0]
    vb_str = "ON" if (vb_vals and all(vb_vals)) else ("OFF" if (vb_vals and not any(vb_vals)) else "mixed")
    print(f"  PC Display: latest={disp_hz_vals[-1]:.1f}Hz avg={avg(disp_hz_vals):.1f}Hz | vblankLock={vb_str}")

has_v2 = any(p.get("udpV2") for p in pcs) or any(
    int(e.get("nackD", 0) or 0) > 0
    or int(e.get("rtxRecD", 0) or 0) > 0
    or int(e.get("rpiReqD", 0) or 0) > 0
    or int(e.get("rpiRecD", 0) or 0) > 0
    for e in shown
)
if has_v2:
    rs_rec = sum(int(e.get("fecD", 0) or 0) for e in shown)
    nack_sent = sum(int(e.get("nackD", 0) or 0) for e in shown)
    rtx_rec = sum(int(e.get("rtxRecD", 0) or 0) for e in shown)
    pc_rtx = sum(int(p.get("rtxSent", 0) or 0) for p in pcs)
    rpi_req = sum(int(e.get("rpiReqD", 0) or 0) for e in shown)
    rpi_rec = sum(int(e.get("rpiRecD", 0) or 0) for e in shown)
    pc_rpi = sum(int(p.get("rpiSent", 0) or 0) for p in pcs)
    enc_flags = [p.get("encDirect") for p in pcs if p.get("encDirect") is not None]
    enc_mode = "NVENC-Direct" if (enc_flags and all(enc_flags)) else ("MFT" if (enc_flags and not any(enc_flags)) else "mixed/unknown")
    nvenc_errs = [str(p.get("nvencErr")) for p in pcs if p.get("nvencErr")]
    if enc_mode == "MFT" and nvenc_errs:
        enc_mode = f"MFT ({nvenc_errs[-1]})"
    send_max_vals = [float(p.get("sendMaxMs", 0) or 0) for p in pcs]
    send_tail = f" | sendMax p50={p50(send_max_vals):.1f}ms p95={p95(send_max_vals):.1f}ms" if send_max_vals else ""
    print(
        f"  Transport v2: enc={enc_mode} | RS-FEC recovered={rs_rec} | "
        f"NACK sent={nack_sent} | RTX recovered={rtx_rec} | PC RTX shards={pc_rtx} | "
        f"RPI req={rpi_req} rec={rpi_rec} host={pc_rpi}{send_tail}"
    )

vsync_phases = [float(e["vsyncMs"]) for e in shown if e.get("vsyncMs") is not None]
vsync_locks = [bool(p["vsyncLock"]) for p in pcs if p.get("vsyncLock") is not None]
vsync_adjs = [int(p["vsyncAdjUs"]) for p in pcs if p.get("vsyncAdjUs") is not None]
if vsync_phases or vsync_locks or vsync_adjs:
    lock_str = "ON" if (vsync_locks and vsync_locks[-1]) else ("OFF" if vsync_locks else "unknown")
    phase_str = f"{avg(vsync_phases):.1f}ms" if vsync_phases else "n/a"
    adj_str = f"{vsync_adjs[-1]:+d}us" if vsync_adjs else "n/a"
    print(f"  VSync PLL: lock={lock_str} | phase={phase_str} | adj={adj_str}")

has_pc = any(e.get("pc") for e in shown)
if not has_pc:
    print("\nNote: No 8RTM host telemetry received from PC yet (update Windows Host to v0.1.31-windows).")
PY
}

run_once() {
  local target_file=""
  if [[ -n "$LOCAL_FILE" ]]; then
    target_file="$LOCAL_FILE"
    if [[ ! -f "$target_file" ]]; then
      echo "Telemetry file not found: $target_file" >&2
      return 1
    fi
  elif [[ "$USE_MAC" -eq 1 ]]; then
    target_file="$(resolve_mac_file)"
    if [[ ! -f "$target_file" ]]; then
      echo "No macOS viewer telemetry file found yet at: $target_file"
      echo "Open 8Remote Viewer on Mac, connect to Windows Host v0.1.31+, and play 20-30s."
      return 0
    fi
  else
    local dev_id="$DEVICE_ID"
    if [[ -z "$dev_id" ]]; then
      if ! dev_id="$(discover_ipad)"; then
        echo "No paired iPad found via xcrun devicectl." >&2
        echo "Connect your iPad or pass --device <id>, --mac, or --file <path>." >&2
        return 1
      fi
    fi
    local dest="$TMP_DIR/live-pipeline-telemetry.json"
    rm -f "$dest"
    if ! xcrun devicectl device copy from \
      --device "$dev_id" \
      --domain-type appDataContainer \
      --domain-identifier "$APP_ID" \
      --source "$REL_PATH" \
      --destination "$dest" >/dev/null 2>&1; then
      echo "Telemetry file not available yet on paired iPad ($APP_ID/$REL_PATH)."
      echo "Open 8Remote Viewer on iPad, connect to Windows Host v0.1.31-windows, play 20-30s, then re-run."
      return 0
    fi
    target_file="$dest"
  fi
  render_report "$target_file"
}

if [[ "$WATCH" -eq 1 ]]; then
  while true; do
    clear
    run_once || true
    sleep 3
  done
else
  run_once
fi
