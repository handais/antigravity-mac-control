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


if __name__ == "__main__":
    unittest.main()
