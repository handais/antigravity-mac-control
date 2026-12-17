#!/usr/bin/env python3
"""Antigravity Stop hook: silently release stuck macOS modifier keys only when GUI automation occurred."""

import importlib.util, json, os, socket, sys, time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

_SESSION_END_DGRAM = b'{"event":"session_end","title":"\xe2\x9c\x93 \xe6\x93\x8d\xe6\x8e\xa7\xe5\xae\x8c\xe6\x88\x90","status":"done"}'


def _read_stdin_payload():
    if sys.stdin is None or sys.stdin.isatty():
        return {}
    try:
        raw = sys.stdin.read()
        data = json.loads(raw) if raw.strip() else {}
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _load_sibling(mod_name, filename):
    spec = importlib.util.spec_from_file_location(mod_name, os.path.join(SCRIPT_DIR, filename))
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _consume_gui_activity_fast(max_age_sec=600.0):
    cache_dir = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
    activity_path = os.path.join(cache_dir, "last-gui-activity")
    try:
        st = os.stat(activity_path)
    except OSError:
        return False, cache_dir
    try:
        os.unlink(activity_path)
    except OSError:
        pass
    age = time.time() - st.st_mtime
    return (0.0 <= age <= float(max_age_sec)), cache_dir


def _resolve_socket_path_fast(cache_dir):
    candidate = os.path.join(cache_dir, "hud.sock")
    if len(candidate.encode("utf-8")) < 100:
        return candidate
    base = None
    if hasattr(os, "confstr"):
        try:
            base = os.confstr("CS_DARWIN_USER_TEMP_DIR")
        except (OSError, ValueError):
            base = None
    if not base:
        base = "/tmp"
    return os.path.join(base.rstrip(os.sep), f"ag-mc-{os.getuid()}", "hud.sock")


def _notify_hud_session_end(sock_path):
    if os.environ.get("MAC_CONTROL_HUD", "").strip().lower() in ("0", "false", "off", "no"):
        return
    if not sock_path or not os.path.exists(sock_path):
        return
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    try:
        sock.setblocking(False)
        sock.sendto(_SESSION_END_DGRAM, sock_path)
    except OSError:
        pass
    finally:
        sock.close()


def main():
    payload = _read_stdin_payload()
    try:
        if payload.get("continuationActive") is True or payload.get("continuation_active") is True:
            return
        if payload.get("fullyIdle") is False or payload.get("fully_idle") is False:
            return
        if sys.platform == "darwin":
            active, cache_dir = _consume_gui_activity_fast()
            if not active:
                return
            mod = _load_sibling("reset_modifiers", "reset-modifiers.py")
            if mod is not None:
                _, state = mod.read_modifier_state()
                if any(state.values()):
                    mod.check_and_reset(check_only=False, force=False)
            _notify_hud_session_end(_resolve_socket_path_fast(cache_dir))
    except Exception as exc:
        print(f"[mac-control-modifier-guard] Ignored error: {exc}", file=sys.stderr)
    finally:
        sys.stdout.write("{}\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
    sys.exit(0)
