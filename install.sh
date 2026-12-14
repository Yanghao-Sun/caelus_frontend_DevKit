#!/usr/bin/env bash
# Caelus Frontend DevKit — Unified Entrance Installer (macOS + Linux)
#
# Installs Frank's latest frontend/mobile engineering practices via symlinks
# (never copying files into hidden caches, so `git pull` updates everything in place).
#
# Usage:
#   ./install.sh [options]
#
# Options:
#   --with-brand        Also federate the standalone sibling `caelus-brand` repo
#                       (clones/pulls sibling ../caelus-brand, links its skill &
#                       evaluator-subtractor agent, and prints MCP wiring)
#   --brand-dir <dir>   Custom path for sibling caelus-brand repo
#   --check             Verify installed symlinks, host prerequisites, and brand status
#   --uninstall         Remove symlinks created by this DevKit (never deletes repos)
#   --force             Replace existing non-symlink skill folders with symlinks
#   -h, --help          Show this help

set -euo pipefail

DEVKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRAND_DIR="${CAELUS_BRAND_DIR:-$(dirname "$DEVKIT_DIR")/caelus-brand}"
BRAND_REPO="${CAELUS_BRAND_REPO:-https://github.com/Yanghao-Sun/caelus-brand.git}"
BIN_DIR="${HOME}/.local/bin"

MODE="install"
WITH_BRAND=0
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --with-brand) WITH_BRAND=1; shift ;;
    --brand-dir) BRAND_DIR="$2"; shift 2 ;;
    --check) MODE="check"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help)
      sed -n '2,18p' "$0"
      exit 0
      ;;
    *) echo "ERROR: Unknown option: $1" >&2; exit 2 ;;
  esac
done

resolve_path() {
  python3 - "$1" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
}

# Resolve Antigravity skill/agent roots while respecting Frank's existing plugin layout
ag_roam_skill_dst() {
  if [[ -d "$HOME/.gemini/config/plugins/frank-core/skills" ]]; then
    echo "$HOME/.gemini/config/plugins/frank-core/skills/roam-and-fix"
  else
    echo "$HOME/.gemini/config/skills/roam-and-fix"
  fi
}

ag_brand_skill_dst() {
  if [[ -d "$HOME/.gemini/config/plugins/caelus-ecosystem/skills" ]]; then
    echo "$HOME/.gemini/config/plugins/caelus-ecosystem/skills/caelus-brand"
  else
    echo "$HOME/.gemini/config/skills/caelus-brand"
  fi
}

ag_evaluator_agent_dst() {
  if [[ -d "$HOME/.gemini/config/plugins/frank-core/agents" ]]; then
    echo "$HOME/.gemini/config/plugins/frank-core/agents/evaluator-subtractor.md"
  else
    echo "$HOME/.gemini/config/agents/evaluator-subtractor.md"
  fi
}

# Detect which AI agent config roots exist; default to Antigravity + Codex on a clean machine
detect_agent_roots() {
  HAS_AG=0
  HAS_CODEX=0
  HAS_CLAUDE=0
  [[ -d "$HOME/.gemini" ]] && HAS_AG=1
  [[ -d "$HOME/.codex" ]] && HAS_CODEX=1
  [[ -d "$HOME/.claude" ]] && HAS_CLAUDE=1
  if [[ "$HAS_AG" -eq 0 && "$HAS_CODEX" -eq 0 && "$HAS_CLAUDE" -eq 0 ]]; then
    HAS_AG=1
    HAS_CODEX=1
  fi
}

link_safe() {
  local src="$1"
  local dst="$2"
  local label="$3"
  local src_real
  src_real="$(resolve_path "$src")"
  mkdir -p "$(dirname "$dst")"

  if [[ -L "$dst" ]]; then
    local cur_real
    cur_real="$(resolve_path "$dst" 2>/dev/null || true)"
    if [[ "$cur_real" == "$src_real" ]]; then
      echo "  [OK]      $label -> $dst (already linked)"
      return 0
    fi
    ln -sfn "$src_real" "$dst"
    echo "  [UPDATED] $label -> $dst"
    return 0
  fi

  if [[ -e "$dst" ]]; then
    if [[ "$FORCE" -eq 1 ]]; then
      rm -rf "$dst"
      ln -s "$src_real" "$dst"
      echo "  [LINKED]  $label -> $dst (replaced via --force)"
      return 0
    fi
    if diff -rq "$src_real" "$dst" >/dev/null 2>&1; then
      rm -rf "$dst"
      ln -s "$src_real" "$dst"
      echo "  [LINKED]  $label -> $dst (identical copy replaced with SSOT symlink)"
      return 0
    fi
    local backup="${dst}.bak.$(date +%Y%m%d%H%M%S)"
    mv "$dst" "$backup"
    ln -s "$src_real" "$dst"
    echo "  [LINKED]  $label -> $dst (previous copy backed up to $backup)"
    return 0
  fi

  ln -s "$src_real" "$dst"
  echo "  [LINKED]  $label -> $dst"
}

unlink_if_owned() {
  local dst="$1"
  local owner_root="$2"
  local label="$3"
  if [[ ! -L "$dst" ]]; then
    return 0
  fi
  local owner_real target_real
  owner_real="$(resolve_path "$owner_root")"
  target_real="$(resolve_path "$dst" 2>/dev/null || true)"
  if [[ "$target_real" == "$owner_real" || "$target_real" == "$owner_real/"* ]]; then
    rm -f "$dst"
    echo "  [REMOVED] $label ($dst)"
  fi
}

check_link() {
  local src="$1"
  local dst="$2"
  local label="$3"
  if [[ ! -L "$dst" ]]; then
    echo "  [MISS]    $label ($dst is not a symlink)"
    return 1
  fi
  local src_real dst_real
  src_real="$(resolve_path "$src")"
  dst_real="$(resolve_path "$dst" 2>/dev/null || true)"
  if [[ "$src_real" == "$dst_real" ]]; then
    echo "  [OK]      $label -> $dst"
    return 0
  fi
  echo "  [DRIFT]   $label ($dst points to $dst_real, expected $src_real)"
  return 1
}

federate_brand_repo() {
  echo ""
  echo "=== Federating Standalone caelus-brand (Zero-Copy Entrance) ==="
  if [[ ! -d "$BRAND_DIR/.git" ]]; then
    echo "  Cloning $BRAND_REPO -> $BRAND_DIR ..."
    git clone "$BRAND_REPO" "$BRAND_DIR"
  else
    if [[ -z "$(git -C "$BRAND_DIR" status --porcelain 2>/dev/null || true)" ]]; then
      echo "  Updating clean sibling repo $BRAND_DIR (git pull --ff-only)..."
      git -C "$BRAND_DIR" pull --ff-only >/dev/null 2>&1 || echo "  [WARN]    git pull skipped (offline or diverged branch); using local $BRAND_DIR"
    else
      echo "  [KEEP]    Local edits present in $BRAND_DIR; skipping git pull"
    fi
  fi

  if [[ ! -d "$BRAND_DIR/skills/caelus-brand" ]]; then
    echo "ERROR: $BRAND_DIR/skills/caelus-brand not found." >&2
    exit 1
  fi

  [[ "$HAS_AG" -eq 1 ]] && link_safe "$BRAND_DIR/skills/caelus-brand" "$(ag_brand_skill_dst)" "Antigravity skill: caelus-brand"
  [[ "$HAS_CODEX" -eq 1 ]] && link_safe "$BRAND_DIR/skills/caelus-brand" "$HOME/.codex/skills/caelus-brand" "Codex skill: caelus-brand"
  [[ "$HAS_CLAUDE" -eq 1 ]] && link_safe "$BRAND_DIR/skills/caelus-brand" "$HOME/.claude/skills/caelus-brand" "Claude skill: caelus-brand"

  if [[ -f "$BRAND_DIR/agents/evaluator-subtractor.md" ]]; then
    [[ "$HAS_AG" -eq 1 ]] && link_safe "$BRAND_DIR/agents/evaluator-subtractor.md" "$(ag_evaluator_agent_dst)" "Antigravity agent: evaluator-subtractor"
    [[ "$HAS_CLAUDE" -eq 1 ]] && link_safe "$BRAND_DIR/agents/evaluator-subtractor.md" "$HOME/.claude/agents/evaluator-subtractor.md" "Claude agent: evaluator-subtractor"
  fi

  local brand_real
  brand_real="$(resolve_path "$BRAND_DIR")"
  echo ""
  echo "  caelus-brand MCP Server Wiring (add to your AI client's MCP config if not already registered):"
  cat <<EOF
    {
      "mcpServers": {
        "caelus-brand": {
          "command": "node",
          "args": ["${brand_real}/mcp/server.mjs"]
        }
      }
    }
EOF
}

detect_agent_roots

case "$MODE" in
  install)
    echo "=== Installing Caelus Frontend DevKit ($DEVKIT_DIR) ==="
    chmod +x \
      "$DEVKIT_DIR/bin/caelus-bench" \
      "$DEVKIT_DIR/bin/caelus-roam" \
      "$DEVKIT_DIR/bin/caelus-dev-usb" \
      "$DEVKIT_DIR/tools/android/bench-android.sh" \
      "$DEVKIT_DIR/tools/android/roam_harness.py" \
      "$DEVKIT_DIR/tools/android/dev-usb.sh" \
      "$DEVKIT_DIR/scripts/caelus-devkit-update.sh" \
      "$DEVKIT_DIR/scripts/sync-from-app.sh"

    echo ""
    echo "--- Skills (SSOT Symlinks) ---"
    [[ "$HAS_AG" -eq 1 ]] && link_safe "$DEVKIT_DIR/skills/roam-and-fix" "$(ag_roam_skill_dst)" "Antigravity skill: roam-and-fix"
    [[ "$HAS_CODEX" -eq 1 ]] && link_safe "$DEVKIT_DIR/skills/roam-and-fix" "$HOME/.codex/skills/roam-and-fix" "Codex skill: roam-and-fix"
    [[ "$HAS_CLAUDE" -eq 1 ]] && link_safe "$DEVKIT_DIR/skills/roam-and-fix" "$HOME/.claude/skills/roam-and-fix" "Claude skill: roam-and-fix"

    echo ""
    echo "--- CLI Commands ($BIN_DIR) ---"
    link_safe "$DEVKIT_DIR/bin/caelus-bench" "$BIN_DIR/caelus-bench" "CLI: caelus-bench"
    link_safe "$DEVKIT_DIR/bin/caelus-roam" "$BIN_DIR/caelus-roam" "CLI: caelus-roam"
    link_safe "$DEVKIT_DIR/bin/caelus-dev-usb" "$BIN_DIR/caelus-dev-usb" "CLI: caelus-dev-usb"
    link_safe "$DEVKIT_DIR/scripts/caelus-devkit-update.sh" "$BIN_DIR/caelus-devkit-update" "CLI: caelus-devkit-update"

    if [[ "$WITH_BRAND" -eq 1 ]]; then
      federate_brand_repo
    fi

    echo ""
    if [[ ":$PATH:" != *":$BIN_DIR:"* ]]; then
      echo "NOTE: Add $BIN_DIR to your shell PATH to invoke caelus-bench / caelus-roam / caelus-dev-usb anywhere:"
      echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
    fi
    echo "DONE: Run ./install.sh --check anytime to verify your environment."
    ;;

  check)
    echo "=== Caelus Frontend DevKit Health Check ==="
    fail=0
    echo "--- Symlinks ---"
    [[ "$HAS_AG" -eq 1 ]] && { check_link "$DEVKIT_DIR/skills/roam-and-fix" "$(ag_roam_skill_dst)" "Antigravity skill: roam-and-fix" || fail=1; }
    [[ "$HAS_CODEX" -eq 1 ]] && { check_link "$DEVKIT_DIR/skills/roam-and-fix" "$HOME/.codex/skills/roam-and-fix" "Codex skill: roam-and-fix" || fail=1; }
    [[ "$HAS_CLAUDE" -eq 1 ]] && { check_link "$DEVKIT_DIR/skills/roam-and-fix" "$HOME/.claude/skills/roam-and-fix" "Claude skill: roam-and-fix" || fail=1; }
    check_link "$DEVKIT_DIR/bin/caelus-bench" "$BIN_DIR/caelus-bench" "CLI: caelus-bench" || fail=1
    check_link "$DEVKIT_DIR/bin/caelus-roam" "$BIN_DIR/caelus-roam" "CLI: caelus-roam" || fail=1
    check_link "$DEVKIT_DIR/bin/caelus-dev-usb" "$BIN_DIR/caelus-dev-usb" "CLI: caelus-dev-usb" || fail=1
    check_link "$DEVKIT_DIR/scripts/caelus-devkit-update.sh" "$BIN_DIR/caelus-devkit-update" "CLI: caelus-devkit-update" || fail=1

    echo ""
    echo "--- Host Prerequisites ---"
    if command -v adb >/dev/null 2>&1 || [[ -x "${ANDROID_HOME:-}/platform-tools/adb" ]] || [[ -x "$HOME/.local/android-toolchain/sdk/platform-tools/adb" ]] || [[ -x "$HOME/Library/Android/sdk/platform-tools/adb" ]]; then
      echo "  [OK]      adb detected"
    else
      echo "  [WARN]    adb not found (install Android platform-tools for device tests)"
    fi
    if command -v python3 >/dev/null 2>&1; then
      echo "  [OK]      python3 ($(python3 --version 2>&1))"
      if python3 -c "import PIL" >/dev/null 2>&1; then
        echo "  [OK]      Python Pillow (PIL) available (atomic PNG verification + pixel diff)"
      else
        echo "  [WARN]    Python Pillow missing (install via: pip3 install Pillow)"
      fi
    else
      echo "  [MISS]    python3 not found"
      fail=1
    fi
    if command -v node >/dev/null 2>&1; then
      node_ver="$(node -v)"
      node_major="${node_ver#v}"
      node_major="${node_major%%.*}"
      if [[ "${node_major:-0}" -ge 22 ]]; then
        echo "  [OK]      node $node_ver (>= 22 ready for caelus-brand MCP)"
      else
        echo "  [WARN]    node $node_ver (caelus-brand MCP requires Node >= 22)"
      fi
    else
      echo "  [WARN]    node not found (required for Expo / caelus-brand MCP)"
    fi

    if [[ "$WITH_BRAND" -eq 1 || -d "$BRAND_DIR/skills/caelus-brand" ]]; then
      echo ""
      echo "--- Standalone caelus-brand Federation ($BRAND_DIR) ---"
      if [[ -f "$BRAND_DIR/mcp/server.mjs" ]]; then
        brand_ver="$(python3 -c "import json; print(json.load(open('$BRAND_DIR/package.json')).get('version','unknown'))" 2>/dev/null || echo unknown)"
        echo "  [OK]      caelus-brand v$brand_ver ($BRAND_DIR/mcp/server.mjs)"
        if [[ "$WITH_BRAND" -eq 1 ]]; then
          [[ "$HAS_AG" -eq 1 ]] && { check_link "$BRAND_DIR/skills/caelus-brand" "$(ag_brand_skill_dst)" "Antigravity skill: caelus-brand" || fail=1; }
          [[ "$HAS_CODEX" -eq 1 ]] && { check_link "$BRAND_DIR/skills/caelus-brand" "$HOME/.codex/skills/caelus-brand" "Codex skill: caelus-brand" || fail=1; }
          [[ "$HAS_CLAUDE" -eq 1 ]] && { check_link "$BRAND_DIR/skills/caelus-brand" "$HOME/.claude/skills/caelus-brand" "Claude skill: caelus-brand" || fail=1; }
          if [[ -f "$BRAND_DIR/agents/evaluator-subtractor.md" ]]; then
            [[ "$HAS_AG" -eq 1 ]] && { check_link "$BRAND_DIR/agents/evaluator-subtractor.md" "$(ag_evaluator_agent_dst)" "Antigravity agent: evaluator-subtractor" || fail=1; }
            [[ "$HAS_CLAUDE" -eq 1 ]] && { check_link "$BRAND_DIR/agents/evaluator-subtractor.md" "$HOME/.claude/agents/evaluator-subtractor.md" "Claude agent: evaluator-subtractor" || fail=1; }
          fi
        else
          # Sibling repo detected, but --with-brand was not requested: report informatively without failing core check
          brand_linked=0
          [[ "$HAS_AG" -eq 1 && -L "$(ag_brand_skill_dst)" ]] && { check_link "$BRAND_DIR/skills/caelus-brand" "$(ag_brand_skill_dst)" "Antigravity skill: caelus-brand" && brand_linked=1 || fail=1; }
          [[ "$HAS_CODEX" -eq 1 && -L "$HOME/.codex/skills/caelus-brand" ]] && { check_link "$BRAND_DIR/skills/caelus-brand" "$HOME/.codex/skills/caelus-brand" "Codex skill: caelus-brand" && brand_linked=1 || fail=1; }
          [[ "$HAS_CLAUDE" -eq 1 && -L "$HOME/.claude/skills/caelus-brand" ]] && { check_link "$BRAND_DIR/skills/caelus-brand" "$HOME/.claude/skills/caelus-brand" "Claude skill: caelus-brand" && brand_linked=1 || fail=1; }
          if [[ "$brand_linked" -eq 0 ]]; then
            echo "  [INFO]    Sibling caelus-brand present (run ./install.sh --with-brand to link skills & agents)"
          fi
        fi
      else
        echo "  [MISS]    caelus-brand not found at $BRAND_DIR (run ./install.sh --with-brand)"
        [[ "$WITH_BRAND" -eq 1 ]] && fail=1
      fi
    fi

    echo ""
    if [[ "$fail" -ne 0 ]]; then
      echo "FAIL: One or more DevKit checks failed. Run ./install.sh to repair." >&2
      exit 1
    fi
    echo "PASS: Caelus Frontend DevKit is healthy."
    ;;

  uninstall)
    echo "=== Uninstalling Caelus Frontend DevKit Symlinks ==="
    unlink_if_owned "$(ag_roam_skill_dst)" "$DEVKIT_DIR" "Antigravity skill: roam-and-fix"
    unlink_if_owned "$HOME/.gemini/config/skills/roam-and-fix" "$DEVKIT_DIR" "Antigravity skill: roam-and-fix"
    unlink_if_owned "$HOME/.codex/skills/roam-and-fix" "$DEVKIT_DIR" "Codex skill: roam-and-fix"
    unlink_if_owned "$HOME/.claude/skills/roam-and-fix" "$DEVKIT_DIR" "Claude skill: roam-and-fix"
    unlink_if_owned "$BIN_DIR/caelus-bench" "$DEVKIT_DIR" "CLI: caelus-bench"
    unlink_if_owned "$BIN_DIR/caelus-roam" "$DEVKIT_DIR" "CLI: caelus-roam"
    unlink_if_owned "$BIN_DIR/caelus-dev-usb" "$DEVKIT_DIR" "CLI: caelus-dev-usb"
    unlink_if_owned "$BIN_DIR/caelus-devkit-update" "$DEVKIT_DIR" "CLI: caelus-devkit-update"

    if [[ "$WITH_BRAND" -eq 1 && -d "$BRAND_DIR" ]]; then
      unlink_if_owned "$(ag_brand_skill_dst)" "$BRAND_DIR" "Antigravity skill: caelus-brand"
      unlink_if_owned "$HOME/.gemini/config/skills/caelus-brand" "$BRAND_DIR" "Antigravity skill: caelus-brand"
      unlink_if_owned "$HOME/.codex/skills/caelus-brand" "$BRAND_DIR" "Codex skill: caelus-brand"
      unlink_if_owned "$HOME/.claude/skills/caelus-brand" "$BRAND_DIR" "Claude skill: caelus-brand"
      unlink_if_owned "$(ag_evaluator_agent_dst)" "$BRAND_DIR" "Antigravity agent: evaluator-subtractor"
      unlink_if_owned "$HOME/.gemini/config/agents/evaluator-subtractor.md" "$BRAND_DIR" "Antigravity agent: evaluator-subtractor"
      unlink_if_owned "$HOME/.claude/agents/evaluator-subtractor.md" "$BRAND_DIR" "Claude agent: evaluator-subtractor"
    fi
    echo "DONE: Removed DevKit symlinks (repositories untouched)."
    ;;
esac
