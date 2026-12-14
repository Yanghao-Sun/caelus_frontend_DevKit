# Caelus Frontend DevKit

Single unified entrance for Caelus frontend & mobile engineers to adopt Frank's latest live-testing, performance-benchmarking, and UI craft practices — with zero duplicated config and zero MCP overhead.

## What's Inside

| Surface | Path | Purpose |
| :--- | :--- | :--- |
| **Live QA Skill** | `skills/roam-and-fix/SKILL.md` | Dual-lens live app roaming (rational user + chaotic mis-touch/interrupts), atomic screenshot hygiene, `FLAG_SECURE` awareness, root-cause fixes, and live replay |
| **Android Benchmark** | `tools/android/bench-android.sh` (`caelus-bench`) | Orthogonal **Matrix A** (pure performance: frame pacing, idle CPU/FPS, PSS, input latency, cold start TTID) + **Matrix B** (visual pixel diff, `0 Hz` Hardware & spring settle gates) |
| **Android Roam Harness** | `tools/android/roam_harness.py` (`caelus-roam`) | Deterministic Android UI roam driver with `--suite prod` (zero-FLOW, side-effect-free for production `apps/mobile/` APKs), `--suite full` (Preview), atomic PIL-verified screenshots, `gfxinfo`, and `logcat` 0-error gate |
| **USB Hot-Reload** | `tools/android/dev-usb.sh` (`caelus-dev-usb`) | Zero-reinstall Metro-over-USB loop for Android dev shells (bypasses OriginOS/vivo/iQOO `PackageInstaller` prompts) |
| **Update Checker** | `scripts/caelus-devkit-update.sh` (`caelus-devkit-update`) | Cached (4h TTL, 2s timeout, offline-safe) version check triggered automatically by CLI wrappers & `roam-and-fix` Step 0, plus 1-command fast-forward update for DevKit + sibling `caelus-brand` |
| **Brand Federation (Optional)** | `./install.sh --with-brand` | Unified entrance to the physically separate [`caelus-brand`](https://github.com/Yanghao-Sun/caelus-brand) repo (never copied here) — clones/pulls sibling `../caelus-brand`, links its `caelus-brand` skill & `evaluator-subtractor` agent, and prints its MCP wiring |

## Quick Start (30 Seconds)

```bash
git clone https://github.com/Yanghao-Sun/caelus_frontend_DevKit.git
cd caelus_frontend_DevKit

# Core DevKit (roam-and-fix skill + Android CLI tools):
./install.sh

# Full unified entrance (DevKit + standalone caelus-brand federation):
./install.sh --with-brand

# Verify symlinks & host prerequisites (adb, python3, Pillow, node):
./install.sh --check
```

`install.sh` creates **symlinks** (never hidden copies) into `~/.local/bin/` and your detected AI agent roots (`~/.gemini/config/`, `~/.codex/`, `~/.claude/`).

## Staying Updated (Automatic Check + 1-Command Update)

Every time you run `caelus-bench`, `caelus-roam`, `caelus-dev-usb`, or launch the `roam-and-fix` skill, DevKit runs a lightweight cached version check (`caelus-devkit-update --check`, 4-hour local cache, 2s network cap, silent no-op offline) against GitHub for both `caelus_frontend_DevKit` and sibling `caelus-brand`.

When a newer version is available, it prints a 1-line notice without mutating files mid-run. Update anytime with:

```bash
caelus-devkit-update
```

Because everything is symlinked, skills and CLI commands pick up updates immediately. Set `CAELUS_NO_UPDATE_CHECK=1` to suppress checks in CI scripts.

## Daily Android Commands (Production `apps/mobile/` APK)

```bash
# 1. Production-safe live roam (zero FLOW drawer, zero live chat sends or hardware toggles)
caelus-roam --suite prod --pkg <your.android.pkg> --out /tmp/caelus-roam/prod

# 2. Orthogonal Matrix A / B real-device benchmark on a production APK
caelus-bench --no-flow --pkg <your.android.pkg> --hw-idle-gate --label prod-check

# 3. Release APK Cold Start TTID (5x symmetrically ART-normalized) + 0 Hz idle gate
caelus-bench --no-flow --pkg <your.android.pkg> --cold-start --hw-idle-gate --label release-check

# 4. Fast USB Metro hot-reload on vivo/iQOO without APK reinstall prompts
caelus-dev-usb --project /path/to/caelus_app/apps/mobile --pkg <your.dev.pkg> --reload
```

For Frank's Preview APK (`cn.caelusagent.preview.dev`), omit `--no-flow` and run `--suite full` to include `FLOW` drawer stress probes (`Huge 40`, `L01_PREP`, `MP-3` mid-fold, `L04` `FLAG_SECURE`).

## Why Plain CLI + `SKILL.md` (No MCP Server Here)?

- `roam-and-fix`, `caelus-bench`, `caelus-roam`, and `caelus-dev-usb` are shell/Python workflows that agents already invoke cleanly via bash + `SKILL.md` with zero background daemon or serialization overhead.
- **`caelus-brand`** stays a physically separate standalone repo with its own `mcp/server.mjs` (because token/spec/audit queries genuinely benefit from typed MCP calls). `--with-brand` unifies the installation entrance without coupling the two repositories.

## Maintainer Sync (`caelus_app` Parity Gate)

```bash
# Sync latest Android harnesses from sibling ../caelus_app into tools/android/
./scripts/sync-from-app.sh

# Verify zero drift + run self-tests
./scripts/sync-from-app.sh --check
./tests/devkit.test.sh
```
