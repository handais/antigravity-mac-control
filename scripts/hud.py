#!/usr/bin/env python3
"""Native macOS HUD client, incremental Swift builder, redactor, and CLI for mac-control."""

import argparse, ctypes, fcntl, hashlib, json, os, re, shutil, signal, socket, subprocess, sys, threading, time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SWIFT_SRC = os.path.join(SCRIPT_DIR, "hud", "MacControlHUD.swift")
get_cache_dir = lambda: os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
get_config_file = lambda: os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "antigravity-mac-control", "hud.json")


def _ensure_private_dir(path):
    os.makedirs(path, mode=0o700, exist_ok=True)
    try:
        os.chmod(path, 0o700)
    except OSError:
        pass
    return path


def _resolve_socket_dir(cache_dir):
    candidate = os.path.join(cache_dir, "hud.sock")
    if len(candidate.encode("utf-8")) < 100:
        return cache_dir
    base = None
    if hasattr(os, "confstr"):
        try:
            base = os.confstr("CS_DARWIN_USER_TEMP_DIR")
        except (OSError, ValueError):
            base = None
    if not base:
        base = "/tmp"
    short_dir = os.path.join(base.rstrip(os.sep), f"ag-mc-{os.getuid()}")
    if os.path.exists(short_dir):
        st = os.lstat(short_dir)
        if not os.path.isdir(short_dir) or os.path.islink(short_dir) or st.st_uid != os.getuid():
            return cache_dir
    _ensure_private_dir(short_dir)
    return short_dir


CACHE_DIR, CONFIG_FILE = get_cache_dir(), get_config_file()
SOCK_DIR = _resolve_socket_dir(CACHE_DIR)
SOCKET_PATH = os.path.join(SOCK_DIR, "hud.sock")
PID_PATH = os.path.join(CACHE_DIR, "hud.pid")
LOCK_PATH = os.path.join(CACHE_DIR, "hud-build.lock")
DAEMON_LOCK_PATH = os.path.join(CACHE_DIR, "hud-daemon.lock")
ACTIVITY_PATH = os.path.join(CACHE_DIR, "last-gui-activity")

_ENABLE_CACHE = _MODE_CACHE = _HASH_CACHE = _DGRAM_SOCK = None
_SOCK_LOCK = threading.Lock()
_COORD_RE = re.compile(r"^\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*$")
_KEY_SPLIT_RE, _HUD_BIN_RE = re.compile(r"[,+]"), re.compile(r"^mac-control-hud-[0-9a-f]{12}$")
_TEXT_COORD_RES = (
    re.compile(r'"x"\s*:\s*(-?\d+(?:\.\d+)?)\s*,\s*"y"\s*:\s*(-?\d+(?:\.\d+)?)'),
    re.compile(r"\(\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*\)"),
    re.compile(r"at\s+(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)"),
)
_KEYCAP_MAP = {
    "cmd": "⌘", "command": "⌘", "shift": "⇧", "alt": "⌥", "option": "⌥", "opt": "⌥", "ctrl": "⌃", "control": "⌃",
    "fn": "fn", "return": "⏎", "enter": "⏎", "tab": "⇥", "escape": "⎋", "esc": "⎋", "delete": "⌫", "backspace": "⌫", "space": "␣",
    "arrow_up": "↑", "arrow_down": "↓", "arrow_left": "←", "arrow_right": "→", "up": "↑", "down": "↓", "left": "←", "right": "→",
}
_APP_VERBS = {"launch": "启动应用", "quit": "退出应用", "relaunch": "重启应用", "focus": "聚焦应用", "hide": "隐藏应用", "unhide": "显示应用", "switch": "切换应用", "list": "列出应用"}
_WIN_VERBS = {"focus": "聚焦窗口", "move": "移动窗口", "resize": "调整窗口大小", "set-bounds": "调整窗口区域", "maximize": "最大化窗口", "minimize": "最小化窗口", "close": "关闭窗口"}
_SPECIAL_TITLES = {"menu": "操作菜单栏", "dock": "操作 Dock", "dialog": "处理弹窗", "space": "切换桌面空间", "perform_action": "执行控件动作"}


def _read_hud_config():
    try:
        st = os.stat(CONFIG_FILE)
        key = (CONFIG_FILE, st.st_mtime_ns, st.st_size)
        if _ENABLE_CACHE and _ENABLE_CACHE[:3] == key:
            return _ENABLE_CACHE[3], (_MODE_CACHE[3] if (_MODE_CACHE and _MODE_CACHE[:3] == key) else "full")
        with open(CONFIG_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            val = bool(data.get("enabled", True))
            mode = str(data.get("mode", "full")).strip().lower()
            if mode not in ("full", "quiet"):
                mode = "full"
            return val, mode, key
    except OSError:
        return None
    except Exception:
        pass
    return None


def is_enabled():
    """Return True if HUD visualization is supported and enabled."""
    global _ENABLE_CACHE, _MODE_CACHE
    if sys.platform != "darwin":
        return False
    env_val = os.environ.get("MAC_CONTROL_HUD", "").strip().lower()
    if env_val in ("0", "false", "off", "no"):
        return False
    if env_val in ("1", "true", "on", "yes"):
        return True
    try:
        st = os.stat(CONFIG_FILE)
        key = (CONFIG_FILE, st.st_mtime_ns, st.st_size)
        if _ENABLE_CACHE and _ENABLE_CACHE[:3] == key:
            return _ENABLE_CACHE[3]
        with open(CONFIG_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            val = bool(data["enabled"]) if "enabled" in data else True
            mode = str(data.get("mode", "full")).strip().lower()
            if mode not in ("full", "quiet"):
                mode = "full"
            _ENABLE_CACHE = (*key, val)
            _MODE_CACHE = (*key, mode)
            return val
    except OSError:
        _ENABLE_CACHE = _MODE_CACHE = None
    except Exception:
        pass
    return True


def get_mode():
    """Return HUD display mode: 'full' (default) or 'quiet' (pill-only, no border/FX)."""
    global _ENABLE_CACHE, _MODE_CACHE
    env_mode = os.environ.get("MAC_CONTROL_HUD_MODE", "").strip().lower()
    if env_mode in ("full", "quiet"):
        return env_mode
    try:
        st = os.stat(CONFIG_FILE)
        key = (CONFIG_FILE, st.st_mtime_ns, st.st_size)
        if _MODE_CACHE and _MODE_CACHE[:3] == key:
            return _MODE_CACHE[3]
        with open(CONFIG_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
        if isinstance(data, dict):
            val = bool(data.get("enabled", True))
            mode = str(data.get("mode", "full")).strip().lower()
            if mode not in ("full", "quiet"):
                mode = "full"
            _ENABLE_CACHE = (*key, val)
            _MODE_CACHE = (*key, mode)
            return mode
    except OSError:
        _ENABLE_CACHE = _MODE_CACHE = None
    except Exception:
        pass
    return "full"


def _write_hud_config(data):
    global _ENABLE_CACHE, _MODE_CACHE
    _ENABLE_CACHE = _MODE_CACHE = None
    _ensure_private_dir(os.path.dirname(CONFIG_FILE))
    tmp = f"{CONFIG_FILE}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, CONFIG_FILE)


def set_enabled(enabled):
    """Persist user HUD enabled preference in ~/.config/antigravity-mac-control/hud.json."""
    cur_mode = get_mode()
    _write_hud_config({"enabled": bool(enabled), "mode": cur_mode})


def set_mode(mode):
    """Persist user HUD display mode ('full' or 'quiet') in ~/.config/antigravity-mac-control/hud.json."""
    norm = str(mode or "full").strip().lower()
    if norm not in ("full", "quiet"):
        raise ValueError(f"Invalid HUD mode: {mode}")
    cur_en = is_enabled() if sys.platform == "darwin" else True
    _write_hud_config({"enabled": cur_en, "mode": norm})


def mark_gui_activity():
    """Record a lightweight timestamp marker indicating desktop GUI automation occurred."""
    try:
        _ensure_private_dir(os.path.dirname(ACTIVITY_PATH))
        fd = os.open(ACTIVITY_PATH, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, f"{time.time():.3f}\n".encode("ascii"))
        finally:
            os.close(fd)
        try:
            os.chmod(ACTIVITY_PATH, 0o600)
        except OSError:
            pass
    except OSError:
        pass


def consume_gui_activity(max_age_sec=600.0):
    """Return True and consume the marker if GUI automation occurred within max_age_sec."""
    try:
        st = os.stat(ACTIVITY_PATH)
    except OSError:
        return False
    try:
        os.unlink(ACTIVITY_PATH)
    except OSError:
        pass
    age = time.time() - st.st_mtime
    return 0.0 <= age <= float(max_age_sec)


def source_hash():
    global _HASH_CACHE
    st = os.stat(SWIFT_SRC)
    key = (SWIFT_SRC, st.st_mtime_ns, st.st_size)
    if _HASH_CACHE and _HASH_CACHE[:3] == key:
        return _HASH_CACHE[3]
    with open(SWIFT_SRC, "rb") as f:
        digest = hashlib.sha256(f.read()).hexdigest()[:12]
    _HASH_CACHE = (*key, digest)
    return digest


expected_binary_path = lambda: os.path.join(CACHE_DIR, f"mac-control-hud-{source_hash()}")


def ensure_binary(force_rebuild=False):
    """Compile MacControlHUD.swift into ~/.cache/antigravity-mac-control/ if missing."""
    if sys.platform != "darwin":
        raise RuntimeError("macOS only")
    if not os.path.isfile(SWIFT_SRC):
        raise FileNotFoundError(f"Missing Swift source: {SWIFT_SRC}")
    _ensure_private_dir(CACHE_DIR)
    target = expected_binary_path()
    if not force_rebuild and os.path.isfile(target) and os.access(target, os.X_OK):
        return target
    swiftc = shutil.which("swiftc")
    if not swiftc:
        raise RuntimeError("swiftc not found")
    fd = os.open(LOCK_PATH, os.O_WRONLY | os.O_CREAT, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        try:
            if not force_rebuild and os.path.isfile(target) and os.access(target, os.X_OK):
                return target
            tmp_bin = f"{target}.tmp.{os.getpid()}"
            proc = subprocess.run(
                [swiftc, "-O", "-swift-version", "5", "-framework", "AppKit", "-framework", "QuartzCore", SWIFT_SRC, "-o", tmp_bin],
                capture_output=True, text=True, timeout=60,
            )
            if proc.returncode != 0:
                try:
                    os.unlink(tmp_bin)
                except OSError:
                    pass
                raise RuntimeError((proc.stderr or proc.stdout or "swiftc failed").strip())
            os.chmod(tmp_bin, 0o755)
            os.replace(tmp_bin, target)
            if read_pid():
                stop_daemon()
            for entry in os.listdir(CACHE_DIR):
                if _HUD_BIN_RE.match(entry) and (full := os.path.join(CACHE_DIR, entry)) != target:
                    try:
                        os.unlink(full)
                    except OSError:
                        pass
            return target
        finally:
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)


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


is_daemon_running = lambda: bool(read_pid() and os.path.exists(SOCKET_PATH))


def _start_daemon():
    _ensure_private_dir(CACHE_DIR)
    _ensure_private_dir(os.path.dirname(SOCKET_PATH))
    fd = os.open(DAEMON_LOCK_PATH, os.O_WRONLY | os.O_CREAT, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        try:
            if is_daemon_running():
                return True
            binary = ensure_binary()
            proc = subprocess.Popen(
                [binary, "--socket", SOCKET_PATH, "--pid", PID_PATH],
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True, close_fds=True,
            )
            deadline = time.monotonic() + 1.2
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    return False
                if os.path.exists(SOCKET_PATH) and read_pid() == proc.pid:
                    return True
                time.sleep(0.03)
            return bool(os.path.exists(SOCKET_PATH) and read_pid() == proc.pid)
        finally:
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)


def _spawn_daemon_async():
    """Kick off background build/start without blocking caller (deduped via DAEMON_LOCK_PATH)."""
    try:
        _ensure_private_dir(CACHE_DIR)
        fd = os.open(DAEMON_LOCK_PATH, os.O_WRONLY | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd)
            return False
        try:
            if is_daemon_running():
                return True
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
        subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), "start"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True, close_fds=True,
        )
        return True
    except Exception:
        return False


def _encode_payload(payload):
    clean = {k: (v[:180] if isinstance(v, str) else ([str(x)[:16] for x in v[:8]] if isinstance(v, list) else v)) for k, v in payload.items() if v is not None}
    raw = json.dumps(clean, ensure_ascii=False).encode("utf-8")
    for drop_key in ("detail", "toast", "keycaps"):
        if len(raw) <= 1400:
            return raw
        clean.pop(drop_key, None)
        raw = json.dumps(clean, ensure_ascii=False).encode("utf-8")
    if len(raw) > 1400 and isinstance(clean.get("title"), str):
        t = clean["title"]
        while len(raw) > 1400 and t:
            t = t[: max(0, len(t) - max(1, len(t) // 4))]
            clean["title"] = t
            raw = json.dumps(clean, ensure_ascii=False).encode("utf-8")
    if len(raw) > 1400:
        clean = {k: v[:64] for k, v in clean.items() if k in ("event", "action", "status") and isinstance(v, str)}
        raw = json.dumps(clean, ensure_ascii=False).encode("utf-8")
    return raw


def _sendto_socket(raw_bytes):
    global _DGRAM_SOCK
    with _SOCK_LOCK:
        for attempt in (0, 1):
            reused = _DGRAM_SOCK is not None
            if _DGRAM_SOCK is None:
                _DGRAM_SOCK = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
                _DGRAM_SOCK.setblocking(False)
            try:
                _DGRAM_SOCK.sendto(raw_bytes, SOCKET_PATH)
                return True
            except OSError:
                try:
                    _DGRAM_SOCK.close()
                except Exception:
                    pass
                _DGRAM_SOCK = None
                if not reused or attempt == 1:
                    raise


def send_raw_event(payload, start_if_needed=True, block_on_start=True):
    """Best-effort, non-blocking send of a JSON datagram to the HUD daemon."""
    if not is_enabled():
        return False
    if isinstance(payload, dict) and "quiet" not in payload and get_mode() == "quiet":
        payload = {**payload, "quiet": True}
    raw = _encode_payload(payload)
    try:
        return _sendto_socket(raw)
    except OSError:
        if not start_if_needed:
            return False
        if not block_on_start:
            _spawn_daemon_async()
            return False
        try:
            return bool(_start_daemon() and _sendto_socket(raw))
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
        except ProcessLookupError:
            pid = None
        except Exception:
            pass
    if pid:
        deadline = time.monotonic() + 0.5
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            except Exception:
                break
            time.sleep(0.03)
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


parse_coords = lambda v: (float(m.group(1)), float(m.group(2))) if isinstance(v, str) and (m := _COORD_RE.match(v)) else None
format_hotkey_keycaps = lambda s: [_KEYCAP_MAP.get(t, t.upper()) for t in (p.strip().lower() for p in _KEY_SPLIT_RE.split(s)) if t] if isinstance(s, str) and s.strip() else []
extract_coords_from_text = lambda t: next(((float(m.group(1)), float(m.group(2))) for pat in _TEXT_COORD_RES if (m := pat.search(t))), None) if isinstance(t, str) else None
_clip_label = lambda v, limit=36: (s if len(s := " ".join(v.split())) <= limit else s[: limit - 1] + "…") if isinstance(v, str) else ""
_fmt_pt = lambda c: f"({int(round(c[0]))}, {int(round(c[1]))})"


def format_peekaboo_event(tool_name, arguments):
    """Map a Peekaboo MCP tool call to a strictly redacted HUD event dict."""
    args, name = (arguments if isinstance(arguments, dict) else {}), (tool_name or "").strip().lower()
    if name == "click":
        coords = parse_coords(args.get("coords"))
        action, verb = ("double_click", "双击") if args.get("double") else (("right_click", "右键") if args.get("right") else ("click", "单击"))
        detail = _fmt_pt(coords) if coords else (_clip_label(str(args.get("on") or args.get("query"))) if (args.get("on") or args.get("query")) else None)
        ev = {"event": "action", "action": action, "title": f"🖱️ {verb}", "detail": detail, "status": "active"}
        if coords:
            ev["x"], ev["y"] = coords
        return ev
    if name == "move":
        coords, target = parse_coords(args.get("to") or args.get("coordinates")), args.get("id") or ("center" if args.get("center") else None)
        ev = {"event": "action", "action": "move", "title": "↗️ 移动光标", "detail": (_fmt_pt(coords) if coords else _clip_label(str(target or ""))) or None, "status": "active"}
        if coords:
            ev["x"], ev["y"] = coords
        return ev
    if name in ("drag", "swipe"):
        s, e = parse_coords(args.get("from_coords") or args.get("from")), parse_coords(args.get("to_coords") or args.get("to"))
        ev = {"event": "action", "action": name, "title": f"✋ {'拖拽' if name == 'drag' else '滑动'}", "detail": f"({int(round(s[0]))},{int(round(s[1]))}) → ({int(round(e[0]))},{int(round(e[1]))})" if s and e else None, "status": "active"}
        if s and e:
            ev["x"], ev["y"], ev["x2"], ev["y2"] = s[0], s[1], e[0], e[1]
        return ev
    if name == "scroll":
        direction = {"up": "向上", "down": "向下", "left": "向左", "right": "向右"}.get(str(args.get("direction", "")).lower(), "页面")
        raw_amt = args.get("amount")
        amount = 3 if raw_amt is None or isinstance(raw_amt, bool) else raw_amt
        return {"event": "action", "action": "scroll", "title": f"↕️ {direction}滚动", "detail": f"×{amount}", "toast": f"↕️ {direction}滚动 ×{amount}", "status": "active"}
    if name == "hotkey":
        caps = format_hotkey_keycaps(args.get("keys", ""))
        return {"event": "action", "action": "hotkey", "title": "⌨️ 快捷键", "detail": "".join(caps) if caps else "快捷键", "keycaps": caps, "status": "active"}
    if name == "paste":  # STRICT PRIVACY REDACTION: never expose text/value/paths!
        text = args.get("text")
        summary = f"📋 粘贴文本 · {len(text)} 字符" if isinstance(text, str) and text else ("🖼️ 粘贴图片" if args.get("imagePath") else ("📎 粘贴文件" if args.get("filePath") else ("📋 粘贴剪贴板数据" if args.get("dataBase64") else "📋 粘贴内容")))
        return {"event": "action", "action": "paste", "title": "📋 安全粘贴", "detail": _clip_label(args.get("app") or args.get("window_title") or "") or summary.replace("📋 ", ""), "toast": summary, "status": "active"}
    if name == "type":
        text, tab_val = args.get("text"), args.get("tab")
        summary = f"⌨️ 输入文本 · {len(text)} 字符" if isinstance(text, str) and text else ("⏎ 按下回车" if args.get("press_return") else ("⎋ 按下 Esc" if args.get("escape") else ("⌫ 删除字符" if args.get("delete") else (f"⇥ Tab ×{tab_val}" if isinstance(tab_val, int) and not isinstance(tab_val, bool) and tab_val > 0 else ("⇥ Tab" if tab_val else "⌨️ 键盘输入")))))
        return {"event": "action", "action": "type", "title": "⌨️ 键盘输入", "detail": summary.replace("⌨️ ", ""), "toast": summary, "status": "active"}
    if name == "set_value":
        n = len(args["value"]) if isinstance(args.get("value"), str) else 0
        return {"event": "action", "action": "set_value", "title": "✏️ 设置字段", "detail": f"{n} 字符" if n else None, "toast": f"✏️ 设置字段 · {n} 字符" if n else "✏️ 设置字段值", "status": "active"}
    if name in ("app", "window"):
        verbs, dflt, keys = (_APP_VERBS, "应用控制", ("name", "to", "bundleId")) if name == "app" else (_WIN_VERBS, "窗口操作", ("app", "title"))
        return {"event": "action", "action": name, "title": f"🪟 {verbs.get(str(args.get('action', '')).lower(), dflt)}", "detail": _clip_label(next((args[k] for k in keys if args.get(k)), "") or "") or None, "status": "active"}
    if name in ("see", "image"):
        return {"event": "capture_flash", "title": "📸 已截屏", "detail": _clip_label(args.get("app_target") or args.get("app") or args.get("window_title") or "桌面"), "status": "active"}
    if name in _SPECIAL_TITLES:
        return {"event": "action", "action": name, "title": f"✨ {_SPECIAL_TITLES[name]}", "detail": _clip_label(str(args.get("app") or args.get("name") or args.get("action") or "")) or None, "status": "active"}
    return {"event": "action", "action": name or "peekaboo", "title": f"🤖 {name or '桌面操作'}", "detail": _clip_label(str(args.get("app") or "")) or None, "status": "active"}


def get_primary_logical_size():
    if sys.platform != "darwin":
        return 1440, 900
    try:
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        class CGPoint(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
        class CGSize(ctypes.Structure): _fields_ = [("width", ctypes.c_double), ("height", ctypes.c_double)]
        class CGRect(ctypes.Structure): _fields_ = [("origin", CGPoint), ("size", CGSize)]
        cg.CGMainDisplayID.restype, cg.CGDisplayBounds.restype, cg.CGDisplayBounds.argtypes = ctypes.c_uint32, CGRect, [ctypes.c_uint32]
        b = cg.CGDisplayBounds(cg.CGMainDisplayID())
        return int(round(b.size.width)), int(round(b.size.height))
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
    bp = expected_binary_path() if sys.platform == "darwin" else None
    pid = read_pid()
    sock_exists = os.path.exists(SOCKET_PATH)
    return {
        "ok": True, "platform": sys.platform, "enabled": is_enabled(), "mode": get_mode(), "swiftc": swiftc,
        "binaryPath": bp, "binaryBuilt": bool(bp and os.path.isfile(bp) and os.access(bp, os.X_OK)),
        "running": bool(pid and sock_exists), "staleSocket": bool(sock_exists and not pid),
        "pid": pid, "socketPath": SOCKET_PATH, "configPath": CONFIG_FILE,
    }


def main():
    p = argparse.ArgumentParser(description="mac-control native HUD controller")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("build", help="Compile MacControlHUD.swift into user cache").add_argument("--force", action="store_true")
    for n, h in (
        ("start", "Build if needed and start HUD daemon"),
        ("status", "Print HUD status JSON"),
        ("enable", "Enable HUD visualization"),
        ("disable", "Disable HUD visualization and stop daemon"),
        ("quiet", "Switch HUD to quiet pill-only mode (no border or FX)"),
        ("full", "Switch HUD to full visual mode (border, ripples, toast)"),
        ("stop", "Stop running HUD daemon"),
        ("capture-prepare", "Hide HUD temporarily prior to screencapture"),
        ("demo", "Run a short visual showcase on the desktop"),
    ):
        sub.add_parser(n, help=h)
    pe = sub.add_parser("emit", help="Emit a single HUD event")
    for fl, kw in (("--event", {"default": "action"}), ("--action", {"default": ""}), ("--title", {"default": None}), ("--detail", {"default": None}), ("--toast", {"default": None}), ("--status", {"default": "active"}), ("--x", {"type": float, "default": None}), ("--y", {"type": float, "default": None}), ("--x2", {"type": float, "default": None}), ("--y2", {"type": float, "default": None}), ("--keycaps", {"default": None, "help": "Comma-separated keycaps"}), ("--no-start", {"action": "store_true"})):
        pe.add_argument(fl, **kw)
    args = p.parse_args()
    if args.cmd == "build":
        try:
            print(json.dumps({"ok": True, "binaryPath": ensure_binary(force_rebuild=args.force)}, ensure_ascii=False))
            return 0
        except Exception as exc:
            print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
            return 1
    if args.cmd == "start":
        if not is_enabled():
            print(json.dumps({"ok": False, "error": "HUD is disabled or non-macOS"}))
            return 1
        try:
            ok = _start_daemon()
            print(json.dumps({"ok": ok, "running": is_daemon_running(), "socketPath": SOCKET_PATH}))
            return 0 if ok else 1
        except Exception as exc:
            print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
            return 1
    if args.cmd == "status":
        print(json.dumps(get_status(), indent=2, ensure_ascii=False))
    elif args.cmd in ("enable", "disable"):
        en = args.cmd == "enable"
        set_enabled(en)
        if not en:
            stop_daemon()
        print(json.dumps({"ok": True, "enabled": en, "mode": get_mode(), "configPath": CONFIG_FILE}, ensure_ascii=False))
    elif args.cmd in ("quiet", "full"):
        set_mode(args.cmd)
        print(json.dumps({"ok": True, "enabled": is_enabled(), "mode": get_mode(), "configPath": CONFIG_FILE}, ensure_ascii=False))
    elif args.cmd == "stop":
        stop_daemon()
        print(json.dumps({"ok": True, "running": False}, ensure_ascii=False))
    elif args.cmd == "capture-prepare":
        print(json.dumps({"ok": True, "prepared": capture_prepare()}))
    elif args.cmd == "demo":
        return run_demo()
    elif args.cmd == "emit":
        payload = {"event": args.event, "action": args.action or None, "title": args.title, "detail": args.detail, "toast": args.toast, "status": args.status, "x": args.x, "y": args.y, "x2": args.x2, "y2": args.y2}
        if args.keycaps:
            payload["keycaps"] = format_hotkey_keycaps(args.keycaps)
        print(json.dumps({"ok": send_raw_event(payload, start_if_needed=not args.no_start, block_on_start=not args.no_start)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
