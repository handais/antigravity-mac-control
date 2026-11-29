#!/usr/bin/env python3
"""Antigravity PreToolUse observer hook: show HUD status only for desktop-control commands.

Strictly emits NO stdout so Antigravity always treats this hook as a pure pass-through.
"""

import json
import os
import re
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)


def _read_payload():
    if sys.stdin is None or sys.stdin.isatty():
        return {}
    try:
        raw = sys.stdin.read()
        if not raw.strip():
            return {}
        data = json.loads(raw)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _detect_desktop_command(cmd):
    if not cmd:
        return None
    # capture.sh and hud.py handle their own HUD lifecycle
    if "capture.sh" in cmd or "hud.py" in cmd:
        return None

    m_open = re.search(r'(?:^|[;&|\s])open\s+(?:-[a-zA-Z]+\s+)*-a\s+(?:"([^"]+)"|\'([^\']+)\'|([^\s;&|]+))', cmd)
    if m_open:
        app = m_open.group(1) or m_open.group(2) or m_open.group(3)
        return {"event": "action", "action": "app", "title": "🪟 打开/聚焦应用", "detail": app, "status": "active"}

    if "obsidian-cli" in cmd:
        return {"event": "action", "action": "app", "title": "📝 Obsidian CLI", "detail": "执行指令", "status": "active"}

    m_pboo = re.search(r'(?:^|[;&|\s/])peekaboo\s+([a-zA-Z0-9_-]+)', cmd)
    if m_pboo:
        subcmd = m_pboo.group(1)
        if subcmd in ("see", "image", "capture"):
            return None
        return {"event": "action", "action": "peekaboo", "title": "🤖 Peekaboo CLI", "detail": subcmd, "status": "active"}

    if "reset-modifiers.py" in cmd and "--check" not in cmd:
        return {"event": "action", "action": "hotkey", "title": "⌨️ 复位修饰键", "detail": "CoreGraphics", "status": "active"}

    return None


def main():
    payload = _read_payload()
    args = (payload.get("toolCall") or {}).get("args") or {}
    cmd = str(args.get("CommandLine") or args.get("command") or "").strip()

    try:
        event = _detect_desktop_command(cmd)
        if event is not None:
            import hud

            if hud.is_enabled():
                hud.send_raw_event(event, start_if_needed=True)
    except Exception:
        pass


if __name__ == "__main__":
    main()
    sys.exit(0)
