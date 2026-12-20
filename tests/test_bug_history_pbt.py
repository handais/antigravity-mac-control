"""Bug-history property-based regression tests (B01-B18) for mac-control."""

import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zipfile
import zlib

from tests.pbt_utils import ROOT, SCRIPTS_DIR, forall, load_script_module, rand_ascii, rand_unicode


def make_test_png(path, width, height):
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    raw = (b"\x00" + b"\x00\x00\x00" * width) * height
    blob = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(blob)


class TestBugHistoryPBT(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.hud = load_script_module("pbt_hud", "hud.py")
        cls.proxy = load_script_module("pbt_proxy", "peekaboo-mcp-proxy.py")
        cls.hook = load_script_module("pbt_hook", "hud-command-hook.py")
        cls.reset = load_script_module("pbt_reset", "reset-modifiers.py")
        cls.capture_sh = os.path.join(SCRIPTS_DIR, "capture.sh")

    def _sh_func(self, body, env=None):
        script = f'awk_test=1\nsed -n "1,/^WINDOW_APP=/p" "{self.capture_sh}" | sed "$d" > "$TMP_LIB"\n. "$TMP_LIB"\n{body}'
        with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as tf:
            lib_path = tf.name
        try:
            merged_env = os.environ.copy()
            if env:
                merged_env.update(env)
            merged_env["TMP_LIB"] = lib_path
            return subprocess.run(["/bin/sh", "-c", script], capture_output=True, text=True, env=merged_env)
        finally:
            if os.path.exists(lib_path):
                os.unlink(lib_path)

    def test_b01_to_b06_capture_fixes(self):
        # B01: format_scale precision & trimming
        def gen_scale(rng):
            lw = rng.randint(800, 3840)
            factor = rng.choice([1, 2, 1.5, 1.25])
            return int(round(lw * factor)), lw

        def prop_scale(pair):
            pw, lw = pair
            res = self._sh_func(f'format_scale {pw} {lw}')
            self.assertEqual(res.returncode, 0)
            val = res.stdout.strip()
            self.assertAlmostEqual(float(val), pw / lw, places=3)
            self.assertRegex(val, r"^\d+\.\d+$")

        forall("B01 format_scale", gen_scale, prop_scale, runs=12)

        # B02: find_app_window_id selects FIRST window ID, never last
        with tempfile.TemporaryDirectory() as td:
            fake_pboo = os.path.join(td, "peekaboo")
            with open(fake_pboo, "w") as f:
                f.write('#!/bin/sh\necho \'[{"window_id":101,"title":"First"},{"window_id":999,"title":"Last"}]\'\n')
            os.chmod(fake_pboo, 0o755)
            res = self._sh_func('find_app_window_id "Obsidian"', env={"PATH": f"{td}:{os.environ.get('PATH', '')}"})
            self.assertEqual(res.returncode, 0)
            self.assertEqual(res.stdout.strip(), "101")

        # B03: json_escape produces valid JSON on control chars, quotes, and backslashes
        def prop_json_escape(s):
            res = self._sh_func('json_escape "$TEST_STR"', env={"TEST_STR": s})
            self.assertEqual(res.returncode, 0)
            parsed = json.loads(f'{{"s": "{res.stdout}"}}')
            self.assertEqual(parsed["s"], s)

        forall("B03 json_escape", lambda r: rand_unicode(r, 0, 30), prop_json_escape, runs=15)

        # B04: CLI validation errors exit 2
        for bad_args in (["--window-app", "Foo", "--display", "1", "/tmp/x.png"], ["--display", "0", "/tmp/x.png"], ["--display", "abc", "/tmp/x.png"]):
            p = subprocess.run([self.capture_sh, *bad_args], capture_output=True, text=True)
            self.assertEqual(p.returncode, 2)
            self.assertFalse(json.loads(p.stdout)["ok"])

        # B05: cache clock-skew rejection & fast PNG IHDR dims
        with tempfile.TemporaryDirectory() as td:
            cdir = os.path.join(td, "antigravity-mac-control")
            os.makedirs(cdir)
            future_ts = int(time.time()) + 3600
            with open(os.path.join(cdir, "display-size.cache"), "w") as f:
                f.write(f"{future_ts} 9999 8888\n")
            res = self._sh_func("get_cached_logical_display_size 2560", env={"XDG_CACHE_HOME": td})
            self.assertEqual(res.returncode, 0)
            self.assertNotEqual(res.stdout.strip(), "9999 8888")

            png_path = os.path.join(td, "test.png")
            def prop_png(dims):
                w, h = dims
                make_test_png(png_path, w, h)
                r = self._sh_func(f'read_png_dims "{png_path}"')
                self.assertEqual(r.returncode, 0)
                self.assertEqual(r.stdout.strip(), f"{w} {h}")

            forall("B05 read_png_dims", lambda r: (r.randint(10, 4096), r.randint(10, 4096)), prop_png, runs=6)

        # B06: SPDisplaysDataType awk fallback prioritizes Main Display + UI Looks like
        sample_sp = "\n".join([
            "Graphics/Displays:",
            "    Apple M4:",
            "      Displays:",
            "        Secondary:",
            "          Resolution: 3840 x 2160",
            "        Built-in Liquid Retina:",
            "          Resolution: 3024 x 1964",
            "          UI Looks like: 1512 x 982 @ 120.00Hz",
            "          Main Display: Yes",
        ])
        awk_prog = """
        function flush(){w=(uiw!=""?uiw:rw); h=(uih!=""?uih:rh); if(w&&h){if(!fw){fw=w;fh=h} if(cm&&!mw){mw=w;mh=h}} uiw=uih=rw=rh=""; cm=0}
        /^[[:space:]]*Displays:[[:space:]]*$/ {ind=1; di=-1; next}
        ind {
          match($0,/^[[:space:]]*/); n=RLENGTH
          if ($0~/^[[:space:]]*[^[:space:]].*:[[:space:]]*$/){ if(di==-1)di=n; else if(n<di){flush();ind=0;next} else if(n==di){flush();next} }
          if ($0~/UI Looks like:[[:space:]]*[0-9]+[[:space:]]*x[[:space:]]*[0-9]+/){ s=$0; sub(/^.*UI Looks like:[[:space:]]*/,"",s); split(s,p,/[^0-9]+/); if(p[1]&&p[2]){uiw=p[1];uih=p[2]} }
          else if ($0~/Resolution:[[:space:]]*[0-9]+[[:space:]]*x[[:space:]]*[0-9]+/){ s=$0; sub(/^.*Resolution:[[:space:]]*/,"",s); split(s,p,/[^0-9]+/); if(p[1]&&p[2]){rw=p[1];rh=p[2]} }
          else if ($0~/Main Display:[[:space:]]*Yes/) cm=1
        }
        END { if(ind)flush(); if(mw)print mw,mh; else if(fw)print fw,fh }
        """
        r_awk = subprocess.run(["awk", awk_prog], input=sample_sp, capture_output=True, text=True)
        self.assertEqual(r_awk.stdout.strip(), "1512 982")

    def test_b07_to_b09_mcp_proxy_fixes(self):
        # B07: Mixed Content-Length (any header order) + NDJSON under random chunk splits
        class ChunkStream:
            def __init__(self, chunks):
                self.r_fd, self.w_fd = os.pipe()
                for ch in chunks:
                    os.write(self.w_fd, ch)
                os.close(self.w_fd)
                self.f = os.fdopen(self.r_fd, "rb", buffering=0)
            def fileno(self):
                return self.f.fileno()
            def close(self):
                self.f.close()

        def prop_framing(rng):
            msgs, wire = [], bytearray()
            for i in range(rng.randint(3, 12)):
                obj = {"jsonrpc": "2.0", "id": i, "text": rand_unicode(rng, 2, 24)}
                body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
                msgs.append(obj)
                if rng.random() < 0.5:
                    wire.extend(b"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n" if rng.random() < 0.5 else b"")
                    wire.extend(f"content-length: {len(body)}\r\n\r\n".encode("ascii") + body)
                else:
                    wire.extend(body + b"\n")
            chunks, pos = [], 0
            while pos < len(wire):
                step = rng.randint(1, 29)
                chunks.append(bytes(wire[pos : pos + step]))
                pos += step
            st = ChunkStream(chunks)
            try:
                rdr = self.proxy.FrameReader(st)
                got = []
                while True:
                    raw, body = rdr.next_frame()
                    if raw is None:
                        break
                    if parsed := self.proxy.safe_json(body):
                        got.append(parsed)
                self.assertEqual(got, msgs)
            finally:
                st.close()

        forall("B07 FrameReader multi-header & splits", lambda r: r, prop_framing, runs=25)

        # B08: Malformed / negative Content-Length recovers cleanly to next NDJSON frame
        bad_stream = b"Content-Length: -5\r\n\r\n" + b'{"jsonrpc":"2.0","id":77}\n'
        st = ChunkStream([bad_stream])
        try:
            rdr = self.proxy.FrameReader(st)
            _, body = rdr.next_frame()
            self.assertEqual(self.proxy.safe_json(body)["id"], 77)
        finally:
            st.close()

        # B09: Non-dict safe_json rejection
        self.assertIsNone(self.proxy.safe_json(b"[1, 2, 3]"))
        self.assertIsNone(self.proxy.safe_json(b"   "))
        self.assertIsNone(self.proxy.safe_json(b"{bad json"))

    def test_b10_to_b13_hud_fixes(self):
        # B10: Strict privacy redaction + boolean tab safety
        def prop_redact(secret):
            for tool, args in (("paste", {"text": secret, "app": "App"}), ("type", {"text": secret}), ("set_value", {"value": secret})):
                ser = json.dumps(self.hud.format_peekaboo_event(tool, args), ensure_ascii=False)
                if len(secret) >= 4:
                    self.assertNotIn(secret, ser)
                self.assertIn(str(len(secret)), ser)
            ev_tab = self.hud.format_peekaboo_event("type", {"tab": True})
            self.assertNotIn("True", ev_tab["toast"])

        forall("B10 privacy redaction", lambda r: rand_ascii(r, 8, 24), prop_redact, runs=30)

        # B11: _encode_payload always produces valid UTF-8 & JSON <= 1400 bytes
        def prop_encode(rng):
            payload = {
                "event": "action",
                "title": "标题" * rng.randint(50, 260),
                "detail": rand_unicode(rng, 100, 300),
                "toast": rand_unicode(rng, 100, 300),
                "keycaps": [rand_unicode(rng, 10, 40) for _ in range(12)],
            }
            raw = self.hud._encode_payload(payload)
            self.assertLessEqual(len(raw), 1400)
            decoded = json.loads(raw.decode("utf-8"))
            self.assertIsInstance(decoded, dict)

        forall("B11 _encode_payload bounds", lambda r: r, prop_encode, runs=30)

        # B12: parse_coords, keycaps, extract_coords_from_text
        def prop_coords(pair):
            x, y = pair
            self.assertEqual(self.hud.parse_coords(f" {x} , {y} "), (x, y))
            self.assertEqual(self.hud.extract_coords_from_text(f'{{"x": {x}, "y": {y}}}'), (x, y))

        forall("B12 coords parse & extract", lambda r: (round(r.uniform(-500, 3000), 2), round(r.uniform(-500, 2000), 2)), prop_coords, runs=25)
        self.assertEqual(self.hud.format_hotkey_keycaps("cmd+shift+return"), ["⌘", "⇧", "⏎"])

        # B13: _HUD_BIN_RE matches only hashed binary names, never .tmp.<pid>
        self.assertIsNotNone(self.hud._HUD_BIN_RE.match("mac-control-hud-0123456789ab"))
        self.assertIsNone(self.hud._HUD_BIN_RE.match("mac-control-hud-0123456789ab.tmp.12345"))

    def test_b14_to_b18_hooks_modifiers_package_and_swift(self):
        # B14: hook detection + multi-schema payload extraction + zero stdout
        for cmd, expected in (
            ('open -a "Obsidian"', True),
            ('/Applications/Obsidian.app/Contents/MacOS/obsidian-cli version', True),
            ('peekaboo click --coords 10,20', True),
            ('peekaboo see --app Finder', False),
            ('python3 ./scripts/reset-modifiers.py --check', False),
            ('git status', False),
        ):
            self.assertEqual(self.hook._detect_desktop_command(cmd) is not None, expected)

        env = os.environ.copy()
        env["MAC_CONTROL_HUD"] = "0"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        for payload in (
            {"toolCall": {"args": {"CommandLine": "open -a Safari"}}},
            {"tool_input": {"command": "peekaboo move --to 10,10"}},
            {"toolInput": {"CommandLine": "obsidian-cli list"}},
            {},
        ):
            p = subprocess.run([sys.executable, os.path.join(SCRIPTS_DIR, "hud-command-hook.py")], input=json.dumps(payload), text=True, capture_output=True, env=env)
            self.assertEqual(p.returncode, 0)
            self.assertEqual(p.stdout, "")

        # B15: stuck_keycodes total on partial dicts
        self.assertEqual(self.reset.stuck_keycodes({"cmd": True}), [55, 54])
        self.assertEqual(self.reset.stuck_keycodes(None), [])

        # B16: stop-modifier-guard emits exact {}\n on any stdin
        for raw_in in ("", "{bad", json.dumps({"a": 1})):
            p = subprocess.run([sys.executable, os.path.join(SCRIPTS_DIR, "stop-modifier-guard.py")], input=raw_in, text=True, capture_output=True, env=env)
            self.assertEqual(p.returncode, 0)
            self.assertEqual(p.stdout, "{}\n")

        # B17 & B18: Swift snapshot render produces 7 valid PNGs
        if sys.platform == "darwin" and shutil.which("swiftc"):
            with tempfile.TemporaryDirectory() as td:
                bin_path = os.path.join(td, "hud-bin")
                snap_dir = os.path.join(td, "snaps")
                comp = subprocess.run(["swiftc", "-O", "-swift-version", "5", "-framework", "AppKit", "-framework", "QuartzCore", os.path.join(SCRIPTS_DIR, "hud", "MacControlHUD.swift"), "-o", bin_path], capture_output=True, text=True)
                self.assertEqual(comp.returncode, 0, comp.stderr)
                snap = subprocess.run([bin_path, "--snapshot", snap_dir], capture_output=True, text=True)
                self.assertEqual(snap.returncode, 0)
                for fn in ("pill-click.png", "pill-hotkey.png", "pill-paste.png", "pill-done.png", "toast-keycaps.png", "toast-paste.png", "fx-scene.png"):
                    fp = os.path.join(snap_dir, fn)
                    self.assertTrue(os.path.isfile(fp) and os.path.getsize(fp) > 1000, f"Bad snapshot: {fn}")

    def test_b19_to_b22_capture_regressions(self):
        # B19: json_escape handles ASCII control chars (0x01-0x1f, 0x7f), quotes, backslashes, newlines
        def prop_ctrl(rng):
            s = "".join(rng.choice(["a", '"', "\\", "\n", "\r", "\t", "\x01", "\x07", "\x1f", "\x7f", "中"]) for _ in range(rng.randint(1, 24)))
            r = self._sh_func('json_escape "$TEST_STR"', env={"TEST_STR": s})
            self.assertEqual(r.returncode, 0)
            parsed = json.loads(f'{{"s": "{r.stdout}"}}')
            self.assertIsInstance(parsed["s"], str)
        forall("B19 json_escape control chars", lambda r: r, prop_ctrl, runs=15)

        # B20: find_app_window_id skips <=0, minimized, offscreen, tiny (<20px), prefers main+largest
        with tempfile.TemporaryDirectory() as td:
            fake_pboo = os.path.join(td, "peekaboo")
            payload = {"windows": [
                {"window_id": -1, "isMainWindow": True, "bounds": {"width": 900, "height": 900}},
                {"window_id": 10, "isMainWindow": True, "isMinimized": True, "bounds": {"width": 900, "height": 900}},
                {"window_id": 11, "isMainWindow": True, "isOnScreen": False, "bounds": {"width": 900, "height": 900}},
                {"window_id": 12, "isMainWindow": True, "bounds": {"width": 10, "height": 10}},
                {"window_id": 13, "isMainWindow": False, "isOnScreen": True, "bounds": {"width": 1200, "height": 800}},
                {"window_id": 14, "isMainWindow": True, "isOnScreen": True, "bounds": {"width": 500, "height": 400}},
            ]}
            with open(fake_pboo, "w", encoding="utf-8") as f:
                f.write(f"#!/bin/sh\ncat <<'JSON'\n{json.dumps(payload)}\nJSON\n")
            os.chmod(fake_pboo, 0o755)
            r = self._sh_func('find_app_window_id "Notes"', env={"PATH": f"{td}:{os.environ.get('PATH', '')}"})
            self.assertEqual(r.returncode, 0)
            self.assertEqual(r.stdout.strip(), "14")

        # B21 (Counterexample #5): read_png_dims preserves img_path ($1) on non-PNG sips fallback
        with tempfile.TemporaryDirectory() as td:
            non_png = os.path.join(td, "fake.jpg")
            with open(non_png, "wb") as f:
                f.write(b"\xff\xd8\xff\xe0" + b"\x00" * 32)
            r = self._sh_func(f'read_png_dims "{non_png}"')
            self.assertEqual(r.returncode, 0)
            self.assertRegex(r.stdout.strip(), r"^\d+ \d+$")

        # B22: --quality rejects out-of-range and non-numeric values with exit 2
        for bad_q in ("0", "-5", "101", "abc", ""):
            p = subprocess.run([self.capture_sh, "--quality", bad_q, "/tmp/x.jpg"], capture_output=True, text=True)
            self.assertEqual(p.returncode, 2)
            self.assertFalse(json.loads(p.stdout)["ok"])

    def test_b23_to_b24_proxy_framing_abort_and_mutating_gate(self):
        # B23 (Counterexample #18): Content-Type before Content-Length, oversized CL rejection, O(N) NDJSON
        def make_pipe(data):
            r_fd, w_fd = os.pipe()
            os.write(w_fd, data)
            os.close(w_fd)
            return os.fdopen(r_fd, "rb", buffering=0)

        body = json.dumps({"jsonrpc": "2.0", "id": 9, "method": "ping"}).encode("utf-8")
        wire = (
            b"Content-Length: 99999999999\r\n\r\n"
            + b"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n"
            + f"Content-Length: {len(body)}\r\n\r\n".encode("ascii")
            + body
            + b'{"jsonrpc":"2.0","id":10,"method":"ping"}\n'
        )
        with make_pipe(wire) as f:
            rdr = self.proxy.FrameReader(f)
            raw1, b1 = rdr.next_frame()
            raw2, b2 = rdr.next_frame()
            self.assertEqual(self.proxy.safe_json(b1)["id"], 9)
            self.assertGreater(len(raw1), len(b1))  # detects Content-Length even with Content-Type first
            self.assertEqual(self.proxy.safe_json(b2)["id"], 10)
            self.assertEqual(len(raw2.strip()), len(b2))

        # B24 (Counterexamples #6, #7, #10): future clock-skew abort never locks out; ALL 18 mutating tools gated
        with tempfile.TemporaryDirectory() as td:
            old_cache = self.proxy.hud.CACHE_DIR
            try:
                self.proxy.hud.CACHE_DIR = td
                flag = os.path.join(td, "abort.flag")
                with open(flag, "w") as f:
                    f.write("1\n")
                future_ts = time.time() + 3600.0
                os.utime(flag, (future_ts, future_ts))
                self.assertFalse(self.proxy._is_abort_active(ttl=15.0))
                self.assertTrue(os.path.exists(flag))  # never unlinked on negative age
            finally:
                self.proxy.hud.CACHE_DIR = old_cache

        mutating_tools = (
            "click", "move", "drag", "swipe", "scroll", "type", "paste", "hotkey",
            "set_value", "perform_action", "app", "window", "menu", "dock", "dialog", "space", "clipboard", "agent",
        )
        for t in mutating_tools:
            self.assertNotIn(t, self.proxy._READ_ONLY_TOOLS, f"Mutating tool {t} must not bypass gate")

        # Live proxy test: previously unguarded tools (set_value, app, clipboard) blocked in background/abort mode
        with tempfile.TemporaryDirectory() as td:
            fake_bin = os.path.join(td, "fake-pboo")
            with open(fake_bin, "w", encoding="utf-8") as f:
                f.write("#!/usr/bin/env python3\nimport sys\nfor line in sys.stdin:\n  pass\n")
            os.chmod(fake_bin, 0o755)
            env = os.environ.copy()
            env.update({"MAC_CONTROL_HUD": "0", "MAC_CONTROL_MODE": "background", "PYTHONDONTWRITEBYTECODE": "1"})
            reqs = [
                {"jsonrpc": "2.0", "id": i + 1, "method": "tools/call", "params": {"name": t, "arguments": {}}}
                for i, t in enumerate(("set_value", "app", "clipboard", "dialog"))
            ]
            # Send with Content-Type before Content-Length to prove #18 end-to-end!
            blob = b""
            for r in reqs:
                b = json.dumps(r).encode("utf-8")
                blob += b"Content-Type: application/json\r\n" + f"Content-Length: {len(b)}\r\n\r\n".encode("ascii") + b
            res = subprocess.run([sys.executable, os.path.join(SCRIPTS_DIR, "peekaboo-mcp-proxy.py"), fake_bin], input=blob, capture_output=True, env=env, timeout=10)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn(b"Content-Length:", res.stdout)
            for t in ("set_value", "app", "clipboard", "dialog"):
                self.assertIn(f"'{t}' blocked in background mode".encode("utf-8"), res.stdout)

    def test_b25_to_b28_hud_hooks_lock_and_doctor(self):
        # B25 (Counterexamples #12, #25): _update_cfg never leaks env vars; bool scroll; dangling symlink rejection
        old_cfg = self.hud.CONFIG_FILE
        old_env = {k: os.environ.get(k) for k in ("MAC_CONTROL_HUD", "MAC_CONTROL_HUD_MODE", "MAC_CONTROL_MODE")}
        try:
            with tempfile.TemporaryDirectory() as td:
                self.hud.CONFIG_FILE = os.path.join(td, "hud.json")
                os.environ["MAC_CONTROL_HUD"] = "0"
                os.environ["MAC_CONTROL_MODE"] = "dry_run"
                self.hud.set_mode("quiet")
                with open(self.hud.CONFIG_FILE, encoding="utf-8") as f:
                    saved = json.load(f)
                self.assertEqual(saved["mode"], "quiet")
                self.assertTrue(saved["enabled"])
                self.assertEqual(saved["execMode"], "drive")
        finally:
            self.hud.CONFIG_FILE = old_cfg
            self.hud._ENABLE_CACHE = self.hud._MODE_CACHE = self.hud._EXEC_MODE_CACHE = None
            for k, v in old_env.items():
                if v is None: os.environ.pop(k, None)
                else: os.environ[k] = v

        ev_sc = self.hud.format_peekaboo_event("scroll", {"direction": "down", "amount": True})
        self.assertNotIn("True", ev_sc["detail"])

        # B26 (Counterexample #30 + P0-5): quoted separators never false-trigger; shell prefilter skips open without -a
        for false_cmd in (
            'git commit -m "docs; open -a Notes"',
            "echo 'foo | peekaboo click --coords 1,2'",
            "openssl rand -hex 16",
            "open README.md",
        ):
            self.assertIsNone(self.hook._detect_desktop_command(false_cmd), f"False positive: {false_cmd}")
        self.assertIsNotNone(self.hook._detect_desktop_command("env FOO=1 sudo nohup open -a Safari"))
        r_sh = subprocess.run(["/bin/sh", os.path.join(SCRIPTS_DIR, "hud-command-hook.sh")], input=json.dumps({"toolCall": {"args": {"CommandLine": "openssl version"}}}), text=True, capture_output=True)
        self.assertEqual((r_sh.returncode, r_sh.stdout), (0, ""))

        # B27 (Counterexamples #22, #25): stop-modifier-guard respects quiet mode
        guard = load_script_module("pbt_guard", "stop-modifier-guard.py")
        with tempfile.TemporaryDirectory() as td:
            old_m = os.environ.get("MAC_CONTROL_HUD_MODE")
            try:
                os.environ.pop("MAC_CONTROL_HUD_MODE", None)
                with open(os.path.join(td, "hud.json"), "w", encoding="utf-8") as f:
                    json.dump({"mode": "quiet"}, f)
                self.assertTrue(guard._is_quiet_mode(td))
                os.environ["MAC_CONTROL_HUD_MODE"] = "full"
                self.assertFalse(guard._is_quiet_mode(td))
            finally:
                if old_m is None: os.environ.pop("MAC_CONTROL_HUD_MODE", None)
                else: os.environ["MAC_CONTROL_HUD_MODE"] = old_m

        # B28 (Counterexamples #26, #27, #31): dead-PID lock reclaimed fast; doctor checks all 4 wrappers
        doctor = load_script_module("pbt_doctor", "doctor.py")
        wrappers = doctor.check_mcp_wrappers()
        self.assertEqual(set(wrappers.keys()), {"run-native-mcp.sh", "run-peekaboo-mcp.sh", "hud-command-hook.sh", "stop-modifier-guard.sh"})
        self.assertTrue(all(wrappers.values()))
        if sys.platform == "darwin" and shutil.which("swiftc"):
            with tempfile.TemporaryDirectory() as td:
                cdir = os.path.join(td, "antigravity-mac-control")
                lock_d = os.path.join(cdir, "engine-build.lock.d")
                os.makedirs(lock_d)
                with open(os.path.join(lock_d, "pid"), "w", encoding="utf-8") as f:
                    f.write("999999\n")  # guaranteed dead PID
                env = os.environ.copy(); env["XDG_CACHE_HOME"] = td
                t0 = time.monotonic()
                p = subprocess.run(["/bin/sh", os.path.join(SCRIPTS_DIR, "run-native-mcp.sh"), "--build-only"], capture_output=True, text=True, env=env, timeout=90)
                self.assertEqual(p.returncode, 0, p.stderr)
                self.assertFalse(os.path.exists(lock_d))
                self.assertLess(time.monotonic() - t0, 60.0)


if __name__ == "__main__":
    unittest.main()
