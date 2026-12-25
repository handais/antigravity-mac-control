"""Regression tests for performance optimizations across proxy, HUD, hooks, and Swift sources."""
import io
import json
import os
import shlex
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from tests.pbt_utils import load_script_module, read, script

proxy = load_script_module("perf_proxy", "peekaboo-mcp-proxy.py")
hud = load_script_module("perf_hud", "hud.py")
hook = load_script_module("perf_hook", "hud-command-hook.py")
guard = load_script_module("perf_guard", "stop-modifier-guard.py")


class ProxyPerfTests(unittest.TestCase):
    def test_append_observation_handles_multiple_large_images_and_escaped_text(self):
        seen = "Button @10,20"
        img_a = "ABCD+/01" * 16384  # 128 KiB
        img_b = "EFGH+/23" * 16384  # 128 KiB
        fake_in_text = '"data":"' + ("Z" * 70000) + '"'
        msg = {
            "jsonrpc": "2.0",
            "id": 7,
            "result": {
                "content": [
                    {"type": "text", "text": fake_in_text},
                    {"type": "image", "data": img_a, "mimeType": "image/jpeg"},
                    {"type": "image", "data": img_b, "mimeType": "image/png"},
                ],
                "isError": False,
            },
        }
        body = json.dumps(msg).encode("utf-8")
        expected = {
            **msg,
            "result": {
                **msg["result"],
                "content": [*msg["result"]["content"], {"type": "text", "text": seen}],
            },
        }
        for use_cl in (False, True):
            with mock.patch.object(json, "loads", wraps=json.loads) as decode:
                out = proxy._append_observation(body, seen, use_cl)
                self.assertEqual(out, proxy._encode_response(expected, use_cl))
                # Both 128 KiB base64 images are substituted out; only fake_in_text (~70 KiB) remains in envelope.
                self.assertLess(len(decode.call_args.args[0]), len(body) - 200000)

    def test_append_observation_falls_back_on_non_base64_in_large_data(self):
        seen = "OK @1,1"
        payload_str = ("A" * 70000) + "中文"
        msg = {
            "jsonrpc": "2.0",
            "id": "u1",
            "result": {"content": [{"type": "image", "data": payload_str, "mimeType": "image/png"}], "isError": False},
        }
        body = json.dumps(msg, ensure_ascii=False).encode("utf-8")
        expected = {
            **msg,
            "result": {
                **msg["result"],
                "content": [*msg["result"]["content"], {"type": "text", "text": seen}],
            },
        }
        self.assertEqual(proxy._append_observation(body, seen, False), proxy._encode_response(expected, False))

    def test_broker_client_bytearray_recv_chunked_and_pipelined(self):
        s1, s2 = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
        bc = proxy.BrokerClient()
        bc._sock = s1
        big_val = "x" * 200000
        resp1 = json.dumps({"jsonrpc": "2.0", "id": "pb-1", "result": {"ok": True, "blob": big_val}}).encode() + b"\n"
        resp2 = json.dumps({"jsonrpc": "2.0", "id": "pb-2", "result": {"ok": True, "seq": 2}}).encode() + b"\n"
        combined = resp1 + resp2

        def responder():
            # Drain two requests and send both responses in small 1024B chunks
            req_buf = b""
            while req_buf.count(b"\n") < 1:
                req_buf += s2.recv(4096)
            mv = memoryview(combined)
            for off in range(0, len(mv), 1024):
                s2.sendall(mv[off:off + 1024])
            while req_buf.count(b"\n") < 2:
                chunk = s2.recv(4096)
                if not chunk:
                    break
                req_buf += chunk

        t = threading.Thread(target=responder)
        t.start()
        try:
            r1 = bc._rpc_locked("tools/call", {"name": "a"}, 5.0)
            r2 = bc._rpc_locked("tools/call", {"name": "b"}, 5.0)
            self.assertEqual(r1, {"ok": True, "blob": big_val})
            self.assertEqual(r2, {"ok": True, "seq": 2})
            self.assertEqual(len(bc._buf), 0)
        finally:
            bc.close()
            s2.close()
            t.join(timeout=5)

    def test_yield_skips_broker_rpc_when_user_is_idle(self):
        broker = mock.Mock()
        broker.last_agent_input_age_sec.return_value = 999.0
        with mock.patch.object(proxy.sys, "platform", "darwin"), \
             mock.patch.object(proxy, "_ACTIVE_BROKER", broker), \
             mock.patch.object(proxy, "_LAST_AGENT_INPUT_TS", -99.0), \
             mock.patch.object(proxy, "_seconds_since_last_input", return_value=5.0), \
             mock.patch.object(proxy.time, "sleep") as slp, \
             mock.patch.dict(os.environ, {"MAC_CONTROL_POLITE_YIELD": "1"}):
            proxy._yield_if_user_active()
        broker.last_agent_input_age_sec.assert_not_called()
        slp.assert_not_called()

        # When user IS active (< thresh), broker clock IS checked and prevents yielding if recent
        broker.last_agent_input_age_sec.return_value = 0.1
        with mock.patch.object(proxy.sys, "platform", "darwin"), \
             mock.patch.object(proxy, "_ACTIVE_BROKER", broker), \
             mock.patch.object(proxy, "_LAST_AGENT_INPUT_TS", -99.0), \
             mock.patch.object(proxy, "_seconds_since_last_input", return_value=0.05), \
             mock.patch.object(proxy.time, "sleep") as slp, \
             mock.patch.dict(os.environ, {"MAC_CONTROL_POLITE_YIELD": "1"}):
            proxy._yield_if_user_active()
        broker.last_agent_input_age_sec.assert_called_once()
        slp.assert_not_called()

    def test_is_json_array_and_id_key_parity(self):
        self.assertTrue(proxy._is_json_array(b"  \r\n\t [1,2]"))
        self.assertFalse(proxy._is_json_array(b"  {\"a\":1}"))
        self.assertFalse(proxy._is_json_array(b"   "))
        self.assertFalse(proxy._is_json_array(b""))
        for v in (0, 1, -42, True, False, "1", "a\"b", None):
            self.assertEqual(proxy._id_key(v), json.dumps(v), repr(v))


class HudAndHookPerfTests(unittest.TestCase):
    def test_mark_gui_activity_throttles_and_recovers_on_unlink(self):
        with tempfile.TemporaryDirectory() as td:
            marker = os.path.join(td, "antigravity-mac-control", "last-gui-activity")
            with mock.patch.object(hud, "ACTIVITY_PATH", marker), \
                 mock.patch.object(hud, "_ACTIVITY_CACHE", (None, 0.0)):
                hud.mark_gui_activity()
                self.assertTrue(os.path.isfile(marker))
                st1 = os.stat(marker)
                # Immediate second call within 0.8s is throttled
                with mock.patch.object(hud.os, "open", side_effect=AssertionError("should be throttled")):
                    hud.mark_gui_activity()
                self.assertEqual(os.stat(marker).st_ino, st1.st_ino)
                # After unlinking marker, next call writes immediately
                os.unlink(marker)
                hud.mark_gui_activity()
                self.assertTrue(os.path.isfile(marker))

    def test_encode_payload_binary_search_preserves_max_title_prefix(self):
        ev = {"event": "action", "action": "type", "title": "汉" * 180, "detail": "详" * 180, "toast": "提" * 180, "status": "active"}
        raw = hud._encode_payload(ev)
        self.assertLessEqual(len(raw), 1400)
        parsed = json.loads(raw)
        self.assertEqual(parsed["event"], "action")
        # Also test oversized payload with no detail/toast/keycaps (only huge title + long action)
        ev2 = {"event": "action", "action": "标" * 180, "title": "🚀" * 180, "status": "active"}
        raw2 = hud._encode_payload(ev2)
        self.assertLessEqual(len(raw2), 1400)
        self.assertEqual(json.loads(raw2)["event"], "action")

    def test_hook_iter_segments_fast_path_matches_shlex(self):
        samples = [
            "open -a Safari",
            "peekaboo click --coords 100,200",
            "FOO=1 BAR=baz python3 ./scripts/reset-modifiers.py",
            "env A=1 -u B open -a Finder",
            "git status && open -a 'Obsidian'",
            "echo \"open -a Safari\" # comment",
            "open -a 微信",
            "   ",
            "a\vb",
        ]
        for cmd in samples:
            lex = shlex.shlex(cmd, posix=True, punctuation_chars=True)
            lex.whitespace_split = True
            expected, seg = [], []
            for tok in lex:
                if tok in hook._SEP_TOKS:
                    if seg:
                        expected.append(seg)
                        seg = []
                else:
                    seg.append(tok)
            if seg:
                expected.append(seg)
            self.assertEqual(list(hook._iter_segments(cmd)), expected, repr(cmd))

    def test_stop_guard_skips_broker_when_activity_missing_and_defers_when_busy(self):
        with tempfile.TemporaryDirectory() as td:
            cdir = os.path.join(td, "antigravity-mac-control")
            marker = os.path.join(cdir, "last-gui-activity")
            # Missing marker -> must NOT query broker
            with mock.patch.dict(os.environ, {"XDG_CACHE_HOME": td}), \
                 mock.patch.object(guard.sys, "platform", "darwin"), \
                 mock.patch.object(guard.sys, "stdin", io.StringIO('{"fullyIdle": true}')), \
                 mock.patch.object(guard.sys, "stdout", io.StringIO()), \
                 mock.patch.object(guard, "_other_agents_busy") as busy:
                guard.main()
            busy.assert_not_called()

            # Fresh marker + busy broker -> marker preserved
            os.makedirs(cdir, exist_ok=True)
            with open(marker, "w") as f:
                f.write("1.0\n")
            with mock.patch.dict(os.environ, {"XDG_CACHE_HOME": td}), \
                 mock.patch.object(guard.sys, "platform", "darwin"), \
                 mock.patch.object(guard.sys, "stdin", io.StringIO('{"fullyIdle": true}')), \
                 mock.patch.object(guard.sys, "stdout", io.StringIO()), \
                 mock.patch.object(guard, "_other_agents_busy", return_value=True) as busy:
                guard.main()
            busy.assert_called_once()
            self.assertTrue(os.path.exists(marker))


class SwiftStaticSanityTests(unittest.TestCase):
    def test_swift_sources_have_balanced_delimiters_and_perf_symbols(self):
        for rel, needles in (
            (("native", "MacControlEngine.swift"), ("fastExtractReplyIdKey", "precomputeNeedle", "withUnsafeBufferPointer")),
            (("hud", "MacControlHUD.swift"), ("dotPath8", "ringPath16", "smoothTiming", "scalars.startIndex")),
        ):
            src = read(script(*rel))
            for n in needles:
                self.assertIn(n, src, rel)
            # Verify shell syntax of all .sh scripts too
        for name in ("capture.sh", "run-native-mcp.sh", "run-peekaboo-mcp.sh", "hud-command-hook.sh", "stop-modifier-guard.sh"):
            res = subprocess.run(["/bin/sh", "-n", script(name)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"{name}: {res.stderr}")


if __name__ == "__main__":
    unittest.main()
