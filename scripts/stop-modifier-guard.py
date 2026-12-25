#!/usr/bin/env python3
"""Antigravity Stop hook: release stuck macOS modifier keys only when GUI automation occurred."""
import json, os, socket, stat, sys, time
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_SESSION_END_FULL = b'{"event":"session_end","title":"\xe2\x9c\x93 \xe6\x93\x8d\xe6\x8e\xa7\xe5\xae\x8c\xe6\x88\x90","status":"done"}'
_SESSION_END_QUIET = b'{"event":"session_end","title":"\xe2\x9c\x93 \xe6\x93\x8d\xe6\x8e\xa7\xe5\xae\x8c\xe6\x88\x90","status":"done","quiet":true}'
def _peek_gui_activity_fast(cdir, max_age_sec=600.0):
    path = os.path.join(cdir, "last-gui-activity")
    try: st = os.stat(path)
    except OSError: return "missing", path
    age = time.time() - st.st_mtime
    return ("fresh" if 0.0 <= age <= float(max_age_sec) else "stale"), path
def _consume_gui_activity_fast(max_age_sec=600.0):
    cdir = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
    status, path = _peek_gui_activity_fast(cdir, max_age_sec=max_age_sec)
    if status == "missing": return False, cdir
    try: os.unlink(path)
    except OSError: pass
    return status == "fresh", cdir
def _fnv1a_hex(s):
    h = 14695981039346656037
    for b in s.encode("utf-8"): h = ((h ^ b) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return f"{h & 0xFFFFFFFFFFFF:012x}"
def _resolve_socket_path_fast(cdir, name="hud.sock"):
    cdir = os.path.normpath(cdir)
    cand = os.path.join(cdir, name)
    if len(cand.encode("utf-8")) < 100: return cand
    base = None
    try: base = os.confstr(65537)  # _CS_DARWIN_USER_TEMP_DIR, as in hud.py
    except (OSError, ValueError): pass
    sdir = os.path.join((base or "/tmp").rstrip(os.sep), f"ag-mc-{os.getuid()}")
    try:
        st = os.lstat(sdir)
        if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid(): return ""
    except OSError: return ""
    return os.path.join(sdir, f"b-{_fnv1a_hex(cdir)}.sock" if name == "broker.sock" else name)
def _other_agents_busy(cdir):
    sock_path = _resolve_socket_path_fast(cdir, "broker.sock")
    if not sock_path or not os.path.exists(sock_path): return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(0.15); s.connect(sock_path)
        s.sendall(b'{"jsonrpc":"2.0","id":1,"method":"broker/status","params":{}}\n')
        buf, scan = bytearray(), 0
        while (nl := buf.find(b"\n", scan)) < 0 and len(buf) < 65536:
            scan = len(buf)
            chunk = s.recv(4096)
            if not chunk: break
            buf += chunk
        line = bytes(memoryview(buf)[:nl]) if nl >= 0 else bytes(buf)
        res = json.loads(line).get("result") or {}
        return bool(res.get("activeMutatingOps", 0) > 0 or res.get("activeForeground") or res.get("activeLeases", 0) > 0)
    except Exception: return False
    finally: s.close()
def _is_quiet_mode():
    em = os.environ.get("MAC_CONTROL_HUD_MODE", "").strip().lower()
    if em in ("quiet", "full"): return em == "quiet"
    try:
        with open(os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "antigravity-mac-control", "hud.json"), "r", encoding="utf-8") as f:
            return str(json.load(f).get("mode", "")).strip().lower() == "quiet"
    except Exception: return False
def _notify_hud_session_end(sock_path, quiet=False):
    if os.environ.get("MAC_CONTROL_HUD", "").strip().lower() in ("0", "false", "off", "no") or not sock_path or not os.path.exists(sock_path): return
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    try: s.setblocking(False); s.sendto(_SESSION_END_QUIET if quiet else _SESSION_END_FULL, sock_path)
    except OSError: pass
    finally: s.close()

def main():
    p = {}
    if sys.stdin is not None and not sys.stdin.isatty():
        try: raw = sys.stdin.read(); d = json.loads(raw) if raw.strip() else {}; p = d if isinstance(d, dict) else {}
        except Exception: pass
    try:
        if p.get("continuationActive") is True or p.get("continuation_active") is True or p.get("fullyIdle") is False or p.get("fully_idle") is False: return
        if sys.platform == "darwin":
            cdir = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
            status, marker = _peek_gui_activity_fast(cdir)
            if status == "missing": return
            if _other_agents_busy(cdir): return
            try: os.unlink(marker)
            except OSError: pass
            if status != "fresh": return
            import importlib.util
            spec = importlib.util.spec_from_file_location("reset_modifiers", os.path.join(SCRIPT_DIR, "reset-modifiers.py"))
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
                mod.check_and_reset(check_only=False, force=True)
            _notify_hud_session_end(_resolve_socket_path_fast(cdir), quiet=_is_quiet_mode())
    except Exception as exc: print(f"[mac-control-modifier-guard] Ignored error: {exc}", file=sys.stderr)
    finally: sys.stdout.write("{}\n"); sys.stdout.flush()
if __name__ == "__main__": main(); sys.exit(0)
