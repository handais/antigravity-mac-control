#!/usr/bin/env python3
"""Antigravity PreToolUse observer hook: show HUD status only for desktop-control commands."""
import json, os, re, sys
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path: sys.path.insert(0, SCRIPT_DIR)
_ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=.*$")
_SHELL_META_RE = re.compile(r"""['"\\#();<>|&\n\v\f]""")
_FALLBACK_SPLIT_RE = re.compile(r"(?:&&|\|\||[;\n|()])+")
_SEP_TOKS = frozenset({";", "|", "||", "&", "&&", "(", ")", "\n"})
_PEEKABOO_SKIP = frozenset({"see", "image", "capture", "list", "permissions", "version", "--version", "-v", "help", "--help", "-h"})
def _iter_segments(cmd):
    if cmd.isascii() and not _SHELL_META_RE.search(cmd):
        if toks := cmd.split(): yield toks
        return
    import shlex
    try:
        lex = shlex.shlex(cmd, posix=True, punctuation_chars=True); lex.whitespace_split = True; seg = []
        for tok in lex:
            if tok in _SEP_TOKS:
                if seg: yield seg; seg = []
            else: seg.append(tok)
        if seg: yield seg
    except ValueError:
        for p in _FALLBACK_SPLIT_RE.split(cmd):
            if toks := p.split(): yield toks
def _extract_exec_and_args(tokens):
    i = 0
    while i < len(tokens):
        t = tokens[i]
        if ("=" in t and _ENV_ASSIGN_RE.match(t)) or t in ("command", "exec", "nohup", "sudo"): i += 1
        elif t == "env":
            i += 1
            while i < len(tokens) and (tokens[i].startswith("-") or ("=" in tokens[i] and _ENV_ASSIGN_RE.match(tokens[i]))): i += 1
        else: return t, tokens[i + 1:]
    return "", []
def _detect_desktop_command(cmd):
    if not cmd or "capture.sh" in cmd or "hud.py" in cmd or not any(k in cmd for k in ("open", "obsidian-cli", "peekaboo", "reset-modifiers.py")): return None
    for seg in _iter_segments(cmd):
        exe, args = _extract_exec_and_args(seg)
        if not exe: continue
        base = os.path.basename(exe)
        if base == "open":
            for idx, a in enumerate(args[:-1]):
                if a == "-a": return {"event": "action", "action": "app", "title": "🪟 打开/聚焦应用", "detail": args[idx + 1], "status": "active"}
        elif base == "obsidian-cli": return {"event": "action", "action": "app", "title": "📝 Obsidian CLI", "detail": "执行指令", "status": "active"}
        elif base == "peekaboo":
            sub = next((a for a in args if not a.startswith("-") or a in ("--version", "--help")), "")
            if sub and sub.lower() not in _PEEKABOO_SKIP: return {"event": "action", "action": "peekaboo", "title": "🤖 Peekaboo CLI", "detail": sub, "status": "active"}
        elif "--check" not in args and (base == "reset-modifiers.py" or ((base in ("python", "python3") or base.startswith("python3.")) and os.path.basename(next((a for a in args if not a.startswith("-")), "")) == "reset-modifiers.py")):
            return {"event": "action", "action": "hotkey", "title": "⌨️ 复位修饰键", "detail": "CoreGraphics", "status": "active"}
    return None

def main():
    if sys.stdin is None or sys.stdin.isatty(): return
    try: raw = sys.stdin.read(); p = json.loads(raw) if raw.strip() else {}
    except Exception: return
    if not isinstance(p, dict): return
    tc = p.get("toolCall")
    args = (tc.get("args") if isinstance(tc, dict) and isinstance(tc.get("args"), dict) else None) or (p.get("tool_input") if isinstance(p.get("tool_input"), dict) else None) or (p.get("toolInput") if isinstance(p.get("toolInput"), dict) else None) or {}
    try:
        if (ev := _detect_desktop_command(str(args.get("CommandLine") or args.get("command") or "").strip())) is not None:
            import hud; hud.mark_gui_activity()
            if hud.is_enabled(): hud.send_raw_event(ev, start_if_needed=True, block_on_start=False)
    except Exception: pass
if __name__ == "__main__": main(); sys.exit(0)
