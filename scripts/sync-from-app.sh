#!/usr/bin/env bash
# Deterministic parity sync between caelus_app/tools/android-preview/scripts/
# and caelus_frontend_DevKit/tools/android/.
#
# Usage:
#   ./scripts/sync-from-app.sh [--app-dir <path>] [--check]
#
# Modes:
#   default  Copy latest Android harnesses from caelus_app into tools/android/
#   --check  Verify byte-for-byte parity (exits non-zero on any drift)

set -euo pipefail

DEVKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="${CAELUS_APP_DIR:-$(dirname "$DEVKIT_DIR")/caelus_app}"
CHECK_ONLY=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-dir) APP_DIR="$2"; shift 2 ;;
    --check) CHECK_ONLY=1; shift ;;
    -h|--help)
      sed -n '2,11p' "$0"
      exit 0
      ;;
    *) echo "ERROR: Unknown option: $1" >&2; exit 2 ;;
  esac
done

SRC_DIR="$APP_DIR/tools/android-preview/scripts"
DST_DIR="$DEVKIT_DIR/tools/android"
FILES=("bench-android.sh" "roam_harness.py" "dev-usb.sh")

if [[ ! -d "$SRC_DIR" ]]; then
  echo "ERROR: caelus_app scripts directory not found at $SRC_DIR (pass --app-dir <path>)." >&2
  exit 1
fi

mkdir -p "$DST_DIR"

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  drift=0
  for f in "${FILES[@]}"; do
    src="$SRC_DIR/$f"
    dst="$DST_DIR/$f"
    if [[ ! -f "$src" ]]; then
      echo "MISSING SRC: $src" >&2
      drift=1
    elif [[ ! -f "$dst" ]]; then
      echo "MISSING DST: $dst" >&2
      drift=1
    elif ! cmp -s "$src" "$dst"; then
      echo "DRIFT DETECTED: $f differs between caelus_app and caelus_frontend_DevKit" >&2
      diff -u "$dst" "$src" | head -n 40 >&2 || true
      drift=1
    else
      echo "OK (parity): $f"
    fi
  done
  if [[ "$drift" -ne 0 ]]; then
    echo "FAIL: Run ./scripts/sync-from-app.sh to resync tools/android/ from caelus_app." >&2
    exit 1
  fi
  echo "PASS: All ${#FILES[@]} Android harnesses match caelus_app byte-for-byte."
  exit 0
fi

for f in "${FILES[@]}"; do
  cp -f "$SRC_DIR/$f" "$DST_DIR/$f"
  chmod +x "$DST_DIR/$f"
  echo "Synced: $f"
done

echo "DONE: Synced ${#FILES[@]} scripts from $SRC_DIR -> $DST_DIR."
