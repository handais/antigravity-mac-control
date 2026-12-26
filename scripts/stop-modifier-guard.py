#!/usr/bin/env python3
"""Antigravity Stop hook: release stuck macOS modifier keys only when GUI automation occurred."""
from contextlib import suppress
import json, os, socket, sys, time
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path: sys.path.insert(0, SCRIPT_DIR)
import hud
_SESSION_END_FULL = b'{"event":"session_end","title":"\xe2\x9c\x93 \xe6\x93\x8d\xe6\x8e\xa7\xe5\xae\x8c\xe6\x88\x90","status":"done"}'
_SESSION_END_QUIET = _SESSION_END_FULL[:-1] + b',"quiet":true}'
_fnv1a_hex = hud.fnv1a_hex
_resolve_socket_path_fast = lambda cdir, name="hud.sock": hud.resolve_socket_path(cdir, name, create=False)
def _peek_gui_activity_fast(cdir, max_age_sec=600.0):
    path = os.path.join(cdir, "last-gui-activity")
    try: age = time.time() - os.stat(path).st_mtime
    except OSError: return "missing", path
    return ("fresh" if -0.5 <= age <= float(max_age_sec) else "stale"), path
def _other_agents_busy(cdir):
    if not (sp := _resolve_socket_path_fast(cdir, "broker.sock")) or not os.path.exists(sp): return False
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        with suppress(Exception):
            s.settimeout(0.15); s.connect(sp); s.sendall(b'{"jsonrpc":"2.0","id":1,"method":"broker/status","params":{}}\n')
            buf = bytearray(); line = hud.read_ndjson_line(buf, lambda: s.recv(4096), 65536)
            res = json.loads(line if line is not None else bytes(buf)).get("result") or {}
            return bool(res.get("activeMutatingOps", 0) > 0 or res.get("activeForeground") or res.get("activeLeases", 0) > 0)
    return False
def _is_quiet_mode():
    em = hud._norm(os.environ.get("MAC_CONTROL_HUD_MODE"))
    return (em == "quiet") if em in ("quiet", "full") else (hud._read_config(hud.get_config_file()).get("mode") == "quiet")
def _notify_hud_session_end(sock_path, quiet=False):
    if hud.env_off("MAC_CONTROL_HUD") or not sock_path or not os.path.exists(sock_path): return
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as s, suppress(OSError):
        s.setblocking(False); s.sendto(_SESSION_END_QUIET if quiet else _SESSION_END_FULL, sock_path)
def main():
    p = {}
    if sys.stdin is not None and not sys.stdin.isatty():
        with suppress(Exception):
            if isinstance(d := json.loads(raw) if (raw := sys.stdin.read()).strip() else {}, dict): p = d
    try:
        if any(p.get(k) is True for k in ("continuationActive", "continuation_active")) or any(p.get(k) is False for k in ("fullyIdle", "fully_idle")): return
        if sys.platform == "darwin":
            cdir = hud.get_cache_dir(); status, marker = _peek_gui_activity_fast(cdir)
            if status == "missing" or _other_agents_busy(cdir): return
            with suppress(OSError): os.unlink(marker)
            if status != "fresh": return
            if (mod := hud.load_reset_mod()) is not None: mod.check_and_reset(check_only=False, force=True)
            _notify_hud_session_end(_resolve_socket_path_fast(cdir), quiet=_is_quiet_mode())
    except Exception as exc: print(f"[mac-control-modifier-guard] Ignored error: {exc}", file=sys.stderr)
    finally: sys.stdout.write("{}\n"); sys.stdout.flush()
if __name__ == "__main__": main(); sys.exit(0)
