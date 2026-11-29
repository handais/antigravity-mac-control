#!/usr/bin/env python3
"""Native macOS HUD client, incremental Swift builder, redactor, and CLI for mac-control."""

import argparse
import ctypes
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import time


SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SWIFT_SRC = os.path.join(SCRIPT_DIR, "hud", "MacControlHUD.swift")


def get_cache_dir():
    base = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    return os.path.join(base, "antigravity-mac-control")


def get_config_file():
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    return os.path.join(base, "antigravity-mac-control", "hud.json")


CACHE_DIR = get_cache_dir()
CONFIG_FILE = get_config_file()
SOCKET_PATH = os.path.join(CACHE_DIR, "hud.sock")
PID_PATH = os.path.join(CACHE_DIR, "hud.pid")
LOCK_PATH = os.path.join(CACHE_DIR, "hud-build.lock")


def is_enabled():
    """Return True if HUD visualization is supported and enabled."""
    if sys.platform != "darwin":
        return False
    env_val = os.environ.get("MAC_CONTROL_HUD", "").strip().lower()
    if env_val in ("0", "false", "off", "no"):
        return False
    if env_val in ("1", "true", "on", "yes"):
        return True
    if os.path.isfile(CONFIG_FILE):
        try:
            with open(CONFIG_FILE, "r", encoding="utf-8") as f:
                data = json.load(f)
            if isinstance(data, dict) and "enabled" in data:
                return bool(data["enabled"])
        except Exception:
            pass
    return True


def set_enabled(enabled):
    """Persist user HUD preference in ~/.config/antigravity-mac-control/hud.json."""
    cfg_dir = os.path.dirname(CONFIG_FILE)
    os.makedirs(cfg_dir, exist_ok=True)
    tmp_path = f"{CONFIG_FILE}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump({"enabled": bool(enabled)}, f, indent=2)
        f.write("\n")
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, CONFIG_FILE)


def source_hash():
    with open(SWIFT_SRC, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()[:12]


def expected_binary_path():
    return os.path.join(CACHE_DIR, f"mac-control-hud-{source_hash()}")


def ensure_binary(force_rebuild=False):
    """Compile MacControlHUD.swift into ~/.cache/antigravity-mac-control/ if missing."""
    if sys.platform != "darwin":
        raise RuntimeError("macOS only")
    if not os.path.isfile(SWIFT_SRC):
        raise FileNotFoundError(f"Missing Swift source: {SWIFT_SRC}")

    os.makedirs(CACHE_DIR, exist_ok=True)
    target = expected_binary_path()
    if not force_rebuild and os.path.isfile(target) and os.access(target, os.X_OK):
        return target

    swiftc = shutil.which("swiftc")
    if not swiftc:
        raise RuntimeError("swiftc not found")

    with open(LOCK_PATH, "w", encoding="utf-8") as lock_f:
        fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)
        try:
            if not force_rebuild and os.path.isfile(target) and os.access(target, os.X_OK):
                return target

            tmp_bin = f"{target}.tmp.{os.getpid()}"
            proc = subprocess.run(
                [
                    swiftc,
                    "-O",
                    "-swift-version",
                    "5",
                    "-framework",
                    "AppKit",
                    "-framework",
                    "QuartzCore",
                    SWIFT_SRC,
                    "-o",
                    tmp_bin,
                ],
                capture_output=True,
                text=True,
                timeout=60,
            )
            if proc.returncode != 0:
                try:
                    os.unlink(tmp_bin)
                except OSError:
                    pass
                err = (proc.stderr or proc.stdout or "swiftc failed").strip()
                raise RuntimeError(err)

            os.chmod(tmp_bin, 0o755)
            os.replace(tmp_bin, target)

            # Stop any older daemon running an outdated binary hash
            if read_pid():
                stop_daemon()

            # Remove stale versions from previous source hashes
            for entry in os.listdir(CACHE_DIR):
                if entry.startswith("mac-control-hud-") and not entry.endswith(".tmp"):
                    full = os.path.join(CACHE_DIR, entry)
                    if full != target:
                        try:
                            os.unlink(full)
                        except OSError:
                            pass
            return target
        finally:
            fcntl.flock(lock_f.fileno(), fcntl.LOCK_UN)


def read_pid():
    if not os.path.isfile(PID_PATH):
        return None
    try:
        with open(PID_PATH, "r", encoding="utf-8") as f:
            pid = int(f.read().strip())
        os.kill(pid, 0)
        return pid
    except Exception:
        return None


def is_daemon_running():
    return bool(read_pid() and os.path.exists(SOCKET_PATH))


def _start_daemon():
    binary = ensure_binary()
    os.makedirs(CACHE_DIR, exist_ok=True)
    subprocess.Popen(
        [binary, "--socket", SOCKET_PATH, "--pid", PID_PATH],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        close_fds=True,
    )
    deadline = time.monotonic() + 1.2
    while time.monotonic() < deadline:
        if os.path.exists(SOCKET_PATH) and read_pid():
            return True
        time.sleep(0.03)
    return os.path.exists(SOCKET_PATH)


def _encode_payload(payload):
    clean = {}
    for k, v in payload.items():
        if v is None:
            continue
        if isinstance(v, str):
            clean[k] = v[:180]
        elif isinstance(v, list):
            clean[k] = [str(item)[:16] for item in v[:8]]
        else:
            clean[k] = v
    raw = json.dumps(clean, ensure_ascii=False).encode("utf-8")
    if len(raw) > 1400:
        clean.pop("detail", None)
        clean.pop("toast", None)
        raw = json.dumps(clean, ensure_ascii=False).encode("utf-8")
    return raw[:1400]


def _sendto_socket(raw_bytes):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    try:
        sock.setblocking(False)
        sock.sendto(raw_bytes, SOCKET_PATH)
        return True
    finally:
        sock.close()


def send_raw_event(payload, start_if_needed=True):
    """Best-effort, non-blocking send of a JSON datagram to the HUD daemon."""
    if not is_enabled():
        return False
    raw = _encode_payload(payload)
    try:
        return _sendto_socket(raw)
    except (FileNotFoundError, ConnectionRefusedError, OSError):
        if not start_if_needed:
            return False
        try:
            if not _start_daemon():
                return False
            return _sendto_socket(raw)
        except Exception:
            return False


def stop_daemon():
    pid = read_pid()
    if os.path.exists(SOCKET_PATH):
        try:
            _sendto_socket(_encode_payload({"event": "shutdown"}))
            time.sleep(0.08)
        except Exception:
            pass
    if pid:
        try:
            os.kill(pid, signal.SIGTERM)
        except Exception:
            pass
    for p in (SOCKET_PATH, PID_PATH):
        try:
            if os.path.exists(p):
                os.unlink(p)
        except OSError:
            pass


def capture_prepare(wait_sec=0.04):
    """Hide active HUD overlays before screencapture without starting a stopped HUD."""
    if sys.platform != "darwin" or not os.path.exists(SOCKET_PATH):
        return False
    try:
        _sendto_socket(_encode_payload({"event": "capture_prepare"}))
        time.sleep(wait_sec)
        return True
    except Exception:
        return False


def parse_coords(value):
    if not isinstance(value, str):
        return None
    m = re.match(r"^\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*$", value)
    if not m:
        return None
    return float(m.group(1)), float(m.group(2))


def format_hotkey_keycaps(keys_str):
    if not isinstance(keys_str, str) or not keys_str.strip():
        return []
    mapping = {
        "cmd": "⌘",
        "command": "⌘",
        "shift": "⇧",
        "alt": "⌥",
        "option": "⌥",
        "opt": "⌥",
        "ctrl": "⌃",
        "control": "⌃",
        "fn": "fn",
        "return": "⏎",
        "enter": "⏎",
        "tab": "⇥",
        "escape": "⎋",
        "esc": "⎋",
        "delete": "⌫",
        "backspace": "⌫",
        "space": "␣",
        "arrow_up": "↑",
        "arrow_down": "↓",
        "arrow_left": "←",
        "arrow_right": "→",
        "up": "↑",
        "down": "↓",
        "left": "←",
        "right": "→",
    }
    caps = []
    for part in re.split(r"[,+]", keys_str):
        token = part.strip().lower()
        if not token:
            continue
        caps.append(mapping.get(token, token.upper()))
    return caps


def extract_coords_from_text(text):
    """Extract fallback (x, y) coordinates from Peekaboo tool output when element ID was used."""
    if not isinstance(text, str):
        return None
    for pattern in (
        r'"x"\s*:\s*(-?\d+(?:\.\d+)?)\s*,\s*"y"\s*:\s*(-?\d+(?:\.\d+)?)',
        r"\(\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*\)",
        r"at\s+(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)",
    ):
        m = re.search(pattern, text)
        if m:
            return float(m.group(1)), float(m.group(2))
    return None


def _clip_label(val, limit=36):
    if not isinstance(val, str):
        return ""
    s = " ".join(val.split())
    return s if len(s) <= limit else s[: limit - 1] + "…"


def format_peekaboo_event(tool_name, arguments):
    """Map a Peekaboo MCP tool call to a strictly redacted HUD event dict."""
    args = arguments if isinstance(arguments, dict) else {}
    name = (tool_name or "").strip().lower()

    if name == "click":
        coords = parse_coords(args.get("coords"))
        if args.get("double"):
            action = "double_click"
            verb = "双击"
        elif args.get("right"):
            action = "right_click"
            verb = "右键"
        else:
            action = "click"
            verb = "单击"
        target = args.get("on") or args.get("query")
        detail = None
        if coords:
            detail = f"({int(round(coords[0]))}, {int(round(coords[1]))})"
        elif target:
            detail = _clip_label(str(target))
        ev = {
            "event": "action",
            "action": action,
            "title": f"🖱️ {verb}",
            "detail": detail,
            "status": "active",
        }
        if coords:
            ev["x"], ev["y"] = coords
        return ev

    if name == "move":
        coords = parse_coords(args.get("to") or args.get("coordinates"))
        target = args.get("id") or ("center" if args.get("center") else None)
        detail = f"({int(round(coords[0]))}, {int(round(coords[1]))})" if coords else _clip_label(str(target or ""))
        ev = {
            "event": "action",
            "action": "move",
            "title": "↗️ 移动光标",
            "detail": detail or None,
            "status": "active",
        }
        if coords:
            ev["x"], ev["y"] = coords
        return ev

    if name in ("drag", "swipe"):
        start = parse_coords(args.get("from_coords") or args.get("from"))
        end = parse_coords(args.get("to_coords") or args.get("to"))
        verb = "拖拽" if name == "drag" else "滑动"
        detail = None
        if start and end:
            detail = f"({int(round(start[0]))},{int(round(start[1]))}) → ({int(round(end[0]))},{int(round(end[1]))})"
        ev = {
            "event": "action",
            "action": name,
            "title": f"✋ {verb}",
            "detail": detail,
            "status": "active",
        }
        if start and end:
            ev["x"], ev["y"] = start
            ev["x2"], ev["y2"] = end
        return ev

    if name == "scroll":
        dir_map = {"up": "向上", "down": "向下", "left": "向左", "right": "向右"}
        direction = dir_map.get(str(args.get("direction", "")).lower(), "页面")
        amount = args.get("amount", 3)
        toast = f"↕️ {direction}滚动 ×{amount}"
        return {
            "event": "action",
            "action": "scroll",
            "title": f"↕️ {direction}滚动",
            "detail": f"×{amount}",
            "toast": toast,
            "status": "active",
        }

    if name == "hotkey":
        caps = format_hotkey_keycaps(args.get("keys", ""))
        joined = "".join(caps) if caps else "快捷键"
        return {
            "event": "action",
            "action": "hotkey",
            "title": "⌨️ 快捷键",
            "detail": joined,
            "keycaps": caps,
            "status": "active",
        }

    # STRICT PRIVACY REDACTION: never include text/value/alsoText/file paths!
    if name == "paste":
        text = args.get("text")
        if isinstance(text, str) and text:
            summary = f"📋 粘贴文本 · {len(text)} 字符"
        elif args.get("imagePath"):
            summary = "🖼️ 粘贴图片"
        elif args.get("filePath"):
            summary = "📎 粘贴文件"
        elif args.get("dataBase64"):
            summary = "📋 粘贴剪贴板数据"
        else:
            summary = "📋 粘贴内容"
        target_app = _clip_label(args.get("app") or args.get("window_title") or "")
        return {
            "event": "action",
            "action": "paste",
            "title": "📋 安全粘贴",
            "detail": target_app or summary.replace("📋 ", ""),
            "toast": summary,
            "status": "active",
        }

    if name == "type":
        text = args.get("text")
        if isinstance(text, str) and text:
            summary = f"⌨️ 输入文本 · {len(text)} 字符"
        elif args.get("press_return"):
            summary = "⏎ 按下回车"
        elif args.get("escape"):
            summary = "⎋ 按下 Esc"
        elif args.get("delete"):
            summary = "⌫ 删除字符"
        elif args.get("tab"):
            summary = f"⇥ Tab ×{args.get('tab')}"
        else:
            summary = "⌨️ 键盘输入"
        return {
            "event": "action",
            "action": "type",
            "title": "⌨️ 键盘输入",
            "detail": summary.replace("⌨️ ", ""),
            "toast": summary,
            "status": "active",
        }

    if name == "set_value":
        val = args.get("value")
        char_len = len(val) if isinstance(val, str) else 0
        summary = f"✏️ 设置字段 · {char_len} 字符" if char_len else "✏️ 设置字段值"
        return {
            "event": "action",
            "action": "set_value",
            "title": "✏️ 设置字段",
            "detail": f"{char_len} 字符" if char_len else None,
            "toast": summary,
            "status": "active",
        }

    if name == "app":
        act = str(args.get("action", "")).lower()
        verb_map = {
            "launch": "启动应用",
            "quit": "退出应用",
            "relaunch": "重启应用",
            "focus": "聚焦应用",
            "hide": "隐藏应用",
            "unhide": "显示应用",
            "switch": "切换应用",
            "list": "列出应用",
        }
        target = _clip_label(args.get("name") or args.get("to") or args.get("bundleId") or "")
        return {
            "event": "action",
            "action": "app",
            "title": f"🪟 {verb_map.get(act, '应用控制')}",
            "detail": target or None,
            "status": "active",
        }

    if name == "window":
        act = str(args.get("action", "")).lower()
        verb_map = {
            "focus": "聚焦窗口",
            "move": "移动窗口",
            "resize": "调整窗口大小",
            "set-bounds": "调整窗口区域",
            "maximize": "最大化窗口",
            "minimize": "最小化窗口",
            "close": "关闭窗口",
        }
        target = _clip_label(args.get("app") or args.get("title") or "")
        return {
            "event": "action",
            "action": "window",
            "title": f"🪟 {verb_map.get(act, '窗口操作')}",
            "detail": target or None,
            "status": "active",
        }

    if name in ("see", "image"):
        target = _clip_label(args.get("app") or args.get("window_title") or "桌面")
        return {
            "event": "capture_flash",
            "title": "📸 已截屏",
            "detail": target,
            "status": "active",
        }

    if name in ("menu", "dock", "dialog", "space", "perform_action"):
        label_map = {
            "menu": "操作菜单栏",
            "dock": "操作 Dock",
            "dialog": "处理弹窗",
            "space": "切换桌面空间",
            "perform_action": "执行控件动作",
        }
        target = _clip_label(str(args.get("app") or args.get("name") or args.get("action") or ""))
        return {
            "event": "action",
            "action": name,
            "title": f"✨ {label_map.get(name, name)}",
            "detail": target or None,
            "status": "active",
        }

    return {
        "event": "action",
        "action": name or "peekaboo",
        "title": f"🤖 {name or '桌面操作'}",
        "detail": _clip_label(str(args.get("app") or "")) or None,
        "status": "active",
    }


def get_primary_logical_size():
    if sys.platform != "darwin":
        return 1440, 900
    try:
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")

        class CGPoint(ctypes.Structure):
            _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]

        class CGSize(ctypes.Structure):
            _fields_ = [("width", ctypes.c_double), ("height", ctypes.c_double)]

        class CGRect(ctypes.Structure):
            _fields_ = [("origin", CGPoint), ("size", CGSize)]

        cg.CGMainDisplayID.restype = ctypes.c_uint32
        cg.CGDisplayBounds.restype = CGRect
        cg.CGDisplayBounds.argtypes = [ctypes.c_uint32]
        bounds = cg.CGDisplayBounds(cg.CGMainDisplayID())
        return int(round(bounds.size.width)), int(round(bounds.size.height))
    except Exception:
        return 1440, 900


def run_demo():
    if not is_enabled():
        print(json.dumps({"ok": False, "error": "HUD is disabled or non-macOS"}))
        return 1

    ensure_binary()
    w, h = get_primary_logical_size()
    cx, cy = w * 0.5, h * 0.48

    steps = [
        (0.0, format_peekaboo_event("click", {"coords": f"{int(cx - 120)},{int(cy - 40)}"})),
        (0.65, format_peekaboo_event("click", {"coords": f"{int(cx + 90)},{int(cy - 30)}", "double": True})),
        (0.65, format_peekaboo_event("click", {"coords": f"{int(cx)},{int(cy + 70)}", "right": True})),
        (0.65, format_peekaboo_event("drag", {"from_coords": f"{int(cx - 140)},{int(cy + 40)}", "to_coords": f"{int(cx + 150)},{int(cy - 50)}"})),
        (0.75, format_peekaboo_event("hotkey", {"keys": "cmd,shift,k"})),
        (0.70, format_peekaboo_event("paste", {"text": "123456789012345678"})),
        (0.65, format_peekaboo_event("scroll", {"direction": "down", "amount": 3})),
        (0.55, {"event": "capture_flash", "title": "📸 已截屏", "detail": "HUD 演示", "status": "active"}),
        (0.70, {"event": "session_end", "title": "✓ 操控完成", "detail": "演示结束", "status": "done"}),
    ]

    for delay, payload in steps:
        if delay > 0:
            time.sleep(delay)
        send_raw_event(payload, start_if_needed=True)

    time.sleep(1.7)
    print(json.dumps({"ok": True, "demo": "completed"}, ensure_ascii=False))
    return 0


def get_status():
    swiftc = shutil.which("swiftc") if sys.platform == "darwin" else None
    bin_path = expected_binary_path() if sys.platform == "darwin" else None
    pid = read_pid()
    return {
        "ok": True,
        "platform": sys.platform,
        "enabled": is_enabled(),
        "swiftc": swiftc,
        "binaryPath": bin_path,
        "binaryBuilt": bool(bin_path and os.path.isfile(bin_path) and os.access(bin_path, os.X_OK)),
        "running": bool(pid and os.path.exists(SOCKET_PATH)),
        "pid": pid,
        "socketPath": SOCKET_PATH,
        "configPath": CONFIG_FILE,
    }


def main():
    parser = argparse.ArgumentParser(description="mac-control native HUD controller")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_build = sub.add_parser("build", help="Compile MacControlHUD.swift into user cache")
    p_build.add_argument("--force", action="store_true")

    sub.add_parser("status", help="Print HUD status JSON")
    sub.add_parser("enable", help="Enable HUD visualization")
    sub.add_parser("disable", help="Disable HUD visualization and stop daemon")
    sub.add_parser("stop", help="Stop running HUD daemon")
    sub.add_parser("capture-prepare", help="Hide HUD temporarily prior to screencapture")
    sub.add_parser("demo", help="Run a short visual showcase on the desktop")

    p_emit = sub.add_parser("emit", help="Emit a single HUD event")
    p_emit.add_argument("--event", default="action")
    p_emit.add_argument("--action", default="")
    p_emit.add_argument("--title", default=None)
    p_emit.add_argument("--detail", default=None)
    p_emit.add_argument("--toast", default=None)
    p_emit.add_argument("--status", default="active")
    p_emit.add_argument("--x", type=float, default=None)
    p_emit.add_argument("--y", type=float, default=None)
    p_emit.add_argument("--x2", type=float, default=None)
    p_emit.add_argument("--y2", type=float, default=None)
    p_emit.add_argument("--keycaps", default=None, help="Comma-separated keycaps")
    p_emit.add_argument("--no-start", action="store_true")

    args = parser.parse_args()

    if args.cmd == "build":
        try:
            path = ensure_binary(force_rebuild=args.force)
            print(json.dumps({"ok": True, "binaryPath": path}, ensure_ascii=False))
            return 0
        except Exception as exc:
            print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
            return 1

    if args.cmd == "status":
        print(json.dumps(get_status(), indent=2, ensure_ascii=False))
        return 0

    if args.cmd == "enable":
        set_enabled(True)
        print(json.dumps({"ok": True, "enabled": True, "configPath": CONFIG_FILE}, ensure_ascii=False))
        return 0

    if args.cmd == "disable":
        set_enabled(False)
        stop_daemon()
        print(json.dumps({"ok": True, "enabled": False, "configPath": CONFIG_FILE}, ensure_ascii=False))
        return 0

    if args.cmd == "stop":
        stop_daemon()
        print(json.dumps({"ok": True, "running": False}, ensure_ascii=False))
        return 0

    if args.cmd == "capture-prepare":
        prepared = capture_prepare()
        print(json.dumps({"ok": True, "prepared": prepared}))
        return 0

    if args.cmd == "demo":
        return run_demo()

    if args.cmd == "emit":
        payload = {
            "event": args.event,
            "action": args.action or None,
            "title": args.title,
            "detail": args.detail,
            "toast": args.toast,
            "status": args.status,
            "x": args.x,
            "y": args.y,
            "x2": args.x2,
            "y2": args.y2,
        }
        if args.keycaps:
            payload["keycaps"] = format_hotkey_keycaps(args.keycaps)
        ok = send_raw_event(payload, start_if_needed=not args.no_start)
        print(json.dumps({"ok": ok}))
        return 0

    return 0


if __name__ == "__main__":
    sys.exit(main())
