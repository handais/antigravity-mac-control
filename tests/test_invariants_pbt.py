"""Formal invariant verification suite (INV-*) for mac-control."""

import json
import os
import re
import socket
import subprocess
import sys
import tempfile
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


if __name__ == "__main__":
    unittest.main()
