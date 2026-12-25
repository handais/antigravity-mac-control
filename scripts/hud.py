#!/usr/bin/env python3
"""Native macOS HUD client, incremental Swift builder, redactor, and CLI for mac-control."""
import json, os, re, socket, sys, threading, time
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SWIFT_SRC = os.path.join(SCRIPT_DIR, "hud", "MacControlHUD.swift")
get_cache_dir = lambda: os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
get_config_file = lambda: os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "antigravity-mac-control", "hud.json")
def _ensure_private_dir(path):
    os.makedirs(path, mode=0o700, exist_ok=True)
    try: os.chmod(path, 0o700)
    except OSError: pass
    return path
def _resolve_socket_dir(cache_dir):
    if len(os.path.join(cache_dir, "hud.sock").encode("utf-8")) < 100: return cache_dir
    base = None
    try: base = os.confstr(65537)  # _CS_DARWIN_USER_TEMP_DIR: Python does not know the name, and /tmp would not match the engine
    except (OSError, ValueError): pass
    short_dir = os.path.join((base or "/tmp").rstrip(os.sep), f"ag-mc-{os.getuid()}")
    if os.path.lexists(short_dir):
        st = os.lstat(short_dir)
        if not os.path.isdir(short_dir) or os.path.islink(short_dir) or st.st_uid != os.getuid(): return cache_dir
    return _ensure_private_dir(short_dir)
CACHE_DIR, CONFIG_FILE = get_cache_dir(), get_config_file()
SOCK_DIR = _resolve_socket_dir(CACHE_DIR)
SOCKET_PATH = os.path.join(SOCK_DIR, "hud.sock")
PID_PATH, LOCK_PATH, DAEMON_LOCK_PATH, ACTIVITY_PATH = (os.path.join(CACHE_DIR, n) for n in ("hud.pid", "hud-build.lock", "hud-daemon.lock", "last-gui-activity"))
_CFG_CACHE = _HASH_CACHE = _DGRAM_SOCK = _DGRAM_TARGET = _LIBPROC = None
_ACTIVITY_CACHE, _ENSURED_DIRS = (None, 0.0), set()
_SOCK_LOCK = threading.Lock()
_JSON_ENCODE = json.JSONEncoder(ensure_ascii=False, separators=(",", ":")).encode
# key -> (environment override, default, allowed values)
_CHOICES = {"mode": ("MAC_CONTROL_HUD_MODE", "full", ("full", "quiet")), "execMode": ("MAC_CONTROL_MODE", "drive", ("guide", "dry_run", "background", "drive")), "actionSpeed": ("MAC_CONTROL_ACTION_SPEED", "balanced", ("slow", "balanced", "fast"))}
_COORD_RE = re.compile(r"^\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*$")
_KEY_SPLIT_RE, _HUD_BIN_RE = re.compile(r"[,+]"), re.compile(r"^mac-control-hud-[0-9a-f]{12}$")
_KEYCAP_MAP = {"cmd": "⌘", "command": "⌘", "shift": "⇧", "alt": "⌥", "option": "⌥", "opt": "⌥", "ctrl": "⌃", "control": "⌃", "fn": "fn", "return": "⏎", "enter": "⏎", "tab": "⇥", "escape": "⎋", "esc": "⎋", "delete": "⌫", "backspace": "⌫", "space": "␣", "arrow_up": "↑", "arrow_down": "↓", "arrow_left": "←", "arrow_right": "→", "up": "↑", "down": "↓", "left": "←", "right": "→"}
_SCROLL_DIRS = {"up": "向上", "down": "向下", "left": "向左", "right": "向右"}
_APP_VERBS = {"launch": "启动应用", "quit": "退出应用", "relaunch": "重启应用", "focus": "聚焦应用", "hide": "隐藏应用", "unhide": "显示应用", "switch": "切换应用", "list": "列出应用"}
_WIN_VERBS = {"focus": "聚焦窗口", "move": "移动窗口", "resize": "调整窗口大小", "set-bounds": "调整窗口区域", "maximize": "最大化窗口", "minimize": "最小化窗口", "close": "关闭窗口"}
_SPECIAL_TITLES = {"menu": "操作菜单栏", "dock": "操作 Dock", "dialog": "处理弹窗", "space": "切换桌面空间", "perform_action": "执行控件动作"}
_norm = lambda v: str(v or "").strip().lower()
class _locked:
    def __init__(self, path): self.path, self.lf = path, None
    def __enter__(self):
        import fcntl
        _ensure_private_dir(os.path.dirname(self.path))
        self.lf = os.fdopen(os.open(self.path, os.O_WRONLY | os.O_CREAT, 0o600), "w")
        fcntl.flock(self.lf, fcntl.LOCK_EX); return self
    def __exit__(self, *_):
        if self.lf is not None: self.lf.close(); self.lf = None
def _read_config():
    try:
        with open(CONFIG_FILE, "r", encoding="utf-8") as f: d = json.load(f)
    except Exception: d = None
    d = d if isinstance(d, dict) else {}
    return {"enabled": bool(d.get("enabled", True)), **{k: v if (v := _norm(d.get(k))) in ok else dflt for k, (_, dflt, ok) in _CHOICES.items()}}
def _config():
    global _CFG_CACHE
    now = time.monotonic()
    if _CFG_CACHE and _CFG_CACHE[0] == CONFIG_FILE and now - _CFG_CACHE[2] < 0.5: return _CFG_CACHE[3]
    try: st = os.stat(CONFIG_FILE); sig = (st.st_mtime_ns, st.st_size)
    except OSError: sig = None
    cfg = _CFG_CACHE[3] if _CFG_CACHE and _CFG_CACHE[:2] == (CONFIG_FILE, sig) else _read_config()
    _CFG_CACHE = (CONFIG_FILE, sig, now, cfg); return cfg
def is_enabled():
    if sys.platform != "darwin": return False
    ev = _norm(os.environ.get("MAC_CONTROL_HUD"))
    if ev in ("0", "false", "off", "no"): return False
    return ev in ("1", "true", "on", "yes") or _config()["enabled"]
def get_setting(key):
    env, _, ok = _CHOICES[key]; ev = _norm(os.environ.get(env))
    return ev if ev in ok else _config()[key]
def set_config(**updates):
    """Persist validated settings; environment overrides are never written to disk."""
    global _CFG_CACHE
    for k, v in updates.items():
        if k == "enabled": updates[k] = bool(v)
        elif _norm(v) in _CHOICES[k][2]: updates[k] = _norm(v)
        else: raise ValueError(f"Invalid {k}: {v}")
    with _locked(CONFIG_FILE + ".lock"):
        tmp = f"{CONFIG_FILE}.tmp.{os.getpid()}"; data = {**_read_config(), **updates}
        with open(tmp, "w", encoding="utf-8") as f: json.dump(data, f, indent=2); f.write("\n")
        os.chmod(tmp, 0o600); os.replace(tmp, CONFIG_FILE); _CFG_CACHE = None
def mark_gui_activity():
    global _ACTIVITY_CACHE
    path = ACTIVITY_PATH
    now = time.monotonic()
    if _ACTIVITY_CACHE[0] == path and now - _ACTIVITY_CACHE[1] < 0.8 and os.path.exists(path):
        return
    try:
        d = os.path.dirname(path)
        if d not in _ENSURED_DIRS:
            _ensure_private_dir(d); _ENSURED_DIRS.add(d)
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        except FileNotFoundError:
            _ensure_private_dir(d); _ENSURED_DIRS.add(d)
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, f"{time.time():.3f}\n".encode("ascii"))
            try: os.fchmod(fd, 0o600)
            except OSError: pass
        finally: os.close(fd)
        _ACTIVITY_CACHE = (path, now)
    except OSError: pass
def source_hash():
    global _HASH_CACHE
    st = os.stat(SWIFT_SRC); key = (SWIFT_SRC, st.st_mtime_ns, st.st_size)
    if _HASH_CACHE and _HASH_CACHE[:3] == key: return _HASH_CACHE[3]
    import hashlib
    with open(SWIFT_SRC, "rb") as f: digest = hashlib.sha256(f.read()).hexdigest()[:12]
    _HASH_CACHE = (*key, digest); return digest
expected_binary_path = lambda: os.path.join(CACHE_DIR, f"mac-control-hud-{source_hash()}")
def ensure_binary(force_rebuild=False):
    if sys.platform != "darwin": raise RuntimeError("macOS only")
    if not os.path.isfile(SWIFT_SRC): raise FileNotFoundError(f"Missing Swift source: {SWIFT_SRC}")
    _ensure_private_dir(CACHE_DIR); target = expected_binary_path()
    if not force_rebuild and os.path.isfile(target) and os.access(target, os.X_OK): return target
    import shutil, subprocess
    swiftc = shutil.which("swiftc")
    if not swiftc: raise RuntimeError("swiftc not found")
    with _locked(LOCK_PATH):
        if not force_rebuild and os.path.isfile(target) and os.access(target, os.X_OK): return target
        tmp_bin = f"{target}.tmp.{os.getpid()}"
        proc = subprocess.run([swiftc, "-O", "-swift-version", "5", "-framework", "AppKit", "-framework", "QuartzCore", SWIFT_SRC, "-o", tmp_bin], capture_output=True, text=True, timeout=60)
        if proc.returncode != 0:
            try: os.unlink(tmp_bin)
            except OSError: pass
            raise RuntimeError((proc.stderr or proc.stdout or "swiftc failed").strip())
        if read_pid(): stop_daemon()  # before the swap: a deleted executable can no longer be identified by path
        os.chmod(tmp_bin, 0o755); os.replace(tmp_bin, target)
        for e in os.listdir(CACHE_DIR):
            if _HUD_BIN_RE.match(e) and (full := os.path.join(CACHE_DIR, e)) != target:
                try: os.unlink(full)
                except OSError: pass
        return target
def _is_hud_process(pid):
    """A PID file outlives crashes and reboots, so the number alone may belong to any process."""
    global _LIBPROC
    try:
        import ctypes
        if _LIBPROC is None:
            lib = ctypes.CDLL("/usr/lib/libproc.dylib")
            lib.proc_pidpath.restype, lib.proc_pidpath.argtypes = ctypes.c_int, [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
            _LIBPROC = lib
        buf = ctypes.create_string_buffer(4096); n = _LIBPROC.proc_pidpath(pid, buf, 4096)
    except OSError: return False
    return n > 0 and os.path.basename(buf.value).startswith(b"mac-control-hud-")
def read_pid():
    if not os.path.isfile(PID_PATH): return None
    try:
        with open(PID_PATH, "r", encoding="utf-8") as f: pid = int(f.read().strip())
        return pid if pid > 1 and _is_hud_process(pid) else None
    except Exception: return None
is_daemon_running = lambda: bool(read_pid() and os.path.exists(SOCKET_PATH))
def _start_daemon():
    import subprocess
    _ensure_private_dir(os.path.dirname(SOCKET_PATH))
    with _locked(DAEMON_LOCK_PATH):
        if is_daemon_running(): return True
        proc = subprocess.Popen([ensure_binary(), "--socket", SOCKET_PATH, "--pid", PID_PATH], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)
        deadline, delay = time.monotonic() + 1.2, 0.005
        while time.monotonic() < deadline:
            if proc.poll() is not None: return False
            if os.path.exists(SOCKET_PATH) and read_pid() == proc.pid: return True
            time.sleep(delay); delay = min(0.03, delay * 2)
        return bool(os.path.exists(SOCKET_PATH) and read_pid() == proc.pid)
def _spawn_daemon_async():
    try:
        import fcntl, subprocess
        _ensure_private_dir(CACHE_DIR); fd = os.open(DAEMON_LOCK_PATH, os.O_WRONLY | os.O_CREAT, 0o600)
        try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError: os.close(fd); return False
        try:
            if is_daemon_running(): return True
        finally: fcntl.flock(fd, fcntl.LOCK_UN); os.close(fd)
        subprocess.Popen([sys.executable, os.path.abspath(__file__), "start"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)
        return True
    except Exception: return False
def _encode_payload(payload):
    clean = {k: (v[:180] if isinstance(v, str) else ([str(x)[:16] for x in v[:8]] if isinstance(v, list) else v)) for k, v in payload.items() if v is not None}
    raw = _JSON_ENCODE(clean).encode("utf-8", "replace")
    if len(raw) <= 1400: return raw
    for dk in ("detail", "toast", "keycaps"):
        if dk in clean:
            del clean[dk]; raw = _JSON_ENCODE(clean).encode("utf-8", "replace")
            if len(raw) <= 1400: return raw
    if isinstance(clean.get("title"), str):
        t = clean["title"]
        lo, hi, best = 0, len(t), None
        while lo <= hi:
            mid = (lo + hi) // 2
            clean["title"] = t[:mid]
            cand = _JSON_ENCODE(clean).encode("utf-8", "replace")
            if len(cand) <= 1400: best = cand; lo = mid + 1
            else: hi = mid - 1
        if best is not None: return best
    return _JSON_ENCODE({k: v[:64] for k, v in clean.items() if k in ("event", "action", "status") and isinstance(v, str)}).encode("utf-8", "replace")
def _sendto_socket(raw_bytes):
    global _DGRAM_SOCK, _DGRAM_TARGET
    with _SOCK_LOCK:
        for attempt in (0, 1):
            reused = _DGRAM_SOCK is not None and _DGRAM_TARGET == SOCKET_PATH
            if not reused:
                if _DGRAM_SOCK is not None:
                    try: _DGRAM_SOCK.close()
                    except Exception: pass
                s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.setblocking(False)
                try: s.connect(SOCKET_PATH)
                except OSError:
                    s.close(); _DGRAM_SOCK = _DGRAM_TARGET = None
                    if attempt == 1: raise
                    continue
                _DGRAM_SOCK, _DGRAM_TARGET = s, SOCKET_PATH
            try: _DGRAM_SOCK.send(raw_bytes); return True
            except OSError:
                try: _DGRAM_SOCK.close()
                except Exception: pass
                _DGRAM_SOCK = _DGRAM_TARGET = None
                if not reused or attempt == 1: raise
def send_raw_event(payload, start_if_needed=True, block_on_start=True):
    if not is_enabled(): return False
    if isinstance(payload, dict) and "quiet" not in payload and get_setting("mode") == "quiet": payload = {**payload, "quiet": True}
    raw = _encode_payload(payload)
    try: return _sendto_socket(raw)
    except OSError:
        if not start_if_needed: return False
        if not block_on_start: _spawn_daemon_async(); return False
        try: return bool(_start_daemon() and _sendto_socket(raw))
        except Exception: return False
def stop_daemon():
    import signal
    pid = read_pid()
    if os.path.exists(SOCKET_PATH):
        try: _sendto_socket(_encode_payload({"event": "shutdown"})); time.sleep(0.08)
        except Exception: pass
    if pid:
        try: os.kill(pid, signal.SIGTERM)
        except Exception: pid = None
        dl = time.monotonic() + 0.5
        while pid and time.monotonic() < dl:
            try: os.kill(pid, 0); time.sleep(0.03)
            except Exception: break
    for p in (SOCKET_PATH, PID_PATH):
        try:
            if os.path.exists(p): os.unlink(p)
        except OSError: pass
def capture_prepare(wait_sec=0.04):
    if sys.platform != "darwin" or not os.path.exists(SOCKET_PATH): return False
    try: _sendto_socket(_encode_payload({"event": "capture_prepare"})); time.sleep(wait_sec); return True
    except Exception: return False
parse_coords = lambda v: (float(m.group(1)), float(m.group(2))) if isinstance(v, str) and (m := _COORD_RE.match(v)) else None
format_hotkey_keycaps = lambda s: [_KEYCAP_MAP.get(t, t.upper()) for t in (p.strip().lower() for p in _KEY_SPLIT_RE.split(s)) if t] if isinstance(s, str) and s.strip() else []
_clip_label = lambda v, limit=36: (s if len(s := " ".join(v.split())) <= limit else s[: limit - 1] + "…") if isinstance(v, str) else ""
_fmt_pt = lambda c: f"({int(round(c[0]))}, {int(round(c[1]))})"

def format_peekaboo_event(tool_name, arguments):
    a, n = (arguments if isinstance(arguments, dict) else {}), (tool_name or "").strip().lower()
    if n == "click":
        c = parse_coords(a.get("coords")); act, verb = ("double_click", "双击") if a.get("double") else (("right_click", "右键") if a.get("right") else ("click", "单击"))
        return {"event": "action", "action": act, "title": f"🖱️ {verb}", "detail": _fmt_pt(c) if c else (_clip_label(str(a.get("on") or a.get("query"))) if (a.get("on") or a.get("query")) else None), "status": "active", **({"x": c[0], "y": c[1]} if c else {})}
    if n == "move":
        c, tgt = parse_coords(a.get("to") or a.get("coordinates")), a.get("id") or ("center" if a.get("center") else None)
        return {"event": "action", "action": "move", "title": "↗️ 移动光标", "detail": (_fmt_pt(c) if c else _clip_label(str(tgt or ""))) or None, "status": "active", **({"x": c[0], "y": c[1]} if c else {})}
    if n in ("drag", "swipe"):
        s, e = parse_coords(a.get("from_coords") or a.get("from")), parse_coords(a.get("to_coords") or a.get("to"))
        return {"event": "action", "action": n, "title": f"✋ {'拖拽' if n == 'drag' else '滑动'}", "detail": f"({int(round(s[0]))},{int(round(s[1]))}) → ({int(round(e[0]))},{int(round(e[1]))})" if s and e else None, "status": "active", **({"x": s[0], "y": s[1], "x2": e[0], "y2": e[1]} if s and e else {})}
    if n == "scroll":
        d = _SCROLL_DIRS.get(str(a.get("direction", "")).lower(), "页面")
        amt = 3 if a.get("amount") is None or isinstance(a.get("amount"), bool) else a["amount"]
        return {"event": "action", "action": "scroll", "title": f"↕️ {d}滚动", "detail": f"×{amt}", "toast": f"↕️ {d}滚动 ×{amt}", "status": "active"}
    if n == "hotkey":
        caps = format_hotkey_keycaps(a.get("keys", ""))
        return {"event": "action", "action": "hotkey", "title": "⌨️ 快捷键", "detail": "".join(caps) or "快捷键", "keycaps": caps, "status": "active"}
    if n == "paste":
        t = a.get("text"); s = f"📋 粘贴文本 · {len(t)} 字符" if isinstance(t, str) and t else ("🖼️ 粘贴图片" if a.get("imagePath") else ("📎 粘贴文件" if a.get("filePath") else ("📋 粘贴剪贴板数据" if a.get("dataBase64") else "📋 粘贴内容")))
        return {"event": "action", "action": "paste", "title": "📋 安全粘贴", "detail": _clip_label(a.get("app") or a.get("window_title") or "") or s.replace("📋 ", ""), "toast": s, "status": "active"}
    if n == "type":
        t, tv = a.get("text"), a.get("tab")
        s = f"⌨️ 输入文本 · {len(t)} 字符" if isinstance(t, str) and t else ("⏎ 按下回车" if a.get("press_return") else ("⎋ 按下 Esc" if a.get("escape") else ("⌫ 删除字符" if a.get("delete") else (f"⇥ Tab ×{tv}" if isinstance(tv, int) and not isinstance(tv, bool) and tv > 0 else ("⇥ Tab" if tv else "⌨️ 键盘输入")))))
        return {"event": "action", "action": "type", "title": "⌨️ 键盘输入", "detail": s.replace("⌨️ ", ""), "toast": s, "status": "active"}
    if n == "set_value":
        ln = len(a["value"]) if isinstance(a.get("value"), str) else 0
        return {"event": "action", "action": "set_value", "title": "✏️ 设置字段", "detail": f"{ln} 字符" if ln else None, "toast": f"✏️ 设置字段 · {ln} 字符" if ln else "✏️ 设置字段值", "status": "active"}
    if n in ("app", "window"):
        verbs, dflt, keys = (_APP_VERBS, "应用控制", ("name", "to", "bundleId")) if n == "app" else (_WIN_VERBS, "窗口操作", ("app", "title"))
        return {"event": "action", "action": n, "title": f"🪟 {verbs.get(str(a.get('action', '')).lower(), dflt)}", "detail": _clip_label(next((a[k] for k in keys if a.get(k)), "") or "") or None, "status": "active"}
    if n in ("see", "image"):
        return {"event": "capture_flash", "title": "📸 已截屏", "detail": _clip_label(a.get("app_target") or a.get("app") or a.get("window_title") or "桌面"), "status": "active"}
    if n in _SPECIAL_TITLES:
        return {"event": "action", "action": n, "title": f"✨ {_SPECIAL_TITLES[n]}", "detail": _clip_label(str(a.get("app") or a.get("name") or a.get("action") or "")) or None, "status": "active"}
    return {"event": "action", "action": n or "peekaboo", "title": f"🤖 {n or '桌面操作'}", "detail": _clip_label(str(a.get("app") or "")) or None, "status": "active"}
def run_demo():
    if not is_enabled(): print(json.dumps({"ok": False, "error": "HUD is disabled or non-macOS"})); return 1
    ensure_binary(); import doctor; d0 = (doctor.get_display_info() or [{}])[0]; w, h = d0.get("logicalWidth", 1440), d0.get("logicalHeight", 900); cx, cy = w * 0.5, h * 0.48
    for d, ev in ((0.0, format_peekaboo_event("click", {"coords": f"{int(cx-120)},{int(cy-40)}"})), (0.65, format_peekaboo_event("click", {"coords": f"{int(cx+90)},{int(cy-30)}", "double": True})), (0.65, format_peekaboo_event("click", {"coords": f"{int(cx)},{int(cy+70)}", "right": True})), (0.65, format_peekaboo_event("drag", {"from_coords": f"{int(cx-140)},{int(cy+40)}", "to_coords": f"{int(cx+150)},{int(cy-50)}"})), (0.75, format_peekaboo_event("hotkey", {"keys": "cmd,shift,k"})), (0.70, format_peekaboo_event("paste", {"text": "123456789012345678"})), (0.65, format_peekaboo_event("scroll", {"direction": "down", "amount": 3})), (0.55, {"event": "capture_flash", "title": "📸 已截屏", "detail": "HUD 演示", "status": "active"}), (0.70, {"event": "session_end", "title": "✓ 操控完成", "detail": "演示结束", "status": "done"})):
        if d > 0: time.sleep(d)
        send_raw_event(ev, start_if_needed=True)
    time.sleep(1.7); print(json.dumps({"ok": True, "demo": "completed"}, ensure_ascii=False)); return 0
get_settings = lambda: {"enabled": is_enabled(), **{k: get_setting(k) for k in _CHOICES}, "configPath": CONFIG_FILE}
def get_status():
    import shutil
    bp, pid, sock = (expected_binary_path() if sys.platform == "darwin" else None), read_pid(), os.path.exists(SOCKET_PATH)
    return {"ok": True, "platform": sys.platform, **get_settings(), "swiftc": shutil.which("swiftc") if sys.platform == "darwin" else None, "binaryPath": bp, "binaryBuilt": bool(bp and os.path.isfile(bp) and os.access(bp, os.X_OK)), "running": bool(pid and sock), "staleSocket": bool(sock and not pid), "pid": pid, "socketPath": SOCKET_PATH}

def main():
    import argparse
    p = argparse.ArgumentParser(description="mac-control native HUD controller")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("build").add_argument("--force", action="store_true")
    for n in ("start", "status", "enable", "disable", "quiet", "full", "stop", "capture-prepare", "demo"): sub.add_parser(n)
    sub.add_parser("exec-mode").add_argument("value", choices=_CHOICES["execMode"][2])
    sub.add_parser("action-speed").add_argument("value", choices=_CHOICES["actionSpeed"][2])
    pe = sub.add_parser("emit")
    for fl, kw in (("--event", {"default": "action"}), ("--action", {"default": ""}), ("--title", {}), ("--detail", {}), ("--toast", {}), ("--status", {"default": "active"}), ("--x", {"type": float}), ("--y", {"type": float}), ("--x2", {"type": float}), ("--y2", {"type": float}), ("--keycaps", {}), ("--no-start", {"action": "store_true"})): pe.add_argument(fl, **kw)
    a = p.parse_args()
    if a.cmd == "build":
        try: print(json.dumps({"ok": True, "binaryPath": ensure_binary(force_rebuild=a.force)}, ensure_ascii=False)); return 0
        except Exception as e: print(json.dumps({"ok": False, "error": str(e)}, ensure_ascii=False)); return 1
    if a.cmd == "start":
        if not is_enabled(): print(json.dumps({"ok": False, "error": "HUD is disabled or non-macOS"})); return 1
        try: ok = _start_daemon(); print(json.dumps({"ok": ok, "running": is_daemon_running(), "socketPath": SOCKET_PATH})); return 0 if ok else 1
        except Exception as e: print(json.dumps({"ok": False, "error": str(e)}, ensure_ascii=False)); return 1
    if a.cmd == "status": print(json.dumps(get_status(), indent=2, ensure_ascii=False))
    elif a.cmd in ("enable", "disable", "quiet", "full", "exec-mode", "action-speed"):
        set_config(**({"enabled": a.cmd == "enable"} if "able" in a.cmd else {"mode": a.cmd} if a.cmd in ("quiet", "full") else {"execMode" if a.cmd == "exec-mode" else "actionSpeed": a.value}))
        if a.cmd == "disable": stop_daemon()
        print(json.dumps({"ok": True, **get_settings()}, ensure_ascii=False))
    elif a.cmd == "stop": stop_daemon(); print(json.dumps({"ok": True, "running": False}, ensure_ascii=False))
    elif a.cmd == "capture-prepare": print(json.dumps({"ok": True, "prepared": capture_prepare()}))
    elif a.cmd == "demo": return run_demo()
    elif a.cmd == "emit":
        pl = {"event": a.event, "action": a.action or None, "title": a.title, "detail": a.detail, "toast": a.toast, "status": a.status, "x": a.x, "y": a.y, "x2": a.x2, "y2": a.y2}
        if a.keycaps: pl["keycaps"] = format_hotkey_keycaps(a.keycaps)
        print(json.dumps({"ok": send_raw_event(pl, start_if_needed=not a.no_start, block_on_start=not a.no_start)}))
    return 0
if __name__ == "__main__": sys.exit(main())
