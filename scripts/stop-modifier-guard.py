#!/usr/bin/env python3
"""Antigravity Stop hook: silently release stuck macOS modifier keys if needed."""

import importlib.util
import os
import sys


def _drain_stdin():
    if sys.stdin is None or sys.stdin.isatty():
        return
    try:
        sys.stdin.read()
    except Exception:
        pass


def _load_reset_module():
    target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "reset-modifiers.py")
    spec = importlib.util.spec_from_file_location("reset_modifiers", target)
    if spec is None or spec.loader is None:
        return None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _notify_hud_session_end():
    hud_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "hud.py")
    cache_base = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    sock_path = os.path.join(cache_base, "antigravity-mac-control", "hud.sock")
    if not os.path.exists(sock_path) or not os.path.isfile(hud_path):
        return
    spec = importlib.util.spec_from_file_location("mac_control_hud", hud_path)
    if spec is None or spec.loader is None:
        return
    hud_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(hud_mod)
    hud_mod.send_raw_event(
        {"event": "session_end", "title": "✓ 操控完成", "status": "done"},
        start_if_needed=False,
    )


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
