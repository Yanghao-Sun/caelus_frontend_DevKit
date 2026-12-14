---
name: roam-and-fix
description: Explore any live running application like a meticulous hands-on tech reviewer—physically exercising every reachable screen, control, and edge state through both rational goal-driven use and chaotic mis-touch/interrupt play—correlate symptoms with logs and source, apply the smallest authorized root-cause repairs, and replay live to prove recovery.
---

# Roam and Fix

Use this skill whenever the user asks to roam, explore, play-test, stress-check, or dynamically debug a running application (`Web`, `Mobile`, `Desktop`, or `CLI/API`).

## Core Mental Model: The Hardcore Tech Reviewer

Never assume a screen or button works because the code compiles or unit tests pass. Operate the live app like a rigorous tech reviewer who refuses to sign off until every reachable control has been physically pressed through **two human lenses**:

1. **Lens 1 — Rational Goal-Driven User:** Walk through every reachable feature, tab, sheet, modal, form, setting, and degraded/empty/offline state to see whether real user tasks succeed smoothly *and* make common sense (catching both technical errors and illogical UX dead ends, confusing copy, or contradictory states).
2. **Lens 2 — Playful / Chaotic / Mis-Touch User:** Deliberately behave like an unpredictable human—rapid multi-taps, spamming toggles/notifications, **mid-flight interrupts** (dragging a drawer/sheet/slider halfway then flicking away or hitting Back, releasing hold-actions early, canceling mid-stream), **gesture clashes** (scrolling vertically across horizontal sliders or rotary dials), rapid theme/locale flips, empty/invalid inputs, and extreme/crowded datasets.

**Equivalence-Class Exhaustiveness:** Physically exercise every unique screen, control archetype, mode, state branch, and interrupt path inside the authorized playground—without wasting time clicking 40 identical rows one by one (on a 40-item list, test each unique item archetype plus full-list scroll/clash stress).

---

## Workflow

### 0. Optional Version Check (Non-Blocking)

If `caelus-devkit-update` is available on `PATH`, run `caelus-devkit-update --check` once at the start of the session to check whether a newer `roam-and-fix` skill or harness version is available on GitHub (4-hour local cache, 2s timeout, silent offline fail-open). Never auto-pull dirty repos or block offline work—if an update is available, surface the 1-line notice (`Run: caelus-devkit-update`) to the user and proceed.

### 1. Orient First & Lock the Scope Fence (Before Pressing Anything)

Always inspect the active workspace's own front door **first** (`AGENTS.md`, `README`, git branch/revision, active process/runtime, and target surface) so in-scope vs. out-of-scope boundaries come from ground truth rather than guesswork.

Derive and keep an explicit **Scope Fence**:
- **In-Scope Playground:** target repo, active branch, live surface (`Web` | `Mobile` | `Desktop` | `CLI`), safe local/sandbox states, and authorized repair class.
- **Out-of-Scope Red Lines:** frozen/other branches, sibling repos, real external/production writes, financial/payment/credential/account-deletion actions, unapproved physical hardware actuation, OS/package reinstalls forbidden by repo rules, and architecture/contract changes owned elsewhere.

**Risk-Proportional Gate:**
- **Local sandbox / preview app + clear user intent + zero external/physical side effects:** State the derived Scope Fence briefly (if pausing) or proceed straight into safe roaming when the user already authorized a roam/repair run.
- **Ambiguous target, missing authorization for mutations, or any external/physical/destructive/cross-repo blast radius:** Present a short proposed Scope Fence & Experience Contract and wait for explicit approval before roaming or mutating.
- **Dry run vs. Repair run:** Respect explicit dry-run requests (roam, correlate, report, stop before edits). In a repair run, fix verified in-scope defects in a bounded sweep unless a finding crosses out-of-scope or product-owner boundaries.

### 2. Inspect Through the Real Live Surface (Surface-Agnostic)

Use the real visible user surface—never substitute unit tests, mental simulation, or headless scraping for actual user interaction:
- **Web:** Visible browser automation (e.g., browser subagent / Playwright non-headless) + browser console/network/server logs.
- **Mobile (Android / iOS):** Connected device or emulator (`adb` / `uiautomator` / `screencap` / `dumpsys gfxinfo` / `logcat` / Metro or native logs), obeying repo reload rules (e.g., hot reload instead of forced APK reinstall).
- **Desktop / CLI:** Real visible window or live PTY/API surface + stdout/stderr/system logs.

**Harness & Capture Hygiene (Non-Negotiable):**
- **Atomic Media Capture & Zero Premature Reads:** Write screenshots/media to a `.tmp` path, verify non-empty decoded integrity (full decode/EOF, never raw zero-byte or truncated streams), then atomically rename (`os.replace`) into place. **Never** inspect (`read_file`) media files generated by a still-`RUNNING` background capture task—reading a half-written PNG can permanently poison model history with `INVALID_MEDIA`.
- **OS Secure-Window Awareness (`FLAG_SECURE`):** Recognize `0 B` captures while a password/secure IME or OS privacy window is focused as expected OS screenshot blocking rather than an app crash; verify keyboard inset on a non-secure input or via accessibility bounds instead of blindly retrying.
- **Deterministic Selectors, Reusable Harness & Motion Telemetry:** Prefer `testID`/exact-match/region-bounded lookups over loose substring matches (which mis-tap headers or hide buttons). Reuse or extract a small repo-local roam driver instead of rewriting fragile one-off scripts every sweep, and pair screenshots with frame/idle telemetry (`dumpsys gfxinfo`, profiler, console/logcat) since sampled stills alone cannot prove smooth frame pacing or `0 Hz` idle hygiene.

### 3. Build a Live Coverage Map & Execute the Dual-Mindset Roam

Before finishing, systematically walk and record coverage across:
1. **Primary Navigation & Core Journeys:** Every tab, drawer, modal, sheet, onboarding/setup flow, and settings sub-page.
2. **Every Unique Control Archetype:** Switches, segmented controls, pills, sliders, rotary dials, steppers, hold-to-confirm buttons, text inputs, pickers, overlays, and banners.
3. **Truthful State Transitions:** Ready, active/loading/streaming, empty (`0`), single (`1`), crowded (`N`), extreme long text, disabled/read-only, offline/remote/degraded, error/recovery, reduced-motion, and theme/locale toggles.
4. **Chaotic Interrupt & Clash Matrix:** Rapid repeated taps, Back-button / backdrop / swipe-to-dismiss mid-transition, vertical scroll vs. horizontal drag clash, modal-over-modal or keyboard-over-nav overlap, and return-after-idle.

Capture fresh accessibility trees, screenshots, and live logs (`logcat`, console, crash/ANR/RedBox/warning streams) continuously as evidence.

### 4. Correlate Symptoms to Root Cause & Bucket Findings

Treat what the screen shows as **evidence**, never final diagnosis. Cross-check every anomaly against live logs, frame/CPU telemetry, and owning source code to classify it cleanly:

1. **Hard Defects (Fix inside scope):** Crashes, RedBoxes, freezes/ANRs, dead/unresponsive controls, gesture clashes, stuck modals/sheets, state corruption, leaked timers/loops, severe visual clipping/overlap.
2. **UX / Logic Friction (Illogical behavior):** Confusing dead ends, missing feedback, contradictory status copy, awkward flows. Fix unmistakable local glitches cleanly; **flag genuine product/design trade-offs** for the user instead of silently redesigning product intent.
3. **Environment / Harness Artifacts:** Clearly distinguish debug-shell overhead or missing local prerequisites from real product bugs (verify with a control check when in doubt).
4. **Intentional Constraints / Out-of-Scope:** Never break deliberate safety gates, offline honesty, or upstream contracts to force a convenient interaction.

### 5. Apply Smallest Root-Cause Repairs & Replay Live

For each authorized defect:
- Make the **smallest, root-cause change** in the owning layer that fixes the general class of bug (never hardcode for one test tap, silence errors, fake state, or weaken safety invariants).
- Run the repo's deterministic test/typecheck/lint gates.
- **Reload or relaunch the exact running artifact** (confirming fresh bytes loaded) and **replay the exact broken path plus its nearest adjacent & interrupt states live** on the real surface to prove recovery.

### 6. Human-in-the-Loop Checkpoints & Honest Final Report

Pause for the user only when evidence requires human senses or consent (physical hardware action, audio/haptic feel, OS/login permission dialog, or an unresolved product/taste decision).

End every roam with a concise, factual report containing:
- **Runtime Identity & Scope Fence:** repo, branch/commit, running build/process, and what stayed out-of-scope.
- **Coverage Map:** every surface, control archetype, state, and chaotic stress probe physically exercised.
- **Defects Fixed & Replayed:** observed symptom → correlated root cause → exact files changed → live replay proof & test results.
- **UX / Logic Friction Flagged:** any illogical UX moments or product trade-offs left for the user's call.
- **Remaining Claim Limits / Blockers:** what could not be verified (e.g., release-build cold start, physical hardware, or out-of-scope layers).
