#!/usr/bin/env bash
# Caelus Frontend DevKit — Fast Cached Version Check & 1-Command Updater
#
# Usage:
#   caelus-devkit-update             Fast-forward pull DevKit (+ sibling caelus-brand if clean)
#   caelus-devkit-update --check     Check if DevKit (+ sibling caelus-brand) is behind origin
#   caelus-devkit-update --check --quiet   Print ONLY if an update is available (used by CLI wrappers)
#   caelus-devkit-update --check --force   Bypass 4-hour cache and query origin now (2s timeout)
#
# Environment variables:
#   CAELUS_NO_UPDATE_CHECK=1         Disable automatic update checks (CI / offline scripts)
#   CAELUS_UPDATE_CHECK_TTL=14400    Cache TTL in seconds (default: 4 hours)
#   CAELUS_BRAND_DIR=<dir>           Custom sibling caelus-brand repo path

set -euo pipefail

# Pure-bash symlink-resolving path lookup (macOS + Linux, 0 subprocesses)
SRC="${BASH_SOURCE[0]}"
while [[ -L "$SRC" ]]; do
  DIR="$(cd -P "$(dirname "$SRC")" && pwd)"
  SRC="$(readlink "$SRC")"
  [[ "$SRC" != /* ]] && SRC="$DIR/$SRC"
done
SCRIPT_DIR="$(cd -P "$(dirname "$SRC")" && pwd)"
DEVKIT_DIR="$(cd -P "$SCRIPT_DIR/.." && pwd)"
BRAND_DIR="${CAELUS_BRAND_DIR:-$(dirname "$DEVKIT_DIR")/caelus-brand}"

MODE="update"
QUIET=0
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE="check"; shift ;;
    --quiet) QUIET=1; shift ;;
    --force) FORCE=1; shift ;;
    --brand-dir) BRAND_DIR="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,13p' "$0"
      exit 0
      ;;
    *) echo "ERROR: Unknown option: $1" >&2; exit 2 ;;
  esac
done

CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/caelus-devkit"
CACHE_FILE="$CACHE_DIR/update-check.json"
TTL_SECS="${CAELUS_UPDATE_CHECK_TTL:-14400}"

if [[ "$MODE" == "check" ]]; then
  if [[ "${CAELUS_NO_UPDATE_CHECK:-0}" == "1" ]]; then
    exit 0
  fi

  python3 - "$DEVKIT_DIR" "$BRAND_DIR" "$CACHE_FILE" "$TTL_SECS" "$FORCE" "$QUIET" <<'PY' || true
import json
import os
import subprocess
import sys
import time

devkit_dir, brand_dir, cache_file, ttl_raw, force_raw, quiet_raw = sys.argv[1:7]
ttl = int(ttl_raw)
force = force_raw == "1"
quiet = quiet_raw == "1"
now = int(time.time())

def git(repo, *args, timeout=2.0):
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_ASKPASS="true")
    return subprocess.run(
        ["git", "-C", repo, *args],
        capture_output=True,
        text=True,
        timeout=timeout,
        env=env,
    )

def load_cache():
    try:
        with open(cache_file, "r", encoding="utf-8") as f:
            data = json.load(f)
            return data if isinstance(data, dict) else {}
    except Exception:
        return {}

def save_cache(data):
    try:
        os.makedirs(os.path.dirname(cache_file), exist_ok=True)
        tmp = f"{cache_file}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, indent=2)
        os.replace(tmp, cache_file)
    except Exception:
        pass

def check_repo(name, repo_dir, cache):
    if not os.path.isdir(os.path.join(repo_dir, ".git")):
        return None
    try:
        head = git(repo_dir, "rev-parse", "HEAD", timeout=1.5).stdout.strip()
        if not head:
            return None
        branch = git(repo_dir, "symbolic-ref", "--short", "HEAD", timeout=1.5).stdout.strip() or "main"
    except Exception:
        return None

    key = os.path.realpath(repo_dir)
    entry = cache.get(key) if isinstance(cache.get(key), dict) else None
    remote_sha = None
    cache_fresh = (
        not force
        and entry is not None
        and entry.get("branch") == branch
        and (now - int(entry.get("checked_at", 0))) < ttl
        and isinstance(entry.get("remote_sha"), str)
        and len(entry.get("remote_sha")) >= 7
    )

    if cache_fresh:
        remote_sha = entry["remote_sha"]
    else:
        try:
            res = git(repo_dir, "ls-remote", "--heads", "origin", branch, timeout=2.0)
            if res.returncode == 0 and res.stdout.strip():
                remote_sha = res.stdout.strip().splitlines()[0].split()[0]
                cache[key] = {
                    "name": name,
                    "branch": branch,
                    "remote_sha": remote_sha,
                    "checked_at": now,
                }
        except Exception:
            # Offline or timeout: silently fail open
            return {"name": name, "status": "offline", "local": head[:7]}

    if not remote_sha:
        return {"name": name, "status": "offline", "local": head[:7]}

    if remote_sha == head:
        return {"name": name, "status": "current", "local": head[:7]}

    # Avoid false "update available" when local HEAD is ahead of origin
    try:
        anc = git(repo_dir, "merge-base", "--is-ancestor", remote_sha, head, timeout=1.5)
        if anc.returncode == 0:
            return {"name": name, "status": "ahead", "local": head[:7], "remote": remote_sha[:7]}
    except Exception:
        pass

    return {"name": name, "status": "behind", "local": head[:7], "remote": remote_sha[:7]}

cache = load_cache()
before = json.dumps(cache, sort_keys=True)

results = []
r_dev = check_repo("caelus_frontend_DevKit", devkit_dir, cache)
if r_dev:
    results.append(r_dev)
r_brand = check_repo("caelus-brand", brand_dir, cache)
if r_brand:
    results.append(r_brand)

if json.dumps(cache, sort_keys=True) != before:
    save_cache(cache)

behind = [r for r in results if r["status"] == "behind"]
if behind:
    stream = sys.stderr if quiet else sys.stdout
    for r in behind:
        print(
            f"[caelus-devkit] Update available for {r['name']} ({r['local']} -> {r['remote']}). "
            f"Run: caelus-devkit-update",
            file=stream,
        )
elif not quiet:
    parts = []
    for r in results:
        if r["status"] == "current":
            parts.append(f"{r['name']}@{r['local']}")
        elif r["status"] == "ahead":
            parts.append(f"{r['name']}@{r['local']} (ahead of origin)")
        else:
            parts.append(f"{r['name']}@{r['local']} (offline)")
    if parts:
        print("[caelus-devkit] Up to date: " + " · ".join(parts))
PY
  exit 0
fi

# Apply mode: safe fast-forward pull for DevKit (+ sibling caelus-brand if present and clean)
update_repo() {
  local name="$1"
  local dir="$2"
  if [[ ! -d "$dir/.git" ]]; then
    return 0
  fi
  if [[ -n "$(git -C "$dir" status --porcelain 2>/dev/null || true)" ]]; then
    echo "  [SKIP]    $name ($dir) has uncommitted local edits; commit or stash first."
    return 0
  fi
  local before after
  before="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  echo "  Updating $name ($dir)..."
  if GIT_TERMINAL_PROMPT=0 git -C "$dir" pull --ff-only; then
    after="$(git -C "$dir" rev-parse --short HEAD 2>/dev/null || echo unknown)"
    if [[ "$before" == "$after" ]]; then
      echo "  [OK]      $name already up to date ($after)"
    else
      echo "  [UPDATED] $name ($before -> $after)"
    fi
  else
    echo "  [WARN]    Fast-forward pull failed for $name (offline or diverged branch)." >&2
    return 1
  fi
}

echo "=== Updating Caelus Frontend DevKit ==="
update_repo "caelus_frontend_DevKit" "$DEVKIT_DIR"

if [[ -d "$BRAND_DIR/.git" ]]; then
  update_repo "caelus-brand" "$BRAND_DIR"
fi

# Clear cached remote SHAs so the next --check reflects the newly pulled HEAD immediately
rm -f "$CACHE_FILE"

echo ""
echo "=== Re-verifying Installation ==="
if [[ -d "$BRAND_DIR/skills/caelus-brand" ]] && (
  [[ -L "$HOME/.gemini/config/skills/caelus-brand" ]] ||
  [[ -L "$HOME/.gemini/config/plugins/caelus-ecosystem/skills/caelus-brand" ]] ||
  [[ -L "$HOME/.codex/skills/caelus-brand" ]] ||
  [[ -L "$HOME/.claude/skills/caelus-brand" ]]
); then
  bash "$DEVKIT_DIR/install.sh" --brand-dir "$BRAND_DIR" --check
else
  bash "$DEVKIT_DIR/install.sh" --check
fi
