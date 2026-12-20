#!/usr/bin/env python3
"""Antigravity Stop hook: release stuck macOS modifier keys only when GUI automation occurred."""
import importlib.util, json, os, socket, stat, sys, time
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_SESSION_END_FULL = b'{"event":"session_end","title":"\xe2\x9c\x93 \xe6\x93\x8d\xe6\x8e\xa7\xe5\xae\x8c\xe6\x88\x90","status":"done"}'
_SESSION_END_QUIET = b'{"event":"session_end","title":"\xe2\x9c\x93 \xe6\x93\x8d\xe6\x8e\xa7\xe5\xae\x8c\xe6\x88\x90","status":"done","quiet":true}'
def _consume_gui_activity_fast(max_age_sec=600.0):
    cdir = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
    path = os.path.join(cdir, "last-gui-activity")
    try: st = os.stat(path)
    except OSError: return False, cdir
    try: os.unlink(path)
    except OSError: pass
    return (0.0 <= (time.time() - st.st_mtime) <= float(max_age_sec)), cdir
def _resolve_socket_path_fast(cdir):
    cand = os.path.join(cdir, "hud.sock")
    if len(cand.encode("utf-8")) < 100: return cand
    base = None
    if hasattr(os, "confstr"):
        try: base = os.confstr("CS_DARWIN_USER_TEMP_DIR")
        except (OSError, ValueError): base = None
    sdir = os.path.join((base or "/tmp").rstrip(os.sep), f"ag-mc-{os.getuid()}")
    try:
        st = os.lstat(sdir)
        if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid(): return ""
    except OSError: return ""
    return os.path.join(sdir, "hud.sock")
def _is_quiet_mode(cdir):
    em = os.environ.get("MAC_CONTROL_HUD_MODE", "").strip().lower()
    if em in ("quiet", "silent", "minimal"): return True
    if em in ("full", "normal", "fx"): return False
    try:
        with open(os.path.join(cdir, "hud.json"), "r", encoding="utf-8") as f:
            return str(json.load(f).get("mode", "")).strip().lower() in ("quiet", "silent", "minimal")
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
            active, cdir = _consume_gui_activity_fast()
            if not active: return
            spec = importlib.util.spec_from_file_location("reset_modifiers", os.path.join(SCRIPT_DIR, "reset-modifiers.py"))
            if spec and spec.loader:
                mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
                if any(mod.read_modifier_state()[1].values()): mod.check_and_reset(check_only=False, force=False)
            _notify_hud_session_end(_resolve_socket_path_fast(cdir), quiet=_is_quiet_mode(cdir))
    except Exception as exc: print(f"[mac-control-modifier-guard] Ignored error: {exc}", file=sys.stderr)
    finally: sys.stdout.write("{}\n"); sys.stdout.flush()
if __name__ == "__main__": main(); sys.exit(0)
