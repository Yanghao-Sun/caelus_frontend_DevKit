#!/usr/bin/env bash
# Deterministic $0 self-test for caelus_frontend_DevKit:
#   1. Syntax checks all bash & Python scripts
#   2. Verifies zero hardcoded /home/frank paths in portable files
#   3. Exercises install -> check -> uninstall in an isolated temp HOME (Antigravity + Codex + Claude)
#   4. Exercises --with-brand federation against a local mock bare caelus-brand repo (offline-safe)
#   5. Verifies sync-from-app.sh --check when sibling ../caelus_app exists

set -euo pipefail

DEVKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d /tmp/caelus-devkit-test.XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT

echo "[1/5] Syntax-checking all DevKit scripts..."
bash -n "$DEVKIT_DIR/install.sh"
bash -n "$DEVKIT_DIR/scripts/sync-from-app.sh"
bash -n "$DEVKIT_DIR/tools/android/bench-android.sh"
bash -n "$DEVKIT_DIR/tools/android/dev-usb.sh"
PYTHONPYCACHEPREFIX="$TMP_ROOT/pycache" python3 -m py_compile "$DEVKIT_DIR/tools/android/roam_harness.py"
echo "  OK: all bash & python scripts syntax-valid"

echo "[2/5] Checking zero hardcoded personal paths..."
if grep -rn "/home/frank/" "$DEVKIT_DIR/install.sh" "$DEVKIT_DIR/scripts/" "$DEVKIT_DIR/tools/" "$DEVKIT_DIR/skills/"; then
  echo "FAIL: Found hardcoded /home/frank/ path in portable DevKit files" >&2
  exit 1
fi
echo "  OK: zero hardcoded personal paths"

echo "[3/5] Testing isolated HOME install -> check -> uninstall..."
FAKE_HOME="$TMP_ROOT/home1"
mkdir -p "$FAKE_HOME/.gemini" "$FAKE_HOME/.codex" "$FAKE_HOME/.claude"
HOME="$FAKE_HOME" bash "$DEVKIT_DIR/install.sh" >/dev/null
HOME="$FAKE_HOME" bash "$DEVKIT_DIR/install.sh" --check >/dev/null

# Verify CLI wrappers resolve & answer --help cleanly
HOME="$FAKE_HOME" "$FAKE_HOME/.local/bin/caelus-bench" --help >/dev/null
HOME="$FAKE_HOME" "$FAKE_HOME/.local/bin/caelus-dev-usb" --help >/dev/null
HOME="$FAKE_HOME" python3 "$FAKE_HOME/.local/bin/caelus-roam" --help >/dev/null

# Verify uninstall removes DevKit symlinks cleanly
HOME="$FAKE_HOME" bash "$DEVKIT_DIR/install.sh" --uninstall >/dev/null
for p in \
  "$FAKE_HOME/.local/bin/caelus-bench" \
  "$FAKE_HOME/.local/bin/caelus-roam" \
  "$FAKE_HOME/.local/bin/caelus-dev-usb" \
  "$FAKE_HOME/.gemini/config/skills/roam-and-fix" \
  "$FAKE_HOME/.codex/skills/roam-and-fix" \
  "$FAKE_HOME/.claude/skills/roam-and-fix"
do
  if [[ -e "$p" || -L "$p" ]]; then
    echo "FAIL: Uninstall left behind $p" >&2
    exit 1
  fi
done
echo "  OK: isolated install, CLI --help, --check, and --uninstall all passed"

echo "[4/5] Testing --with-brand zero-copy federation (offline local mock repo)..."
MOCK_BRAND_SRC="$TMP_ROOT/mock-brand-src"
mkdir -p "$MOCK_BRAND_SRC/skills/caelus-brand" "$MOCK_BRAND_SRC/agents" "$MOCK_BRAND_SRC/mcp"
echo '{"name":"caelus-brand","version":"1.5.0"}' > "$MOCK_BRAND_SRC/package.json"
echo '# caelus-brand' > "$MOCK_BRAND_SRC/skills/caelus-brand/SKILL.md"
echo '# evaluator-subtractor' > "$MOCK_BRAND_SRC/agents/evaluator-subtractor.md"
echo '// mock mcp server' > "$MOCK_BRAND_SRC/mcp/server.mjs"
git -C "$MOCK_BRAND_SRC" init -q
git -C "$MOCK_BRAND_SRC" config user.email "test@caelus.local"
git -C "$MOCK_BRAND_SRC" config user.name "Test"
git -C "$MOCK_BRAND_SRC" add .
git -C "$MOCK_BRAND_SRC" commit -qm "init mock brand"

FAKE_HOME2="$TMP_ROOT/home2"
BRAND_TARGET="$TMP_ROOT/sibling-caelus-brand"
mkdir -p "$FAKE_HOME2/.gemini" "$FAKE_HOME2/.codex"
HOME="$FAKE_HOME2" CAELUS_BRAND_REPO="$MOCK_BRAND_SRC" \
  bash "$DEVKIT_DIR/install.sh" --with-brand --brand-dir "$BRAND_TARGET" >/dev/null
HOME="$FAKE_HOME2" bash "$DEVKIT_DIR/install.sh" --with-brand --brand-dir "$BRAND_TARGET" --check >/dev/null
if [[ ! -L "$FAKE_HOME2/.gemini/config/agents/evaluator-subtractor.md" ]]; then
  echo "FAIL: evaluator-subtractor agent symlink missing under --with-brand" >&2
  exit 1
fi
HOME="$FAKE_HOME2" bash "$DEVKIT_DIR/install.sh" --with-brand --brand-dir "$BRAND_TARGET" --uninstall >/dev/null
if [[ ! -d "$BRAND_TARGET/.git" ]]; then
  echo "FAIL: --uninstall must never delete the sibling caelus-brand repository" >&2
  exit 1
fi
echo "  OK: --with-brand clone, skill/agent federation, --check, and safe --uninstall passed"

echo "[5/5] Checking parity against sibling ../caelus_app (if present)..."
SIBLING_APP="$(dirname "$DEVKIT_DIR")/caelus_app"
if [[ -d "$SIBLING_APP/tools/android-preview/scripts" ]]; then
  bash "$DEVKIT_DIR/scripts/sync-from-app.sh" --app-dir "$SIBLING_APP" --check
else
  echo "  SKIP: sibling ../caelus_app not present on this machine"
fi

echo ""
echo "ALL DEVKIT SELF-TESTS PASSED"
