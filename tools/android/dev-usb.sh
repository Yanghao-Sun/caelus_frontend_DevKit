#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
infer_project_dir() {
  local cand
  for cand in "$SCRIPT_DIR/.." "$PWD" "$PWD/apps/mobile" "$PWD/tools/android-preview"; do
    if [ -f "$cand/app.json" ]; then
      (cd "$cand" && pwd)
      return 0
    fi
  done
  (cd "$SCRIPT_DIR/.." && pwd)
}
PROJECT_DIR="$(infer_project_dir)"

DEV_PACKAGE="cn.caelusagent.preview.dev"
METRO_PORT="${CAELUS_METRO_PORT:-8081}"
ARCHS="${CAELUS_ANDROID_ARCHS:-arm64-v8a}"

MODE="reload"
INSTALL_SHELL=0
RESET_CACHE=0

usage() {
  cat <<'EOF'
Usage: dev-usb.sh [options]

Fast zero-reinstall Android preview/dev loop over USB Metro (avoids OriginOS vivo/iQOO
PackageInstaller prompts during UI iteration & automation).

Options:
  --project <dir>    Target Expo Android project directory (e.g. tools/android-preview or apps/mobile)
  --pkg <package>    Debug/dev Android package to relaunch (default: cn.caelusagent.preview.dev)
  --port <port>      Metro port (default: 8081)
  --install-shell    Build & install the one-time Caelus Dev shell APK
  --reload           Start/switch background Metro, verify bundle, relaunch Dev shell, exit 0 (default)
  --foreground       Run Metro in foreground attached to this terminal
  --reset-cache      Restart Metro with --clear
  --stop             Stop background Metro on --port
  --status           Show ADB device, installed shell, Metro target, and reverse tunnels
  -h, --help         Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --project)
      PROJECT_DIR="$(cd "$2" && pwd)"
      shift 2
      ;;
    --pkg)
      DEV_PACKAGE="$2"
      shift 2
      ;;
    --port)
      METRO_PORT="$2"
      shift 2
      ;;
    --install-shell)
      INSTALL_SHELL=1
      shift
      ;;
    --reload)
      MODE="reload"
      shift
      ;;
    --foreground)
      MODE="foreground"
      shift
      ;;
    --reset-cache)
      RESET_CACHE=1
      shift
      ;;
    --stop)
      MODE="stop"
      shift
      ;;
    --status)
      MODE="status"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

TOOL_DIR="$HOME/.local/android-toolchain"
if [ -z "${JAVA_HOME:-}" ]; then
  if [ -d "$TOOL_DIR/jdk-17" ]; then
    export JAVA_HOME="$TOOL_DIR/jdk-17"
  elif [ -x /usr/libexec/java_home ]; then
    export JAVA_HOME="$(/usr/libexec/java_home -v 17 2>/dev/null || /usr/libexec/java_home 2>/dev/null || true)"
  fi
fi
if [ -z "${ANDROID_HOME:-}" ]; then
  for _sdk in "${ANDROID_SDK_ROOT:-}" "$HOME/Library/Android/sdk" "$HOME/Android/Sdk" "$TOOL_DIR/sdk"; do
    if [ -n "$_sdk" ] && [ -d "$_sdk" ]; then
      export ANDROID_HOME="$_sdk"
      break
    fi
  done
fi
if [ -n "${ANDROID_HOME:-}" ]; then
  export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"
  [ -d "$ANDROID_HOME/platform-tools" ] && export PATH="$ANDROID_HOME/platform-tools:$PATH"
  [ -d "$ANDROID_HOME/cmdline-tools/latest/bin" ] && export PATH="$ANDROID_HOME/cmdline-tools/latest/bin:$PATH"
fi
if [ -n "${JAVA_HOME:-}" ] && [ -d "$JAVA_HOME/bin" ]; then
  export PATH="$JAVA_HOME/bin:$PATH"
fi

hash_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$@"
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$@"
  else
    python3 -c 'import hashlib,sys
files=sys.argv[1:]
if not files:
  print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())
else:
  for p in files:
    print(hashlib.sha256(open(p,"rb").read()).hexdigest(), p)
' "$@"
  fi
}

META_FILE="/tmp/caelus-metro-${METRO_PORT}.meta"
LOG_FILE="/tmp/caelus-metro-${METRO_PORT}.log"

require_adb_device() {
  if ! command -v adb >/dev/null 2>&1; then
    echo "ERROR: adb not found (expected under $ANDROID_HOME/platform-tools)" >&2
    exit 1
  fi
  local state
  state="$(adb get-state 2>/dev/null || true)"
  if [ "$state" != "device" ]; then
    echo "ERROR: No authorized Android device connected via ADB (state='${state:-none}')." >&2
    adb devices -l >&2 || true
    exit 1
  fi
}

shell_installed() {
  adb shell pm path "$DEV_PACKAGE" 2>/dev/null | grep -q "^package:"
}

metro_is_running() {
  curl -sf --max-time 2 "http://127.0.0.1:${METRO_PORT}/status" 2>/dev/null | grep -q "packager-status:running"
}

read_meta_project() {
  if [ -f "$META_FILE" ]; then
    awk -F= '$1=="PROJECT_DIR"{print $2}' "$META_FILE" 2>/dev/null || true
  fi
}

read_meta_pid() {
  if [ -f "$META_FILE" ]; then
    awk -F= '$1=="PID"{print $2}' "$META_FILE" 2>/dev/null || true
  fi
}

stop_metro() {
  local pid=""
  pid="$(read_meta_pid)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    echo "Stopping Metro process group (pgid=$pid)..."
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      if ! kill -0 "$pid" 2>/dev/null; then break; fi
      sleep 0.25
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
  fi

  # Also catch any stray listener on METRO_PORT not tracked by META_FILE (Linux ss / macOS lsof)
  local port_pids=""
  if command -v ss >/dev/null 2>&1; then
    port_pids="$(ss -tlnp "sport = :${METRO_PORT}" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u || true)"
  elif command -v lsof >/dev/null 2>&1; then
    port_pids="$(lsof -tiTCP:"${METRO_PORT}" -sTCP:LISTEN 2>/dev/null | sort -u || true)"
  fi
  if [ -n "$port_pids" ]; then
    for p in $port_pids; do
      echo "Stopping listener on port ${METRO_PORT} (pid=$p)..."
      kill -TERM "$p" 2>/dev/null || true
    done
    sleep 1
  fi

  rm -f "$META_FILE"
}

ensure_debug_gradle_config() {
  local gradle_file="$PROJECT_DIR/android/app/build.gradle"
  local debug_strings_dir="$PROJECT_DIR/android/app/src/debug/res/values"
  local debug_strings_file="$debug_strings_dir/strings.xml"

  mkdir -p "$debug_strings_dir"
  cat > "$debug_strings_file" <<'EOF'
<resources>
  <string name="app_name">Caelus Dev</string>
</resources>
EOF

  node -e '
    const fs = require("fs");
    const file = process.argv[1];
    let src = fs.readFileSync(file, "utf8");
    const debugBlockRe = /(buildTypes\s*\{\s*debug\s*\{)([\s\S]*?)(\n\s*\})/;
    const m = src.match(debugBlockRe);
    if (!m) {
      console.error("ERROR: Could not locate buildTypes.debug in " + file);
      process.exit(1);
    }
    if (!m[2].includes("applicationIdSuffix")) {
      src = src.replace(debugBlockRe, `$1\n            applicationIdSuffix ".dev"$2$3`);
      fs.writeFileSync(file, src, "utf8");
      console.log("Configured debug applicationIdSuffix \".dev\" in build.gradle");
    }
  ' "$gradle_file"
}

install_dev_shell() {
  if [ ! -x "$JAVA_HOME/bin/java" ]; then
    echo "ERROR: JAVA_HOME not found at $JAVA_HOME" >&2
    exit 1
  fi
  if [ ! -d "$ANDROID_HOME" ]; then
    echo "ERROR: ANDROID_HOME not found at $ANDROID_HOME" >&2
    exit 1
  fi

  cd "$PROJECT_DIR"
  local prebuild_hash_file="$PROJECT_DIR/android/.caelus-prebuild.sha256"
  local desired_prebuild_hash
  desired_prebuild_hash="$(
    hash_files=()
    for f in \
      "$PROJECT_DIR/app.json" "$PROJECT_DIR/package.json" \
      "$PROJECT_DIR/plugins/withCaelusDeviceCapabilities.js" \
      "$PROJECT_DIR/plugins/withCaelusHaptics.js" \
      "$PROJECT_DIR/plugins/withCaelusSoundFX.js" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/audio/celebration-popper.wav" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/audio/egg-knock.wav" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/audio/egg-crack.wav" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/audio/goose-boop.wav" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/splash/splash-goose-light.png" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/splash/splash-goose-dark.png" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/splash/splash-goose-light.xml" \
      "$PROJECT_DIR/../../packages/ui-kit/assets/splash/splash-goose-dark.xml"
    do
      [ -f "$f" ] && hash_files+=("$f")
    done
    hash_sha256 "${hash_files[@]}" 2>/dev/null | hash_sha256 | awk '{print $1}'
  )"
  local current_prebuild_hash=""
  if [ -f "$prebuild_hash_file" ]; then
    current_prebuild_hash="$(cat "$prebuild_hash_file" 2>/dev/null || true)"
  fi

  if [ ! -d "$PROJECT_DIR/android" ] || [ "$current_prebuild_hash" != "$desired_prebuild_hash" ]; then
    echo "[shell 1/3] Generating native Android project (expo prebuild --clean)..."
    npx expo prebuild --platform android --clean --no-install
    echo "$desired_prebuild_hash" > "$prebuild_hash_file"
  fi

  echo "sdk.dir=$ANDROID_HOME" > "$PROJECT_DIR/android/local.properties"
  ensure_debug_gradle_config

  echo "[shell 2/3] Building Caelus Dev debug shell APK ($ARCHS)..."
  (
    cd "$PROJECT_DIR/android"
    ./gradlew assembleDebug \
      -PreactNativeArchitectures="$ARCHS" \
      --no-daemon
  )

  local debug_apk="$PROJECT_DIR/android/app/build/outputs/apk/debug/app-debug.apk"
  if [ ! -f "$debug_apk" ]; then
    echo "ERROR: Expected debug APK not found at $debug_apk" >&2
    exit 1
  fi

  echo "[shell 3/3] Installing $DEV_PACKAGE (one-time OEM confirmation if prompted on device)..."
  adb install -r "$debug_apk"
  echo "DONE: Installed $DEV_PACKAGE side-by-side with cn.caelusagent.preview."
}

start_background_metro() {
  local current_project=""
  current_project="$(read_meta_project)"

  if [ "$RESET_CACHE" -eq 0 ] && metro_is_running && [ "$current_project" = "$PROJECT_DIR" ]; then
    echo "Reusing running Metro on :${METRO_PORT} for $PROJECT_DIR"
    return 0
  fi

  if metro_is_running || [ -f "$META_FILE" ]; then
    stop_metro
  fi

  local extra_args=()
  if [ "$RESET_CACHE" -eq 1 ]; then
    extra_args+=(--clear)
  fi

  echo "Starting Metro in background on :${METRO_PORT} for $PROJECT_DIR..."
  : > "$LOG_FILE"
  (
    cd "$PROJECT_DIR"
    unset CI
    if command -v setsid >/dev/null 2>&1; then
      setsid npx expo start --localhost --port "$METRO_PORT" "${extra_args[@]}" </dev/null >>"$LOG_FILE" 2>&1 &
    else
      nohup npx expo start --localhost --port "$METRO_PORT" "${extra_args[@]}" </dev/null >>"$LOG_FILE" 2>&1 &
    fi
    metro_pid=$!
    cat > "$META_FILE" <<EOF
PID=$metro_pid
PROJECT_DIR=$PROJECT_DIR
PORT=$METRO_PORT
EOF
  )

  for _ in $(seq 1 60); do
    if metro_is_running; then
      echo "Metro ready on http://127.0.0.1:${METRO_PORT}"
      return 0
    fi
    sleep 0.5
  done

  echo "ERROR: Metro did not become ready within 30s. Recent log ($LOG_FILE):" >&2
  tail -n 40 "$LOG_FILE" >&2 || true
  exit 1
}

prewarm_and_verify_bundle() {
  local entry_rel
  entry_rel="$(node -e "const p=require('path'); const r=require(require.resolve('expo/scripts/resolveAppEntry',{paths:['$PROJECT_DIR']})); console.log(p.relative('$PROJECT_DIR', r));" 2>/dev/null || true)"
  # Expo SDK 58 uses index.ts -> /index.bundle or /.expo/.virtual-metro-entry.bundle
  local bundle_path="/index.bundle"
  if [ -n "$entry_rel" ] && [[ "$entry_rel" == *virtual-metro-entry* ]]; then
    bundle_path="/.expo/.virtual-metro-entry.bundle"
  fi
  local url="http://127.0.0.1:${METRO_PORT}${bundle_path}?platform=android&dev=true&minify=false"
  local http_code
  local tmp_out="/tmp/caelus-bundle-check-${METRO_PORT}.out"
  echo "Verifying Android JS bundle via Metro ($bundle_path)..."
  http_code="$(curl -sS --max-time 60 -o "$tmp_out" -w '%{http_code}' "$url" || echo "000")"
  if [ "$http_code" != "200" ]; then
    echo "ERROR: Metro bundle check failed (HTTP $http_code) for $url" >&2
    head -c 1200 "$tmp_out" >&2 || true
    echo "" >&2
    rm -f "$tmp_out"
    exit 1
  fi
  local bytes
  bytes="$(wc -c < "$tmp_out" | tr -d ' ')"
  rm -f "$tmp_out"
  echo "Bundle OK (${bytes} bytes)."
}

relaunch_dev_app() {
  adb reverse "tcp:${METRO_PORT}" "tcp:${METRO_PORT}" >/dev/null
  echo "Relaunching $DEV_PACKAGE on device (zero APK install)..."
  adb shell am force-stop "$DEV_PACKAGE"
  adb shell monkey -p "$DEV_PACKAGE" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1
  sleep 2
  local resumed
  resumed="$(adb shell dumpsys activity activities 2>/dev/null | grep -E "mResumedActivity|topResumedActivity" | head -n 2 || true)"
  echo "Device top activity: ${resumed:-unknown}"
}

case "$MODE" in
  stop)
    stop_metro
    if command -v adb >/dev/null 2>&1 && [ "$(adb get-state 2>/dev/null || true)" = "device" ]; then
      adb reverse --remove "tcp:${METRO_PORT}" 2>/dev/null || true
    fi
    echo "Stopped Metro on :${METRO_PORT}."
    exit 0
    ;;
  status)
    echo "Project dir: $PROJECT_DIR"
    if command -v adb >/dev/null 2>&1 && [ "$(adb get-state 2>/dev/null || true)" = "device" ]; then
      echo "ADB device:  $(adb devices -l | awk 'NR==2{print}')"
      if shell_installed; then
        echo "Dev shell:   INSTALLED ($DEV_PACKAGE)"
      else
        echo "Dev shell:   NOT INSTALLED (run with --install-shell once)"
      fi
      echo "ADB reverse: $(adb reverse --list | tr '\n' ' ')"
    else
      echo "ADB device:  NONE"
    fi
    if metro_is_running; then
      echo "Metro :${METRO_PORT}: RUNNING (pid=$(read_meta_pid), project=$(read_meta_project), log=$LOG_FILE)"
    else
      echo "Metro :${METRO_PORT}: STOPPED"
    fi
    exit 0
    ;;
  foreground)
    require_adb_device
    if [ "$INSTALL_SHELL" -eq 1 ] || ! shell_installed; then
      install_dev_shell
    fi
    if metro_is_running || [ -f "$META_FILE" ]; then
      stop_metro
    fi
    adb reverse "tcp:${METRO_PORT}" "tcp:${METRO_PORT}" >/dev/null
    local_args=()
    if [ "$RESET_CACHE" -eq 1 ]; then
      local_args+=(--clear)
    fi
    echo "Launching $DEV_PACKAGE and attaching Metro in foreground..."
    (sleep 3 && adb shell am force-stop "$DEV_PACKAGE" && adb shell monkey -p "$DEV_PACKAGE" -c android.intent.category.LAUNCHER 1 >/dev/null 2>&1) &
    cd "$PROJECT_DIR"
    unset CI
    exec npx expo start --localhost --port "$METRO_PORT" "${local_args[@]}"
    ;;
  reload)
    require_adb_device
    if [ "$INSTALL_SHELL" -eq 1 ] || ! shell_installed; then
      install_dev_shell
    fi
    start_background_metro
    prewarm_and_verify_bundle
    relaunch_dev_app
    echo "READY: $DEV_PACKAGE is running live from $PROJECT_DIR (Metro :${METRO_PORT}, log: $LOG_FILE)"
    ;;
esac
