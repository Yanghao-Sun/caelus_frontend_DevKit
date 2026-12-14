#!/usr/bin/env bash
# Caelus Android Decoupled Performance & Visual Fidelity Benchmark Harness
#
# Implements Frank's orthogonal two-matrix evaluation model:
#   - Matrix A: Pure Performance (0-100) — Active Frame Pacing, Idle Power/FPS,
#               Memory (PSS), Input Responsiveness, and Cold Start (TTID).
#               Visual settings NEVER affect Matrix A scoring.
#   - Matrix B: Visual Fidelity & Correctness — Separate pixel-diff (MAE/255)
#               against reference captures across Light & Dark themes, plus
#               L01_PREP visual verification captures.
#
# Usage:
#   bash tools/android-preview/scripts/bench-android.sh [options]
#
# Options:
#   --pkg <package>          Android package (default: cn.caelusagent.preview.dev)
#   --tier <auto|full|lite>  Select tier in FLOW drawer before benchmarking (default: full)
#   --label <name>           Run label for output directory & JSON receipt (default: run)
#   --out-dir <dir>          Output directory for receipts/screenshots (default: /tmp/caelus-bench)
#   --pixel-ref-dir <dir>    Optional dir containing before-{chat,home}-{light,dark}.png for Matrix B pixel diff
#   --l01-capture            Also jump to F01 -> E (L01_PREP) to measure peak onboarding PSS + capture screenshot
#   --cold-start             Measure 5x am start -W Cold Start TTID (recommended on Release APK)
#   --art-mode <mode>        Normalize ART compiler filter before --cold-start (verify|speed-profile|none; default: verify)
#   --skip-relaunch          Do not force-stop/relaunch before benchmarking (Dev shell stays warm)
#   --hw-idle-gate           Assert static Caelus Hardware page renders <= 2 frames over 4s idle (0 Hz Gate)
#   --stress-huge40          Run automated 40-device Home scroll stress check via FLOW -> Huge (40)
#   --no-flow                Production APK mode: skip Preview FLOW drawer actions (tier/Huge40/L01)

set -euo pipefail

PKG="cn.caelusagent.preview.dev"
ACTIVITY=""
TIER="full"
LABEL="run"
OUT_DIR="/tmp/caelus-bench"
PIXEL_REF_DIR=""
L01_CAPTURE=0
MEASURE_COLD_START=0
ART_MODE="verify"
SKIP_RELAUNCH=0
HW_IDLE_GATE=0
STRESS_HUGE40=0
NO_FLOW=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pkg) PKG="$2"; shift 2 ;;
    --tier) TIER="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --pixel-ref-dir) PIXEL_REF_DIR="$2"; shift 2 ;;
    --l01-capture) L01_CAPTURE=1; shift ;;
    --cold-start) MEASURE_COLD_START=1; shift ;;
    --art-mode) ART_MODE="$2"; shift 2 ;;
    --skip-relaunch) SKIP_RELAUNCH=1; shift ;;
    --hw-idle-gate) HW_IDLE_GATE=1; shift ;;
    --stress-huge40) STRESS_HUGE40=1; shift ;;
    --no-flow) NO_FLOW=1; shift ;;
    -h|--help)
      sed -n '2,28p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

if [[ "$NO_FLOW" -eq 1 ]]; then
  TIER="prod-auto"
fi

# Cross-platform timeout shim (macOS lacks GNU timeout unless coreutils is installed)
if ! command -v timeout >/dev/null 2>&1; then
  if command -v gtimeout >/dev/null 2>&1; then
    timeout() { gtimeout "$@"; }
  else
    timeout() {
      local secs="$1"; shift
      python3 - "$secs" "$@" <<'PY'
import subprocess, sys
secs = float(sys.argv[1])
try:
    res = subprocess.run(sys.argv[2:], timeout=secs)
    sys.exit(res.returncode)
except subprocess.TimeoutExpired:
    sys.exit(124)
PY
    }
  fi
fi

# Resolve adb across Linux/macOS standard SDK paths + Frank's local toolchain
resolve_adb_bin() {
  local cand
  for cand in \
    "${ADB:-}" \
    "$(command -v adb 2>/dev/null || true)" \
    "${ANDROID_HOME:-}/platform-tools/adb" \
    "${ANDROID_SDK_ROOT:-}/platform-tools/adb" \
    "$HOME/Library/Android/sdk/platform-tools/adb" \
    "$HOME/Android/Sdk/platform-tools/adb" \
    "$HOME/.local/android-toolchain/sdk/platform-tools/adb"
  do
    if [[ -n "$cand" && -x "$cand" ]]; then
      echo "$cand"
      return 0
    fi
  done
  return 1
}

ADB="$(resolve_adb_bin || true)"
if [[ -z "$ADB" || ! -x "$ADB" ]]; then
  echo "ERROR: adb not found. Set ADB or ANDROID_HOME, or install Android platform-tools." >&2
  exit 1
fi

mkdir -p "$OUT_DIR/$LABEL"
RUN_DIR="$OUT_DIR/$LABEL"

# Device metadata & resolution scaling (base design grid: 1080x2408)
MODEL="$("$ADB" shell getprop ro.product.model | tr -d '\r')"
SOC_MODEL="$("$ADB" shell getprop ro.soc.model | tr -d '\r')"
SOC_MODEL="${SOC_MODEL:-unknown}"
ANDROID_VER="$("$ADB" shell getprop ro.build.version.release | tr -d '\r')"
API_LEVEL="$("$ADB" shell getprop ro.build.version.sdk | tr -d '\r')"
MEM_KB="$("$ADB" shell cat /proc/meminfo | awk '/MemTotal/{print $2}' | tr -d '\r')"
WM_RAW="$("$ADB" shell wm size | tail -n 1 | tr -d '\r')"
SCREEN_W="$(echo "$WM_RAW" | grep -oE '[0-9]+x[0-9]+' | cut -dx -f1)"
SCREEN_H="$(echo "$WM_RAW" | grep -oE '[0-9]+x[0-9]+' | cut -dx -f2)"
SCREEN_W="${SCREEN_W:-1080}"
SCREEN_H="${SCREEN_H:-2408}"

sx() { awk -v x="$1" -v w="$SCREEN_W" 'BEGIN{printf "%d", (x * w / 1080.0) + 0.5}'; }
sy() { awk -v y="$1" -v h="$SCREEN_H" 'BEGIN{printf "%d", (y * h / 2408.0) + 0.5}'; }
tap() { "$ADB" shell input tap "$(sx "$1")" "$(sy "$2")"; }
swipe() { "$ADB" shell input swipe "$(sx "$1")" "$(sy "$2")" "$(sx "$3")" "$(sy "$4")" "$5"; }
long_press_raw() { "$ADB" shell input swipe "$1" "$2" "$1" "$2" "${3:-900}"; }

BENCH_UI_XML="/sdcard/caelus_bench_ui.xml"

# Timeout-guarded UI hierarchy dump (prevents indefinite Android uiautomator hangs)
dump_ui_xml() {
  local attempt
  for attempt in 1 2; do
    "$ADB" shell rm -f "$BENCH_UI_XML" >/dev/null 2>&1 || true
    if timeout 10 "$ADB" shell uiautomator dump "$BENCH_UI_XML" >/dev/null 2>&1; then
      local xml_size
      xml_size="$("$ADB" shell stat -c %s "$BENCH_UI_XML" 2>/dev/null | tr -d '\r' || echo 0)"
      if [[ "${xml_size:-0}" -gt 200 ]]; then
        return 0
      fi
    fi
    sleep 0.35
  done
  return 1
}

# Atomic screencap (writes *.tmp, verifies PNG header & non-empty size, then moves into place)
atomic_screencap() {
  local dest="$1"
  local tmp="${dest}.tmp"
  local attempt
  for attempt in 1 2 3; do
    rm -f "$tmp"
    if timeout 15 "$ADB" exec-out screencap -p > "$tmp" 2>/dev/null; then
      if python3 - "$tmp" <<'PY'
import os, sys
p = sys.argv[1]
if not os.path.exists(p) or os.path.getsize(p) < 10_000:
    sys.exit(1)
with open(p, 'rb') as f:
    sig = f.read(8)
sys.exit(0 if sig == b'\x89PNG\r\n\x1a\n' else 1)
PY
      then
        mv -f "$tmp" "$dest"
        return 0
      fi
    fi
    rm -f "$tmp"
    sleep 0.3
  done
  echo "ERROR: Atomic screencap failed for $dest" >&2
  return 1
}

# Query coordinates of a UI node matching pipe-separated needles within optional [min_y, max_y]
find_ui_node() {
  local needle="$1"
  local min_y="${2:-0}"
  local max_y="${3:-$SCREEN_H}"
  local fresh="${4:-1}"
  local exclude="${5:-}"
  if [[ "$fresh" -eq 1 ]]; then
    dump_ui_xml || true
  fi
  "$ADB" shell cat "$BENCH_UI_XML" 2>/dev/null | python3 -c '
import re, sys, xml.etree.ElementTree as ET
needles = [n for n in sys.argv[1].split("|") if n]
min_y, max_y = int(sys.argv[2]), int(sys.argv[3])
excludes = [e for e in sys.argv[4].split("|") if e]
raw = sys.stdin.read()
try:
    root = ET.fromstring(raw)
except Exception:
    sys.exit(0)
exact, prefix, substr = [], [], []
for node in root.iter("node"):
    txt = (node.attrib.get("text") or "").strip()
    desc = (node.attrib.get("content-desc") or "").strip()
    combined = txt or desc
    if any(ex in txt or ex in desc for ex in excludes):
        continue
    m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", node.attrib.get("bounds", ""))
    if not m:
        continue
    x1, y1, x2, y2 = map(int, m.groups())
    if x2 <= x1 + 4 or y2 <= y1 + 4:
        continue
    cx, cy = (x1 + x2) // 2, (y1 + y2) // 2
    if not (min_y <= cy <= max_y):
        continue
    pt = (cx, cy)
    if any(txt == n or desc == n for n in needles):
        exact.append(pt)
    elif any(txt.startswith(n + ",") or desc.startswith(n + ",") for n in needles):
        prefix.append(pt)
    elif any(n in txt or n in desc for n in needles):
        substr.append(pt)
hit = exact[0] if exact else (prefix[0] if prefix else (substr[0] if substr else None))
if hit:
    print(hit[0], hit[1])
' "$needle" "$min_y" "$max_y" "$exclude" 2>/dev/null || true
}

ui_has_any() {
  local needle="$1"
  local fresh="${2:-1}"
  [[ -n "$(find_ui_node "$needle" 0 "$SCREEN_H" "$fresh")" ]]
}

tap_ui_node() {
  local needle="$1"
  local fallback_x="${2:-}"
  local fallback_y="${3:-}"
  local min_y="${4:-0}"
  local max_y="${5:-$SCREEN_H}"
  local coords
  coords="$(find_ui_node "$needle" "$min_y" "$max_y" 1)"
  if [[ -n "$coords" ]]; then
    local cx cy
    cx="$(echo "$coords" | awk '{print $1}')"
    cy="$(echo "$coords" | awk '{print $2}')"
    "$ADB" shell input tap "$cx" "$cy"
    return 0
  elif [[ -n "$fallback_x" && -n "$fallback_y" ]]; then
    tap "$fallback_x" "$fallback_y"
    return 0
  fi
  return 1
}

tap_ui_node_strict() {
  local needle="$1"
  local min_y="${2:-0}"
  local max_y="${3:-$SCREEN_H}"
  local fresh="${4:-1}"
  local exclude="${5:-}"
  local coords
  coords="$(find_ui_node "$needle" "$min_y" "$max_y" "$fresh" "$exclude")"
  if [[ -n "$coords" ]]; then
    local cx cy
    cx="$(echo "$coords" | awk '{print $1}')"
    cy="$(echo "$coords" | awk '{print $2}')"
    "$ADB" shell input tap "$cx" "$cy"
    return 0
  fi
  return 1
}

# Wait until React Native main shell chrome is actually mounted (avoids cold Metro bundle race)
wait_for_app_ready() {
  local max_wait="${1:-20}"
  local i
  for ((i = 1; i <= max_wait; i++)); do
    if ui_has_any "账号与家|Account|Open flowchart demo|FLOW|对「|和 Caelus|Ask Caelus|Message " 1; then
      sleep 1.2
      return 0
    fi
    sleep 1.0
  done
  echo "ERROR: App main shell did not mount within ${max_wait}s." >&2
  return 1
}

# Reveal hidden developer FLOW tab via long-press Account (supports drawerVisible=false and true)
reveal_flow_if_hidden() {
  if ui_has_any "Open flowchart demo|FLOW" 1; then
    return 0
  fi
  echo "  (FLOW pill hidden -> long-pressing Account to reveal)"
  local acc_coords cx cy
  acc_coords="$(find_ui_node "账号与家|Account" 0 "$(sy 420)" 0)"
  if [[ -n "$acc_coords" ]]; then
    cx="$(echo "$acc_coords" | awk '{print $1}')"
    cy="$(echo "$acc_coords" | awk '{print $2}')"
  else
    cx="$(sx 117)"
    cy="$(sy 219)"
  fi
  long_press_raw "$cx" "$cy" 900
  sleep 0.8
  if ui_has_any "Open flowchart demo|FLOW" 1; then
    return 0
  fi
  # One retry in case splash/fade was still finishing
  long_press_raw "$cx" "$cy" 950
  sleep 0.9
  ui_has_any "Open flowchart demo|FLOW" 1
}

FLOW_DRAWER_SENTINEL="V3 主干演示|V3 Master Demo|隐藏 FLOW 标签|Hide FLOW tab|性能自适应档位|Adaptive Perf Tier"

open_flow_drawer() {
  if ui_has_any "$FLOW_DRAWER_SENTINEL" 1; then
    return 0
  fi
  if ! reveal_flow_if_hidden; then
    echo "ERROR: Could not reveal developer FLOW pill via long-press Account." >&2
    return 1
  fi
  local attempt
  for attempt in 1 2; do
    if tap_ui_node_strict "Open flowchart demo|FLOW" 0 "$SCREEN_H" 1; then
      sleep 0.85
      if ui_has_any "$FLOW_DRAWER_SENTINEL" 1; then
        return 0
      fi
    fi
    sleep 0.4
  done
  echo "ERROR: FLOW drawer failed to open." >&2
  return 1
}

close_flow_drawer() {
  if ! ui_has_any "$FLOW_DRAWER_SENTINEL" 1; then
    return 0
  fi
  if tap_ui_node_strict "Close|关闭" 0 "$(sy 900)" 0; then
    sleep 0.5
  fi
  if ui_has_any "$FLOW_DRAWER_SENTINEL" 1; then
    "$ADB" shell input keyevent KEYCODE_BACK
    sleep 0.55
  fi
  if ui_has_any "$FLOW_DRAWER_SENTINEL" 1; then
    echo "ERROR: FLOW drawer did not close cleanly." >&2
    return 1
  fi
  return 0
}

# Scroll inside an open FLOW sheet until a target chip/node appears, then tap it strictly
scroll_flow_and_tap() {
  local direction="$1"  # "down" or "up"
  local needle="$2"
  local max_steps="${3:-5}"
  local step
  for ((step = 0; step <= max_steps; step++)); do
    if tap_ui_node_strict "$needle" "$(sy 420)" "$(sy 2340)" 1 "当前节点|Current node|Active:"; then
      return 0
    fi
    if [[ "$step" -lt "$max_steps" ]]; then
      if [[ "$direction" == "down" ]]; then
        swipe 540 1900 540 1000 260
      else
        swipe 540 1050 540 1950 240
      fi
      sleep 0.45
    fi
  done
  echo "ERROR: FLOW item not found after scrolling $direction ($max_steps steps): $needle" >&2
  return 1
}

# Switch primary bottom tab via a11y lookup in bottom nav band (supports glowing Home labels)
tap_tab() {
  local which="$1"
  local nav_min_y
  nav_min_y="$(sy 2120)"
  case "$which" in
    chat)     tap_ui_node "Caelus|对话" 195 2295 "$nav_min_y" "$SCREEN_H" ;;
    home)     tap_ui_node "Home|家" 540 2295 "$nav_min_y" "$SCREEN_H" ;;
    discover) tap_ui_node "Discover|发现" 885 2295 "$nav_min_y" "$SCREEN_H" ;;
    *) echo "ERROR: Unknown tab '$which'" >&2; return 2 ;;
  esac
}

# Auto-resolve launcher ComponentName so preview / dev / klab flavors all launch cleanly
RESOLVED_COMP="$("$ADB" shell cmd package resolve-activity --brief "$PKG" 2>/dev/null | tr -d '\r' | tail -n 1 || true)"
if [[ "$RESOLVED_COMP" == *"/"* ]]; then
  START_COMPONENT="$RESOLVED_COMP"
else
  START_COMPONENT="$PKG/${ACTIVITY:-cn.caelusagent.preview.MainActivity}"
fi

echo "=== Caelus Android Benchmark: $LABEL ($TIER) ==="
echo "Device: $MODEL / $SOC_MODEL (Android $ANDROID_VER / API $API_LEVEL, $((MEM_KB / 1024)) MB RAM, ${SCREEN_W}x${SCREEN_H})"
echo "Package: $PKG ($START_COMPONENT)"

# Wake screen if dimmed
"$ADB" shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true

# Optional Cold Start (5x am start -W) with symmetric ART compiler normalization
COLD_JSON="null"
ART_FILTER="unknown"
if [[ "$MEASURE_COLD_START" -eq 1 ]]; then
  if [[ "$ART_MODE" != "none" ]]; then
    echo "[1/6] Normalizing ART compiler filter ($ART_MODE) & warming once before 5x Cold Start TTID..."
    if [[ "$ART_MODE" == "speed-profile" ]]; then
      "$ADB" shell am start -W -n "$START_COMPONENT" >/dev/null 2>&1 || true
      sleep 2.0
      "$ADB" shell am force-stop "$PKG" >/dev/null 2>&1 || true
    fi
    "$ADB" shell cmd package compile -m "$ART_MODE" -f "$PKG" >/dev/null 2>&1 || true
  else
    echo "[1/6] Measuring 5x Cold Start TTID..."
  fi
  ART_FILTER="$("$ADB" shell dumpsys package "$PKG" 2>/dev/null | grep -oE 'status=[a-z-]+' | head -n 1 | cut -d= -f2 || echo unknown)"
  echo "  ART filter: $ART_FILTER"
  # 1 unmeasured warm-up launch eliminates fresh-install dex/cache first-run skew
  "$ADB" shell am force-stop "$PKG"
  sleep 0.8
  "$ADB" shell am start -W -n "$START_COMPONENT" >/dev/null 2>&1 || true
  sleep 1.5
  COLD_SAMPLES=""
  for i in 1 2 3 4 5; do
    "$ADB" shell am force-stop "$PKG"
    sleep 1.0
    START_OUT="$("$ADB" shell am start -W -n "$START_COMPONENT" 2>&1 | tr -d '\r')"
    TT="$(echo "$START_OUT" | awk '/TotalTime:/{print $2}' | tail -n 1)"
    WT="$(echo "$START_OUT" | awk '/WaitTime:/{print $2}' | tail -n 1)"
    echo "  run $i: TotalTime=${TT:-?}ms WaitTime=${WT:-?}ms"
    if [[ -n "$TT" ]]; then
      COLD_SAMPLES="${COLD_SAMPLES}${TT},"
    fi
    sleep 2.0
  done
  COLD_JSON="[${COLD_SAMPLES%,}]"
else
  ART_FILTER="$("$ADB" shell dumpsys package "$PKG" 2>/dev/null | grep -oE 'status=[a-z-]+' | head -n 1 | cut -d= -f2 || echo unknown)"
  if [[ "$SKIP_RELAUNCH" -eq 0 ]]; then
    echo "[1/6] Relaunching $PKG cleanly..."
    "$ADB" shell am force-stop "$PKG"
    sleep 0.6
    "$ADB" shell am start -n "$START_COMPONENT" >/dev/null
    sleep 2.5
  else
    echo "[1/6] Keeping warm $PKG session (--skip-relaunch)..."
  fi
fi

# Verify process is alive & React Native shell has mounted before touching UI
PID="$("$ADB" shell pidof "$PKG" | tr -d '\r' | awk '{print $1}')"
if [[ -z "$PID" ]]; then
  echo "ERROR: $PKG is not running!" >&2
  exit 1
fi
echo "Active PID: $PID"
wait_for_app_ready 20

# Select requested tier via FLOW drawer -> Adaptive Perf Tier chips (skipped in --no-flow prod mode)
if [[ "$NO_FLOW" -eq 1 ]]; then
  echo "[2/6] Production mode (--no-flow): keeping runtime auto tier (skipping FLOW drawer)..."
  TIER="prod-auto"
else
  echo "[2/6] Selecting performance tier: $TIER ..."
  open_flow_drawer
  case "$TIER" in
    auto) scroll_flow_and_tap down "Auto|自动" 5 ;;
    full) scroll_flow_and_tap down "Full|满血 Full" 5 ;;
    lite) scroll_flow_and_tap down "Lite|轻量 Lite" 5 ;;
    *) echo "ERROR: Invalid --tier '$TIER' (use auto|full|lite)" >&2; exit 2 ;;
  esac
  sleep 0.45
  close_flow_drawer
fi
tap_tab chat    # Ensure Chat tab is active
sleep 5.0       # Let opening settle/single-breath cadence finish so Idle measures steady-state reading

# Helper: sample /proc/<pid>/task/*/stat over a 5.0s window for exact per-thread CPU%
sample_idle_cpu_and_gfx() {
  "$ADB" shell dumpsys gfxinfo "$PKG" reset >/dev/null
  sleep 0.2
  "$ADB" shell "
    T0=\$(date +%s%3N)
    echo '===T0===' \$T0
    cat /proc/$PID/task/*/stat 2>/dev/null || true
    sleep 5
    T1=\$(date +%s%3N)
    echo '===T1===' \$T1
    cat /proc/$PID/task/*/stat 2>/dev/null || true
  " > "$RUN_DIR/idle_proc.txt"
  sleep 0.8
  "$ADB" shell dumpsys gfxinfo "$PKG" framestats > "$RUN_DIR/idle_gfx.txt"
  "$ADB" shell dumpsys meminfo "$PKG" > "$RUN_DIR/idle_mem.txt"
}

echo "[3/6] Measuring 6.0s untouched Idle Chat (CPU threads, FPS, GPU, PSS)..."
sample_idle_cpu_and_gfx

# Optional Matrix B pixel-diff captures BEFORE Active Journey alters scroll/dimmer state
if [[ -n "$PIXEL_REF_DIR" ]]; then
  echo "[4/6] Capturing pristine Light + Dark Chat & Home screenshots for Matrix B pixel diff..."
  tap_tab chat
  sleep 0.8
  atomic_screencap "$RUN_DIR/chat-light.png"
  tap_tab home
  sleep 1.0
  atomic_screencap "$RUN_DIR/home-light.png"
  tap_tab chat
  sleep 0.6
  # Switch to Dark in Account
  tap_ui_node "账号与家|Account" 117 219 0 "$(sy 420)"
  sleep 1.0
  tap_ui_node "Dark|深色" 840 750
  sleep 1.4
  "$ADB" shell input keyevent KEYCODE_BACK
  sleep 1.6
  atomic_screencap "$RUN_DIR/chat-dark.png"
  tap_tab home
  sleep 1.0
  atomic_screencap "$RUN_DIR/home-dark.png"
  # Restore System (Light)
  tap_tab chat
  sleep 0.6
  tap_ui_node "账号与家|Account" 117 219 0 "$(sy 420)"
  sleep 1.0
  tap_ui_node "System|跟随系统" 540 750
  sleep 1.4
  "$ADB" shell input keyevent KEYCODE_BACK
  sleep 1.6
else
  echo "[4/6] Skipping Matrix B pixel-diff capture (pass --pixel-ref-dir to enable)."
fi

echo "[5/6] Running scripted Active Journey (Chat -> Home -> S07 -> Discover -> S08 A/B/C -> Account)..."
"$ADB" shell dumpsys gfxinfo "$PKG" reset >/dev/null
sleep 0.2
# 4x Chat scroll flings
swipe 540 1550 540 750 260
sleep 0.45
swipe 540 750 540 1550 260
sleep 0.45
swipe 540 1550 540 750 220
sleep 0.45
swipe 540 750 540 1550 220
sleep 0.5
# Home tab + scroll (+ S07 sheet & rotary dial in preview mode; skip blind tile taps in --no-flow prod mode)
tap 540 2300
sleep 0.8
swipe 540 1700 540 900 260
sleep 0.45
swipe 540 900 540 1700 260
sleep 0.55
if [[ "$NO_FLOW" -eq 0 ]]; then
  tap 280 1050    # Bedside Lamp tile
  sleep 0.8
  swipe 360 1240 720 1240 350   # Rotary dial gesture
  sleep 0.45
  tap 540 260     # Close S07 sheet via backdrop
  sleep 0.6
fi
# Discover tab + scroll + back to Chat
tap 885 2300
sleep 0.75
swipe 540 1650 540 950 260
sleep 0.5
tap 195 2300
sleep 0.7
# k-lab full-screen shared-canvas spring transitions: S08 Plans (A) <-> Studio (B) [<-> Task Detail (C)]
tap 540 246     # Open S08 Plans (View A)
sleep 0.65
tap 540 426     # Glide View A -> View B (Appearance Studio)
sleep 0.6
"$ADB" shell input keyevent KEYCODE_BACK
sleep 0.55
if [[ "$NO_FLOW" -eq 0 ]]; then
  tap 540 972   # Glide View A -> View C (Task Detail, preview seeded row)
  sleep 0.6
  "$ADB" shell input keyevent KEYCODE_BACK
  sleep 0.55
fi
"$ADB" shell input keyevent KEYCODE_BACK
sleep 0.6
# SmoothFullScreenOverlay spring enter: Account overlay
tap_ui_node "账号与家|Account" 117 219 0 "$(sy 420)"
sleep 0.75

"$ADB" shell dumpsys gfxinfo "$PKG" framestats > "$RUN_DIR/active_gfx.txt"
"$ADB" shell dumpsys meminfo "$PKG" > "$RUN_DIR/active_mem.txt"

# k-lab Post-Spring 0 Hz Settle Gate (Account SmoothFullScreenOverlay settled after 750ms)
echo "[5a/6] Running k-lab Post-Spring 0 Hz Settle Gate (Account overlay, 2.5s untouched)..."
"$ADB" shell dumpsys gfxinfo "$PKG" reset >/dev/null
sleep 2.5
SPRING_SETTLE_GFX="$RUN_DIR/spring_settle_gfx.txt"
"$ADB" shell dumpsys gfxinfo "$PKG" framestats > "$SPRING_SETTLE_GFX"
"$ADB" shell input keyevent KEYCODE_BACK
sleep 0.6

# Optional Permanent 0 Hz Idle Gate on static Caelus Hardware Status page
HW_IDLE_GFX=""
if [[ "$HW_IDLE_GATE" -eq 1 ]]; then
  echo "[5b/6] Running 0 Hz Idle Gate on Caelus Hardware page..."
  tap_tab home
  sleep 0.8
  tap_ui_node "View Caelus Hub and Voice Modules status|查看 Caelus 中枢与语音模块状态" 858 450 0 "$(sy 800)"
  sleep 0.9
  if ! ui_has_any "Caelus 硬件|Caelus Hardware" 1; then
    echo "ERROR: Caelus Hardware status page did not open before 0 Hz Idle Gate." >&2
    exit 1
  fi
  sleep 2.6       # Wait past single-shot arrival pulse
  "$ADB" shell dumpsys gfxinfo "$PKG" reset >/dev/null
  sleep 4.0       # 4.0s completely untouched static page
  HW_IDLE_GFX="$RUN_DIR/hw_idle_gfx.txt"
  "$ADB" shell dumpsys gfxinfo "$PKG" framestats > "$HW_IDLE_GFX"
  "$ADB" shell input keyevent KEYCODE_BACK
  sleep 0.6
  tap_tab chat    # Return to Chat tab
  sleep 0.5
fi

# Optional Huge (40 devices) Home Scroll Stress Pass
HUGE40_GFX=""
if [[ "$STRESS_HUGE40" -eq 1 && "$NO_FLOW" -eq 1 ]]; then
  echo "[5c/6] Skipping --stress-huge40 (requires Preview FLOW drawer; disabled under --no-flow)."
elif [[ "$STRESS_HUGE40" -eq 1 ]]; then
  echo "[5c/6] Running Huge (40 devices) Home scroll stress check..."
  open_flow_drawer
  scroll_flow_and_tap down "Huge (40)|40 台压测" 5
  sleep 0.5
  close_flow_drawer
  tap_tab home
  sleep 0.9
  "$ADB" shell dumpsys gfxinfo "$PKG" reset >/dev/null
  sleep 0.2
  for _ in 1 2 3; do
    swipe 540 1850 540 650 220
    sleep 0.4
  done
  for _ in 1 2 3; do
    swipe 540 650 540 1850 220
    sleep 0.4
  done
  sleep 0.4
  HUGE40_GFX="$RUN_DIR/huge40_gfx.txt"
  "$ADB" shell dumpsys gfxinfo "$PKG" framestats > "$HUGE40_GFX"
  # Restore Demo dataset cleanly
  tap_tab chat
  sleep 0.5
  open_flow_drawer
  scroll_flow_and_tap down "Demo|默认" 5
  sleep 0.45
  close_flow_drawer
fi

# Optional L01_PREP / L02 Hub Wake onboarding peak PSS + screenshot
L01_IMG=""
if [[ "$L01_CAPTURE" -eq 1 && "$NO_FLOW" -eq 1 ]]; then
  echo "[6/6] Skipping --l01-capture (requires Preview FLOW drawer; disabled under --no-flow)."
elif [[ "$L01_CAPTURE" -eq 1 ]]; then
  echo "[6/6] Visiting F01 -> E (Hub Wake / L02) for peak PSS & visual check..."
  open_flow_drawer
  # Scroll FLOW drawer back to top before selecting F01 tab + node E
  scroll_flow_and_tap up "F01" 4
  sleep 0.45
  if ! scroll_flow_and_tap down "Wake Hub -> Scan QR -> Wi-Fi (Beats 1–4)|插电 -> 扫码 -> 家庭 Wi-Fi (Beats 1–4)|Wake Hub -> Scan QR|插电 -> 扫码" 5; then
    echo "ERROR: L02 Hub Wake screen did not mount for --l01-capture." >&2
    exit 1
  fi
  sleep 1.4
  # L02 runs a continuous 24fps sprite-atlas pulse that can prevent Android uiautomator from
  # reaching idle; if dump succeeds, confirm we left FLOW/main tabs and mounted L02 copy.
  if dump_ui_xml; then
    if ui_has_any "V3 主干演示|V3 Master Demo|隐藏 FLOW 标签|Hide FLOW tab|发现|Discover" 1; then
      echo "ERROR: L02 Hub Wake screen did not mount for --l01-capture." >&2
      exit 1
    fi
    if ! ui_has_any "开始闪烁了|光环没闪烁|给 Hub 插电|亮起来了|It's glowing|pulsing|Plug in" 1; then
      echo "ERROR: L02 Hub Wake screen did not mount for --l01-capture." >&2
      exit 1
    fi
  else
    # Verify app stayed in foreground (did not crash) while L02 sprite animation kept UI busy
    if ! "$ADB" shell dumpsys activity activities 2>/dev/null | grep -q "topResumedActivity=.*$PKG"; then
      echo "ERROR: L02 Hub Wake screen did not mount for --l01-capture." >&2
      exit 1
    fi
  fi
  "$ADB" shell dumpsys meminfo "$PKG" > "$RUN_DIR/l01_mem.txt"
  L01_IMG="$RUN_DIR/l01-prep-$TIER.png"
  atomic_screencap "$L01_IMG"
else
  echo "[6/6] Skipping L01_PREP capture (pass --l01-capture to enable)."
fi

# Analyze telemetry & compute strictly decoupled Matrix A + Matrix B
python3 - "$RUN_DIR" "$MODEL" "$SOC_MODEL" "$ANDROID_VER" "$API_LEVEL" "$MEM_KB" "$PKG" "$TIER" "$LABEL" "$COLD_JSON" "$PIXEL_REF_DIR" "$L01_IMG" "$HW_IDLE_GFX" "$HUGE40_GFX" "$ART_FILTER" "$SPRING_SETTLE_GFX" <<'PY'
import json, os, re, statistics, sys

(
    run_dir, model, soc_model, android_ver, api_level, mem_kb,
    pkg, tier, label, cold_json, pixel_ref_dir, l01_img, hw_idle_gfx_path, huge40_gfx_path, art_filter, spring_settle_gfx_path
) = sys.argv[1:]

def parse_gfx(path):
    txt = open(path, errors='ignore').read()
    def rx_int(pat):
        m = re.search(pat, txt)
        return int(m.group(1)) if m else None
    def rx_float(pat):
        m = re.search(pat, txt)
        return float(m.group(1)) if m else None

    total = rx_int(r'Total frames rendered:\s*(\d+)') or 0
    jank = rx_int(r'Janky frames:\s*(\d+)') or 0
    jank_pct = rx_float(r'Janky frames:\s*\d+\s*\(([0-9.]+)%\)')
    if jank_pct is None:
        jank_pct = (jank * 100.0 / total) if total else 0.0
    p50 = rx_int(r'50th percentile:\s*(\d+)ms')
    p90 = rx_int(r'90th percentile:\s*(\d+)ms')
    p95 = rx_int(r'95th percentile:\s*(\d+)ms')
    p99 = rx_int(r'99th percentile:\s*(\d+)ms')
    gpu50 = rx_int(r'50th gpu percentile:\s*(\d+)ms')
    gpu90 = rx_int(r'90th gpu percentile:\s*(\d+)ms')
    gpu95 = rx_int(r'95th gpu percentile:\s*(\d+)ms')
    gpu99 = rx_int(r'99th gpu percentile:\s*(\d+)ms')
    high_input = rx_int(r'Number High input latency:\s*(\d+)') or 0
    slow_ui = rx_int(r'Number Slow UI thread:\s*(\d+)') or 0
    slow_draw = rx_int(r'Number Slow issue draw commands:\s*(\d+)') or 0
    missed_vsync = rx_int(r'Number Missed Vsync:\s*(\d+)') or 0
    tex_m = re.search(r'Texture:\s*([0-9.]+)\s*(KB|MB)', txt)
    tex_mb = None
    if tex_m:
        tex_mb = float(tex_m.group(1)) / (1024.0 if tex_m.group(2) == 'KB' else 1.0)

    # Parse framestats stage medians
    stages = {}
    lines = txt.splitlines()
    try:
        idx = lines.index('---PROFILEDATA---')
        hdr = [h for h in lines[idx+1].split(',') if h]
        rows = []
        for l in lines[idx+2:]:
            if l.startswith('---PROFILEDATA---'):
                break
            vals = [int(x) for x in l.split(',') if x]
            if len(vals) == len(hdr):
                r = dict(zip(hdr, vals))
                if r.get('FrameCompleted', 0) > r.get('IntendedVsync', 0):
                    rows.append(r)
        if rows:
            def med(a, b):
                ds = [(r[b] - r[a]) / 1e6 for r in rows if r.get(b, 0) > 0 and r.get(a, 0) > 0 and r[b] >= r[a]]
                return round(statistics.median(ds), 2) if ds else None
            in_lat = [(r['HandleInputStart'] - r['IntendedVsync']) / 1e6 for r in rows if r.get('HandleInputStart', 0) > r.get('IntendedVsync', 0)]
            hi_in_pct = round(sum(1 for x in in_lat if x > 2.0) * 100.0 / len(in_lat), 2) if in_lat else 0.0
            stages = {
                'samples': len(rows),
                'vsync_to_input_ms': med('IntendedVsync', 'HandleInputStart'),
                'high_input_pct': hi_in_pct,
                'anim_to_draw_ms': med('AnimationStart', 'DrawStart'),
                'sync_to_swap_ms': med('SyncStart', 'SwapBuffers'),
                'swap_to_gpu_ms': med('SwapBuffers', 'GpuCompleted'),
                'total_frame_ms': med('IntendedVsync', 'FrameCompleted'),
            }
    except ValueError:
        pass

    return {
        'total_frames': total,
        'jank_frames': jank,
        'jank_pct': round(jank_pct, 2),
        'p50_ms': p50, 'p90_ms': p90, 'p95_ms': p95, 'p99_ms': p99,
        'gpu_p50_ms': gpu50, 'gpu_p90_ms': gpu90, 'gpu_p95_ms': gpu95, 'gpu_p99_ms': gpu99,
        'high_input_latency': high_input,
        'high_input_pct': stages.get('high_input_pct', 0.0),
        'slow_ui': slow_ui, 'slow_draw': slow_draw, 'missed_vsync': missed_vsync,
        'gpu_texture_mb': round(tex_mb, 2) if tex_mb is not None else None,
        'stages': stages,
    }

def parse_mem(path):
    if not os.path.exists(path):
        return None
    txt = open(path, errors='ignore').read()
    def kb(pat):
        m = re.search(pat, txt)
        return round(int(m.group(1)) / 1024.0, 1) if m else None
    return {
        'total_pss_mb': kb(r'TOTAL PSS:\s*(\d+)'),
        'native_heap_mb': kb(r'Native Heap:\s*(\d+)') or kb(r'Native Heap\s+(\d+)'),
        'graphics_mb': kb(r'Graphics:\s*(\d+)'),
        'gl_mtrack_mb': kb(r'GL mtrack\s+(\d+)'),
        'egl_mtrack_mb': kb(r'EGL mtrack\s+(\d+)'),
    }

def parse_proc_cpu(path):
    lines = open(path, errors='ignore').read().splitlines()
    t0 = t1 = None
    phase = 0
    s0, s1 = {}, {}
    for l in lines:
        if l.startswith('===T0==='):
            t0 = int(l.split()[1]); phase = 1; continue
        if l.startswith('===T1==='):
            t1 = int(l.split()[1]); phase = 2; continue
        m = re.match(r'^(\d+)\s+\((.+)\)\s+\S+\s+(.*)$', l)
        if not m:
            continue
        tid, name, rest = int(m.group(1)), m.group(2), m.group(3).split()
        if len(rest) < 12:
            continue
        # utime is field 14 (index 10 in rest after state), stime is field 15 (index 11)
        ticks = int(rest[10]) + int(rest[11])
        if phase == 1:
            s0[tid] = (name, ticks)
        elif phase == 2:
            s1[tid] = (name, ticks)
    wall_s = max(0.1, ((t1 - t0) / 1000.0) if (t0 and t1) else 5.0)
    per_thread = []
    total_ticks = 0
    main_cpu = render_cpu = js_cpu = 0.0
    pid_min = min(s1.keys()) if s1 else 0
    for tid, (name, t_end) in s1.items():
        t_start = s0.get(tid, (name, t_end))[1]
        dt = max(0, t_end - t_start)
        total_ticks += dt
        pct = (dt / 100.0) / wall_s * 100.0  # CLK_TCK = 100 Hz on Android
        if pct >= 0.2:
            per_thread.append({'tid': tid, 'name': name, 'cpu_pct': round(pct, 1)})
        if tid == pid_min or name.endswith('preview.dev') or name.endswith('.preview') or name.endswith('.klab'):
            main_cpu += pct
        elif name == 'RenderThread':
            render_cpu += pct
        elif 'mqt_v_js' in name or 'mqt_js' in name:
            js_cpu += pct
    per_thread.sort(key=lambda x: -x['cpu_pct'])
    return {
        'window_s': round(wall_s, 2),
        'total_cpu_pct': round((total_ticks / 100.0) / wall_s * 100.0, 1),
        'main_ui_cpu_pct': round(main_cpu, 1),
        'render_thread_cpu_pct': round(render_cpu, 1),
        'js_thread_cpu_pct': round(js_cpu, 1),
        'top_threads': per_thread[:6],
    }

def band_score(val, bands, max_pts):
    """Piecewise linear interpolation across [(threshold, pts), ...] (lower val is better)."""
    if val is None:
        return None
    if val <= bands[0][0]:
        return float(bands[0][1])
    for (x0, y0), (x1, y1) in zip(bands, bands[1:]):
        if val <= x1:
            frac = (val - x0) / (x1 - x0)
            return round(y0 + frac * (y1 - y0), 2)
    return float(bands[-1][1])

idle_gfx = parse_gfx(os.path.join(run_dir, 'idle_gfx.txt'))
active_gfx = parse_gfx(os.path.join(run_dir, 'active_gfx.txt'))
hw_idle_gfx = parse_gfx(hw_idle_gfx_path) if (hw_idle_gfx_path and os.path.exists(hw_idle_gfx_path)) else None
huge40_gfx = parse_gfx(huge40_gfx_path) if (huge40_gfx_path and os.path.exists(huge40_gfx_path)) else None
spring_settle_gfx = parse_gfx(spring_settle_gfx_path) if (spring_settle_gfx_path and os.path.exists(spring_settle_gfx_path)) else None
hw_idle_gate = (
    {
        'window_s': 4.0,
        'total_frames': hw_idle_gfx['total_frames'],
        'max_allowed_frames': 2,
        'pass': hw_idle_gfx['total_frames'] <= 2,
    }
    if hw_idle_gfx is not None
    else None
)
spring_settle_gate = (
    {
        'settle_delay_ms': 750,
        'window_s': 2.5,
        'total_frames': spring_settle_gfx['total_frames'],
        'max_allowed_frames': 2,
        'pass': spring_settle_gfx['total_frames'] <= 2,
    }
    if spring_settle_gfx is not None
    else None
)
idle_mem = parse_mem(os.path.join(run_dir, 'idle_mem.txt'))
active_mem = parse_mem(os.path.join(run_dir, 'active_mem.txt'))
l01_mem = parse_mem(os.path.join(run_dir, 'l01_mem.txt'))
idle_cpu = parse_proc_cpu(os.path.join(run_dir, 'idle_proc.txt'))
cold_samples = json.loads(cold_json) if cold_json != 'null' else None
cold_med = round(statistics.median(cold_samples), 1) if cold_samples else None

idle_fps = round(idle_gfx['total_frames'] / 6.0, 1)
peak_pss = max(
    x for x in [
        idle_mem['total_pss_mb'] if idle_mem else 0,
        active_mem['total_pss_mb'] if active_mem else 0,
        l01_mem['total_pss_mb'] if l01_mem else 0,
    ]
)

# --- MATRIX A: PURE PERFORMANCE SCORING (100 pts total, ZERO visual bias) ---
# 1. Active Frame Pacing (35 pts)
s_p95 = band_score(active_gfx['p95_ms'], [(8, 15), (12, 12), (16.6, 8), (24, 4), (33, 0)], 15) or 0
s_p99 = band_score(active_gfx['p99_ms'], [(14, 10), (20, 7), (30, 4), (45, 0)], 10) or 0
s_jank = band_score(active_gfx['jank_pct'], [(0.0, 5), (1.0, 4), (2.5, 2), (5.0, 0)], 5) or 0
s_gpu = band_score(active_gfx['gpu_p95_ms'], [(2.0, 5), (5.0, 3.5), (8.0, 1.5), (12.0, 0)], 5) or 0
score_pacing = round(s_p95 + s_p99 + s_jank + s_gpu, 1)

# 2. Idle Power & Render Efficiency (20 pts)
s_idle_cpu = band_score(idle_cpu['total_cpu_pct'], [(1.0, 10), (5.0, 8), (15.0, 5), (35.0, 2), (55.0, 0)], 10) or 0
s_idle_fps = band_score(idle_fps, [(2.0, 10), (10.0, 7), (30.0, 4), (55.0, 0)], 10) or 0
score_idle = round(s_idle_cpu + s_idle_fps, 1)

# 3. Memory / PSS Budget (20 pts, raw PSS; Dev shell overhead noted transparently)
s_idle_pss = band_score(idle_mem['total_pss_mb'] if idle_mem else None, [(160, 10), (210, 7.5), (260, 4.5), (340, 0)], 10) or 0
s_peak_pss = band_score(peak_pss, [(190, 10), (240, 7.5), (300, 4.5), (380, 0)], 10) or 0
score_mem = round(s_idle_pss + s_peak_pss, 1)

# 4. Input & Pipeline Responsiveness (15 pts)
s_hi_in = band_score(active_gfx['high_input_pct'], [(2.0, 8), (10.0, 6), (25.0, 3), (60.0, 0)], 8) or 0
vsync_in = active_gfx['stages'].get('vsync_to_input_ms')
s_vsync_in = band_score(vsync_in, [(1.0, 7), (2.0, 5), (3.5, 2), (5.0, 0)], 7) if vsync_in is not None else 3.5
score_input = round(s_hi_in + s_vsync_in, 1)

# 5. Cold Start TTID (10 pts, optional)
score_cold = band_score(cold_med, [(450, 10), (700, 7), (1000, 4), (1600, 0)], 10) if cold_med is not None else None

measured_max = 90.0 + (10.0 if score_cold is not None else 0.0)
raw_total = round(score_pacing + score_idle + score_mem + score_input + (score_cold or 0.0), 1)
norm_100 = round(raw_total * 100.0 / measured_max, 1)

# --- MATRIX B: VISUAL FIDELITY & CORRECTNESS (Strictly Separate) ---
pixel_diffs = {}
if pixel_ref_dir and os.path.isdir(pixel_ref_dir):
    try:
        from PIL import Image, ImageChops, ImageStat
        for key, ref_name, cur_name in [
            ('chat_light', 'before-chat-light.png', 'chat-light.png'),
            ('home_light', 'before-home-light.png', 'home-light.png'),
            ('chat_dark', 'before-chat-dark.png', 'chat-dark.png'),
            ('home_dark', 'before-home-dark.png', 'home-dark.png'),
        ]:
            rp = os.path.join(pixel_ref_dir, ref_name)
            cp = os.path.join(run_dir, cur_name)
            if os.path.exists(rp) and os.path.exists(cp):
                a = Image.open(rp).convert('RGB')
                b = Image.open(cp).convert('RGB')
                if a.size == b.size:
                    # Mask top status bar (y < 110) & bottom gesture bar (y > H-48)
                    w, h = a.size
                    box = (0, 110, w, h - 48)
                    diff = ImageChops.difference(a.crop(box), b.crop(box))
                    mae = sum(ImageStat.Stat(diff).mean) / 3.0
                    pixel_diffs[key] = round(mae, 3)
    except Exception as e:
        pixel_diffs['error'] = str(e)

receipt = {
    'label': label,
    'tier': tier,
    'pkg': pkg,
    'device': {
        'model': model, 'soc': soc_model, 'android': android_ver, 'api': int(api_level),
        'ram_mb': round(int(mem_kb) / 1024.0, 1),
    },
    'matrix_a_performance': {
        'normalized_100': norm_100,
        'raw_score': raw_total,
        'measured_max': measured_max,
        'rows': {
            'active_frame_pacing_35': score_pacing,
            'idle_power_efficiency_20': score_idle,
            'memory_pss_20': score_mem,
            'input_responsiveness_15': score_input,
            'cold_start_ttid_10': score_cold,
        },
        'telemetry': {
            'idle_fps': idle_fps,
            'idle_cpu': idle_cpu,
            'idle_gfx': idle_gfx,
            'active_gfx': active_gfx,
            'idle_mem': idle_mem,
            'active_mem': active_mem,
            'l01_mem': l01_mem,
            'peak_pss_mb': peak_pss,
            'cold_start_ms': cold_samples,
            'cold_start_median_ms': cold_med,
            'art_filter': art_filter,
            'hw_idle_gate': hw_idle_gate,
            'spring_settle_gate': spring_settle_gate,
            'huge40_scroll_gfx': huge40_gfx,
        },
    },
    'matrix_b_visual': {
        'tier_preset': tier,
        'pixel_mae_255': pixel_diffs,
        'l01_prep_capture': l01_img or None,
    },
}

out_json = os.path.join(run_dir, 'receipt.json')
with open(out_json, 'w') as f:
    json.dump(receipt, f, indent=2)

print()
print("========================================================================")
print(f" MATRIX A — PURE PERFORMANCE  [{label} · {tier.upper()} · {model}]")
print("========================================================================")
print(f"  Active Frame Pacing (35) : {score_pacing:5.1f} / 35   "
      f"(p50={active_gfx['p50_ms']}ms p95={active_gfx['p95_ms']}ms p99={active_gfx['p99_ms']}ms "
      f"jank={active_gfx['jank_pct']}% gpu95={active_gfx['gpu_p95_ms']}ms n={active_gfx['total_frames']})")
print(f"  Idle Power & FPS    (20) : {score_idle:5.1f} / 20   "
      f"(idle={idle_fps} fps | CPU total={idle_cpu['total_cpu_pct']}% "
      f"[UI={idle_cpu['main_ui_cpu_pct']}% RT={idle_cpu['render_thread_cpu_pct']}% JS={idle_cpu['js_thread_cpu_pct']}%])")
print(f"  Memory / PSS        (20) : {score_mem:5.1f} / 20   "
      f"(idle={idle_mem['total_pss_mb']}MB peak={peak_pss}MB native={idle_mem['native_heap_mb']}MB gfx={idle_mem['graphics_mb']}MB)")
print(f"  Input Response      (15) : {score_input:5.1f} / 15   "
      f"(high_input={active_gfx['high_input_pct']}% vsync->in={vsync_in}ms)")
if score_cold is not None:
    print(f"  Cold Start TTID     (10) : {score_cold:5.1f} / 10   (median={cold_med}ms samples={cold_samples})")
else:
    print("  Cold Start TTID     (10) :   N/A / 10   (Dev shell; pass --cold-start on Release APK)")
print("------------------------------------------------------------------------")
print(f"  MATRIX A SCORE           : {norm_100:5.1f} / 100  (raw {raw_total} / {int(measured_max)})")
print("========================================================================")
print(f" MATRIX B — VISUAL FIDELITY & CORRECTNESS (Orthogonal · Zero Perf Blend)")
print("========================================================================")
if pixel_diffs:
    for k, v in pixel_diffs.items():
        print(f"  Pixel MAE/255 [{k:10s}] : {v}")
else:
    print("  Pixel Diff               : skipped (pass --pixel-ref-dir)")
if l01_img:
    print(f"  L01_PREP Capture         : {l01_img}")
if hw_idle_gate is not None:
    status = "PASS" if hw_idle_gate['pass'] else "FAIL"
    print(f"  0 Hz Idle Gate (HW Page) : {status} ({hw_idle_gate['total_frames']} frames / 4.0s, max <= {hw_idle_gate['max_allowed_frames']})")
if spring_settle_gate is not None:
    status = "PASS" if spring_settle_gate['pass'] else "FAIL"
    print(f"  k-lab Spring 0 Hz Settle : {status} ({spring_settle_gate['total_frames']} frames / 2.5s post-750ms, max <= {spring_settle_gate['max_allowed_frames']})")
if huge40_gfx is not None:
    print(f"  Huge (40) Scroll Stress  : p50={huge40_gfx['p50_ms']}ms p95={huge40_gfx['p95_ms']}ms p99={huge40_gfx['p99_ms']}ms "
          f"jank={huge40_gfx['jank_pct']}% n={huge40_gfx['total_frames']}")
if cold_med is not None:
    ttid_ok = "PASS" if cold_med <= 620 else "WARN"
    print(f"  Cold Start Gate (<=620ms): {ttid_ok} (median={cold_med}ms, art={art_filter})")
if pixel_diffs and 'error' not in pixel_diffs:
    max_mae = max(pixel_diffs.values()) if pixel_diffs else 0.0
    mae_ok = "PASS" if max_mae <= 0.20 else "WARN"
    print(f"  Visual Lock (<=0.20/255) : {mae_ok} (max MAE={max_mae})")
print(f"  Receipt JSON             : {out_json}")
print("========================================================================")
if (hw_idle_gate is not None and not hw_idle_gate['pass']) or (spring_settle_gate is not None and not spring_settle_gate['pass']):
    sys.exit(1)
PY
