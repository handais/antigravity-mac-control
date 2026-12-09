#!/usr/bin/env python3
"""Antigravity PreToolUse observer hook: show HUD status only for desktop-control commands.

Strictly emits NO stdout so Antigravity always treats this hook as a pure pass-through.
"""

import json, os, re, sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

_OPEN_A_RE = re.compile(r'(?:^|[;&|\s])open\s+(?:-[a-zA-Z]+\s+)*-a\s+(?:"([^"]+)"|\'([^\']+)\'|([^\s;&|]+))')
_PEEKABOO_RE = re.compile(r"(?:^|[;&|\s/])peekaboo\s+([a-zA-Z0-9_-]+)")


def _read_payload():
    if sys.stdin is None or sys.stdin.isatty():
        return {}
    try:
        raw = sys.stdin.read()
        data = json.loads(raw) if raw.strip() else {}
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _detect_desktop_command(cmd):
    if not cmd or "capture.sh" in cmd or "hud.py" in cmd:
        return None
    if not any(k in cmd for k in ("open", "obsidian-cli", "peekaboo", "reset-modifiers.py")):
        return None
    if m_open := _OPEN_A_RE.search(cmd):
        app = m_open.group(1) or m_open.group(2) or m_open.group(3)
        return {"event": "action", "action": "app", "title": "🪟 打开/聚焦应用", "detail": app, "status": "active"}
    if "obsidian-cli" in cmd:
        return {"event": "action", "action": "app", "title": "📝 Obsidian CLI", "detail": "执行指令", "status": "active"}
    if m_pboo := _PEEKABOO_RE.search(cmd):
        subcmd = m_pboo.group(1)
        if subcmd not in ("see", "image", "capture"):
            return {"event": "action", "action": "peekaboo", "title": "🤖 Peekaboo CLI", "detail": subcmd, "status": "active"}
    if "reset-modifiers.py" in cmd and "--check" not in cmd:
        return {"event": "action", "action": "hotkey", "title": "⌨️ 复位修饰键", "detail": "CoreGraphics", "status": "active"}
    return None


def main():
    payload = _read_payload()
    tc = payload.get("toolCall")
    args = (tc.get("args") if isinstance(tc, dict) and isinstance(tc.get("args"), dict) else None) or (
        payload.get("tool_input") if isinstance(payload.get("tool_input"), dict) else None
    ) or (payload.get("toolInput") if isinstance(payload.get("toolInput"), dict) else None) or {}
    cmd = str(args.get("CommandLine") or args.get("command") or "").strip()
    try:
        if (event := _detect_desktop_command(cmd)) is not None:
            import hud
            if hud.is_enabled():
                hud.send_raw_event(event, start_if_needed=True)
    except Exception:
        pass


if __name__ == "__main__":
    main()
    sys.exit(0)
