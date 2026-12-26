"""Static lexer, syntax, API contract, and hygiene verifier for Swift sources (Linux-compatible)."""
from dataclasses import dataclass
import json
import os
import re
import sys
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if REPO_ROOT not in sys.path:
    sys.path.insert(0, REPO_ROOT)

from tests.pbt_utils import ROOT, read, script

ENGINE_PATH = script("native", "MacControlEngine.swift")
HUD_PATH = script("hud", "MacControlHUD.swift")
PLUGIN_JSON_PATH = os.path.join(ROOT, "plugin.json")

_FORBIDDEN_PYTHONISMS = frozenset({"def", "elif", "None", "True", "False", "lambda", "isinstance", "nonlocal"})
_DECL_MODIFIERS = frozenset({
    "private", "fileprivate", "public", "internal", "open", "final", "indirect",
    "static", "override", "mutating", "nonmutating", "convenience", "required",
    "nonisolated", "async", "weak", "unowned", "lazy", "actor",
})
_TYPE_DECL_KEYWORDS = frozenset({"struct", "class", "enum", "extension", "protocol"})


@dataclass(frozen=True)
class Token:
    kind: str   # IDENT, NUMBER, STRING, DELIM, SEMI, OP
    value: str
    line: int
    col: int
    end_col: int


@dataclass(frozen=True)
class LexError:
    line: int
    col: int
    message: str


def tokenize_swift(src: str) -> tuple[list[Token], list[LexError]]:
    """Recursive Swift lexer supporting //, nested /* */, strings, raw strings, and \\(...) interpolation."""
    tokens: list[Token] = []
    errors: list[LexError] = []
    n = len(src)
    i = 0
    line = 1
    col = 1

    def advance(count: int = 1) -> None:
        nonlocal i, line, col
        for _ in range(count):
            if i >= n:
                return
            if src[i] == "\n":
                line += 1
                col = 1
            else:
                col += 1
            i += 1

    def scan_string(hashes: int, multiline: bool, start_line: int, start_col: int) -> None:
        buf: list[str] = []
        interpolated = False
        close_delim = ('"""' if multiline else '"') + ("#" * hashes)
        esc_prefix = "\\" + ("#" * hashes)
        esc_len = 1 + hashes
        while i < n:
            if not multiline and src[i] == "\n":
                errors.append(LexError(start_line, start_col, "Unclosed single-line string literal before newline"))
                return
            if src.startswith(esc_prefix, i):
                after = i + esc_len
                if after < n and src[after] == "(":
                    interpolated = True
                    advance(esc_len)
                    open_line, open_col = line, col
                    advance(1)
                    tokens.append(Token("DELIM", "(", open_line, open_col, open_col + 1))
                    closed = scan_code(stop_on_interp_close=True)
                    if not closed:
                        errors.append(LexError(open_line, open_col, "Unclosed string interpolation"))
                        return
                    continue
                if after < n:
                    buf.append(src[i:after + 1])
                    advance(esc_len + 1)
                    continue
            if src.startswith(close_delim, i):
                advance(len(close_delim))
                tokens.append(Token("STRING", "".join(buf), start_line, start_col, col))
                return
            buf.append(src[i])
            advance(1)
        errors.append(LexError(start_line, start_col, "Unclosed string literal at EOF"))

    def scan_code(stop_on_interp_close: bool = False) -> bool:
        nonlocal i
        interp_depth = 0
        while i < n:
            ch = src[i]
            if ch in " \t\r\n":
                advance(1)
                continue
            if ch == "/" and i + 1 < n and src[i + 1] == "/":
                while i < n and src[i] != "\n":
                    advance(1)
                continue
            if ch == "/" and i + 1 < n and src[i + 1] == "*":
                c_line, c_col = line, col
                advance(2)
                depth = 1
                while i < n and depth > 0:
                    if src[i] == "/" and i + 1 < n and src[i + 1] == "*":
                        depth += 1
                        advance(2)
                    elif src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                        depth -= 1
                        advance(2)
                    else:
                        advance(1)
                if depth > 0:
                    errors.append(LexError(c_line, c_col, "Unclosed block comment"))
                continue
            if ch == "#":
                j = i
                while j < n and src[j] == "#":
                    j += 1
                hashes = j - i
                if j < n and src[j] == '"':
                    s_line, s_col = line, col
                    if src.startswith('"""', j):
                        advance(hashes + 3)
                        scan_string(hashes, True, s_line, s_col)
                    else:
                        advance(hashes + 1)
                        scan_string(hashes, False, s_line, s_col)
                    continue
                t_line, t_col = line, col
                advance(1)
                tokens.append(Token("OP", "#", t_line, t_col, col))
                continue
            if ch == '"':
                s_line, s_col = line, col
                if src.startswith('"""', i):
                    advance(3)
                    scan_string(0, True, s_line, s_col)
                else:
                    advance(1)
                    scan_string(0, False, s_line, s_col)
                continue
            if ch == "'":
                errors.append(LexError(line, col, "Stray single quote outside string/comment"))
                advance(1)
                continue
            if ch == "`":
                t_line, t_col = line, col
                advance(1)
                start_idx = i
                while i < n and src[i] != "`" and src[i] != "\n":
                    advance(1)
                if i >= n or src[i] != "`":
                    errors.append(LexError(t_line, t_col, "Unclosed backtick identifier"))
                    continue
                ident = src[start_idx:i]
                advance(1)
                tokens.append(Token("IDENT", ident, t_line, t_col, col))
                continue
            if ch in "()[]{}":
                t_line, t_col = line, col
                advance(1)
                tokens.append(Token("DELIM", ch, t_line, t_col, col))
                if stop_on_interp_close:
                    if ch == "(":
                        interp_depth += 1
                    elif ch == ")":
                        if interp_depth == 0:
                            return True
                        interp_depth -= 1
                continue
            if ch == ";":
                t_line, t_col = line, col
                advance(1)
                tokens.append(Token("SEMI", ";", t_line, t_col, col))
                continue
            if ch.isalpha() or ch == "_":
                t_line, t_col = line, col
                start_idx = i
                while i < n and (src[i].isalnum() or src[i] == "_"):
                    advance(1)
                tokens.append(Token("IDENT", src[start_idx:i], t_line, t_col, col))
                continue
            if ch.isdigit():
                t_line, t_col = line, col
                start_idx = i
                while i < n and (src[i].isalnum() or src[i] in "_."):
                    if src[i] == "." and (i + 1 >= n or not src[i + 1].isdigit()):
                        break
                    advance(1)
                tokens.append(Token("NUMBER", src[start_idx:i], t_line, t_col, col))
                continue
            t_line, t_col = line, col
            advance(1)
            tokens.append(Token("OP", ch, t_line, t_col, col))
        return not stop_on_interp_close

    scan_code(stop_on_interp_close=False)
    return tokens, errors


def check_delimiters(tokens: list[Token]) -> tuple[list[str], dict[int, int]]:
    """Verify exact nesting balance of (), [], {} and return open->close index map."""
    pairs = {"(": ")", "[": "]", "{": "}"}
    closers = {")", "]", "}"}
    stack: list[tuple[int, Token]] = []
    match_map: dict[int, int] = {}
    errs: list[str] = []
    for idx, tok in enumerate(tokens):
        if tok.kind != "DELIM":
            continue
        if tok.value in pairs:
            stack.append((idx, tok))
        elif tok.value in closers:
            if not stack:
                errs.append(f"Unexpected closing '{tok.value}' at {tok.line}:{tok.col}")
                continue
            open_idx, open_tok = stack.pop()
            if pairs[open_tok.value] != tok.value:
                errs.append(
                    f"Mismatched delimiter '{open_tok.value}' at {open_tok.line}:{open_tok.col} "
                    f"closed by '{tok.value}' at {tok.line}:{tok.col}"
                )
            else:
                match_map[open_idx] = idx
    for _, open_tok in stack:
        errs.append(f"Unclosed delimiter '{open_tok.value}' at {open_tok.line}:{open_tok.col}")
    return errs, match_map


def check_pythonisms(tokens: list[Token]) -> list[str]:
    """Detect accidentally leaked Python syntax in Swift token streams."""
    errs: list[str] = []
    for idx, tok in enumerate(tokens):
        if tok.kind == "IDENT" and tok.value in _FORBIDDEN_PYTHONISMS:
            prev = tokens[idx - 1] if idx > 0 else None
            if prev is not None and prev.kind == "OP" and prev.value == ".":
                continue
            errs.append(f"Python-ism '{tok.value}' at {tok.line}:{tok.col}")
        if (
            idx > 0
            and tok.kind == "STRING"
            and tokens[idx - 1].kind == "IDENT"
            and tokens[idx - 1].value == "f"
            and tokens[idx - 1].line == tok.line
            and tokens[idx - 1].end_col == tok.col
        ):
            errs.append(f"Python f-string at {tokens[idx - 1].line}:{tokens[idx - 1].col}")
    return errs


def _is_decl_position(tokens: list[Token], idx: int) -> bool:
    if idx == 0:
        return True
    prev = tokens[idx - 1]
    if prev.kind == "OP" and prev.value == ".":
        return False
    if prev.kind in ("DELIM", "SEMI") and prev.value in ("{", "}", ";"):
        return True
    if prev.kind == "IDENT" and prev.value in _DECL_MODIFIERS:
        return True
    if prev.line < tokens[idx].line and not (prev.kind == "OP" and prev.value in (":", ",", "=")):
        return True
    if prev.kind == "DELIM" and prev.value == ")":
        # e.g. @available(macOS 14.0, *) final class ... or @objc(...) func ...
        return True
    return False


def analyze_declarations(tokens: list[Token], match_map: dict[int, int]) -> dict:
    """Parse type and function declarations, checking valid headers, balanced bodies, and top-level uniqueness."""
    errors: list[str] = []
    all_types: dict[str, set[str]] = {k: set() for k in _TYPE_DECL_KEYWORDS}
    all_funcs: set[str] = set()
    func_ranges: dict[str, list[tuple[int, int]]] = {}
    top_types: list[tuple[str, str, int]] = []
    top_funcs: list[tuple[str, str, int]] = []
    protocol_closes: list[int] = []
    brace_depth = 0
    n = len(tokens)

    for idx, tok in enumerate(tokens):
        while protocol_closes and idx > protocol_closes[-1]:
            protocol_closes.pop()
        if tok.kind == "DELIM":
            if tok.value == "{":
                brace_depth += 1
            elif tok.value == "}":
                brace_depth = max(0, brace_depth - 1)
            continue

        if tok.kind == "IDENT" and tok.value in _TYPE_DECL_KEYWORDS and _is_decl_position(tokens, idx):
            # Ignore `class func` / `class var` / `class let` member modifiers
            if tok.value == "class" and idx + 1 < n and tokens[idx + 1].kind == "IDENT" and tokens[idx + 1].value in ("func", "var", "let"):
                continue
            if idx + 1 >= n or tokens[idx + 1].kind != "IDENT":
                errors.append(f"Invalid {tok.value} declaration header at {tok.line}:{tok.col}")
                continue
            name = tokens[idx + 1].value
            all_types[tok.value].add(name)
            if brace_depth == 0 and tok.value != "extension":
                top_types.append((tok.value, name, tok.line))
            # Find opening '{' at same paren/bracket depth before unrelated ';'
            j = idx + 2
            pd = 0
            found_open = None
            while j < n:
                t = tokens[j]
                if t.kind == "DELIM" and t.value in ("(", "["):
                    pd += 1
                elif t.kind == "DELIM" and t.value in (")", "]"):
                    pd -= 1
                elif pd == 0 and t.kind == "DELIM" and t.value == "{":
                    found_open = j
                    break
                elif pd == 0 and t.kind == "SEMI":
                    break
                j += 1
            if found_open is None or found_open not in match_map:
                errors.append(f"{tok.value} {name} at {tok.line}:{tok.col} missing balanced body")
            elif tok.value == "protocol":
                protocol_closes.append(match_map[found_open])

        elif tok.kind == "IDENT" and tok.value == "func" and _is_decl_position(tokens, idx):
            if idx + 1 >= n or tokens[idx + 1].kind not in ("IDENT", "OP"):
                errors.append(f"Invalid func header at {tok.line}:{tok.col}")
                continue
            name = tokens[idx + 1].value
            all_funcs.add(name)
            j = idx + 2
            # Skip optional generic parameter list <...>
            if j < n and tokens[j].kind == "OP" and tokens[j].value == "<":
                ad = 1
                j += 1
                while j < n and ad > 0:
                    if tokens[j].kind == "OP" and tokens[j].value == "<":
                        ad += 1
                    elif tokens[j].kind == "OP" and tokens[j].value == ">":
                        ad -= 1
                    j += 1
            if j >= n or tokens[j].kind != "DELIM" or tokens[j].value != "(" or j not in match_map:
                errors.append(f"func {name} at {tok.line}:{tok.col} missing parameter list")
                continue
            p_close = match_map[j]
            # Build normalized param signature for top-level duplicate detection
            param_toks = [t.value for t in tokens[j + 1:p_close]]
            if brace_depth == 0:
                top_funcs.append((name, "".join(param_toks), tok.line))
            if not protocol_closes:
                k = p_close + 1
                pd = 0
                found_open = None
                while k < n:
                    t = tokens[k]
                    if t.kind == "DELIM" and t.value in ("(", "["):
                        pd += 1
                    elif t.kind == "DELIM" and t.value in (")", "]"):
                        pd -= 1
                    elif pd == 0 and t.kind == "DELIM" and t.value == "{":
                        found_open = k
                        break
                    elif pd == 0 and t.kind == "SEMI":
                        break
                    k += 1
                if found_open is None or found_open not in match_map:
                    errors.append(f"func {name} at {tok.line}:{tok.col} missing balanced body")
                else:
                    func_ranges.setdefault(name, []).append((found_open, match_map[found_open]))

    # Check duplicate top-level type names
    seen_types: dict[str, int] = {}
    for kind, name, ln in top_types:
        if name in seen_types:
            errors.append(f"Duplicate top-level type '{name}' at line {ln} (first at line {seen_types[name]})")
        else:
            seen_types[name] = ln

    # Check duplicate top-level functions with identical (name, param_sig)
    seen_funcs: dict[tuple[str, str], int] = {}
    for name, sig, ln in top_funcs:
        key = (name, sig)
        if key in seen_funcs:
            errors.append(f"Duplicate top-level func '{name}' at line {ln} (first at line {seen_funcs[key]})")
        else:
            seen_funcs[key] = ln

    return {
        "errors": errors,
        "all_types": set().union(*all_types.values()),
        "all_funcs": all_funcs,
        "func_ranges": func_ranges,
    }


def extract_imports(tokens: list[Token]) -> set[str]:
    out: set[str] = set()
    for i in range(len(tokens) - 1):
        if tokens[i].kind == "IDENT" and tokens[i].value == "import" and tokens[i + 1].kind == "IDENT":
            out.add(tokens[i + 1].value)
    return out


class TestSwiftLexerUnit(unittest.TestCase):
    def test_nested_block_comments(self):
        toks, errs = tokenize_swift("/* outer /* inner */ still outer */ let x = 1")
        self.assertEqual(errs, [])
        self.assertEqual([t.value for t in toks], ["let", "x", "=", "1"])
        _, errs2 = tokenize_swift("/* outer /* inner */ unclosed")
        self.assertTrue(errs2)

    def test_raw_and_multiline_strings_with_interpolation(self):
        src = '#"say "hi" \\n \\#(1 + 2)"#\n##"a "# b \\##(x)"##\n"""\nhello \\(a + "inner \\(b)")\n"""'
        toks, errs = tokenize_swift(src)
        self.assertEqual(errs, [])
        d_errs, _ = check_delimiters(toks)
        self.assertEqual(d_errs, [])

    def test_unclosed_string_before_newline(self):
        _, errs = tokenize_swift('let s = "abc\ndef"')
        self.assertTrue(errs)

    def test_unbalanced_brace_inside_interpolation(self):
        toks, errs = tokenize_swift('let s = "val = \\(foo({ bar()))"')
        self.assertEqual(errs, [])
        d_errs, _ = check_delimiters(toks)
        self.assertTrue(d_errs)

    def test_stray_single_quote_and_pythonisms(self):
        _, errs = tokenize_swift("let x = 'a'")
        self.assertTrue(errs)
        for bad in ("def foo():", "let x = None", "let y = True", "let z = False", "elif x {}", 'let s = f"hello {x}"'):
            toks, _ = tokenize_swift(bad)
            self.assertTrue(check_pythonisms(toks), f"Expected pythonism error for: {bad}")


class TestSwiftSyntaxInvariants(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files = {
            "engine": (ENGINE_PATH, read(ENGINE_PATH)),
            "hud": (HUD_PATH, read(HUD_PATH)),
        }
        cls.parsed = {}
        for key, (_, src) in cls.files.items():
            toks, lex_errs = tokenize_swift(src)
            delim_errs, match_map = check_delimiters(toks)
            decl = analyze_declarations(toks, match_map)
            py_errs = check_pythonisms(toks)
            cls.parsed[key] = (toks, lex_errs, delim_errs, decl, py_errs)

    def test_zero_lex_errors(self):
        for key, (_, lex_errs, _, _, _) in self.parsed.items():
            self.assertEqual(lex_errs, [], f"{key}: {lex_errs[:5]}")

    def test_exact_delimiter_balance(self):
        for key, (_, _, delim_errs, _, _) in self.parsed.items():
            self.assertEqual(delim_errs, [], f"{key}: {delim_errs[:5]}")

    def test_valid_declarations_and_no_duplicates(self):
        for key, (_, _, _, decl, _) in self.parsed.items():
            self.assertEqual(decl["errors"], [], f"{key}: {decl['errors'][:5]}")

    def test_zero_pythonisms(self):
        for key, (_, _, _, _, py_errs) in self.parsed.items():
            self.assertEqual(py_errs, [], f"{key}: {py_errs[:5]}")

    def test_core_imports_present(self):
        eng_imp = extract_imports(self.parsed["engine"][0])
        for mod in ("Foundation", "AppKit", "CoreGraphics", "ApplicationServices", "ScreenCaptureKit", "Vision", "ImageIO", "Darwin"):
            self.assertIn(mod, eng_imp)
        hud_imp = extract_imports(self.parsed["hud"][0])
        for mod in ("AppKit", "QuartzCore", "Foundation", "Darwin"):
            self.assertIn(mod, hud_imp)


class TestEngineStaticContracts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.src = read(ENGINE_PATH)
        cls.toks, _ = tokenize_swift(cls.src)
        _, cls.match_map = check_delimiters(cls.toks)
        cls.decl = analyze_declarations(cls.toks, cls.match_map)
        cls.strings = {t.value for t in cls.toks if t.kind == "STRING"}

    def test_mcp_tools_schemas_and_dispatch(self):
        public_tools = ("windows", "capture", "ax_tree", "ax_action", "bg_input", "batch", "annotate", "lease", "status")
        for tool in public_tools:
            self.assertIn(f'"{tool}"', self.src)
            self.assertIn(tool, self.strings)
            self.assertRegex(self.src, rf'case\s+"{re.escape(tool)}"')
        self.assertRegex(self.src, r'case\s+"observe_front"')

    def test_broker_rpcs_batch_steps_eval_and_cli_flags(self):
        for rpc in ("broker/hello", "broker/status", "broker/record_input", "broker/fg_acquire", "broker/fg_release", "broker/shutdown"):
            self.assertIn(rpc, self.strings)
        for step in (
            "open_app", "wait_for_element", "wait_for_text", "wait_for_change", "click_text",
            "smart_click", "scroll_until", "if_element", "if_text", "click_template",
            "ax_action", "bg_input", "annotate", "sleep",
        ):
            self.assertIn(step, self.strings)
        for ev in (
            "chunks", "crop", "frame", "destructive", "match", "compact", "ax_lines",
            "obs_diff", "interpolate", "template_match", "scancode", "is_remote_desktop", "lease_conflict",
        ):
            self.assertIn(ev, self.strings)
        for flag in ("--self-test", "--warm-ocr", "--eval", "--broker", "--standalone"):
            self.assertIn(flag, self.strings)

    def test_required_declared_symbols(self):
        req_funcs = (
            "fastExtractReplyIdKey", "matchTemplateGray", "seedObservation", "computeCropRect",
            "interpolateParams", "leasesConflict", "waitForNoConflictingLease", "acquireForeground",
            "runOpenAppStep", "runScrollUntilStep", "loadTemplateImage", "encodeAsciiScancodes",
            "computeCompactLineDiff", "isDestructiveText", "isValidSafeAssetName", "isRemoteDesktopApp",
            "checkDestructiveKey", "captureWaitBaseline", "resetLocked",
        )
        for fn in req_funcs:
            self.assertIn(fn, self.decl["all_funcs"], f"Missing declared func: {fn}")
        req_types = (
            "StdioFramer", "MultiAgentCoordinator", "AxStore", "FrameHashCache",
            "OcrCache", "WarmStreamManager", "ClientContext",
        )
        for tp in req_types:
            self.assertIn(tp, self.decl["all_types"], f"Missing declared type: {tp}")

    def test_verbatim_needles_and_manifest_version(self):
        version = json.loads(read(PLUGIN_JSON_PATH))["version"]
        self.assertIn(f'"version": "{version}"', self.src)
        for needle in (
            "kAXHelpAttribute",
            "AXUIElementCopyElementAtPosition",
            'at.subrole == "AXSecureTextField"',
            'n.subrole == "AXSecureTextField"',
            "resetLocked(bumpGen: true)",
            "checkDestructiveKey(pid: tPid",
            "fastExtractReplyIdKey",
            "precomputeNeedle",
            "withUnsafeBufferPointer",
            'exact: args.bool("exact") || !preferWarm',
        ):
            self.assertIn(needle, self.src)
        self.assertLess(
            self.src.index("baseline = captureWaitBaseline("),
            self.src.index('case "ax_action": r = performAxAction'),
        )


class TestHudStaticContracts(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.src = read(HUD_PATH)
        cls.toks, _ = tokenize_swift(cls.src)
        _, cls.match_map = check_delimiters(cls.toks)
        cls.decl = analyze_declarations(cls.toks, cls.match_map)
        cls.strings = {t.value for t in cls.toks if t.kind == "STRING"}
        cls.idents = {t.value for t in cls.toks if t.kind == "IDENT"}

    def test_required_types_and_functions(self):
        for tp in (
            "HudEvent", "VisualCache", "GlassOverlayPanel", "StatusPillPanel",
            "BottomToastPanel", "FxOverlayView", "ConfirmGatePanel", "HudController",
        ):
            self.assertIn(tp, self.decl["all_types"], f"Missing HUD type: {tp}")
        for fn in ("stripLeadingEmoji", "releaseAllModifierKeys", "writeConfirmDecision", "runSnapshots"):
            self.assertIn(fn, self.decl["all_funcs"], f"Missing HUD func: {fn}")

    def test_hudevent_before_first_private_func(self):
        prefix = self.src.split("private func", 1)[0]
        self.assertIn("struct HudEvent", prefix)
        for field in (
            "event", "action", "title", "detail", "toast", "status", "style", "confirmId",
            "keycaps", "x", "y", "x2", "y2", "w", "h", "duration", "clear", "quiet",
        ):
            self.assertRegex(prefix, rf"\b{field}\b")

    def test_protocol_ipc_kill_switch_and_snapshots(self):
        for s in ("--socket", "--pid", "--snapshot", "abort.flag"):
            self.assertIn(s, self.strings)
        for s in ("hud.sock", "hud.pid"):
            self.assertTrue(any(s in lit for lit in self.strings), f"Missing {s} in HUD string literals")
        for ident in ("AF_UNIX", "SOCK_DGRAM"):
            self.assertIn(ident, self.idents)
        for ev in ("shutdown", "capture_prepare", "capture_flash", "session_end", "confirm_gate", "annotate"):
            self.assertIn(ev, self.strings)
        self.assertIn("keyCode == 53", self.src)
        self.assertIn("0x4D434147", self.src)
        ranges = self.decl["func_ranges"].get("releaseAllModifierKeys", [])
        self.assertTrue(ranges, "Missing releaseAllModifierKeys body")
        lo, hi = ranges[0]
        body_nums = {t.value for t in self.toks[lo:hi + 1] if t.kind == "NUMBER"}
        for kc in ("55", "54", "56", "60", "58", "61", "59", "62"):
            self.assertIn(kc, body_nums, f"Missing modifier keycode {kc}")
        for png in (
            "pill-click.png", "pill-hotkey.png", "pill-paste.png", "pill-done.png",
            "toast-keycaps.png", "toast-paste.png", "fx-scene.png",
        ):
            self.assertTrue(any(png in lit for lit in self.strings), f"Missing snapshot PNG {png}")

    def test_verbatim_needles(self):
        for needle in (
            "flashWork?.cancel()",
            "maxActiveFx = 12",
            'source: "interrupted"',
            "rename(tmp, dest)",
            "ev.quiet != true && isFxVisible",
            "dotPath8",
            "ringPath16",
            "smoothTiming",
            "scalars.startIndex",
        ):
            self.assertIn(needle, self.src)


class TestSwiftHygiene(unittest.TestCase):
    def _metrics(self, path: str) -> dict:
        with open(path, "rb") as f:
            raw = f.read()
        src = raw.decode("utf-8")
        lines = src.splitlines()
        toks, _ = tokenize_swift(src)
        code_semis = sum(1 for t in toks if t.kind == "SEMI")
        lengths = sorted(len(l) for l in lines)
        p95 = lengths[int(0.95 * (len(lengths) - 1))] if lengths else 0
        avg = (sum(lengths) / len(lengths)) if lengths else 0.0
        return {
            "lines": len(lines),
            "bytes": len(raw),
            "code_semis": code_semis,
            "semi_density": code_semis / max(1, len(lines)),
            "avg_len": avg,
            "p95_len": p95,
        }

    def test_engine_hygiene(self):
        m = self._metrics(ENGINE_PATH)
        self.assertLessEqual(m["semi_density"], 0.30, f"Engine semicolon density too high: {m}")
        self.assertLessEqual(m["code_semis"], 746, f"Engine code semicolons exceeded baseline: {m}")
        self.assertLessEqual(m["bytes"], 245409, f"Engine bytes exceeded baseline: {m}")
        self.assertLessEqual(m["avg_len"], 105.0, f"Engine avg line length too high: {m}")
        self.assertLessEqual(m["p95_len"], 230, f"Engine p95 line length too high: {m}")

    def test_hud_hygiene(self):
        m = self._metrics(HUD_PATH)
        self.assertLessEqual(m["semi_density"], 0.55, f"HUD semicolon density too high: {m}")
        self.assertLessEqual(m["code_semis"], 220, f"HUD code semicolons too high: {m}")
        self.assertLessEqual(m["bytes"], 45000, f"HUD bytes too high: {m}")
        self.assertLessEqual(m["avg_len"], 105.0, f"HUD avg line length too high: {m}")
        self.assertLessEqual(m["p95_len"], 220, f"HUD p95 line length too high: {m}")


if __name__ == "__main__":
    unittest.main()
