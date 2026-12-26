#!/usr/bin/env python3
"""Native macOS HUD client, incremental Swift builder, redactor, and CLI for mac-control."""
from contextlib import contextmanager, suppress
import fcntl, importlib.util, json, math, os, re, signal, socket, stat, sys, threading, time
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SWIFT_SRC = os.path.join(SCRIPT_DIR, "hud", "MacControlHUD.swift")
_xdg = lambda env, base, *sub: os.path.join(os.environ.get(env) or os.path.expanduser(base), "antigravity-mac-control", *sub)
get_cache_dir, get_config_file = (lambda: _xdg("XDG_CACHE_HOME", "~/.cache")), (lambda: _xdg("XDG_CONFIG_HOME", "~/.config", "hud.json"))
_norm = lambda v: str(v or "").strip().lower()
env_off = lambda key: _norm(os.environ.get(key)) in ("0", "false", "off", "no")
_is_exec = lambda p: bool(p and os.path.isfile(p) and os.access(p, os.X_OK))
def _ensure_private_dir(p):
    os.makedirs(p, mode=0o700, exist_ok=True)
    with suppress(OSError): os.chmod(p, 0o700)
    return p
def fnv1a_hex(s):
    h = 14695981039346656037
    for b in s.encode("utf-8"): h = ((h ^ b) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return f"{h & 0xFFFFFFFFFFFF:012x}"
def read_ndjson_line(buf, recv_chunk, limit=67108864):
    scan = 0
    while (nl := buf.find(b"\n", scan)) < 0:
        scan = len(buf)
        if not (chunk := recv_chunk()) or len(buf) + len(chunk) > limit: return None
        buf += chunk
    line = bytes(memoryview(buf)[:nl]); del buf[:nl + 1]; return line
def resolve_socket_path(cache_dir, name="hud.sock", create=False):
    cdir = os.path.normpath(cache_dir)
    if len((cand := os.path.join(cdir, name)).encode("utf-8")) < 100: return cand
    base = None
    with suppress(OSError, ValueError): base = os.confstr(65537)
    sdir = os.path.join((base or "/tmp").rstrip(os.sep), f"ag-mc-{os.getuid()}")
    if os.path.lexists(sdir):
        try: st = os.lstat(sdir)
        except OSError: return ""
        if not (stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode) and st.st_uid == os.getuid()): return ""
    elif create: _ensure_private_dir(sdir)
    else: return ""
    return os.path.join(sdir, f"b-{fnv1a_hex(cdir)}.sock" if name == "broker.sock" else name)
_resolve_socket_dir = lambda cdir: os.path.dirname(p) if (p := resolve_socket_path(cdir, "hud.sock", create=True)) else cdir
CACHE_DIR, CONFIG_FILE = get_cache_dir(), get_config_file()
SOCK_DIR = _resolve_socket_dir(CACHE_DIR)
SOCKET_PATH = os.path.join(SOCK_DIR, "hud.sock")
PID_PATH, LOCK_PATH, DAEMON_LOCK_PATH, ACTIVITY_PATH = (os.path.join(CACHE_DIR, n) for n in ("hud.pid", "hud-build.lock", "hud-daemon.lock", "last-gui-activity"))
_S = {"cfg": None, "hash": None, "sock": None, "tgt": None, "proc": None, "reset": None}
_ACTIVITY_CACHE, _SOCK_LOCK = (None, 0.0), threading.Lock()
_JSON_ENCODE = json.JSONEncoder(ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode
_jenc = lambda obj: _JSON_ENCODE(obj).encode("utf-8", "replace")
_JSON_ESC_RE = re.compile(r'[\x00-\x1f"\\\ud800-\udfff]')
_CHOICES = {"mode": ("MAC_CONTROL_HUD_MODE", "full", ("full", "quiet")), "execMode": ("MAC_CONTROL_MODE", "drive", ("guide", "dry_run", "background", "drive")), "actionSpeed": ("MAC_CONTROL_ACTION_SPEED", "balanced", ("slow", "balanced", "fast"))}
_COORD_RE, _KEY_SPLIT_RE, _HUD_BIN_RE = re.compile(r"^\s*(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*$"), re.compile(r"[,+]"), re.compile(r"^mac-control-hud-[0-9a-f]{12}$")
_KEYCAP_MAP = {"cmd": "⌘", "command": "⌘", "shift": "⇧", "alt": "⌥", "option": "⌥", "opt": "⌥", "ctrl": "⌃", "control": "⌃", "fn": "fn", "return": "⏎", "enter": "⏎", "tab": "⇥", "escape": "⎋", "esc": "⎋", "delete": "⌫", "backspace": "⌫", "space": "␣", **{p + d: g for d, g in (("up", "↑"), ("down", "↓"), ("left", "←"), ("right", "→")) for p in ("", "arrow_")}}
_SCROLL_DIRS = {"up": "向上", "down": "向下", "left": "向左", "right": "向右"}
_APP_VERBS = {"launch": "启动应用", "quit": "退出应用", "relaunch": "重启应用", "focus": "聚焦应用", "hide": "隐藏应用", "unhide": "显示应用", "switch": "切换应用", "list": "列出应用"}
_WIN_VERBS = {"focus": "聚焦窗口", "move": "移动窗口", "resize": "调整窗口大小", "set-bounds": "调整窗口区域", "maximize": "最大化窗口", "minimize": "最小化窗口", "close": "关闭窗口"}
_SPECIAL_TITLES = {"menu": "操作菜单栏", "dock": "操作 Dock", "dialog": "处理弹窗", "space": "切换桌面空间", "perform_action": "执行控件动作"}
def _spawn_bg(argv):
    import subprocess
    return subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True, close_fds=True)
def load_reset_mod():
    if _S["reset"] is None and (spec := importlib.util.spec_from_file_location("reset_modifiers", os.path.join(SCRIPT_DIR, "reset-modifiers.py"))) and spec.loader:
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod); _S["reset"] = mod
    return _S["reset"]
@contextmanager
def _locked(path, nb=False):
    _ensure_private_dir(os.path.dirname(path))
    lf = os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT, 0o600), "w")
    try: fcntl.flock(lf, fcntl.LOCK_EX | (fcntl.LOCK_NB if nb else 0)); yield
    finally: lf.close()
def _read_config(path=None):
    d = None
    with suppress(Exception):
        with open(path or CONFIG_FILE, "r", encoding="utf-8") as f: d = json.load(f)
    d = d if isinstance(d, dict) else {}
    return {"enabled": bool(d.get("enabled", True)), **{k: v if (v := _norm(d.get(k))) in ok else dflt for k, (_, dflt, ok) in _CHOICES.items()}}
def _config():
    now, c = time.monotonic(), _S["cfg"]
    if c and c[0] == CONFIG_FILE and now - c[2] < 0.5: return c[3]
    try: st = os.stat(CONFIG_FILE); sig = (st.st_mtime_ns, st.st_size)
    except OSError: sig = None
    cfg = c[3] if c and c[:2] == (CONFIG_FILE, sig) else _read_config()
    _S["cfg"] = (CONFIG_FILE, sig, now, cfg); return cfg
is_enabled = lambda: sys.platform == "darwin" and not env_off("MAC_CONTROL_HUD") and (_norm(os.environ.get("MAC_CONTROL_HUD")) in ("1", "true", "on", "yes") or _config()["enabled"])
get_setting = lambda key: ev if (ev := _norm(os.environ.get(_CHOICES[key][0]))) in _CHOICES[key][2] else _config()[key]
def set_config(**updates):
    for k, v in updates.items():
        if k == "enabled": updates[k] = bool(v)
        elif k in _CHOICES and _norm(v) in _CHOICES[k][2]: updates[k] = _norm(v)
        else: raise ValueError(f"Invalid {k}: {v}")
    with _locked(CONFIG_FILE + ".lock"):
        tmp = f"{CONFIG_FILE}.tmp.{os.getpid()}"
        with open(tmp, "w", encoding="utf-8") as f: f.write(json.dumps({**_read_config(), **updates}, indent=2) + "\n")
        os.chmod(tmp, 0o600); os.replace(tmp, CONFIG_FILE); _S["cfg"] = None
def mark_gui_activity():
    global _ACTIVITY_CACHE
    path, now = ACTIVITY_PATH, time.monotonic()
    if _ACTIVITY_CACHE[0] == path and now - _ACTIVITY_CACHE[1] < 0.8 and os.path.exists(path): return
    with suppress(OSError):
        d = os.path.dirname(path)
        if _ACTIVITY_CACHE[0] != path: _ensure_private_dir(d)
        try: fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        except FileNotFoundError: _ensure_private_dir(d); fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try: os.write(fd, f"{time.time():.3f}\n".encode("ascii")); os.fchmod(fd, 0o600)
        finally: os.close(fd)
        _ACTIVITY_CACHE = (path, now)
def source_hash():
    st = os.stat(SWIFT_SRC); key, hc = (SWIFT_SRC, st.st_mtime_ns, st.st_size), _S["hash"]
    if hc and hc[:3] == key: return hc[3]
    import hashlib
    with open(SWIFT_SRC, "rb") as f: digest = hashlib.sha256(f.read()).hexdigest()[:12]
    _S["hash"] = (*key, digest); return digest
expected_binary_path = lambda: os.path.join(CACHE_DIR, f"mac-control-hud-{source_hash()}")
def ensure_binary(force_rebuild=False):
    if sys.platform != "darwin": raise RuntimeError("macOS only")
    if not os.path.isfile(SWIFT_SRC): raise FileNotFoundError(f"Missing Swift source: {SWIFT_SRC}")
    _ensure_private_dir(CACHE_DIR); target = expected_binary_path()
    if not force_rebuild and _is_exec(target): return target
    import shutil, subprocess
    if not (swiftc := shutil.which("swiftc")): raise RuntimeError("swiftc not found")
    with _locked(LOCK_PATH):
        if not force_rebuild and _is_exec(target): return target
        tmp_bin = f"{target}.tmp.{os.getpid()}"
        proc = subprocess.run([swiftc, "-O", "-swift-version", "5", "-framework", "AppKit", "-framework", "QuartzCore", SWIFT_SRC, "-o", tmp_bin], capture_output=True, text=True, timeout=60)
        if proc.returncode != 0:
            with suppress(OSError): os.unlink(tmp_bin)
            raise RuntimeError((proc.stderr or proc.stdout or "swiftc failed").strip())
        if read_pid(): stop_daemon()
        os.chmod(tmp_bin, 0o755); os.replace(tmp_bin, target)
        for e in os.listdir(CACHE_DIR):
            if _HUD_BIN_RE.match(e) and (full := os.path.join(CACHE_DIR, e)) != target:
                with suppress(OSError): os.unlink(full)
        return target
def read_pid():
    with suppress(Exception):
        with open(PID_PATH, "r", encoding="utf-8") as f: pid = int(f.read().strip())
        if pid <= 1: return None
        import ctypes
        if _S["proc"] is None:
            lib = ctypes.CDLL("/usr/lib/libproc.dylib"); lib.proc_pidpath.restype, lib.proc_pidpath.argtypes = ctypes.c_int, [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]; _S["proc"] = lib
        buf = ctypes.create_string_buffer(4096)
        return pid if _S["proc"].proc_pidpath(pid, buf, 4096) > 0 and os.path.basename(buf.value).startswith(b"mac-control-hud-") else None
    return None
is_daemon_running = lambda: bool(read_pid() and os.path.exists(SOCKET_PATH))
def _start_daemon():
    _ensure_private_dir(os.path.dirname(SOCKET_PATH))
    with _locked(DAEMON_LOCK_PATH):
        if is_daemon_running(): return True
        proc, dl, delay = _spawn_bg([ensure_binary(), "--socket", SOCKET_PATH, "--pid", PID_PATH]), time.monotonic() + 1.2, 0.005
        up = lambda: os.path.exists(SOCKET_PATH) and read_pid() == proc.pid
        while time.monotonic() < dl:
            if proc.poll() is not None: return False
            if up(): return True
            time.sleep(delay); delay = min(0.03, delay * 2)
        return bool(up())
def _spawn_daemon_async():
    with suppress(Exception):
        try:
            with _locked(DAEMON_LOCK_PATH, nb=True):
                if is_daemon_running(): return True
        except BlockingIOError: return False
        _spawn_bg([sys.executable, os.path.abspath(__file__), "start"]); return True
    return False
_jlen = lambda v: (len(v.encode("utf-8")) + 2) if isinstance(v, str) and not _JSON_ESC_RE.search(v) else len(_jenc(v))
def _encode_payload(payload):
    clean = {k: (v[:180] if isinstance(v, str) else ([str(x)[:16] for x in v[:8]] if isinstance(v, list) else v)) for k, v in payload.items() if v is not None and not (isinstance(v, float) and not math.isfinite(v))}
    if len(raw := _jenc(clean)) <= 1400: return raw
    excess = len(raw) - 1400
    for dk in ("detail", "toast", "keycaps"):
        if (dv := clean.pop(dk, None)) is not None:
            excess -= len(dk) + 4 + _jlen(dv)
            if excess <= 0 and len(raw := _jenc(clean)) <= 1400: return raw
    if isinstance(t := clean.get("title"), str) and (budget := _jlen(t) - 2 - excess) >= 0:
        if not _JSON_ESC_RE.search(t): clean["title"] = t.encode("utf-8")[:budget].decode("utf-8", "ignore")
        else:
            used = idx = 0
            for ch in t:
                if used + (cl := len(_jenc(ch)) - 2) > budget: break
                used, idx = used + cl, idx + 1
            clean["title"] = t[:idx]
        if len(raw := _jenc(clean)) <= 1400: return raw
    return _jenc({k: v[:64] for k, v in clean.items() if k in ("event", "action", "status") and isinstance(v, str)})
def _sendto_socket(raw_bytes):
    def close():
        if _S["sock"] is not None:
            with suppress(Exception): _S["sock"].close()
        _S["sock"] = _S["tgt"] = None
    with _SOCK_LOCK:
        for attempt in (0, 1):
            reused = _S["sock"] is not None and _S["tgt"] == SOCKET_PATH
            if not reused:
                close(); s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.setblocking(False)
                try: s.connect(SOCKET_PATH)
                except OSError: s.close(); raise
                _S["sock"], _S["tgt"] = s, SOCKET_PATH
            try: _S["sock"].send(raw_bytes); return True
            except OSError:
                close()
                if not reused or attempt: raise
def send_raw_event(payload, start_if_needed=True, block_on_start=True):
    if not is_enabled(): return False
    if isinstance(payload, dict) and "quiet" not in payload and get_setting("mode") == "quiet": payload = {**payload, "quiet": True}
    raw = _encode_payload(payload)
    try: return _sendto_socket(raw)
    except OSError:
        if not start_if_needed: return False
        if not block_on_start: _spawn_daemon_async(); return False
        with suppress(Exception): return bool(_start_daemon() and _sendto_socket(raw))
        return False
def _send_ctrl(event, delay):
    if not os.path.exists(SOCKET_PATH): return False
    with suppress(Exception): _sendto_socket(_encode_payload({"event": event})); time.sleep(delay); return True
    return False
def stop_daemon():
    pid = read_pid(); _send_ctrl("shutdown", 0.08)
    if pid:
        with suppress(Exception):
            os.kill(pid, signal.SIGTERM); dl = time.monotonic() + 0.5
            while time.monotonic() < dl: os.kill(pid, 0); time.sleep(0.03)
    for p in (SOCKET_PATH, PID_PATH):
        with suppress(OSError): os.unlink(p)
capture_prepare = lambda wait_sec=0.04: sys.platform == "darwin" and _send_ctrl("capture_prepare", wait_sec)
parse_coords = lambda v: (float(m.group(1)), float(m.group(2))) if isinstance(v, str) and (m := _COORD_RE.match(v)) else None
format_hotkey_keycaps = lambda s: [_KEYCAP_MAP.get(t, t.upper()) for t in (p.strip().lower() for p in _KEY_SPLIT_RE.split(s)) if t] if isinstance(s, str) and s.strip() else []
_clip_label = lambda v, limit=36: (s if len(s := " ".join(v.split())) <= limit else s[: limit - 1] + "…") if isinstance(v, str) else ""
_fmt_pt = lambda c: f"({int(round(c[0]))}, {int(round(c[1]))})"
def format_peekaboo_event(tool_name, arguments):
    a, n = (arguments if isinstance(arguments, dict) else {}), _norm(tool_name)
    clip = lambda *ks: _clip_label(str(next((a[k] for k in ks if a.get(k)), ""))) or None
    act = lambda action, title, detail=None, pt=None, pt2=None, **kw: {"event": "action", "action": action, "title": title, "detail": detail, "status": "active", **({"x": pt[0], "y": pt[1]} if pt else {}), **({"x2": pt2[0], "y2": pt2[1]} if pt2 else {}), **kw}
    if n == "click":
        c, (kind, verb) = parse_coords(a.get("coords")), (("double_click", "双击") if a.get("double") else (("right_click", "右键") if a.get("right") else ("click", "单击")))
        return act(kind, f"🖱️ {verb}", _fmt_pt(c) if c else clip("on", "query"), pt=c)
    if n == "move":
        c = parse_coords(a.get("to") or a.get("coordinates"))
        return act("move", "↗️ 移动光标", _fmt_pt(c) if c else (clip("id") or ("center" if a.get("center") else None)), pt=c)
    if n in ("drag", "swipe"):
        s, e = parse_coords(a.get("from_coords") or a.get("from")), parse_coords(a.get("to_coords") or a.get("to"))
        return act(n, f"✋ {'拖拽' if n == 'drag' else '滑动'}", f"({int(round(s[0]))},{int(round(s[1]))}) → ({int(round(e[0]))},{int(round(e[1]))})" if s and e else None, pt=s if e else None, pt2=e if s else None)
    if n == "scroll":
        d, amt = _SCROLL_DIRS.get(_norm(a.get("direction")), "页面"), 3 if a.get("amount") is None or isinstance(a.get("amount"), bool) else a["amount"]
        return act("scroll", f"↕️ {d}滚动", f"×{amt}", toast=f"↕️ {d}滚动 ×{amt}")
    if n == "hotkey": caps = format_hotkey_keycaps(a.get("keys", "")); return act("hotkey", "⌨️ 快捷键", "".join(caps) or "快捷键", keycaps=caps)
    if n == "paste":
        t = a.get("text"); s = f"📋 粘贴文本 · {len(t)} 字符" if isinstance(t, str) and t else next((m for k, m in (("imagePath", "🖼️ 粘贴图片"), ("filePath", "📎 粘贴文件"), ("dataBase64", "📋 粘贴剪贴板数据")) if a.get(k)), "📋 粘贴内容")
        return act("paste", "📋 安全粘贴", clip("app", "window_title") or s.removeprefix("📋 "), toast=s)
    if n == "type":
        t, tv = a.get("text"), a.get("tab")
        s = f"⌨️ 输入文本 · {len(t)} 字符" if isinstance(t, str) and t else next((m for cond, m in ((a.get("press_return"), "⏎ 按下回车"), (a.get("escape"), "⎋ 按下 Esc"), (a.get("delete"), "⌫ 删除字符"), (isinstance(tv, int) and not isinstance(tv, bool) and tv > 0, f"⇥ Tab ×{tv}"), (tv, "⇥ Tab")) if cond), "⌨️ 键盘输入")
        return act("type", "⌨️ 键盘输入", s.removeprefix("⌨️ "), toast=s)
    if n == "set_value":
        ln = len(a["value"]) if isinstance(a.get("value"), str) else 0
        return act("set_value", "✏️ 设置字段", f"{ln} 字符" if ln else None, toast=f"✏️ 设置字段 · {ln} 字符" if ln else "✏️ 设置字段值")
    if n in ("app", "window"):
        verbs, dflt, ks = (_APP_VERBS, "应用控制", ("name", "to", "bundleId")) if n == "app" else (_WIN_VERBS, "窗口操作", ("app", "title"))
        return act(n, f"🪟 {verbs.get(_norm(a.get('action')), dflt)}", clip(*ks))
    if n in ("see", "image"): return {"event": "capture_flash", "title": "📸 已截屏", "detail": clip("app_target", "app", "window_title") or "桌面", "status": "active"}
    return act(n or "peekaboo", f"✨ {_SPECIAL_TITLES[n]}" if n in _SPECIAL_TITLES else f"🤖 {n or '桌面操作'}", clip("app", "name", "action") if n in _SPECIAL_TITLES else clip("app"))
def run_demo():
    if not is_enabled(): print(json.dumps({"ok": False, "error": "HUD is disabled or non-macOS"})); return 1
    ensure_binary()
    import doctor
    d0 = (doctor.get_display_info() or [{}])[0]; cx, cy = d0.get("logicalWidth", 1440) * 0.5, d0.get("logicalHeight", 900) * 0.48
    pt = lambda dx, dy: f"{int(cx + dx)},{int(cy + dy)}"
    for d, tool, spec in ((0.0, "click", {"coords": pt(-120, -40)}), (0.65, "click", {"coords": pt(90, -30), "double": True}), (0.65, "click", {"coords": pt(0, 70), "right": True}), (0.65, "drag", {"from_coords": pt(-140, 40), "to_coords": pt(150, -50)}), (0.75, "hotkey", {"keys": "cmd,shift,k"}), (0.70, "paste", {"text": "123456789012345678"}), (0.65, "scroll", {"direction": "down", "amount": 3}), (0.55, None, {"event": "capture_flash", "title": "📸 已截屏", "detail": "HUD 演示", "status": "active"}), (0.70, None, {"event": "session_end", "title": "✓ 操控完成", "detail": "演示结束", "status": "done"})):
        if d > 0: time.sleep(d)
        send_raw_event(format_peekaboo_event(tool, spec) if tool else spec, start_if_needed=True)
    time.sleep(1.7); print(json.dumps({"ok": True, "demo": "completed"}, ensure_ascii=False)); return 0
get_settings = lambda: {"enabled": is_enabled(), **{k: get_setting(k) for k in _CHOICES}, "configPath": CONFIG_FILE}
def get_status():
    import shutil
    bp, pid, sock = (expected_binary_path() if sys.platform == "darwin" else None), read_pid(), os.path.exists(SOCKET_PATH)
    return {"ok": True, "platform": sys.platform, **get_settings(), "swiftc": shutil.which("swiftc") if sys.platform == "darwin" else None, "binaryPath": bp, "binaryBuilt": _is_exec(bp), "running": bool(pid and sock), "staleSocket": bool(sock and not pid), "pid": pid, "socketPath": SOCKET_PATH}
def main():
    import argparse
    p = argparse.ArgumentParser(description="mac-control native HUD controller")
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("build").add_argument("--force", action="store_true")
    for n in ("start", "status", "enable", "disable", "quiet", "full", "stop", "capture-prepare", "demo"): sub.add_parser(n)
    for n, k in (("exec-mode", "execMode"), ("action-speed", "actionSpeed")): sub.add_parser(n).add_argument("value", choices=_CHOICES[k][2])
    pe = sub.add_parser("emit")
    for fl in ("--title", "--detail", "--toast", "--keycaps"): pe.add_argument(fl)
    for fl in ("--x", "--y", "--x2", "--y2"): pe.add_argument(fl, type=float)
    for fl, df in (("--event", "action"), ("--action", ""), ("--status", "active")): pe.add_argument(fl, default=df)
    pe.add_argument("--no-start", action="store_true")
    a, out = p.parse_args(), lambda obj: print(json.dumps(obj, ensure_ascii=False))
    if a.cmd in ("build", "start"):
        if a.cmd == "start" and not is_enabled(): out({"ok": False, "error": "HUD is disabled or non-macOS"}); return 1
        try:
            if a.cmd == "build": out({"ok": True, "binaryPath": ensure_binary(force_rebuild=a.force)}); return 0
            ok = _start_daemon(); out({"ok": ok, "running": is_daemon_running(), "socketPath": SOCKET_PATH}); return 0 if ok else 1
        except Exception as e: out({"ok": False, "error": str(e)}); return 1
    if a.cmd == "status": print(json.dumps(get_status(), indent=2, ensure_ascii=False))
    elif a.cmd in ("enable", "disable", "quiet", "full", "exec-mode", "action-speed"):
        set_config(**({"enabled": a.cmd == "enable"} if "able" in a.cmd else {"mode": a.cmd} if a.cmd in ("quiet", "full") else {"execMode" if a.cmd == "exec-mode" else "actionSpeed": a.value}))
        if a.cmd == "disable": stop_daemon()
        out({"ok": True, **get_settings()})
    elif a.cmd == "stop": stop_daemon(); out({"ok": True, "running": False})
    elif a.cmd == "capture-prepare": out({"ok": True, "prepared": capture_prepare()})
    elif a.cmd == "demo": return run_demo()
    elif a.cmd == "emit":
        pl = {**{k: getattr(a, k) for k in ("event", "title", "detail", "toast", "status", "x", "y", "x2", "y2")}, "action": a.action or None}
        if a.keycaps: pl["keycaps"] = format_hotkey_keycaps(a.keycaps)
        out({"ok": send_raw_event(pl, start_if_needed=not a.no_start, block_on_start=not a.no_start)})
    return 0
if __name__ == "__main__": sys.exit(main())
