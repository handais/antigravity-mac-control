#!/usr/bin/env python3
"""Antigravity PreToolUse observer hook: show HUD status only for desktop-control commands.

Strictly emits NO stdout so Antigravity always treats this hook as a pure pass-through.
"""

import json, os, re, shlex, sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

_SEG_SPLIT_RE = re.compile(r"(?:&&|\|\||[;\n|()])+")
_ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=.*$")
_PEEKABOO_SKIP_SUBCMDS = {"see", "image", "capture", "list", "permissions", "version", "--version", "-v", "help", "--help", "-h"}


def _read_payload():
    if sys.stdin is None or sys.stdin.isatty():
        return {}
    try:
        raw = sys.stdin.read()
        data = json.loads(raw) if raw.strip() else {}
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _split_tokens(segment):
    try:
        return shlex.split(segment)
    except ValueError:
        return segment.split()


def _extract_exec_and_args(segment):
    tokens = _split_tokens(segment.strip())
    i = 0
    while i < len(tokens):
        tok = tokens[i]
        if _ENV_ASSIGN_RE.match(tok):
            i += 1
            continue
        if tok in ("command", "exec", "nohup", "sudo"):
            i += 1
            continue
        if tok == "env":
            i += 1
            while i < len(tokens) and (tokens[i].startswith("-") or _ENV_ASSIGN_RE.match(tokens[i])):
                i += 1
            continue
        return tok, tokens[i + 1 :]
    return "", []


def _detect_desktop_command(cmd):
    if not cmd or "capture.sh" in cmd or "hud.py" in cmd:
        return None
    if not any(k in cmd for k in ("open", "obsidian-cli", "peekaboo", "reset-modifiers.py")):
        return None
    for seg in _SEG_SPLIT_RE.split(cmd):
        exe, args = _extract_exec_and_args(seg)
        if not exe:
            continue
        base = os.path.basename(exe)
        if base == "open":
            idx = 0
            while idx < len(args):
                if args[idx] == "-a" and idx + 1 < len(args):
                    return {"event": "action", "action": "app", "title": "🪟 打开/聚焦应用", "detail": args[idx + 1], "status": "active"}
                idx += 1
        elif base == "obsidian-cli":
            return {"event": "action", "action": "app", "title": "📝 Obsidian CLI", "detail": "执行指令", "status": "active"}
        elif base == "peekaboo":
            subcmd = next((a for a in args if not a.startswith("-") or a in ("--version", "--help")), "")
            if subcmd and subcmd.lower() not in _PEEKABOO_SKIP_SUBCMDS:
                return {"event": "action", "action": "peekaboo", "title": "🤖 Peekaboo CLI", "detail": subcmd, "status": "active"}
        elif base in ("python", "python3") or base.startswith("python3."):
            script_arg = next((a for a in args if not a.startswith("-")), "")
            if os.path.basename(script_arg) == "reset-modifiers.py" and "--check" not in args:
                return {"event": "action", "action": "hotkey", "title": "⌨️ 复位修饰键", "detail": "CoreGraphics", "status": "active"}
        elif base == "reset-modifiers.py" and "--check" not in args:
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
            hud.mark_gui_activity()
            if hud.is_enabled():
                hud.send_raw_event(event, start_if_needed=True, block_on_start=False)
    except Exception:
        pass


if __name__ == "__main__":
    main()
    sys.exit(0)
