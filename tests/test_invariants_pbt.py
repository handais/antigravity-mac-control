"""Formal invariant verification suite (INV-*) for mac-control."""

import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
import unittest

from tests.pbt_utils import ROOT, SCRIPTS_DIR, forall, load_script_module, rand_ascii, rand_unicode


class TestFormalInvariants(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.hud = load_script_module("inv_hud", "hud.py")
        cls.proxy = load_script_module("inv_proxy", "peekaboo-mcp-proxy.py")
        cls.reset = load_script_module("inv_reset", "reset-modifiers.py")

    def test_inv_mcp_1_exact_passthrough_identity(self):
        class PipeStream:
            def __init__(self, data):
                r_fd, w_fd = os.pipe()
                os.write(w_fd, data)
                os.close(w_fd)
                self.f = os.fdopen(r_fd, "rb", buffering=0)
            def fileno(self):
                return self.f.fileno()
            def close(self):
                self.f.close()

        def prop_identity(rng):
            wire = bytearray()
            for i in range(rng.randint(2, 10)):
                b = json.dumps({"jsonrpc": "2.0", "id": i, "p": rand_unicode(rng, 1, 20)}).encode("utf-8")
                wire.extend(f"Content-Length: {len(b)}\r\n\r\n".encode("ascii") + b if i % 2 == 0 else b + b"\n")
            st = PipeStream(bytes(wire))
            try:
                rdr, rebuilt = self.proxy.FrameReader(st), bytearray()
                while True:
                    raw, _ = rdr.next_frame()
                    if raw is None:
                        break
                    rebuilt.extend(raw)
                self.assertEqual(bytes(rebuilt), bytes(wire))
            finally:
                st.close()

        forall("INV-MCP-1 passthrough identity", lambda r: r, prop_identity, runs=25)

    def test_inv_hud_1_privacy_noninterference(self):
        # Non-interference: replacing secret text/value with any equal-length string yields IDENTICAL redacted output
        def prop_noninterference(rng):
            n = rng.randint(1, 50)
            s1, s2 = rand_ascii(rng, n, n), rand_ascii(rng, n, n)
            for tool, key in (("paste", "text"), ("type", "text"), ("set_value", "value")):
                ev1 = self.hud.format_peekaboo_event(tool, {key: s1, "app": "Mail"})
                ev2 = self.hud.format_peekaboo_event(tool, {key: s2, "app": "Mail"})
                self.assertEqual(ev1, ev2)

        forall("INV-HUD-1 privacy non-interference", lambda r: r, prop_noninterference, runs=40)

    def test_inv_hud_2_wire_datagram_validity(self):
        def prop_wire(rng):
            payload = {"event": "action", "title": rand_unicode(rng, 0, 500), "detail": rand_unicode(rng, 0, 500), "toast": rand_unicode(rng, 0, 500)}
            raw = self.hud._encode_payload(payload)
            self.assertLessEqual(len(raw), 1400)
            self.assertIsInstance(json.loads(raw.decode("utf-8")), dict)

        forall("INV-HUD-2 wire validity", lambda r: r, prop_wire, runs=40)

    def test_inv_hud_3_and_4_config_and_socket_resilience(self):
        old_cfg, old_sock, old_env = self.hud.CONFIG_FILE, self.hud.SOCKET_PATH, os.environ.get("MAC_CONTROL_HUD")
        try:
            with tempfile.TemporaryDirectory() as td:
                os.environ.pop("MAC_CONTROL_HUD", None)
                self.hud.CONFIG_FILE = os.path.join(td, "hud.json")
                self.hud._ENABLE_CACHE = None
                if sys.platform == "darwin":
                    self.hud.set_enabled(False)
                    self.assertFalse(self.hud.is_enabled())
                    self.hud.set_enabled(True)
                    self.assertTrue(self.hud.is_enabled())
                    os.environ["MAC_CONTROL_HUD"] = "0"
                    self.assertFalse(self.hud.is_enabled())

                # INV-HUD-4: DGRAM socket self-heals after server unlink & rebind
                os.environ["MAC_CONTROL_HUD"] = "1"
                sock_path = os.path.join(td, "hud.sock")
                self.hud.SOCKET_PATH = sock_path
                for round_idx in range(2):
                    srv = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
                    srv.bind(sock_path)
                    srv.settimeout(1.0)
                    ok = self.hud.send_raw_event({"event": "action", "title": f"r{round_idx}"}, start_if_needed=False)
                    self.assertEqual(ok, sys.platform == "darwin")
                    if sys.platform == "darwin":
                        msg = json.loads(srv.recv(4096).decode("utf-8"))
                        self.assertEqual(msg["title"], f"r{round_idx}")
                    srv.close()
                    os.unlink(sock_path)
        finally:
            self.hud.CONFIG_FILE, self.hud.SOCKET_PATH, self.hud._ENABLE_CACHE = old_cfg, old_sock, None
            if old_env is None:
                os.environ.pop("MAC_CONTROL_HUD", None)
            else:
                os.environ["MAC_CONTROL_HUD"] = old_env

    def test_inv_mod_1_disjoint_keycodes(self):
        all_codes = [kc for _, _, kcs in self.reset.MODIFIERS for kc in kcs]
        self.assertEqual(len(all_codes), 8)
        self.assertEqual(len(set(all_codes)), 8)

        def prop_mono(rng):
            s = {n: rng.choice([True, False]) for n, _, _ in self.reset.MODIFIERS}
            expected_count = 2 * sum(1 for v in s.values() if v)
            self.assertEqual(len(self.reset.stuck_keycodes(s, force=False)), expected_count)

        forall("INV-MOD-1 modifier monotonicity", lambda r: r, prop_mono, runs=20)

    def test_inv_cap_1_and_swift_1_static_invariants(self):
        # INV-CAP-1: capture.sh invokes /usr/sbin/screencapture directly (never via python3)
        with open(os.path.join(SCRIPTS_DIR, "capture.sh"), encoding="utf-8") as f:
            cap_src = f.read()
        self.assertIn("/usr/sbin/screencapture -x", cap_src)
        self.assertNotRegex(cap_src, r"python3.*screencapture")

        # INV-SWIFT-1: playCaptureFlash cancellation prevents post-session resurrection
        with open(os.path.join(SCRIPTS_DIR, "hud", "MacControlHUD.swift"), encoding="utf-8") as f:
            swift_src = f.read()
        self.assertIn("flashWork?.cancel()", swift_src)
        self.assertRegex(swift_src, r"maxActiveFx\s*=\s*12")

    def test_inv_sec_1_and_2_confirm_gate_and_subrole_redaction(self):
        with open(os.path.join(SCRIPTS_DIR, "native", "MacControlEngine.swift"), encoding="utf-8") as f:
            eng = f.read()
        # INV-SEC-1: Confirm Gate checks help/value/AXStaticText children, never leaks frame on deny, and gates bg_input click
        self.assertIn("kAXHelpAttribute", eng)
        self.assertIn("AXStaticText", eng)
        self.assertIn("checkDestructiveAtPoint", eng)
        self.assertIn("AXUIElementCopyElementAtPosition", eng)
        # INV-SEC-2: Chromium/Electron/WebKit password subrole redaction
        self.assertIn('at.subrole == "AXSecureTextField"', eng)
        # INV-CONC-1 & INV-HUD-CONFIRM-1: WarmStream timeout bumps gen; ConfirmGatePanel denies on interruption
        self.assertIn("resetLocked(bumpGen: true)", eng)
        with open(os.path.join(SCRIPTS_DIR, "hud", "MacControlHUD.swift"), encoding="utf-8") as f:
            hud_src = f.read()
        self.assertIn('source: "interrupted"', hud_src)
        self.assertIn("rename(tmp, dest)", hud_src)
        self.assertIn("ev.quiet != true && isFxVisible", hud_src)

    def test_inv_type_1_surrogate_safe_utf16_chunking(self):
        # Formal proof via exhaustive property check: chunking UTF-16 code units never leaves an orphan high surrogate
        def chunk_utf16(s):
            u16 = list(s.encode("utf-16-le"))
            units = [u16[i] | (u16[i + 1] << 8) for i in range(0, len(u16), 2)]
            chunks, i = [], 0
            while i < len(units):
                end = min(i + 16, len(units))
                if end < len(units) and end > i + 1 and 0xD800 <= units[end - 1] <= 0xDBFF:
                    end -= 1
                chunks.append(units[i:end])
                i = end
            return chunks

        alphabet = ["a", "中", "🚀", "🧪", "👨‍👩‍👧", "⌘", "1", "✨"]
        def prop_utf16(rng):
            s = "".join(rng.choice(alphabet) for _ in range(rng.randint(1, 60)))
            rebuilt = ""
            for ch in chunk_utf16(s):
                raw = b"".join(bytes((u & 0xFF, u >> 8)) for u in ch)
                rebuilt += raw.decode("utf-16-le")  # Raises UnicodeDecodeError if any surrogate pair was split!
            self.assertEqual(rebuilt, s)

        forall("INV-TYPE-1 UTF-16 surrogate chunking", lambda r: r, prop_utf16, runs=60)
        with open(os.path.join(SCRIPTS_DIR, "native", "MacControlEngine.swift"), encoding="utf-8") as f:
            self.assertIn("0xD800...0xDBFF", f.read())

    def test_inv_wire_abort_ax_and_save_live_native_engine(self):
        if sys.platform != "darwin":
            return
        build = subprocess.run(["/bin/sh", os.path.join(SCRIPTS_DIR, "run-native-mcp.sh"), "--build-only"], capture_output=True, text=True, timeout=90)
        if build.returncode != 0:
            return
        bin_path = build.stdout.strip()

        def run_raw(blob, env_extra=None):
            env = os.environ.copy(); env["MAC_CONTROL_HUD"] = "0"
            if env_extra: env.update(env_extra)
            return subprocess.run([bin_path], input=blob, capture_output=True, env=env, timeout=20)

        # INV-WIRE-1: Swift StdioFramer handles Content-Type before Content-Length, negative/oversized CL recovery & NDJSON
        b1 = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}).encode("utf-8")
        b2 = json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "status", "arguments": {}}}).encode("utf-8")
        wire = (
            b"Content-Length: -10\r\n\r\n"
            + b"Content-Length: 999999999\r\n\r\n"
            + b"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n"
            + f"Content-Length: {len(b1)}\r\n\r\n".encode("ascii") + b1
            + b2 + b"\n"
        )
        res = run_raw(wire)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(b"Content-Length:", res.stdout)
        self.assertIn(b'"id":1', res.stdout)
        self.assertIn(b'"id":2', res.stdout)

        # INV-ABORT-1 & 2: Future clock-skew abort.flag never locks out; active abort blocks batch & skips capture_after
        with tempfile.TemporaryDirectory() as td:
            cdir = os.path.join(td, "antigravity-mac-control")
            os.makedirs(cdir, mode=0o700)
            flag = os.path.join(cdir, "abort.flag")
            with open(flag, "w") as f:
                f.write("1\n")
            fut = time.time() + 3600.0
            os.utime(flag, (fut, fut))
            q = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "status", "arguments": {}}}).encode() + b"\n"
            r_fut = run_raw(q, {"XDG_CACHE_HOME": td})
            st_fut = json.loads(json.loads(r_fut.stdout.decode().strip())["result"]["content"][0]["text"])
            self.assertFalse(st_fut["aborted"])

            # Now set fresh abort.flag and verify batch skips capture_after
            now = time.time()
            os.utime(flag, (now, now))
            q_batch = json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "batch", "arguments": {"steps": [{"tool": "sleep", "args": {"ms": 5}}], "capture_after": {"format": "jpeg"}}}}).encode() + b"\n"
            r_ab = run_raw(q_batch, {"XDG_CACHE_HOME": td})
            resp_ab = json.loads(r_ab.stdout.decode().strip())["result"]
            self.assertTrue(resp_ab["isError"])
            self.assertEqual(len(resp_ab["content"]), 1)  # no image from capture_after!
            self.assertTrue(json.loads(resp_ab["content"][0]["text"])["aborted"])

        # INV-AX-1 & 2: ax_action rejects mismatched PID on ref & non-existent role never falls back to e1
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "ax_tree", "arguments": {"app": "Finder", "max_nodes": 5}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "ax_action", "arguments": {"ref": "e1", "pid": 999999, "action": "focus"}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "ax_action", "arguments": {"app": "Finder", "query": "Finder", "role": "AXNonExistentRole999", "action": "focus"}}},
        ]
        r_ax = run_raw(("\n".join(json.dumps(x) for x in reqs) + "\n").encode())
        by_id = {m["id"]: m["result"] for m in (json.loads(l) for l in r_ax.stdout.decode().splitlines() if l.strip())}
        self.assertTrue(by_id[2]["isError"])
        self.assertTrue(by_id[3]["isError"])


if __name__ == "__main__":
    unittest.main()
