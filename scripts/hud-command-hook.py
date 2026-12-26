#!/usr/bin/env python3
"""Antigravity PreToolUse observer hook: show HUD status only for desktop-control commands."""
import json, os, re, sys
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path: sys.path.insert(0, SCRIPT_DIR)
_WS_SPLIT_RE, _SIMPLE_META_RE, _FALLBACK_SPLIT_RE = re.compile(r"[ \t\r\n]+"), re.compile(r"""['"\\#();<>|&]"""), re.compile(r"(?:&&|\|\||[;\n|()])+")
_DQ_TOK_RE = re.compile(r'(?:[^ \t\r\n();<>|&"]++|"[^"]*+")++|[();<>|&]++|"')
_TOK_RE = re.compile(r"""(?:[^ \t\r\n();<>|&#'"\\]++|'[^']*+'|"(?:\\.|[^"\\])*+"|\\.)++|[();<>|&]++|#[^\n]*+|['"\\]""", re.DOTALL)
_WORD_PART_RE, _DQ_ESC_RE = re.compile(r"""'([^']*+)'|"((?:\\.|[^"\\])*+)"|\\(.)|([^'"\\]++)""", re.DOTALL), re.compile(r"""\\(["\\])""")
_SEP_TOKS, _BAD_TOKS = frozenset({";", "|", "||", "&", "&&", "(", ")", "\n"}), frozenset({"'", '"', "\\"})
_PEEKABOO_SKIP = frozenset({"see", "image", "capture", "list", "permissions", "version", "--version", "-v", "help", "--help", "-h"})
_WRAPPER_FLAGS = {"sudo": frozenset({"-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-T", "-U", "--user", "--group", "--chdir", "--host", "--prompt", "--role", "--type", "--command-timeout", "--other-user"}), "env": frozenset({"-u", "-C", "-S", "--unset", "--chdir", "--split-string"}), "exec": frozenset({"-a"}), "command": frozenset()}
_is_env = lambda t: "=" in t and (k := t.split("=", 1)[0]).isascii() and k.isidentifier()
_ev = lambda action, title, detail: {"event": "action", "action": action, "title": title, "detail": detail, "status": "active"}
def _unquote(raw):
    if "'" not in raw and '"' not in raw and "\\" not in raw: return raw
    if "\\" not in raw: return raw.replace('"', "") if "'" not in raw else (raw.replace("'", "") if '"' not in raw else "".join(sq or dq or lit for sq, dq, _, lit in _WORD_PART_RE.findall(raw)))
    return "".join(sq if (sq or not (dq or esc or lit)) else (_DQ_ESC_RE.sub(r"\1", dq) if dq else (esc or lit)) for sq, dq, esc, lit in _WORD_PART_RE.findall(raw))
def _iter_segments(cmd):
    if not _SIMPLE_META_RE.search(cmd):
        if toks := [t for t in _WS_SPLIT_RE.split(cmd) if t]: yield toks
        return
    if "\\" not in cmd and "'" not in cmd and "#" not in cmd and '"' not in (toks := _DQ_TOK_RE.findall(cmd)):
        seg = []
        for t in toks:
            if t in _SEP_TOKS:
                if seg: yield seg; seg = []
            else: seg.append(t.replace('"', "") if '"' in t else t)
        if seg: yield seg
        return
    segs, seg = [], []
    for t in _TOK_RE.findall(cmd):
        if t[0] == "#": continue
        if t in _BAD_TOKS:
            for p in _FALLBACK_SPLIT_RE.split(cmd):
                if toks := [x for x in _WS_SPLIT_RE.split(p) if x]: yield toks
            return
        if t in _SEP_TOKS:
            if seg: segs.append(seg); seg = []
        else: seg.append(_unquote(t))
    if seg: segs.append(seg)
    yield from segs
def _extract_exec_and_args(tokens):
    i, n = 0, len(tokens)
    while i < n:
        t = tokens[i]
        if t == "nohup" or _is_env(t): i += 1
        elif (af := _WRAPPER_FLAGS.get(t)) is not None:
            i += 1
            while i < n:
                tk = tokens[i]
                if tk == "--": i += 1; break
                if tk in af: i += 2
                elif (tk.startswith("-") and tk != "-") or (t in ("sudo", "env") and _is_env(tk)): i += 1
                else: break
        else: return t, tokens[i + 1:]
    return "", []
def _detect_desktop_command(cmd):
    if not cmd or not any(k in cmd for k in ("open", "obsidian-cli", "peekaboo", "reset-modifiers.py")): return None
    for seg in _iter_segments(cmd):
        exe, args = _extract_exec_and_args(seg)
        if not exe: continue
        base = exe.rsplit("/", 1)[-1]
        if base == "open":
            for idx, a in enumerate(args):
                if a == "--": break
                if a == "-a" and idx + 1 < len(args): return _ev("app", "🪟 打开/聚焦应用", args[idx + 1])
                if a.startswith("-a") and len(a) > 2: return _ev("app", "🪟 打开/聚焦应用", a[2:])
        elif base == "obsidian-cli": return _ev("app", "📝 Obsidian CLI", "执行指令")
        elif base == "peekaboo":
            sub = next((a for a in args if not a.startswith("-") or a in ("--version", "--help")), "")
            if sub and sub.lower() not in _PEEKABOO_SKIP: return _ev("peekaboo", "🤖 Peekaboo CLI", sub)
        elif "--check" not in args and (base == "reset-modifiers.py" or ((base in ("python", "python3") or base.startswith("python3.")) and next((a for a in args if not a.startswith("-")), "").rsplit("/", 1)[-1] == "reset-modifiers.py")):
            return _ev("hotkey", "⌨️ 复位修饰键", "CoreGraphics")
    return None
def main():
    if sys.stdin is None or sys.stdin.isatty(): return
    try: raw = sys.stdin.read(); p = json.loads(raw) if raw.strip() else {}
    except Exception: return
    if not isinstance(p, dict): return
    tc = p.get("toolCall")
    args = next((d for d in (tc.get("args") if isinstance(tc, dict) else None, p.get("tool_input"), p.get("toolInput")) if isinstance(d, dict)), {})
    try:
        if (ev := _detect_desktop_command(str(args.get("CommandLine") or args.get("command") or "").strip())) is not None:
            import hud
            hud.mark_gui_activity()
            if hud.is_enabled(): hud.send_raw_event(ev, start_if_needed=True, block_on_start=False)
    except Exception: pass
if __name__ == "__main__": main(); sys.exit(0)
