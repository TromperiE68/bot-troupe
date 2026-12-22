#!/usr/bin/env python3
"""Reusable isolated black-box UX regression harness for AI Pet Stage (orca-pet-stage).

Strictly isolated:
- Launches a target OrcaPetStage.app (or executable wrapped as a temporary .app)
  under a temporary HOME, lock file, token file, bots directory, assets directory,
  mock TTS server, and non-default loopback port (never 19882).
- Uses only generic synthetic bot identities and visibly distinct solid-color
  pixel-art sprite packs (alpha=RED, beta=BLUE, gamma=GREEN).
- Verifies actual onscreen pet windows via CoreGraphics window metadata,
  `screencapture -l <windowID>`, pixel RGB sampling, `orca computer` AX/UI
  inspection, and real HTTP mock TTS captures.
- Never touches real ~/.config/orca-pet-stage, ~/.local/share/orca-pet-stage,
  ~/.orca/bots, live port 19882, or real Orca chats.
"""

from __future__ import annotations

import argparse
import dataclasses
import http.client
import json
import os
import pathlib
import plistlib
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


# ---------------------------------------------------------------------------
# Pure-stdlib PNG writer (9-row sprite sheet, 32x32 frame x 8 cols x 9 rows)
# ---------------------------------------------------------------------------

def _png_chunk(tag: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(tag + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)


def write_sprite_png(
    path: pathlib.Path,
    fw: int,
    fh: int,
    cols: int,
    rows: int,
    fill_rgba: tuple[int, int, int, int],
    border_rgba: tuple[int, int, int, int],
    shape: str,
) -> None:
    width = fw * cols
    height = fh * rows
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter type 0
        ly = y % fh
        for x in range(width):
            lx = x % fw
            # Draw distinct recognizable silhouette per bot inside each cell
            margin = 3
            cx = (fw - 1) / 2.0
            cy = (fh - 1) / 2.0
            dx = abs(lx - cx)
            dy = abs(ly - cy)
            inside = False
            is_border = False
            if shape == "square":
                inside = margin <= lx < fw - margin and margin <= ly < fh - margin
                is_border = inside and (
                    lx in (margin, fw - margin - 1) or ly in (margin, fh - margin - 1)
                )
            elif shape == "diamond":
                inside = (dx + dy) <= (fw / 2.0 - margin)
                is_border = inside and (dx + dy) >= (fw / 2.0 - margin - 1.5)
            elif shape == "cross":
                arm_w = 5
                bar_h = inside_h = margin <= ly < fh - margin and dx <= arm_w
                bar_v = margin <= lx < fw - margin and dy <= arm_w
                inside = bar_h or bar_v
                is_border = inside and (
                    (lx in (margin, fw - margin - 1))
                    or (ly in (margin, fh - margin - 1))
                    or (abs(dx - arm_w) < 1.0 and margin <= ly < fh - margin)
                    or (abs(dy - arm_w) < 1.0 and margin <= lx < fw - margin)
                )
            else:
                r = fw / 2.0 - margin
                dist = (dx * dx + dy * dy) ** 0.5
                inside = dist <= r
                is_border = inside and dist >= r - 1.5
            px = border_rgba if is_border else (fill_rgba if inside else (0, 0, 0, 0))
            raw.extend(px)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", zlib.compress(bytes(raw), level=6))
        + _png_chunk(b"IEND", b"")
    )
    path.write_bytes(png)
    os.chmod(path, 0o644)


ANIM_ROWS = {
    "idle": 0,
    "running-right": 1,
    "running-left": 2,
    "waving": 3,
    "jumping": 4,
    "failed": 5,
    "waiting": 6,
    "running": 7,
    "review": 8,
}


def write_pet_pack(
    parent: pathlib.Path,
    dir_name: str,
    pack_id: str,
    display_name: str,
    accent_hex: str,
    fill_rgba: tuple[int, int, int, int],
    border_rgba: tuple[int, int, int, int],
    shape: str,
) -> pathlib.Path:
    pack_dir = parent / dir_name
    pack_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(pack_dir, 0o755)
    write_sprite_png(
        pack_dir / "spritesheet.png",
        fw=32,
        fh=32,
        cols=8,
        rows=9,
        fill_rgba=fill_rgba,
        border_rgba=border_rgba,
        shape=shape,
    )
    manifest = {
        "id": pack_id,
        "displayName": display_name,
        "spritesheetPath": "spritesheet.png",
        "frame": {"width": 32, "height": 32},
        "fps": 8,
        "metadata": {"accentColor": accent_hex},
        "animations": {name: {"row": row, "frames": 2} for name, row in ANIM_ROWS.items()},
    }
    manifest_path = pack_dir / "pet.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    os.chmod(manifest_path, 0o644)
    return pack_dir


# ---------------------------------------------------------------------------
# Mock loopback TTS server to capture click / speech routing
# ---------------------------------------------------------------------------

class MockTTSState:
    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.requests: list[dict[str, Any]] = []

    def record(self, method: str, path: str, body: str) -> None:
        with self.lock:
            parsed: Any = body
            try:
                parsed = json.loads(body) if body else None
            except Exception:
                pass
            self.requests.append({
                "ts_ms": int(time.time() * 1000),
                "method": method,
                "path": path,
                "body": parsed,
            })

    def snapshot(self) -> list[dict[str, Any]]:
        with self.lock:
            return list(self.requests)

    def clear(self) -> None:
        with self.lock:
            self.requests.clear()


def start_mock_tts(port: int) -> tuple[ThreadingHTTPServer, MockTTSState]:
    state = MockTTSState()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            state.record("GET", self.path, "")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"ok":true,"status":"idle"}')

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0") or 0)
            body = self.rfile.read(length).decode("utf-8", errors="replace") if length else ""
            state.record("POST", self.path, body)
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b'{"ok":true}')

        def log_message(self, format: str, *args: Any) -> None:
            return

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    t = threading.Thread(target=server.serve_forever, daemon=True)
    t.start()
    return server, state


# ---------------------------------------------------------------------------
# macOS window inspection + real screen capture + RGB dominant classifier
# ---------------------------------------------------------------------------

SWIFT_LIST_WINDOWS = r"""
import CoreGraphics
import Foundation
let targetPid = Int(CommandLine.arguments[1]) ?? -1
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
var out: [[String: Any]] = []
for w in list {
    let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0
    if pid != targetPid { continue }
    let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    out.append([
        "id": w[kCGWindowNumber as String] as? Int ?? 0,
        "name": w[kCGWindowName as String] as? String ?? "",
        "layer": w[kCGWindowLayer as String] as? Int ?? 0,
        "onscreen": (w[kCGWindowIsOnscreen as String] as? Int ?? 0) != 0,
        "alpha": w[kCGWindowAlpha as String] as? Double ?? 0,
        "x": bounds["X"] as? Double ?? 0,
        "y": bounds["Y"] as? Double ?? 0,
        "width": bounds["Width"] as? Double ?? 0,
        "height": bounds["Height"] as? Double ?? 0,
    ])
}
let data = try! JSONSerialization.data(withJSONObject: out, options: [])
print(String(data: data, encoding: .utf8)!)
"""

SWIFT_SAMPLE_PNG = r"""
import CoreGraphics
import Foundation
import ImageIO
let path = CommandLine.arguments[1]
let url = URL(fileURLWithPath: path)
guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    print("{\"error\":\"decode_failed\"}")
    exit(0)
}
let w = img.width
let h = img.height
var data = [UInt8](repeating: 0, count: w * h * 4)
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: &data, width: w, height: h,
    bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    print("{\"error\":\"ctx_failed\"}")
    exit(0)
}
ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
var red = 0, green = 0, blue = 0, yellow = 0, other = 0, opaque = 0
var i = 0
while i < data.count {
    let r = Int(data[i]), g = Int(data[i+1]), b = Int(data[i+2]), a = Int(data[i+3])
    if a > 128 {
        opaque += 1
        if r > 180 && g < 110 && b < 110 { red += 1 }
        else if r < 60 && g > 110 && g < 165 && b > 200 { blue += 1 }
        else if g > 130 && r < 110 && b < 120 { green += 1 }
        else if r > 200 && g > 170 && b < 100 { yellow += 1 }
        else { other += 1 }
    }
    i += 4
}
let obj: [String: Any] = [
    "w": w, "h": h, "opaque": opaque,
    "red": red, "green": green, "blue": blue, "yellow": yellow, "other": other
]
let out = try! JSONSerialization.data(withJSONObject: obj, options: [])
print(String(data: out, encoding: .utf8)!)
"""

SWIFT_CLICK = r"""
import CoreGraphics
import Foundation
let x = Double(CommandLine.arguments[1])!
let y = Double(CommandLine.arguments[2])!
let pt = CGPoint(x: x, y: y)
if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
   let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
    down.post(tap: .cghidEventTap)
    usleep(50_000)
    up.post(tap: .cghidEventTap)
    print("ok")
} else {
    print("fail")
    exit(1)
}
"""

SWIFT_DRAG = r"""
import CoreGraphics
import Foundation
let x1 = Double(CommandLine.arguments[1])!
let y1 = Double(CommandLine.arguments[2])!
let x2 = Double(CommandLine.arguments[3])!
let y2 = Double(CommandLine.arguments[4])!
let start = CGPoint(x: x1, y: y1)
if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
    down.post(tap: .cghidEventTap)
}
let steps = 12
for s in 1...steps {
    let t = Double(s) / Double(steps)
    let p = CGPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t)
    if let mv = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left) {
        mv.post(tap: .cghidEventTap)
    }
    usleep(25_000)
}
let end = CGPoint(x: x2, y: y2)
if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
    up.post(tap: .cghidEventTap)
}
print("ok")
"""


def compile_swift_helper(name: str, code: str, out_dir: pathlib.Path) -> pathlib.Path:
    src = out_dir / f"{name}.swift"
    bin_path = out_dir / name
    src.write_text(code, encoding="utf-8")
    subprocess.run(["swiftc", "-O", str(src), "-o", str(bin_path)], check=True)
    return bin_path


@dataclasses.dataclass
class StageEnv:
    root: pathlib.Path
    home: pathlib.Path
    config_dir: pathlib.Path
    share_dir: pathlib.Path
    bots_dir: pathlib.Path
    assets_dir: pathlib.Path
    token_path: pathlib.Path
    lock_path: pathlib.Path
    app_path: pathlib.Path
    bundle_id: str
    port: int
    tts_port: int
    helpers_dir: pathlib.Path
    shots_dir: pathlib.Path
    proc: subprocess.Popen[str] | None = None
    token: str = "iso-ux-test-token-0123456789abcdef"

    def list_windows(self) -> list[dict[str, Any]]:
        assert self.proc is not None
        out = subprocess.check_output(
            [str(self.helpers_dir / "list_windows"), str(self.proc.pid)],
            text=True,
        )
        return json.loads(out)

    def pet_windows(self, only_onscreen: bool = True) -> list[dict[str, Any]]:
        wins = self.list_windows()
        res = []
        for w in wins:
            # Pet windows are floating layer=3 (bubbles layer=4), width>=60, height>=60, no title
            if w["layer"] == 3 and w["width"] >= 60 and w["height"] >= 60 and w["name"] == "":
                if not only_onscreen or (w["onscreen"] and w["alpha"] > 0.05):
                    res.append(w)
        res.sort(key=lambda x: (x["x"], x["y"], x["id"]))
        return res

    def bubble_windows(self, only_onscreen: bool = True) -> list[dict[str, Any]]:
        wins = self.list_windows()
        res = []
        for w in wins:
            if w["layer"] == 4 and w["width"] >= 40 and w["height"] >= 20 and w["name"] == "":
                if not only_onscreen or (w["onscreen"] and w["alpha"] > 0.05):
                    res.append(w)
        return res

    def capture_window(self, win_id: int, label: str) -> tuple[pathlib.Path, dict[str, Any]]:
        out = self.shots_dir / f"{label}.png"
        rc = subprocess.run(
            ["screencapture", "-x", "-o", "-l", str(win_id), str(out)],
            capture_output=True,
            text=True,
        )
        if rc.returncode != 0 or not out.exists():
            return out, {"error": f"screencapture_failed:{rc.returncode}:{rc.stderr.strip()}"}
        sample_out = subprocess.check_output(
            [str(self.helpers_dir / "sample_png"), str(out)],
            text=True,
        )
        stats = json.loads(sample_out)
        # Classify dominant synthetic bot color
        counts = {
            "alpha_red": stats.get("red", 0),
            "beta_blue": stats.get("blue", 0),
            "gamma_green": stats.get("green", 0),
            "yellow": stats.get("yellow", 0),
        }
        dom = max(counts, key=lambda k: counts[k]) if max(counts.values()) >= 80 else "unknown_or_procedural"
        stats["dominant"] = dom
        return out, stats

    def snapshot_pets(self, tag: str) -> list[dict[str, Any]]:
        pets = self.pet_windows(only_onscreen=True)
        out = []
        for idx, w in enumerate(pets):
            shot_path, stats = self.capture_window(w["id"], f"{tag}_pet{idx}_w{w['id']}")
            out.append({
                "window": w,
                "screenshot": str(shot_path),
                "color_stats": stats,
            })
        return out

    def http(self, method: str, path: str, body: dict[str, Any] | None = None, empty: bool = False) -> tuple[int, Any]:
        if empty:
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=3)
            try:
                headers = {
                    "Authorization": f"Bearer {self.token}",
                    "X-Orca-Pet-Token": self.token,
                    "Content-Length": "0",
                }
                conn.request(method, path, body=b"", headers=headers)
                resp = conn.getresponse()
                raw = resp.read().decode("utf-8", errors="replace")
                try:
                    return resp.status, json.loads(raw) if raw else None
                except Exception:
                    return resp.status, raw
            finally:
                conn.close()
        url = f"http://127.0.0.1:{self.port}{path}"
        headers = {
            "Authorization": f"Bearer {self.token}",
            "X-Orca-Pet-Token": self.token,
        }
        data: bytes | None = None
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=3) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                try:
                    return resp.status, json.loads(raw) if raw else None
                except Exception:
                    return resp.status, raw
        except urllib.error.HTTPError as e:
            raw = e.read().decode("utf-8", errors="replace")
            try:
                return e.code, json.loads(raw) if raw else None
            except Exception:
                return e.code, raw

    def send_event(self, payload: dict[str, Any]) -> tuple[int, Any]:
        return self.http("POST", "/event", payload)

    def send_orca_status(
        self,
        bot: str,
        state: str,
        session_id: str,
        event_id: str,
        display_name: str | None = None,
        occurred_at_ms: int | None = None,
        activity: str | None = None,
        connection_id: str | None = None,
    ) -> tuple[int, Any]:
        ts = occurred_at_ms if occurred_at_ms is not None else int(time.time() * 1000)
        payload: dict[str, Any] = {
            "v": 2,
            "type": "agent.status",
            "source": "orca",
            "harness": "orca",
            "event_id": event_id,
            "occurred_at_ms": ts,
            "state": state,
            "session_id": session_id,
            "bot": bot,
            "host_bundle": "com.stablyai.orca",
        }
        if display_name:
            payload["display_name"] = display_name
        if activity:
            payload["activity"] = activity
        if connection_id:
            payload["connection_id"] = connection_id
        return self.send_event(payload)

    def send_workspace_changed(self, bot: str, display_name: str | None = None, occurred_at_ms: int | None = None) -> tuple[int, Any]:
        ts = occurred_at_ms if occurred_at_ms is not None else int(time.time() * 1000)
        payload: dict[str, Any] = {
            "type": "workspace.changed",
            "source": "orca",
            "bot": bot,
            "occurred_at_ms": ts,
        }
        if display_name:
            payload["display_name"] = display_name
        return self.send_event(payload)

    def send_sync(self, entries: list[dict[str, Any]]) -> tuple[int, Any]:
        return self.send_event({
            "type": "sync",
            "source": "orca",
            "bots": entries,
            "occurred_at_ms": int(time.time() * 1000),
        })

    def launch(self) -> None:
        env = os.environ.copy()
        env.update({
            "HOME": str(self.home),
            "ORCA_PET_STAGE_ISOLATED": "1",
            "ORCA_PET_STAGE_DISABLE_SMAPPSERVICE": "1",
            "ORCA_PET_STAGE_NO_DEFAULT_PETS": "1",
            "ORCA_PET_STAGE_PORT": str(self.port),
            "ORCA_PET_STAGE_LOCK_PATH": str(self.lock_path),
            "ORCA_PET_STAGE_TOKEN_PATH": str(self.token_path),
            "ORCA_PET_STAGE_ROOT": str(self.share_dir),
            "ORCA_PET_STAGE_CONFIG_PATH": str(self.config_dir / "config.json"),
            "ORCA_BOTS_DIR": str(self.bots_dir),
            "ORCA_PET_ASSETS_DIR": str(self.assets_dir),
        })
        exe = self.app_path / "Contents" / "MacOS" / "OrcaPetStage"
        log_file = open(self.root / "stage.log", "a", encoding="utf-8")
        self.proc = subprocess.Popen(
            [str(exe)],
            env=env,
            stdout=log_file,
            stderr=log_file,
            text=True,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(f"Isolated Stage exited early with code {self.proc.returncode}")
            try:
                code, _ = self.http("GET", "/health")
                if code == 200:
                    if self.token_path.exists():
                        self.token = self.token_path.read_text(encoding="utf-8").strip()
                    return
            except Exception:
                pass
            time.sleep(0.2)
        raise RuntimeError("Isolated Stage did not answer /health within 10s")

    def stop(self) -> None:
        if self.proc is not None and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2)
        self.proc = None

    def read_config(self) -> dict[str, Any]:
        return json.loads((self.config_dir / "config.json").read_text(encoding="utf-8"))

    def read_state(self) -> dict[str, Any]:
        p = self.share_dir / "state.json"
        return json.loads(p.read_text(encoding="utf-8")) if p.exists() else {}


def build_temp_app(binary: pathlib.Path, app_path: pathlib.Path, bundle_id: str) -> None:
    contents = app_path / "Contents"
    macos = contents / "MacOS"
    resources = contents / "Resources"
    macos.mkdir(parents=True, exist_ok=True)
    resources.mkdir(parents=True, exist_ok=True)
    dest_exe = macos / "OrcaPetStage"
    shutil.copy2(binary, dest_exe)
    os.chmod(dest_exe, 0o755)
    plist = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleDisplayName": "AI Pet Stage UXTest",
        "CFBundleExecutable": "OrcaPetStage",
        "CFBundleIdentifier": bundle_id,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "AI Pet Stage UXTest",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.5.0",
        "CFBundleVersion": "5",
        "LSMinimumSystemVersion": "13.0",
        "LSUIElement": True,
        "NSHighResolutionCapable": True,
    }
    with open(contents / "Info.plist", "wb") as f:
        plistlib.dump(plist, f)


def prepare_env(
    root: pathlib.Path,
    binary: pathlib.Path,
    port: int,
    tts_port: int,
    max_concurrent: int,
    mixed_placements: bool,
    helpers_dir: pathlib.Path,
    display_mode: str = "desktop",
) -> StageEnv:
    home = root / "home"
    config_dir = home / ".config" / "orca-pet-stage"
    share_dir = home / ".local" / "share" / "orca-pet-stage"
    bots_dir = root / "bots"
    assets_dir = root / "assets"
    shots_dir = root / "shots"
    for d in (home, config_dir, share_dir, bots_dir, assets_dir, shots_dir):
        d.mkdir(parents=True, exist_ok=True)
    os.chmod(config_dir, 0o700)
    os.chmod(share_dir, 0o700)

    token = "iso-ux-test-token-0123456789abcdef"
    token_path = share_dir / "auth.token"
    token_path.write_text(token + "\n", encoding="utf-8")
    os.chmod(token_path, 0o600)
    lock_path = share_dir / "instance.lock"

    # Generic distinct sprite packs
    # alpha (AUTO): bright RED square
    write_pet_pack(assets_dir, "alpha", "alpha", "Alpha Red Square", "#E53935", (229, 57, 53, 255), (120, 15, 15, 255), "square")
    # beta (EXPLICIT): bright BLUE diamond stored under neutral pack id "generic-beta-skin"
    write_pet_pack(assets_dir, "generic-beta-skin", "generic-beta-skin", "Generic Blue Diamond", "#1E88E5", (30, 136, 229, 255), (10, 50, 110, 255), "diamond")
    # gamma (AUTO): bright GREEN cross
    write_pet_pack(assets_dir, "gamma", "gamma", "Gamma Green Cross", "#43A047", (67, 160, 71, 255), (20, 80, 25, 255), "cross")
    # extra skin for preview/cancel/save test: bright YELLOW circle
    write_pet_pack(assets_dir, "generic-yellow-orb", "generic-yellow-orb", "Generic Yellow Orb", "#FDD835", (253, 216, 53, 255), (140, 100, 0, 255), "circle")

    # 9 generic Orca bots (mirrors multi-bot scrollable list UX)
    bot_defs = [
        ("alpha", "Alpha", "#E53935"),
        ("beta", "Beta", "#1E88E5"),
        ("gamma", "Gamma", "#43A047"),
        ("delta", "Delta", "#8E24AA"),
        ("epsilon", "Epsilon", "#FB8C00"),
        ("zeta", "Zeta", "#00ACC1"),
        ("eta", "Eta", "#5E35B1"),
        ("theta", "Theta", "#D81B60"),
        ("iota", "Iota", "#546E7A"),
    ]
    for slug, name, color in bot_defs:
        d = bots_dir / slug
        d.mkdir(parents=True, exist_ok=True)
        (d / "bot.json").write_text(
            json.dumps({"id": slug, "name": name, "avatarColor": color}, indent=2) + "\n",
            encoding="utf-8",
        )

    config = {
        "schemaVersion": 2,
        "enabled": True,
        "paused": False,
        "language": "zh",
        "hostMode": "all" if display_mode == "desktop" else "hosts",
        "displayMode": display_mode,
        "bubbleStyle": "default",
        "maxConcurrentPets": max_concurrent,
        "orca_split_named_bots": True,
        "showDiscoveredBots": False,
        "pinnedBots": [],
        "botPets": {
            "beta": "generic-beta-skin",
        },
        "petsDirs": [str(assets_dir)],
        "edgePeekEnabled": True,
        "hideInFullscreen": False,
        "engagedWindowSec": 600,
        "ttsSpeakEnabled": True,
        "ttsSpeakUrl": f"http://127.0.0.1:{tts_port}/enqueue",
        "ttsStatusUrl": f"http://127.0.0.1:{tts_port}/status",
        "askingSoundEnabled": False,
        "doneSoundEnabled": False,
        "interactionEffectsEnabled": True,
        "clickCooldownSec": 0.5,
        "spriteScale": 1,
    }
    cfg_path = config_dir / "config.json"
    cfg_path.write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
    os.chmod(cfg_path, 0o600)

    if mixed_placements:
        # Mirror live state.json key mix & 3pt overlap ("orca:alpha", "gamma" at 139, "beta" at 136)
        state = {
            "schemaVersion": 2,
            "hiddenBots": [],
            "peekEdges": {},
            "placements": {
                "orca:alpha": {
                    "anchorX": 136,
                    "anchorY": 4,
                    "isRelativeToOrca": True,
                    "relativeEdge": "left",
                    "relativeOffsetX": 84,
                    "relativeOffsetY": 4,
                    "roamRadius": 75,
                },
                "gamma": {
                    "anchorX": 191,
                    "anchorY": 4,
                    "isRelativeToOrca": True,
                    "relativeEdge": "left",
                    "relativeOffsetX": 139,
                    "relativeOffsetY": 4,
                    "roamRadius": 75,
                },
                "beta": {
                    "anchorX": 188,
                    "anchorY": 4,
                    "isRelativeToOrca": True,
                    "relativeEdge": "left",
                    "relativeOffsetX": 136,
                    "relativeOffsetY": 4,
                    "roamRadius": 75,
                },
            },
        }
        st_path = share_dir / "state.json"
        st_path.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
        os.chmod(st_path, 0o600)

    bundle_id = "com.local.orca-pet-stage-uxtest"
    app_path = root / "AI Pet Stage UXTest.app"
    build_temp_app(binary, app_path, bundle_id)

    return StageEnv(
        root=root,
        home=home,
        config_dir=config_dir,
        share_dir=share_dir,
        bots_dir=bots_dir,
        assets_dir=assets_dir,
        token_path=token_path,
        lock_path=lock_path,
        app_path=app_path,
        bundle_id=bundle_id,
        port=port,
        tts_port=tts_port,
        helpers_dir=helpers_dir,
        shots_dir=shots_dir,
        token=token,
    )


def rect_overlap_ratio(a: dict[str, Any], b: dict[str, Any]) -> float:
    ax1, ay1 = a["x"], a["y"]
    ax2, ay2 = ax1 + a["width"], ay1 + a["height"]
    bx1, by1 = b["x"], b["y"]
    bx2, by2 = bx1 + b["width"], by1 + b["height"]
    ix = max(0.0, min(ax2, bx2) - max(ax1, bx1))
    iy = max(0.0, min(ay2, by2) - max(ay1, by1))
    inter = ix * iy
    min_area = max(1.0, min(a["width"] * a["height"], b["width"] * b["height"]))
    return inter / min_area


def run_scenarios(args: argparse.Namespace) -> dict[str, Any]:
    work = pathlib.Path(tempfile.mkdtemp(prefix="pet160-ux-run-")) if not args.out_dir else pathlib.Path(args.out_dir)
    work.mkdir(parents=True, exist_ok=True)
    helpers = work / "helpers"
    helpers.mkdir(parents=True, exist_ok=True)
    compile_swift_helper("list_windows", SWIFT_LIST_WINDOWS, helpers)
    compile_swift_helper("sample_png", SWIFT_SAMPLE_PNG, helpers)
    compile_swift_helper("click", SWIFT_CLICK, helpers)
    compile_swift_helper("drag", SWIFT_DRAG, helpers)

    tts_server, tts_state = start_mock_tts(args.tts_port)
    results: dict[str, Any] = {
        "binary": str(args.binary),
        "work_dir": str(work),
        "port": args.port,
        "tts_port": args.tts_port,
        "scenarios": {},
    }

    binary = pathlib.Path(args.binary).resolve()
    env = prepare_env(
        root=work / "run1",
        binary=binary,
        port=args.port,
        tts_port=args.tts_port,
        max_concurrent=2,
        mixed_placements=True,
        helpers_dir=helpers,
        display_mode="desktop",
    )

    try:
        env.launch()
        time.sleep(1.5)

        # S1: Idle state
        s1_pets = env.snapshot_pets("s1_idle")
        _, state_snap = env.http("GET", "/state")
        orca_conn_id = None
        if isinstance(state_snap, dict):
            oc = state_snap.get("orca_connection")
            if isinstance(oc, dict) and isinstance(oc.get("connection_id"), str):
                orca_conn_id = oc["connection_id"]
        results["scenarios"]["S1_idle"] = {
            "onscreen_pets": len(s1_pets),
            "pets": s1_pets,
            "orca_connection_id": orca_conn_id,
            "state_summary": state_snap,
        }

        # S2: Click alpha (workspace.changed) after beta had a session, verify who pops out
        now = int(time.time() * 1000)
        r_ws_alpha = env.send_workspace_changed("alpha", display_name="Alpha", occurred_at_ms=now)
        time.sleep(1.5)
        s2a = env.snapshot_pets("s2a_ws_alpha_only")
        r_work_alpha = env.send_orca_status("alpha", "working", "sess-a1", "evt-a1", display_name="Alpha", occurred_at_ms=now + 100, activity="thinking", connection_id=orca_conn_id)
        time.sleep(1.5)
        s2b = env.snapshot_pets("s2b_alpha_working")
        # Now send beta working
        r_work_beta = env.send_orca_status("beta", "working", "sess-b1", "evt-b1", display_name="Beta", occurred_at_ms=now + 200, activity="thinking", connection_id=orca_conn_id)
        time.sleep(1.5)
        s2c = env.snapshot_pets("s2c_alpha_and_beta_working")
        # Check overlap between onscreen pets
        overlaps_s2c = []
        for i in range(len(s2c)):
            for j in range(i + 1, len(s2c)):
                overlaps_s2c.append({
                    "pair": [i, j],
                    "ratio": round(rect_overlap_ratio(s2c[i]["window"], s2c[j]["window"]), 3),
                })
        results["scenarios"]["S2_switch_and_overlap"] = {
            "r_ws_alpha": r_ws_alpha,
            "r_work_alpha": r_work_alpha,
            "r_work_beta": r_work_beta,
            "s2a_ws_alpha_only": s2a,
            "s2b_alpha_working": s2b,
            "s2c_dual_working": s2c,
            "s2c_overlaps": overlaps_s2c,
        }

        # S3: Click the visible pet at its center and record TTS routing
        tts_state.clear()
        s3_clicks = []
        for idx, p in enumerate(s2c):
            w = p["window"]
            cx = w["x"] + w["width"] / 2.0
            cy = w["y"] + w["height"] / 2.0
            if args.real_pointer:
                subprocess.run([str(helpers / "click"), f"{cx:.1f}", f"{cy:.1f}"], check=False)
                time.sleep(1.2)
            s3_clicks.append({"idx": idx, "dominant": p["color_stats"]["dominant"], "center": [cx, cy]})
        results["scenarios"]["S3_click_routing"] = {
            "real_pointer_used": args.real_pointer,
            "clicks": s3_clicks,
            "tts_requests": tts_state.snapshot(),
        }

        # S4: Queue backfill with maxConcurrentPets=2 (add gamma while alpha & beta working, then finish alpha)
        now = int(time.time() * 1000)
        r_work_gamma = env.send_orca_status("gamma", "working", "sess-g1", "evt-g1", display_name="Gamma", occurred_at_ms=now, activity="coding", connection_id=orca_conn_id)
        time.sleep(1.5)
        s4a = env.snapshot_pets("s4a_three_working_max2")
        # Finish alpha -> idle
        env.send_orca_status("alpha", "idle", "sess-a1", "evt-a2", display_name="Alpha", occurred_at_ms=now + 200, connection_id=orca_conn_id)
        time.sleep(2.0)
        s4b = env.snapshot_pets("s4b_after_alpha_idle")
        results["scenarios"]["S4_queue_backfill"] = {
            "r_work_gamma": r_work_gamma,
            "s4a_three_working_max2": s4a,
            "s4b_after_alpha_idle": s4b,
        }

        # S5: Rapid sequential switching alpha <-> beta, then settle on alpha with stale beta event
        now = int(time.time() * 1000)
        # Clear gamma & beta first
        env.send_orca_status("gamma", "idle", "sess-g1", "evt-g2", display_name="Gamma", occurred_at_ms=now, connection_id=orca_conn_id)
        env.send_orca_status("beta", "idle", "sess-b1", "evt-b2", display_name="Beta", occurred_at_ms=now, connection_id=orca_conn_id)
        time.sleep(1.2)
        seq = 0
        for hop in range(5):
            seq += 1
            env.send_workspace_changed("alpha", display_name="Alpha", occurred_at_ms=now + seq * 100)
            env.send_orca_status("alpha", "working", f"sess-ra-{hop}", f"evt-ra-{hop}", display_name="Alpha", occurred_at_ms=now + seq * 100 + 10, connection_id=orca_conn_id)
            time.sleep(0.08)
            seq += 1
            env.send_orca_status("alpha", "idle", f"sess-ra-{hop}", f"evt-ra-end-{hop}", display_name="Alpha", occurred_at_ms=now + seq * 100, connection_id=orca_conn_id)
            env.send_workspace_changed("beta", display_name="Beta", occurred_at_ms=now + seq * 100 + 10)
            env.send_orca_status("beta", "working", f"sess-rb-{hop}", f"evt-rb-{hop}", display_name="Beta", occurred_at_ms=now + seq * 100 + 20, connection_id=orca_conn_id)
            time.sleep(0.08)
            env.send_orca_status("beta", "idle", f"sess-rb-{hop}", f"evt-rb-end-{hop}", display_name="Beta", occurred_at_ms=now + seq * 100 + 30, connection_id=orca_conn_id)
        # Final: focus alpha and send alpha working + stale beta working (older timestamp!)
        final_ts = now + 5000
        env.send_workspace_changed("alpha", display_name="Alpha", occurred_at_ms=final_ts)
        env.send_orca_status("alpha", "working", "sess-final-a", "evt-final-a", display_name="Alpha", occurred_at_ms=final_ts + 50, connection_id=orca_conn_id)
        r_stale_beta = env.send_orca_status("beta", "working", "sess-stale-b", "evt-stale-b", display_name="Beta", occurred_at_ms=now - 5000, connection_id=orca_conn_id)
        time.sleep(1.5)
        s5_final = env.snapshot_pets("s5_rapid_switch_plus_stale_beta")
        results["scenarios"]["S5_rapid_switch_stale_event"] = {
            "r_stale_beta_http": r_stale_beta,
            "onscreen_pets": len(s5_final),
            "pets": s5_final,
        }

        # S6: Workspace switch to alpha while beta sends sync=working or asking
        now = int(time.time() * 1000)
        env.send_orca_status("beta", "idle", "sess-stale-b", "evt-stale-b-clear", display_name="Beta", occurred_at_ms=now, connection_id=orca_conn_id)
        time.sleep(1.0)
        r_sync = env.send_sync([
            {"bot": "beta", "display_name": "Beta", "session_id": "sess-sync-b", "state": "working", "occurred_at_ms": now + 100}
        ])
        env.send_workspace_changed("alpha", display_name="Alpha", occurred_at_ms=now + 150)
        time.sleep(1.5)
        s6_sync = env.snapshot_pets("s6_alpha_focus_beta_sync_working")
        r_beta_ask = env.send_orca_status("beta", "asking", "sess-ask-b", "evt-ask-b", display_name="Beta", occurred_at_ms=now + 300, activity="asking", connection_id=orca_conn_id)
        time.sleep(1.5)
        s6_ask = env.snapshot_pets("s6_alpha_focus_beta_asking")
        results["scenarios"]["S6_background_sync_and_asking"] = {
            "r_sync_http": r_sync,
            "r_beta_ask_http": r_beta_ask,
            "s6_sync": s6_sync,
            "s6_ask": s6_ask,
        }

        # S7: Open Settings window via POST /ui/open-settings (try empty no-CT first, then JSON {})
        r_open = env.http("POST", "/ui/open-settings", empty=True)
        r_open_json = None
        if r_open[0] not in (200, 204):
            r_open_json = env.http("POST", "/ui/open-settings", body={})
        time.sleep(1.5)
        all_wins = env.list_windows()
        settings_wins = [w for w in all_wins if w["name"] == "宠物设置" or w["layer"] == 0 and w["width"] >= 500]
        ax_info = None
        if settings_wins:
            sw = settings_wins[0]
            ax = subprocess.run(
                [
                    "orca", "computer", "get-app-state",
                    "--app", f"pid:{env.proc.pid}",
                    "--window-id", str(sw["id"]),
                    "--no-screenshot", "--json",
                ],
                capture_output=True,
                text=True,
            )
            try:
                ax_info = json.loads(ax.stdout)
            except Exception:
                ax_info = {"raw": ax.stdout[:1000], "stderr": ax.stderr[:500]}
        results["scenarios"]["S7_settings_window"] = {
            "open_http_empty": r_open,
            "open_http_json": r_open_json,
            "settings_windows": settings_wins,
            "ax_ok": ax_info.get("ok") if isinstance(ax_info, dict) else False,
            "ax_tree": (
                ax_info.get("result", {}).get("snapshot", {}).get("treeText")
                if isinstance(ax_info, dict) and ax_info.get("ok")
                else ax_info
            ),
        }

        results["final_state_json"] = env.read_state()
        results["final_config_json"] = env.read_config()
    finally:
        if not args.keep_running:
            env.stop()
            tts_server.shutdown()
        else:
            print(f"KEEP_RUNNING pid={env.proc.pid if env.proc else None} port={env.port} tts_port={env.tts_port} work={work}", file=sys.stderr)

    report_path = work / "report.json"
    report_path.write_text(json.dumps(results, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(str(report_path))
    return results


def main() -> int:
    p = argparse.ArgumentParser(description="Isolated black-box UX regression harness for AI Pet Stage")
    p.add_argument("--binary", required=True, help="Path to built OrcaPetStage executable")
    p.add_argument("--port", type=int, default=29888, help="Isolated Stage HTTP port (must not be 19882)")
    p.add_argument("--tts-port", type=int, default=29889, help="Isolated mock TTS HTTP port")
    p.add_argument("--out-dir", default="", help="Optional output directory for screenshots and report.json")
    p.add_argument("--real-pointer", action="store_true", help="Send real CGEvent clicks (moves cursor)")
    p.add_argument("--keep-running", action="store_true", help="Keep isolated Stage alive for manual inspection")
    args = p.parse_args()
    if args.port == 19882:
        print("ERROR: --port must not equal live port 19882", file=sys.stderr)
        return 2
    run_scenarios(args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
