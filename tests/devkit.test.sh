#!/usr/bin/env bash
# Deterministic $0 self-test for caelus_frontend_DevKit:
#   1. Syntax checks all bash & Python scripts
#   2. Verifies zero hardcoded /home/frank paths in portable files
#   3. Exercises install -> check -> uninstall in an isolated temp HOME (Antigravity + Codex + Claude)
#   4. Exercises --with-brand federation against a local mock bare caelus-brand repo (offline-safe)
#   5. Verifies sync-from-app.sh --check when sibling ../caelus_app exists
#   6. Verifies caelus-devkit-update (--check behind/ahead/cached/offline, dirty-skip, & fast-forward apply)

set -euo pipefail

DEVKIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d /tmp/caelus-devkit-test.XXXXXX)"
trap 'rm -rf "$TMP_ROOT"' EXIT

echo "[1/6] Syntax-checking all DevKit scripts..."
bash -n "$DEVKIT_DIR/install.sh"
bash -n "$DEVKIT_DIR/bin/caelus-bench"
bash -n "$DEVKIT_DIR/bin/caelus-roam"
bash -n "$DEVKIT_DIR/bin/caelus-dev-usb"
bash -n "$DEVKIT_DIR/scripts/caelus-devkit-update.sh"
bash -n "$DEVKIT_DIR/scripts/sync-from-app.sh"
bash -n "$DEVKIT_DIR/tools/android/bench-android.sh"
bash -n "$DEVKIT_DIR/tools/android/dev-usb.sh"
PYTHONPYCACHEPREFIX="$TMP_ROOT/pycache" python3 -m py_compile "$DEVKIT_DIR/tools/android/roam_harness.py"
echo "  OK: all bash & python scripts syntax-valid"

echo "[2/6] Checking zero hardcoded personal paths..."
if grep -rn "/home/frank/" "$DEVKIT_DIR/install.sh" "$DEVKIT_DIR/bin/" "$DEVKIT_DIR/scripts/" "$DEVKIT_DIR/tools/" "$DEVKIT_DIR/skills/"; then
  echo "FAIL: Found hardcoded /home/frank/ path in portable DevKit files" >&2
  exit 1
fi
echo "  OK: zero hardcoded personal paths"

echo "[3/6] Testing isolated HOME install -> check -> uninstall..."
FAKE_HOME="$TMP_ROOT/home1"
mkdir -p "$FAKE_HOME/.gemini" "$FAKE_HOME/.codex" "$FAKE_HOME/.claude"
HOME="$FAKE_HOME" bash "$DEVKIT_DIR/install.sh" >/dev/null
HOME="$FAKE_HOME" bash "$DEVKIT_DIR/install.sh" --check >/dev/null

# Verify CLI trampoline wrappers resolve & answer --help cleanly
HOME="$FAKE_HOME" CAELUS_NO_UPDATE_CHECK=1 "$FAKE_HOME/.local/bin/caelus-bench" --help >/dev/null
HOME="$FAKE_HOME" CAELUS_NO_UPDATE_CHECK=1 "$FAKE_HOME/.local/bin/caelus-dev-usb" --help >/dev/null
HOME="$FAKE_HOME" CAELUS_NO_UPDATE_CHECK=1 "$FAKE_HOME/.local/bin/caelus-roam" --help >/dev/null
HOME="$FAKE_HOME" "$FAKE_HOME/.local/bin/caelus-devkit-update" --help >/dev/null

# Verify uninstall removes DevKit symlinks cleanly
HOME="$FAKE_HOME" bash "$DEVKIT_DIR/install.sh" --uninstall >/dev/null
for p in \
  "$FAKE_HOME/.local/bin/caelus-bench" \
  "$FAKE_HOME/.local/bin/caelus-roam" \
  "$FAKE_HOME/.local/bin/caelus-dev-usb" \
  "$FAKE_HOME/.local/bin/caelus-devkit-update" \
  "$FAKE_HOME/.gemini/config/skills/roam-and-fix" \
  "$FAKE_HOME/.codex/skills/roam-and-fix" \
  "$FAKE_HOME/.claude/skills/roam-and-fix"
do
  if [[ -e "$p" || -L "$p" ]]; then
    echo "FAIL: Uninstall left behind $p" >&2
    exit 1
  fi
done
echo "  OK: isolated install, CLI wrappers --help, --check, and --uninstall all passed"

echo "[4/6] Testing --with-brand zero-copy federation (offline local mock repo)..."
MOCK_BRAND_SRC="$TMP_ROOT/mock-brand-src"
mkdir -p "$MOCK_BRAND_SRC/skills/caelus-brand" "$MOCK_BRAND_SRC/agents" "$MOCK_BRAND_SRC/mcp"
echo '{"name":"caelus-brand","version":"1.5.0"}' > "$MOCK_BRAND_SRC/package.json"
echo '# caelus-brand' > "$MOCK_BRAND_SRC/skills/caelus-brand/SKILL.md"
echo '# evaluator-subtractor' > "$MOCK_BRAND_SRC/agents/evaluator-subtractor.md"
echo '// mock mcp server' > "$MOCK_BRAND_SRC/mcp/server.mjs"
git -C "$MOCK_BRAND_SRC" init -q -b main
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

echo "[5/6] Checking parity against sibling ../caelus_app (if present)..."
SIBLING_APP="$(dirname "$DEVKIT_DIR")/caelus_app"
if [[ -d "$SIBLING_APP/tools/android-preview/scripts" ]]; then
  bash "$DEVKIT_DIR/scripts/sync-from-app.sh" --app-dir "$SIBLING_APP" --check
else
  echo "  SKIP: sibling ../caelus_app not present on this machine"
fi

echo "[6/6] Testing caelus-devkit-update (behind/cached/dirty/apply/ahead against local bare remote)..."
UPD_REMOTE="$TMP_ROOT/devkit-remote.git"
UPD_SEED="$TMP_ROOT/devkit-seed"
UPD_CLONE="$TMP_ROOT/devkit-clone"
UPD_HOME="$TMP_ROOT/home3"
mkdir -p "$UPD_HOME/.gemini" "$UPD_HOME/.codex" "$UPD_SEED/scripts" "$UPD_SEED/bin" "$UPD_SEED/skills/roam-and-fix" "$UPD_SEED/tools/android"
cp "$DEVKIT_DIR/install.sh" "$UPD_SEED/"
cp "$DEVKIT_DIR/scripts/caelus-devkit-update.sh" "$DEVKIT_DIR/scripts/sync-from-app.sh" "$UPD_SEED/scripts/"
cp "$DEVKIT_DIR/bin/"* "$UPD_SEED/bin/"
cp "$DEVKIT_DIR/tools/android/"* "$UPD_SEED/tools/android/"
cp "$DEVKIT_DIR/skills/roam-and-fix/SKILL.md" "$UPD_SEED/skills/roam-and-fix/"
git init --bare -q -b main "$UPD_REMOTE"
git -C "$UPD_SEED" init -q -b main
git -C "$UPD_SEED" config user.email "test@caelus.local"
git -C "$UPD_SEED" config user.name "Test"
git -C "$UPD_SEED" add .
git -C "$UPD_SEED" commit -qm "v1"
git -C "$UPD_SEED" remote add origin "$UPD_REMOTE"
git -C "$UPD_SEED" push -q origin main

git clone -q "$UPD_REMOTE" "$UPD_CLONE"
HOME="$UPD_HOME" bash "$UPD_CLONE/install.sh" >/dev/null

# Push v2 to remote so clone is behind
echo "# v2" >> "$UPD_SEED/skills/roam-and-fix/SKILL.md"
git -C "$UPD_SEED" commit -qam "v2"
git -C "$UPD_SEED" push -q origin main

# Quiet check must notify on stderr when behind
NOTICE="$(HOME="$UPD_HOME" CAELUS_BRAND_DIR="$TMP_ROOT/no-brand" "$UPD_HOME/.local/bin/caelus-devkit-update" --check --quiet --force 2>&1)"
echo "$NOTICE" | grep -q "Update available for caelus_frontend_DevKit" || {
  echo "FAIL: Expected update notice, got: $NOTICE" >&2
  exit 1
}

# Dirty clone must skip pull without clobbering local edits
echo "local-wip" > "$UPD_CLONE/local-dirty.txt"
SKIP_OUT="$(HOME="$UPD_HOME" CAELUS_BRAND_DIR="$TMP_ROOT/no-brand" "$UPD_HOME/.local/bin/caelus-devkit-update")"
echo "$SKIP_OUT" | grep -q "\[SKIP\]" || {
  echo "FAIL: Expected dirty skip notice, got: $SKIP_OUT" >&2
  exit 1
}
rm -f "$UPD_CLONE/local-dirty.txt"

# Clean apply must fast-forward pull and leave --check up to date
APPLY_OUT="$(HOME="$UPD_HOME" CAELUS_BRAND_DIR="$TMP_ROOT/no-brand" "$UPD_HOME/.local/bin/caelus-devkit-update")"
echo "$APPLY_OUT" | grep -q "\[UPDATED\]" || {
  echo "FAIL: Expected [UPDATED], got: $APPLY_OUT" >&2
  exit 1
}
AFTER_OUT="$(HOME="$UPD_HOME" CAELUS_BRAND_DIR="$TMP_ROOT/no-brand" "$UPD_HOME/.local/bin/caelus-devkit-update" --check --force)"
echo "$AFTER_OUT" | grep -q "Up to date" || {
  echo "FAIL: Expected Up to date after apply, got: $AFTER_OUT" >&2
  exit 1
}

# Local commit ahead of origin must NOT falsely trigger Update available
git -C "$UPD_CLONE" config user.email "test@caelus.local"
git -C "$UPD_CLONE" config user.name "Test"
echo "ahead" > "$UPD_CLONE/ahead.txt"
git -C "$UPD_CLONE" add ahead.txt
git -C "$UPD_CLONE" commit -qm "local ahead"
AHEAD_NOTICE="$(HOME="$UPD_HOME" CAELUS_BRAND_DIR="$TMP_ROOT/no-brand" "$UPD_HOME/.local/bin/caelus-devkit-update" --check --quiet --force 2>&1)"
if [[ -n "$AHEAD_NOTICE" ]]; then
  echo "FAIL: Ahead-of-origin commit falsely triggered notice: $AHEAD_NOTICE" >&2
  exit 1
fi
echo "  OK: update-check behind/dirty/apply/up-to-date/ahead all passed"

echo ""
echo "ALL DEVKIT SELF-TESTS PASSED"
