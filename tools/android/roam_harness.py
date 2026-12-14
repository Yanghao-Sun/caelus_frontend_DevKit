#!/usr/bin/env python3
"""
Reusable Android Live Roam & Fix Harness for Caelus Preview (`cn.caelusagent.preview.dev`).

Enforces roam-and-fix Capture Hygiene & Harness Reliability invariants:
  1. Atomic screenshot writes (`*.tmp` -> PIL decode/EOF validation -> `os.replace`) so no reader
     ever observes a zero-byte or truncated PNG.
  2. Explicit Android `FLAG_SECURE` detection on secure password/IME windows (logs cleanly instead
     of blindly retrying or crashing).
  3. Exact-first & region-bounded UI tree lookups + automatic React Native RedBox detection.
  4. Resolution-adaptive scaling (base 1080x2408 grid -> works across iQOO V2353A & vivo Y33s).
  5. Live HWUI `dumpsys gfxinfo` frame-pacing & `0 Hz` idle telemetry alongside `logcat` error gates.

Usage:
  python3 tools/android-preview/scripts/roam_harness.py --suite full --reload
  python3 tools/android-preview/scripts/roam_harness.py --suite prod --pkg <your.android.pkg>
  python3 tools/android-preview/scripts/roam_harness.py --suite smoke --out /tmp/caelus-roam/smoke
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field
from pathlib import Path
from typing import Optional

from PIL import Image

SCRIPT_DIR = Path(__file__).resolve().parent
DEV_USB_SCRIPT = SCRIPT_DIR / "dev-usb.sh"
DEFAULT_PKG = "cn.caelusagent.preview.dev"
REDBOX_TOKENS = (
    "Render Error",
    "Unhandled JS",
    "TypeError:",
    "ReferenceError:",
    "Invariant Violation",
    "SyntaxError:",
)
LOGCAT_TAGS = (
    "ReactNativeJS",
    "AndroidRuntime",
    "FATAL",
    "ANR ",
    "ExceptionsManager",
)
LOGCAT_ERR_TOKENS = (
    "Error",
    "Exception",
    "FATAL",
    "ANR",
    "TypeError",
    "ReferenceError",
    "processFontVariant",
    "Invariant Violation",
)


FLOW_DRAWER_SENTINELS = (
    "V3 主干演示",
    "V3 Master Demo",
    "隐藏 FLOW 标签",
    "Hide FLOW tab",
    "性能自适应档位",
    "Adaptive Perf Tier",
)


def detect_secure_window_from_dumpsys(dumpsys_text: str, keyboard_open: bool = False) -> bool:
    """Detect active visible FLAG_SECURE / OEM safe-IME windows across AOSP & OriginOS Android 12-15.

    Android WindowManager `LayoutParams.flagsToString()` strips the `FLAG_` prefix and prints
    `fl=... SECURE ...` on Android 12-15 / OriginOS, while legacy builds may print `FLAG_SECURE`.
    Only surface-backed / visible windows count so hidden background windows never trigger false hits.
    """
    blocks = re.split(r"(?=\bWindow #\d+\b)", dumpsys_text or "")
    for block in blocks:
        if not block.strip():
            continue
        is_visible = (
            "mHasSurface=true" in block
            or "mViewVisibility=0x0" in block
            or "isReadyForDisplay()=true" in block
        )
        if not is_visible:
            continue
        if re.search(r"\b(?:FLAG_)?SECURE\b", block) or "isSecure=true" in block:
            return True
        if keyboard_open:
            low = block.lower()
            if any(tok in low for tok in ("secime", "safeime", "safekeyboard", "secureinputmethod")):
                return True
    return False


def resolve_adb() -> str:
    candidates = [
        os.environ.get("ADB"),
        shutil.which("adb"),
        os.path.join(os.environ.get("ANDROID_HOME", ""), "platform-tools", "adb")
        if os.environ.get("ANDROID_HOME")
        else None,
        os.path.join(os.environ.get("ANDROID_SDK_ROOT", ""), "platform-tools", "adb")
        if os.environ.get("ANDROID_SDK_ROOT")
        else None,
        str(Path.home() / "Library/Android/sdk/platform-tools/adb"),
        str(Path.home() / "Android/Sdk/platform-tools/adb"),
        str(Path.home() / ".local/android-toolchain/sdk/platform-tools/adb"),
    ]
    for cand in candidates:
        if cand and os.access(cand, os.X_OK):
            return cand
    raise RuntimeError("adb binary not found (set ADB or ANDROID_HOME, or install Android platform-tools)")


@dataclass
class CaptureRecord:
    name: str
    status: str  # "ok" | "secure_window_blocked"
    path: Optional[str] = None
    bytes: int = 0
    size: Optional[list[int]] = None


@dataclass
class GfxMetrics:
    label: str
    total_frames: int = 0
    janky_frames: int = 0
    janky_pct: float = 0.0
    p50_ms: Optional[int] = None
    p90_ms: Optional[int] = None
    p95_ms: Optional[int] = None
    p99_ms: Optional[int] = None


@dataclass
class RoamDriver:
    out_dir: Path
    pkg: str = DEFAULT_PKG
    adb: str = field(default_factory=resolve_adb)
    screen_w: int = 1080
    screen_h: int = 2408
    density_dpi: int = 480
    model: str = "unknown"
    android_ver: str = "unknown"
    captures: list[CaptureRecord] = field(default_factory=list)
    gfx_samples: list[GfxMetrics] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)

    def __post_init__(self) -> None:
        self.out_dir.mkdir(parents=True, exist_ok=True)
        for existing in self.out_dir.iterdir():
            if existing.is_file():
                existing.unlink()
        self._probe_device()

    def sh(self, *args: str, check: bool = True, timeout: int = 15) -> str:
        res = subprocess.run(
            [self.adb, *args],
            capture_output=True,
            text=True,
            check=check,
            timeout=timeout,
        )
        return res.stdout

    def _probe_device(self) -> None:
        self.model = self.sh("shell", "getprop", "ro.product.model", check=False).strip() or "unknown"
        self.android_ver = (
            self.sh("shell", "getprop", "ro.build.version.release", check=False).strip() or "unknown"
        )
        wm = self.sh("shell", "wm", "size", check=False)
        m = re.search(r"(\d+)x(\d+)", wm)
        if m:
            self.screen_w, self.screen_h = int(m.group(1)), int(m.group(2))
        dens = self.sh("shell", "wm", "density", check=False)
        dm = re.search(r"(\d+)", dens)
        if dm:
            self.density_dpi = int(dm.group(1))
        print(
            f"[DEVICE] {self.model} Android {self.android_ver} | "
            f"{self.screen_w}x{self.screen_h} @ {self.density_dpi}dpi"
        )

    def sx(self, x_1080: float) -> int:
        return int(round(x_1080 * self.screen_w / 1080.0))

    def sy(self, y_2408: float) -> int:
        return int(round(y_2408 * self.screen_h / 2408.0))

    def reload_dev_shell(self, project_dir: Optional[Path] = None) -> None:
        target_proj = project_dir
        if target_proj is None:
            for cand in (
                SCRIPT_DIR.parent,
                Path.cwd(),
                Path.cwd() / "apps/mobile",
                Path.cwd() / "tools/android-preview",
            ):
                if (cand / "app.json").exists():
                    target_proj = cand
                    break
        if target_proj is None:
            raise RuntimeError("Could not infer Expo project directory for --reload; pass --project <dir>.")
        print(f"[RELOAD] Reloading {self.pkg} via USB Metro ({target_proj})...")
        subprocess.run(
            [
                str(DEV_USB_SCRIPT),
                "--project",
                str(target_proj),
                "--pkg",
                self.pkg,
                "--reload",
            ],
            check=True,
            timeout=60,
        )
        self.wait_for_app_ready(timeout_s=20.0)

    def wait_for_app_ready(self, timeout_s: float = 20.0) -> None:
        deadline = time.time() + timeout_s
        while time.time() < deadline:
            tree = self.dump("wait_ready", retries=1)
            if self.find_sub(
                tree,
                "账号与家",
                "Account",
                "Open flowchart demo",
                "FLOW",
                "对「",
                "和 Caelus",
                "Ask Caelus",
                "Message ",
            ):
                time.sleep(0.9)
                return
            time.sleep(0.9)
        raise RuntimeError(f"Caelus main shell did not mount within {timeout_s:.0f}s")

    def top_activity(self) -> str:
        out = self.sh("shell", "dumpsys", "activity", "activities", check=False, timeout=10)
        for ln in out.splitlines():
            if "topResumedActivity=" in ln:
                return ln.strip()
        return "unknown"

    def assert_foreground(self, context: str = "") -> None:
        top = self.top_activity()
        if self.pkg not in top:
            raise AssertionError(f"App not in foreground ({context}): {top}")

    def is_secure_window_active(self) -> bool:
        out = self.sh("shell", "dumpsys", "window", "windows", check=False, timeout=10)
        return detect_secure_window_from_dumpsys(out, keyboard_open=self.is_keyboard_open())

    def cap(self, name: str, *, allow_secure: bool = False, retries: int = 3) -> Optional[Path]:
        final_path = self.out_dir / f"{name}.png"
        tmp_path = self.out_dir / f"{name}.png.tmp"
        last_err: Optional[Exception] = None
        for attempt in range(retries):
            try:
                with open(tmp_path, "wb") as f:
                    subprocess.run(
                        [self.adb, "exec-out", "screencap", "-p"],
                        stdout=f,
                        check=True,
                        timeout=15,
                    )
                sz = tmp_path.stat().st_size if tmp_path.exists() else 0
                if sz == 0:
                    if allow_secure and self.is_secure_window_active():
                        tmp_path.unlink(missing_ok=True)
                        rec = CaptureRecord(name=name, status="secure_window_blocked", bytes=0)
                        self.captures.append(rec)
                        self.notes.append(f"{name}: FLAG_SECURE blocked screencap (expected OS privacy gate)")
                        print(f"  [CAP SECURE] {name}: 0B blocked by OS FLAG_SECURE (expected)")
                        return None
                    raise RuntimeError("screencap returned 0B")
                if sz < 10_000:
                    raise RuntimeError(f"screencap suspiciously small ({sz}B)")
                with Image.open(tmp_path) as im:
                    im.load()
                    dims = [im.size[0], im.size[1]]
                os.replace(tmp_path, final_path)
                self.captures.append(
                    CaptureRecord(name=name, status="ok", path=str(final_path), bytes=sz, size=dims)
                )
                print(f"  [CAP] {name}.png ({sz // 1024}KB {dims[0]}x{dims[1]})")
                return final_path
            except Exception as exc:
                last_err = exc
                tmp_path.unlink(missing_ok=True)
                time.sleep(0.3)
        raise RuntimeError(f"Atomic capture failed for {name}: {last_err}")

    def tap(self, x: float, y: float, wait: float = 0.65, label: str = "", scaled: bool = False) -> None:
        px = self.sx(x) if scaled else int(round(x))
        py = self.sy(y) if scaled else int(round(y))
        self.sh("shell", "input", "tap", str(px), str(py))
        if wait > 0:
            time.sleep(wait)
        if label:
            print(f"  [TAP] {label} @ ({px},{py})")

    def swipe(
        self,
        x1: float,
        y1: float,
        x2: float,
        y2: float,
        dur_ms: int = 240,
        wait: float = 0.35,
        label: str = "",
        scaled: bool = False,
    ) -> None:
        ax1, ay1 = (self.sx(x1), self.sy(y1)) if scaled else (int(round(x1)), int(round(y1)))
        ax2, ay2 = (self.sx(x2), self.sy(y2)) if scaled else (int(round(x2)), int(round(y2)))
        self.sh("shell", "input", "swipe", str(ax1), str(ay1), str(ax2), str(ay2), str(int(dur_ms)))
        if wait > 0:
            time.sleep(wait)
        if label:
            print(f"  [SWIPE] {label} ({ax1},{ay1})->({ax2},{ay2})")

    def back(self, wait: float = 0.7, label: str = "Hardware BACK") -> str:
        self.sh("shell", "input", "keyevent", "4")
        if wait > 0:
            time.sleep(wait)
        top = self.top_activity()
        parts = top.split()
        short = parts[2] if len(parts) > 2 else top
        print(f"  [BACK] {label} -> {short}")
        return top

    def is_keyboard_open(self) -> bool:
        out = self.sh("shell", "dumpsys", "input_method", check=False, timeout=8)
        return "mInputShown=true" in out

    def dismiss_keyboard_if_open(self, wait: float = 0.55) -> bool:
        if self.is_keyboard_open():
            self.back(wait, "Dismiss soft keyboard")
            return True
        return False

    def input_text(self, ascii_text: str, wait: float = 0.4) -> None:
        encoded = ascii_text.replace(" ", "%s")
        self.sh("shell", "input", "text", encoded)
        if wait > 0:
            time.sleep(wait)

    def long_press(
        self,
        x: float,
        y: float,
        dur_ms: int = 900,
        wait: float = 0.75,
        label: str = "",
        scaled: bool = False,
    ) -> None:
        px = self.sx(x) if scaled else int(round(x))
        py = self.sy(y) if scaled else int(round(y))
        self.sh("shell", "input", "swipe", str(px), str(py), str(px), str(py), str(int(dur_ms)))
        if wait > 0:
            time.sleep(wait)
        if label:
            print(f"  [LONG-PRESS] {label} @ ({px},{py}) {dur_ms}ms")

    def dump(self, tag: str, retries: int = 2) -> Optional[ET.ElementTree]:
        remote = "/sdcard/caelus_roam_tree.xml"
        local = self.out_dir / f"{tag}.xml"
        for _ in range(retries):
            try:
                self.sh("shell", "rm", "-f", remote, check=False, timeout=5)
                res = self.sh("shell", "uiautomator", "dump", remote, check=False, timeout=12)
                if "dumped to" in res:
                    self.sh("pull", remote, str(local), check=False, timeout=6)
                    if local.exists() and local.stat().st_size > 100:
                        tree = ET.parse(local)
                        for node in tree.iter("node"):
                            txt = node.attrib.get("text") or ""
                            if any(tok in txt for tok in REDBOX_TOKENS):
                                self.cap(f"REDBOX_{tag}")
                                raise RuntimeError(f"React Native RedBox detected at {tag}: {txt}")
                        return tree
            except subprocess.TimeoutExpired:
                print(f"  [WARN] uiautomator dump timed out on {tag}; retrying...")
            except ET.ParseError:
                print(f"  [WARN] uiautomator XML parse failed on {tag}; retrying...")
            time.sleep(0.3)
        return None

    @staticmethod
    def _parse_bounds(bounds: str) -> Optional[tuple[int, int, int, int]]:
        m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", bounds or "")
        if not m:
            return None
        x1, y1, x2, y2 = map(int, m.groups())
        if x2 <= x1 + 2 or y2 <= y1 + 2:
            return None
        return x1, y1, x2, y2

    def find_exact(
        self,
        tree: Optional[ET.ElementTree],
        *targets: str,
        min_y: int = 0,
        max_y: Optional[int] = None,
    ) -> Optional[tuple[int, int, str]]:
        if not tree:
            return None
        hi = max_y if max_y is not None else self.screen_h
        for node in tree.iter("node"):
            t = (node.attrib.get("text") or "").strip()
            d = (node.attrib.get("content-desc") or "").strip()
            box = self._parse_bounds(node.attrib.get("bounds", ""))
            if not box:
                continue
            cx, cy = (box[0] + box[2]) // 2, (box[1] + box[3]) // 2
            if not (min_y <= cy <= hi):
                continue
            if t in targets or d in targets:
                return cx, cy, (t or d)
        return None

    def find_prefix(
        self,
        tree: Optional[ET.ElementTree],
        *prefixes: str,
        min_y: int = 0,
        max_y: Optional[int] = None,
    ) -> Optional[tuple[int, int, str]]:
        """Match exact labels OR comma-delimited status prefixes (e.g. 'Home, updated, ...')."""
        if not tree:
            return None
        hi = max_y if max_y is not None else self.screen_h
        exact_hit: Optional[tuple[int, int, str]] = None
        prefix_hit: Optional[tuple[int, int, str]] = None
        for node in tree.iter("node"):
            t = (node.attrib.get("text") or "").strip()
            d = (node.attrib.get("content-desc") or "").strip()
            box = self._parse_bounds(node.attrib.get("bounds", ""))
            if not box:
                continue
            cx, cy = (box[0] + box[2]) // 2, (box[1] + box[3]) // 2
            if not (min_y <= cy <= hi):
                continue
            if t in prefixes or d in prefixes:
                exact_hit = exact_hit or (cx, cy, t or d)
            elif any(t.startswith(p + ",") or d.startswith(p + ",") for p in prefixes):
                prefix_hit = prefix_hit or (cx, cy, t or d)
        return exact_hit or prefix_hit

    def find_by_class(
        self,
        tree: Optional[ET.ElementTree],
        class_name: str,
        *,
        min_y: int = 0,
        max_y: Optional[int] = None,
        index: int = 0,
    ) -> Optional[tuple[int, int, str]]:
        """Locate Android widget by class name (e.g. 'android.widget.EditText') independent of copy."""
        if not tree:
            return None
        hi = max_y if max_y is not None else self.screen_h
        matches: list[tuple[int, int, str]] = []
        for node in tree.iter("node"):
            if (node.attrib.get("class") or "") != class_name:
                continue
            box = self._parse_bounds(node.attrib.get("bounds", ""))
            if not box:
                continue
            cx, cy = (box[0] + box[2]) // 2, (box[1] + box[3]) // 2
            if not (min_y <= cy <= hi):
                continue
            txt = (node.attrib.get("text") or node.attrib.get("content-desc") or class_name).strip()
            matches.append((cx, cy, txt))
        if 0 <= index < len(matches):
            return matches[index]
        return None

    def find_sub(
        self,
        tree: Optional[ET.ElementTree],
        *needles: str,
        exclude: tuple[str, ...] = (),
        min_y: int = 0,
        max_y: Optional[int] = None,
    ) -> Optional[tuple[int, int, str]]:
        if not tree:
            return None
        hi = max_y if max_y is not None else self.screen_h
        for node in tree.iter("node"):
            t = (node.attrib.get("text") or "").strip()
            d = (node.attrib.get("content-desc") or "").strip()
            box = self._parse_bounds(node.attrib.get("bounds", ""))
            if not box:
                continue
            cx, cy = (box[0] + box[2]) // 2, (box[1] + box[3]) // 2
            if not (min_y <= cy <= hi):
                continue
            txt = t or d
            if any(ex in txt for ex in exclude):
                continue
            for nd in needles:
                if nd in t or nd in d:
                    return cx, cy, txt
        return None

    def tap_tab(self, tab: str, wait: float = 0.75) -> None:
        nav_min_y = self.sy(2120)
        tree = self.dump(f"pre_tab_{tab}", retries=1)
        spec = {
            "chat": (("Caelus", "对话"), (195, 2285)),
            "home": (("Home", "家"), (540, 2285)),
            "discover": (("Discover", "发现"), (885, 2285)),
        }
        if tab not in spec:
            raise ValueError(f"Unknown tab: {tab}")
        labels, fallback = spec[tab]
        pos = self.find_prefix(tree, *labels, min_y=nav_min_y)
        if pos:
            self.tap(pos[0], pos[1], wait, f"Switch to {tab} tab ({pos[2][:28]})")
        else:
            self.tap(fallback[0], fallback[1], wait, f"Switch to {tab} tab (scaled)", scaled=True)

    def reveal_flow_if_hidden(self) -> Optional[tuple[int, int, str]]:
        tree = self.dump("check_flow_vis", retries=1)
        pos = self.find_exact(tree, "FLOW", "Open flowchart demo", "Open Flow Demo")
        if pos:
            self._last_flow_pos = pos
            return pos
        acc = self.find_sub(tree, "账号与家", "Account", max_y=self.sy(420))
        if not acc and tree is not None:
            # Onboarding screens (e.g. L03) have no Account avatar; avoid blind long-press on Back
            return None
        for attempt in range(2):
            if acc:
                self.long_press(acc[0], acc[1], 900, 0.8, f"Long-press Account to reveal FLOW (#{attempt + 1})")
            else:
                self.long_press(117, 219, 900, 0.8, f"Long-press Account to reveal FLOW (#{attempt + 1})", scaled=True)
            tree2 = self.dump("check_flow_after_lp", retries=1)
            pos = self.find_exact(tree2, "FLOW", "Open flowchart demo", "Open Flow Demo")
            if pos:
                self._last_flow_pos = pos
                return pos
        return None

    def open_flow_drawer(self) -> Optional[ET.ElementTree]:
        pre = self.dump("pre_flow", retries=1)
        if self.find_sub(pre, *FLOW_DRAWER_SENTINELS):
            return pre
        pos = self.find_exact(pre, "FLOW", "Open flowchart demo", "Open Flow Demo")
        if pos:
            self._last_flow_pos = pos
        elif getattr(self, "_last_flow_pos", None):
            # On continuously animated screens (e.g. L03 QR laser), uiautomator dump can time out
            # waiting for idle even while the FLOW edge pill is visible at its fixed coordinates.
            pos = self._last_flow_pos
        else:
            pos = self.reveal_flow_if_hidden()
        if not pos:
            pos = (self.sx(1012), self.sy(1887), "FLOW (cached edge fallback)")
        for attempt in range(2):
            self.tap(pos[0], pos[1], 0.8, f"Open FLOW drawer (#{attempt + 1})")
            sheet = self.dump("flow_drawer")
            if self.find_sub(sheet, *FLOW_DRAWER_SENTINELS):
                return sheet
            if attempt == 0:
                revealed = self.reveal_flow_if_hidden()
                if revealed:
                    pos = revealed
        raise RuntimeError("FLOW drawer failed to open after tapping FLOW pill")

    def open_flow_node(self, flow_tab: str, *node_needles: str, max_scrolls: int = 6) -> None:
        tree = self.open_flow_drawer()
        # Reset near top first so F01/F02/F03/F04 pills are guaranteed visible even after QA bottom scroll
        tpos = self.find_exact(tree, flow_tab, min_y=self.sy(450), max_y=self.sy(960))
        if not tpos:
            for _ in range(3):
                self.swipe(540, 1050, 540, 1980, 220, 0.35, "", scaled=True)
            tree = self.dump(f"flow_top_{flow_tab}")
            tpos = self.find_exact(tree, flow_tab, min_y=self.sy(450), max_y=self.sy(960))
        if not tpos:
            tpos = self.find_sub(
                tree, flow_tab, exclude=("当前节点", "Current node", "Active:"), min_y=self.sy(450), max_y=self.sy(960)
            )
        if tpos:
            self.tap(tpos[0], tpos[1], 0.5, f"FLOW tab {flow_tab}")
        # Reset list near top so downward gentle scan never misses upper items
        self.swipe(540, 1150, 540, 1980, 220, 0.35, "", scaled=True)
        for step in range(max_scrolls):
            tree = self.dump(f"flow_{flow_tab}_{step}")
            found = self.find_sub(
                tree,
                *node_needles,
                exclude=("当前节点", "Current node", "Active:"),
                min_y=self.sy(700),
                max_y=self.sy(2180),
            )
            if found:
                self.tap(found[0], found[1], 0.85, f"FLOW pick {found[2][:34]}")
                return
            self.swipe(540, 1820, 540, 1340, 240, 0.35, f"FLOW scroll {step + 1}", scaled=True)
        raise RuntimeError(f"FLOW node not found: tab={flow_tab} needles={node_needles}")

    def tap_flow_qa(self, *qa_labels: str) -> None:
        self.open_flow_drawer()
        # QA stress chips sit at bottom of the FLOW drawer ScrollView; scroll until found
        pos = None
        for step in range(5):
            tree = self.dump(f"flow_qa_{step}")
            pos = self.find_exact(tree, *qa_labels, min_y=self.sy(650), max_y=self.sy(2340))
            if not pos:
                pos = self.find_sub(tree, *qa_labels, min_y=self.sy(650), max_y=self.sy(2340))
            if pos:
                break
            self.swipe(540, 1960, 540, 1080, 220, 0.32, "", scaled=True)
        if not pos:
            raise RuntimeError(f"FLOW QA control not found: {qa_labels}")
        self.tap(pos[0], pos[1], 0.75, f"FLOW QA -> {pos[2]}")
        # Close drawer if it stayed open (QA toggles like reduceMotion / presets may keep drawer open)
        after = self.dump("flow_qa_after", retries=1)
        if self.find_sub(after, *FLOW_DRAWER_SENTINELS, "Close", "关闭"):
            self.back(0.6, "Close FLOW drawer after QA toggle")

    def clear_logcat(self) -> None:
        self.sh("logcat", "-c", check=False)

    def collect_logcat_errors(self) -> list[str]:
        raw = self.sh("logcat", "-d", check=False, timeout=12)
        errs: list[str] = []
        for ln in raw.splitlines():
            if any(tag in ln for tag in LOGCAT_TAGS) and any(tok in ln for tok in LOGCAT_ERR_TOKENS):
                errs.append(ln)
        return errs

    def reset_gfxinfo(self) -> None:
        self.sh("shell", "dumpsys", "gfxinfo", self.pkg, "reset", check=False, timeout=10)

    def collect_gfxinfo(self, label: str) -> GfxMetrics:
        raw = self.sh("shell", "dumpsys", "gfxinfo", self.pkg, check=False, timeout=10)
        m = GfxMetrics(label=label)
        tm = re.search(r"Total frames rendered:\s*(\d+)", raw)
        if tm:
            m.total_frames = int(tm.group(1))
        jm = re.search(r"Janky frames:\s*(\d+)\s*\(([\d.]+)%\)", raw)
        if jm:
            m.janky_frames = int(jm.group(1))
            m.janky_pct = float(jm.group(2))
        for pct, attr in (("50th", "p50_ms"), ("90th", "p90_ms"), ("95th", "p95_ms"), ("99th", "p99_ms")):
            pm = re.search(rf"{pct} percentile:\s*(\d+)ms", raw)
            if pm:
                setattr(m, attr, int(pm.group(1)))
        self.gfx_samples.append(m)
        print(
            f"  [GFX] {label}: frames={m.total_frames} janky={m.janky_frames} ({m.janky_pct:.1f}%) "
            f"p50={m.p50_ms}ms p95={m.p95_ms}ms p99={m.p99_ms}ms"
        )
        return m

    def measure_idle_hz(self, label: str, duration_s: float = 4.0, settle_s: float = 3.2) -> GfxMetrics:
        time.sleep(settle_s)  # wait past 2.8s arrival breath before measuring true steady-state 0 Hz
        self.reset_gfxinfo()
        time.sleep(duration_s)
        return self.collect_gfxinfo(f"{label} ({duration_s:.1f}s steady idle)")

    def finalize(self) -> dict:
        self.assert_foreground("finalize")
        errs = self.collect_logcat_errors()
        # Re-verify every recorded valid PNG on disk before reporting DONE
        verified = 0
        for rec in self.captures:
            if rec.status == "ok" and rec.path:
                with Image.open(rec.path) as im:
                    im.load()
                verified += 1
        summary = {
            "device": {
                "model": self.model,
                "android": self.android_ver,
                "resolution": f"{self.screen_w}x{self.screen_h}",
                "density_dpi": self.density_dpi,
                "pkg": self.pkg,
            },
            "captures_verified": verified,
            "captures_secure_blocked": sum(1 for c in self.captures if c.status == "secure_window_blocked"),
            "captures": [c.__dict__ for c in self.captures],
            "gfx_samples": [g.__dict__ for g in self.gfx_samples],
            "logcat_errors_count": len(errs),
            "logcat_errors": errs[:20],
            "notes": self.notes,
        }
        receipt = self.out_dir / "summary.json"
        tmp = self.out_dir / "summary.json.tmp"
        tmp.write_text(json.dumps(summary, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, receipt)
        print(
            f"\n=== ROAM COMPLETE | CAPTURES: {verified} verified "
            f"({summary['captures_secure_blocked']} FLAG_SECURE) | LOGCAT ERRORS: {len(errs)} ==="
        )
        print(f"Receipt: {receipt}")
        if errs:
            for e in errs[:10]:
                print("  ERR:", e)
            raise AssertionError(f"Detected {len(errs)} logcat error(s)")
        return summary


# ---------------------------------------------------------------------------
# Dual-Lens Comprehensive Roam Suite (`--suite full` / `--suite prod` / `--suite smoke`)
# ---------------------------------------------------------------------------


def check_plans_sheet(d: RoamDriver, *, require_seeded_task: bool = True) -> None:
    """Verify full-screen S08 Plans (View A) + Appearance Studio (View B) draft-vs-confirm flow."""
    start = d.dump("c1_before_s08")
    entry = d.find_exact(start, "计划", "Plans", max_y=d.sy(410))
    if not entry or d.find_sub(start, "编辑外观", "Edit appearance"):
        raise AssertionError("Expected the Plans avatar in Chat before starting S08")
    d.tap(entry[0], entry[1], 0.8, "Open full-screen S08 Plans")
    tree = d.dump("c1_s08")
    d.cap("01c_s08_presence_open")

    def open_studio(plans_tree: Optional[ET.ElementTree], tag: str) -> ET.ElementTree:
        edit = d.find_sub(plans_tree, "编辑外观", "Edit appearance")
        if not edit:
            raise AssertionError("S08 Avatar edit trigger missing on full-screen Plans")
        d.tap(edit[0], edit[1], 0.65, "Open Appearance Studio (View B)")
        studio = d.dump("c1_s08_studio_" + tag)
        if not d.find_exact(studio, "取消", "Cancel"):
            raise AssertionError("Appearance Studio missing Discard (×) button")
        if not d.find_exact(studio, "完成", "Done"):
            raise AssertionError("Appearance Studio missing Confirm (✓) button")
        return studio

    def choose_specimen(studio_tree: ET.ElementTree, zh: str, en: str) -> ET.ElementTree:
        tile = d.find_exact(studio_tree, zh, en)
        if not tile:
            raise AssertionError("Missing character specimen tile " + en)
        d.tap(tile[0], tile[1], 0.5, "Preview specimen " + en)
        updated = d.dump("c1_s08_pick_" + en)
        selected = [n.get("content-desc") for n in updated.iter("node") if n.get("checked") == "true"]
        if tile[2] not in selected:
            raise AssertionError(f"Expected {tile[2]} checked, got {selected}")
        return updated

    # 1. Open Appearance Studio, preview Peach -> Wisteria, confirm (✓) -> verify retained on Plans
    studio = open_studio(tree, "wisteria")
    studio = choose_specimen(studio, "杏桃", "Peach")
    d.cap("01c_s08_appearance_peach")
    studio = choose_specimen(studio, "藤紫", "Wisteria")
    d.cap("01c_s08_appearance_wisteria")
    confirm_btn = d.find_exact(studio, "完成", "Done")
    assert confirm_btn is not None
    d.tap(confirm_btn[0], confirm_btn[1], 0.65, "Confirm Wisteria -> Plans")
    plans_after = d.dump("c1_s08_plans_wisteria")
    current = d.find_sub(plans_after, "编辑外观", "Edit appearance")
    if not current or not any(tok in current[2] for tok in ("藤紫", "Wisteria")):
        raise AssertionError(f"Failed to persist confirmed Wisteria appearance: {current}")

    # 2. Verify Discard (×) does NOT overwrite Wisteria
    studio2 = open_studio(plans_after, "discard_check")
    studio2 = choose_specimen(studio2, "蔷薇粉", "Rose")
    cancel_btn = d.find_exact(studio2, "取消", "Cancel")
    assert cancel_btn is not None
    d.tap(cancel_btn[0], cancel_btn[1], 0.65, "Discard Rose draft -> Plans")
    plans_discard = d.dump("c1_s08_plans_after_discard")
    current2 = d.find_sub(plans_discard, "编辑外观", "Edit appearance")
    if not current2 or not any(tok in current2[2] for tok in ("藤紫", "Wisteria")):
        raise AssertionError(f"Discard (×) failed to restore Wisteria: {current2}")

    # 3. Switch back to Goose and confirm (✓)
    studio3 = open_studio(plans_discard, "goose")
    studio3 = choose_specimen(studio3, "小鹅", "Goose")
    confirm_btn3 = d.find_exact(studio3, "完成", "Done")
    assert confirm_btn3 is not None
    d.tap(confirm_btn3[0], confirm_btn3[1], 0.65, "Confirm Goose -> Plans")

    # 4. Open View C (Task Detail & Progress Timeline) -> inspect `⋮` overflow cancel -> Keep -> Back
    plans_goose = d.dump("c1_s08_plans_goose")
    task_row = d.find_sub(plans_goose, "自动柔和卧室灯光", "Soften bedroom lights")
    if task_row:
        d.tap(task_row[0], task_row[1], 0.65, "Open Task Detail (View C)")
        detail_tree = d.dump("c1_s08_detail")
        d.cap("01c_s08_task_detail")
        if not d.find_exact(detail_tree, "进度", "Progress"):
            raise AssertionError("View C missing Progress timeline heading")
        overflow_btn = d.find_exact(detail_tree, "更多选项", "More options")
        if not overflow_btn:
            raise AssertionError("View C missing overflow (⋮) button")
        d.tap(overflow_btn[0], overflow_btn[1], 0.55, "Open View C overflow cancel sheet")
        sheet_tree = d.dump("c1_s08_detail_overflow")
        keep_btn = d.find_exact(sheet_tree, "保留", "Keep")
        if not keep_btn or not d.find_exact(sheet_tree, "取消该计划", "Cancel plan"):
            raise AssertionError("View C overflow sheet missing Keep / Cancel plan buttons")
        d.tap(keep_btn[0], keep_btn[1], 0.5, "Dismiss overflow sheet via Keep")
        detail_after = d.dump("c1_s08_detail_after_keep")
        back_btn = d.find_exact(detail_after, "返回", "Back")
        if not back_btn:
            raise AssertionError("View C missing Back (←) button")
        d.tap(back_btn[0], back_btn[1], 0.6, "Return from View C -> Plans")
    elif require_seeded_task:
        raise AssertionError("Seeded task row missing on S08 Plans")
    else:
        d.notes.append("INFO: Prod mode — no seeded task row on S08 Plans; View C detail check skipped")

    # 4b. k-lab Mid-Flight Interrupt Resilience: instant BACK mid-spring out of View B (& View C if present)
    plans_pre_int = d.dump("c1_s08_pre_interrupt")
    edit_int = d.find_sub(plans_pre_int, "编辑外观", "Edit appearance")
    if not edit_int:
        raise AssertionError("Plans missing edit trigger before mid-flight interrupt check")
    d.tap(edit_int[0], edit_int[1], 0.14, "Mid-flight interrupt: rapid tap View B")
    d.back(0.45, "Mid-flight BACK out of View B")
    plans_mid = d.dump("c1_s08_after_vb_interrupt")
    if not d.find_sub(plans_mid, "编辑外观", "Edit appearance"):
        raise AssertionError("Plans froze or lost interactivity after mid-flight View B BACK")
    row_int = d.find_sub(plans_mid, "自动柔和卧室灯光", "Soften bedroom lights")
    if row_int:
        d.tap(row_int[0], row_int[1], 0.14, "Mid-flight interrupt: rapid tap View C")
        d.back(0.45, "Mid-flight BACK out of View C")
        plans_mid2 = d.dump("c1_s08_after_vc_interrupt")
        if not d.find_sub(plans_mid2, "编辑外观", "Edit appearance"):
            raise AssertionError("Plans froze or lost interactivity after mid-flight View C BACK")
    elif require_seeded_task:
        raise AssertionError("Plans froze or lost interactivity after mid-flight View B BACK")

    # 5. Hardware BACK closes S08 to Chat
    d.back(0.65, "Dismiss S08 via Hardware BACK")
    d.assert_foreground("after S08 back")


def run_full_suite(d: RoamDriver) -> None:
    d.clear_logcat()

    # =========================================================================
    # CLUSTER 1: Chat Core, Fabric Undo, Goose Persona Spam, S08 & Keyboard-Nav
    # =========================================================================
    print("\n=== [CLUSTER 1] Chat, Fabric Undo, Persona Shuffle, S08 & Composer Keyboard ===")
    tree = d.dump("c1_chat_init")
    undo = d.find_sub(tree, "撤回灯光调整", "撤回调整", "撤回", "Undo brightness", "Undo")
    if undo:
        d.tap(undo[0], undo[1], 0.7, f"Undo receipt ({undo[2]})")
    else:
        d.notes.append("INFO: Initial Chat Undo control not present on startup (already restored or scrolled)")
    d.cap("01a_chat_receipt_undo")

    # Chaotic Lens 2: rapid 3x Chat-margin Goose profile persona shuffle (avoid top-fog zone!)
    goose_mark = d.find_sub(
        d.dump("c1_goose_mark"),
        "Caelus chat avatar",
        "Caelus 头像",
        min_y=d.sy(420),
        max_y=d.sy(2050),
    )
    gx, gy = (goose_mark[0], goose_mark[1]) if goose_mark else (d.sx(96), d.sy(1550))
    for i in range(3):
        d.tap(gx, gy, 0.28, f"Persona shuffle #{i + 1}")
    d.cap("01b_chat_persona_shuffled")

    check_plans_sheet(d)

    # Composer keyboard-over-nav invariant (locate EditText by widget class so copy changes never break it)
    chat_tree = d.dump("c1_pre_composer")
    comp = d.find_by_class(chat_tree, "android.widget.EditText", min_y=d.sy(1600)) or d.find_sub(
        chat_tree, "对「", "Message ", "和 Caelus 说点什么", "Ask Caelus", min_y=d.sy(1600)
    )
    if not comp:
        raise RuntimeError("Chat composer EditText not found in Cluster 1")
    d.tap(comp[0], comp[1], 0.85, f"Focus Chat composer ({comp[2][:22]})")
    d.input_text("hello caelus")
    kbd_tree = d.dump("c1_composer_kbd_open")
    if d.find_prefix(kbd_tree, "Discover", "发现", min_y=d.sy(2120)):
        d.notes.append("WARN: FloatingNav remained visible while soft keyboard was open")
    d.cap("01d_chat_keyboard_nav_hidden")
    send_btn = d.find_sub(kbd_tree, "发送", "Send", min_y=d.sy(900))
    if send_btn:
        d.tap(send_btn[0], send_btn[1], 0.9, f"Send chat message via {send_btn[2]}")
    else:
        d.tap(940, 1445, 0.9, "Send chat message (auto-dismisses keyboard)", scaled=True)
    d.dismiss_keyboard_if_open(0.55)
    d.assert_foreground("after chat send")
    after_send = d.dump("c1_after_send")
    if not d.find_prefix(after_send, "Discover", "发现", min_y=d.sy(2120)):
        d.notes.append("WARN: FloatingNav did not restore cleanly after chat send")
    d.cap("01e_chat_after_send_nav_restored")

    # =========================================================================
    # CLUSTER 2: MP-3 Room Stage, Mid-Fold Clipping, Cross-Tab Back & Dark Mode
    # =========================================================================
    print("\n=== [CLUSTER 2] MP-3 Mid-Fold Clipping, Cross-Tab Back Isolation & Dark Mode ===")
    d.open_flow_node("F02", "多设备房间继续添新", "Add More to Crowded Room", "14 + 7")
    time.sleep(0.7)
    d.tap(540, 1020, 0.85, "Unfold MP-3 exploded corner", scaled=True)
    d.cap("02a_mp3_exploded_light")

    # Switch to Home -> Account -> toggle Dark Mode -> F03 -> Back -> Back (instant overlay!)
    d.tap_tab("home", wait=0.65)
    d.tap(117, 218, 0.65, "Open Account overlay", scaled=True)
    acc_tree = d.dump("c2_acc_root")
    dark_btn = d.find_exact(acc_tree, "深色", "Dark")
    if dark_btn:
        d.tap(dark_btn[0], dark_btn[1], 0.55, "Switch theme -> Dark")
    f03_row = d.find_sub(d.dump("c2_acc_dark"), "远程对话", "Remote Chat")
    if f03_row:
        d.tap(f03_row[0], f03_row[1], 0.65, f"Open F03 ({f03_row[2]})")
    d.back(0.6, "F03 -> Account Root (Dark)")
    d.cap("02b_account_dark_back_root")
    d.back(0.6, "Account Root -> Instant return to Home (Dark)")
    d.assert_foreground("after Account back")
    d.cap("02c_home_dark_instant_return")

    # Return to Chat -> C02 MUST still be exploded (now in Dark Mode!) -> capture mid-fold 140ms on Back!
    d.tap_tab("chat", wait=0.65)
    d.cap("02d_mp3_exploded_dark_preserved")
    d.sh("shell", "input", "keyevent", "4")
    time.sleep(0.14)
    d.cap("02e_mp3_midfold_dark_clipped")
    time.sleep(0.65)
    d.assert_foreground("after exploded MP-3 Back")
    d.cap("02f_mp3_dark_back_collapsed")

    # Restore System/Light theme cleanly (allow full Dev SVG re-theme to settle before switching tabs)
    d.tap(117, 218, 0.7, "Open Account to restore System theme", scaled=True)
    sys_btn = d.find_exact(d.dump("c2_acc_restore"), "跟随系统", "System")
    if sys_btn:
        d.tap(sys_btn[0], sys_btn[1], 1.15, "Restore theme -> System")
    d.back(0.85, "Close Account")

    # =========================================================================
    # CLUSTER 3: Home MP-5 V4 Scroll Clash, 0 Hz Hardware Gate, S07, Huge40, Remote
    # =========================================================================
    print("\n=== [CLUSTER 3] Home MP-5 V4, 0 Hz Hardware Page Gate, S07, Huge40 & Remote ===")
    d.tap_tab("home", wait=0.85)
    home_tree = d.dump("c3_home_top")
    if not d.find_sub(
        home_tree,
        "切换房屋",
        "Switch home",
        "我的家",
        "Your Home",
        "望月",
        "Wangyue",
        "查看 Caelus 中枢",
        "View Caelus Hub",
    ):
        d.tap_tab("home", wait=0.85)
    d.reset_gfxinfo()
    d.swipe(320, 1650, 320, 750, 260, 0.45, "Vertical scroll down across dimmable tiles", scaled=True)
    d.swipe(320, 780, 320, 1700, 260, 0.55, "Vertical scroll up back to top", scaled=True)
    d.collect_gfxinfo("Home normal scroll clash")

    # Open read-only Caelus Hardware page via Glass Horizon 3D sculpture a11y handle -> 0 Hz idle gate!
    hw_tree = d.dump("c3_pre_hw")
    hw_entry = d.find_sub(hw_tree, "查看 Caelus 中枢", "View Caelus Hub", max_y=d.sy(800))
    if hw_entry:
        d.tap(hw_entry[0], hw_entry[1], 0.9, f"Open Caelus Hardware ({hw_entry[2][:24]})")
    else:
        d.tap(880, 440, 0.9, "Open Caelus Hardware via Glass Horizon sculpture", scaled=True)
    hw_open_tree = d.dump("c3_hw_open")
    if not d.find_sub(hw_open_tree, "Caelus 硬件", "Caelus Hardware"):
        raise RuntimeError("Caelus Hardware status page did not open before 0 Hz idle check")
    d.cap("03a_caelus_hardware_readonly")
    hw_idle = d.measure_idle_hz("Caelus Hardware static page", duration_s=4.0)
    if hw_idle.total_frames > 2:
        d.notes.append(f"WARN: Caelus Hardware idle rendered {hw_idle.total_frames} frames in 4s (target <= 2)")
    d.back(0.75, "Dismiss Caelus Hardware modal -> Home")
    d.assert_foreground("after Hardware modal back")

    # Tap first dimmable light tile -> open polymorphic S07 rotary dial sheet -> Back dismiss
    d.tap(290, 1020, 0.8, "Open S07 polymorphic light sheet", scaled=True)
    d.cap("03b_s07_light_rotary")
    d.back(0.7, "Dismiss S07 sheet -> Home")

    # QA Stress: Huge (40) crowded Home scroll + gfxinfo
    d.tap_flow_qa("40 台压测", "Huge (40)")
    time.sleep(0.6)
    d.reset_gfxinfo()
    for i in range(3):
        d.swipe(540, 1850, 540, 620, 240, 0.35, f"Huge40 scroll down #{i + 1}", scaled=True)
    d.collect_gfxinfo("Home Huge-40 scroll")
    d.cap("03c_home_huge40_scrolled")

    # QA Stress: Extreme Copy
    d.tap_flow_qa("极端文案", "Worst")
    time.sleep(0.5)
    d.cap("03d_home_extreme_copy")

    # Restore default preset & verify Remote Mode lock
    d.tap_flow_qa("默认", "Demo")
    d.open_flow_node("F03", "外出远程模式", "Remote Mode", "AWAY")
    time.sleep(0.6)
    d.tap_tab("home", wait=0.7)
    d.cap("03e_home_remote_mode")

    # =========================================================================
    # CLUSTER 4: Discover Playbook & S05 Live Call Pickup Clearance + Back Minimize
    # =========================================================================
    print("\n=== [CLUSTER 4] Discover Playbook & S05 Live Call Pickup + Back Minimize ===")
    d.tap_tab("discover", wait=0.7)
    d.cap("04a_discover_board")
    # Tap a playbook card -> routes straight to Chat
    d.tap(540, 1080, 0.8, "Tap Discover playbook card -> Chat", scaled=True)
    d.assert_foreground("after Discover playbook tap")

    # Launch S05 Live Call -> verify early pickup clearance (t=320ms) & settled (t=1.65s) -> Back minimize
    d.tap(960, 220, 0.32, "Launch S05 Live Call (capture early pickup)", scaled=True)
    d.cap("04b_call_early_pickup_clear")
    time.sleep(1.38)
    d.cap("04c_call_settled_listening")
    d.back(0.65, "S05 Live Call -> Instant Back minimize to CallBanner")
    d.assert_foreground("after Live Call back minimize")
    d.cap("04d_call_minimized_banner")
    # End call cleanly via banner hangup button
    banner_tree = d.dump("c4_call_banner", retries=1)
    end_btn = d.find_sub(banner_tree, "挂断", "结束通话", "End call", "End")
    if end_btn:
        d.tap(end_btn[0], end_btn[1], 0.65, f"End Call ({end_btn[2]})")
    else:
        d.tap(945, 1935, 0.65, "End Call banner red icon", scaled=True)

    # =========================================================================
    # CLUSTER 5: Onboarding L04 Keyboard + FLAG_SECURE + L06->L04 + L09 Popper
    # =========================================================================
    print("\n=== [CLUSTER 5] Onboarding L04 Keyboard + FLAG_SECURE + L06 Back + L09 Popper ===")
    d.open_flow_node("F01", "回连排查页", "Reconnection Recovery", "E02")
    time.sleep(0.45)
    e02_tree = d.dump("c5_e02")
    edit_wifi = d.find_sub(e02_tree, "修改家庭 Wi-Fi", "Edit home Wi-Fi", "Wi-Fi")
    if edit_wifi and edit_wifi[1] > d.sy(1400):
        d.tap(edit_wifi[0], edit_wifi[1], 0.75, f"E02 -> L04 ({edit_wifi[2]})")
    else:
        d.tap(540, 2245, 0.75, "E02 -> L04 Edit home Wi-Fi", scaled=True)

    l04_tree = d.dump("c5_l04")
    ssid_box = d.find_by_class(l04_tree, "android.widget.EditText", index=0)
    if ssid_box:
        d.tap(ssid_box[0], ssid_box[1], 0.9, "Focus L04 SSID TextInput (non-secure IME)")
    else:
        d.tap(540, 975, 0.9, "Focus L04 SSID TextInput (non-secure IME)", scaled=True)
    d.cap("05a_l04_ssid_kbd_cta_clear")

    # Also exercise secureTextEntry password input & verify graceful OriginOS/AOSP FLAG_SECURE handling
    pwd_box = d.find_by_class(l04_tree, "android.widget.EditText", index=1)
    if pwd_box:
        d.tap(pwd_box[0], pwd_box[1], 0.85, "Focus L04 Password TextInput (secure IME)")
    else:
        d.tap(540, 1135, 0.85, "Focus L04 Password TextInput (secure IME)", scaled=True)
    d.cap("05b_l04_password_secure_check", allow_secure=True)
    d.dismiss_keyboard_if_open(0.55)
    d.back(0.7, "L04 -> Hardware BACK to L03")
    d.cap("05c_l04_back_to_l03")

    d.open_flow_node("F01", "唤醒并配对语音模块", "Voice Module", "Beat 5")
    time.sleep(0.5)
    d.back(2.2, "L06 -> Hardware BACK to L04 (verify zero L05 auto-advance trap)")
    d.cap("05d_l06_back_to_l04_no_trap")

    d.open_flow_node("F01", "半破壳气泡首聊", "First Hello", "Beat 6")
    time.sleep(0.5)
    d.tap(540, 2180, 0.1, "Start L09 First Hello handshake", scaled=True)
    time.sleep(3.5)
    d.cap("05e_l09_goose_speaking")
    time.sleep(6.8)
    d.cap("05f_l09_fresh_chat_handoff")


def run_prod_suite(d: RoamDriver) -> None:
    """Zero-FLOW, side-effect-free production-APK roam suite (safe for apps/mobile/ connected to live backends)."""
    d.clear_logcat()

    print("\n=== [PROD 1/3] Chat, S08 Plans + Appearance Studio + Mid-Flight Interrupt & Keyboard-over-Nav ===")
    d.tap_tab("chat", wait=0.7)
    d.cap("01a_prod_chat_light")

    goose_mark = d.find_sub(
        d.dump("p1_goose_mark"),
        "Caelus chat avatar",
        "Caelus 头像",
        min_y=d.sy(420),
        max_y=d.sy(2050),
    )
    if goose_mark:
        for i in range(3):
            d.tap(goose_mark[0], goose_mark[1], 0.28, f"Persona shuffle #{i + 1}")
        d.cap("01b_prod_persona_shuffled")

    check_plans_sheet(d, require_seeded_task=False)

    # Focus composer to verify keyboard hides FloatingNav, then dismiss cleanly WITHOUT sending to live LLM/Hub
    chat_tree = d.dump("p1_pre_composer")
    comp = d.find_by_class(chat_tree, "android.widget.EditText", min_y=d.sy(1600)) or d.find_sub(
        chat_tree, "对「", "Message ", "和 Caelus 说点什么", "Ask Caelus", min_y=d.sy(1600)
    )
    if comp:
        d.tap(comp[0], comp[1], 0.85, f"Focus Chat composer ({comp[2][:22]})")
        kbd_tree = d.dump("p1_composer_kbd_open")
        if d.find_prefix(kbd_tree, "Discover", "发现", min_y=d.sy(2120)):
            d.notes.append("WARN: FloatingNav remained visible while soft keyboard was open")
        d.cap("01d_prod_chat_keyboard_nav_hidden")
        d.dismiss_keyboard_if_open(0.6)
        d.assert_foreground("after composer keyboard dismiss")
        after_kbd = d.dump("p1_after_kbd")
        if not d.find_prefix(after_kbd, "Discover", "发现", min_y=d.sy(2120)):
            d.notes.append("WARN: FloatingNav did not restore cleanly after keyboard dismiss")
    else:
        d.notes.append("INFO: Chat composer EditText not found on startup screen (onboarding or empty state)")

    print("\n=== [PROD 2/3] Account Overlay, Dark/Light Theme Flip & Back Isolation ===")
    acc_entry = d.find_sub(d.dump("p2_pre_acc"), "账号与家", "Account", max_y=d.sy(420))
    if acc_entry:
        d.tap(acc_entry[0], acc_entry[1], 0.7, f"Open Account ({acc_entry[2]})")
    else:
        d.tap(117, 218, 0.7, "Open Account overlay", scaled=True)
    acc_tree = d.dump("p2_acc_root")
    dark_btn = d.find_exact(acc_tree, "深色", "Dark")
    if dark_btn:
        d.tap(dark_btn[0], dark_btn[1], 0.65, "Switch theme -> Dark")
    f03_row = d.find_sub(d.dump("p2_acc_dark"), "远程对话", "Remote Chat")
    if f03_row:
        d.tap(f03_row[0], f03_row[1], 0.65, f"Open F03 ({f03_row[2]})")
        d.back(0.6, "F03 -> Account Root (Dark)")
    d.cap("02a_prod_account_dark")
    d.back(0.65, "Account Root -> Chat (Dark)")
    d.assert_foreground("after Account back")
    d.cap("02b_prod_chat_dark")

    d.tap_tab("home", wait=0.8)
    d.cap("02c_prod_home_dark")

    # Restore System theme cleanly
    d.tap_tab("chat", wait=0.65)
    acc_entry2 = d.find_sub(d.dump("p2_pre_restore"), "账号与家", "Account", max_y=d.sy(420))
    if acc_entry2:
        d.tap(acc_entry2[0], acc_entry2[1], 0.7, "Open Account to restore System theme")
    else:
        d.tap(117, 218, 0.7, "Open Account to restore System theme", scaled=True)
    sys_btn = d.find_exact(d.dump("p2_acc_restore"), "跟随系统", "System")
    if sys_btn:
        d.tap(sys_btn[0], sys_btn[1], 1.0, "Restore theme -> System")
    d.back(0.75, "Close Account")

    print("\n=== [PROD 3/3] Home Scroll Clash, Read-Only Hardware 0 Hz Idle Gate & Discover ===")
    d.tap_tab("home", wait=0.85)
    d.cap("03a_prod_home_light")
    d.reset_gfxinfo()
    d.swipe(320, 1650, 320, 750, 260, 0.45, "Vertical scroll down across Home", scaled=True)
    d.swipe(320, 780, 320, 1700, 260, 0.55, "Vertical scroll up back to top", scaled=True)
    d.collect_gfxinfo("Home prod scroll")

    hw_entry = d.find_sub(d.dump("p3_pre_hw"), "查看 Caelus 中枢", "View Caelus Hub", max_y=d.sy(800))
    if hw_entry:
        d.tap(hw_entry[0], hw_entry[1], 0.9, f"Open Caelus Hardware ({hw_entry[2][:24]})")
    else:
        d.tap(880, 440, 0.9, "Open Caelus Hardware via Glass Horizon sculpture", scaled=True)
    hw_open_tree = d.dump("p3_hw_open")
    if d.find_sub(hw_open_tree, "Caelus 硬件", "Caelus Hardware"):
        d.cap("03b_prod_hardware_readonly")
        hw_idle = d.measure_idle_hz("Caelus Hardware static page", duration_s=4.0)
        if hw_idle.total_frames > 2:
            d.notes.append(f"WARN: Caelus Hardware idle rendered {hw_idle.total_frames} frames in 4s (target <= 2)")
        d.back(0.75, "Dismiss Caelus Hardware modal -> Home")
        d.assert_foreground("after Hardware modal back")
    else:
        d.notes.append("WARN: Caelus Hardware status page did not open in prod suite")

    d.tap_tab("discover", wait=0.75)
    d.cap("03c_prod_discover")
    d.tap_tab("chat", wait=0.7)


def run_smoke_suite(d: RoamDriver) -> None:
    d.clear_logcat()
    d.cap("01_smoke_chat")
    d.tap_tab("home", wait=0.7)
    d.cap("02_smoke_home")
    d.tap_tab("discover", wait=0.7)
    d.cap("03_smoke_discover")
    d.tap_tab("chat", wait=0.7)


def main() -> int:
    parser = argparse.ArgumentParser(description="Caelus Android Live Roam & Fix Harness")
    parser.add_argument("--suite", choices=("full", "prod", "smoke"), default="full")
    parser.add_argument("--out", default="/tmp/caelus-roam/harness-run")
    parser.add_argument("--pkg", default=DEFAULT_PKG)
    parser.add_argument("--reload", action="store_true", help="Hot-reload Caelus Dev via dev-usb.sh first")
    parser.add_argument(
        "--project",
        default=None,
        help="Optional Expo Android project directory for --reload (supports apps/mobile or git worktrees)",
    )
    args = parser.parse_args()

    driver = RoamDriver(out_dir=Path(args.out), pkg=args.pkg)
    if args.reload:
        driver.reload_dev_shell(Path(args.project) if args.project else None)
    else:
        driver.wait_for_app_ready(timeout_s=15.0)
    driver.assert_foreground("startup")

    if args.suite == "full":
        run_full_suite(driver)
    elif args.suite == "prod":
        run_prod_suite(driver)
    else:
        run_smoke_suite(driver)

    driver.finalize()
    return 0


if __name__ == "__main__":
    sys.exit(main())
