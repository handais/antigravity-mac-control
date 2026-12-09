#!/usr/bin/env python3
"""Antigravity Stop hook: silently release stuck macOS modifier keys if needed."""

import importlib.util, os, socket, sys

_SESSION_END_DGRAM = b'{"event":"session_end","title":"\xe2\x9c\x93 \xe6\x93\x8d\xe6\x8e\xa7\xe5\xae\x8c\xe6\x88\x90","status":"done"}'


def _drain_stdin():
    if sys.stdin is not None and not sys.stdin.isatty():
        try:
            sys.stdin.read()
        except Exception:
            pass


def _load_reset_module():
    spec = importlib.util.spec_from_file_location("reset_modifiers", os.path.join(os.path.dirname(os.path.abspath(__file__)), "reset-modifiers.py"))
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _notify_hud_session_end():
    if os.environ.get("MAC_CONTROL_HUD", "").strip().lower() in ("0", "false", "off", "no"):
        return
    sock_path = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control", "hud.sock")
    if not os.path.exists(sock_path):
        return
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    try:
        sock.setblocking(False)
        sock.sendto(_SESSION_END_DGRAM, sock_path)
    finally:
        sock.close()


def main():
    _drain_stdin()
    try:
        if sys.platform == "darwin":
            mod = _load_reset_module()
            if mod is not None:
                _, state = mod.read_modifier_state()
                if any(state.values()):
                    mod.check_and_reset(check_only=False, force=False)
            _notify_hud_session_end()
    except Exception as exc:
        print(f"[mac-control-modifier-guard] Ignored error: {exc}", file=sys.stderr)
    finally:
        sys.stdout.write("{}\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
    sys.exit(0)
