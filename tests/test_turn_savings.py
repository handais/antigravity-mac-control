"""Replies must answer "what does the screen show now?" so the model needs no extra screenshot turn."""
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from tests.pbt_utils import HAS_ENGINE, call, engine_rpc, fake_bin, load_script_module, payload, script

proxy = load_script_module("turns_proxy", "peekaboo-mcp-proxy.py")
ECHO = """#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    m = json.loads(line)
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": {"content": [{"type": "text", "text": "done"}], "isError": m["params"]["arguments"].get("fail", False)}}), flush=True)
"""


class ProxyObservation(unittest.TestCase):
    def test_image_observations_preserve_content_and_framing(self):
        seen = '屏幕 "OK" @1,2\nNext @3,4'
        large = "AB+/" * 32768
        for data, escaped in (("short", False), (large, False), (large, True)):
            msg = {"jsonrpc": "2.0", "id": "a", "result": {"content": [
                {"type": "text", "text": '"data":"not an image"'},
                {"type": "image", "data": data, "mimeType": "image/jpeg"},
                {"type": "image", "data": "other", "mimeType": "image/png"},
            ], "isError": False}}
            body = json.dumps(msg).encode()
            if escaped: body = body.replace(b"/", br"\/")
            msg["result"]["content"].append({"type": "text", "text": seen})
            for use_cl in (False, True):
                with self.subTest(size=len(data), escaped=escaped, use_cl=use_cl), \
                        mock.patch.object(json, "loads", wraps=json.loads) as decode:
                    self.assertEqual(proxy._append_observation(body, seen, use_cl),
                                     proxy._encode_response(msg, use_cl))
                    if not escaped:
                        self.assertLess(len(decode.call_args.args[0]), 1024)

    def test_only_actions_and_images_are_observed(self):
        obs = proxy.Observer()
        replies = {"observe_front": {"ok": True, "app": "A", "screenText": ["OK @1,2"]}, "capture": {"ok": True, "ocrElements": [{"text": "OK", "cx": 1, "cy": 2}]}}
        with mock.patch.object(obs, "_call", side_effect=lambda name, args, t: replies[name]) as c:
            for tool in ("click", "type", "hotkey", "image"):
                self.assertIn("OK @1,2", obs.look(tool, {}))
            for tool in ("list", "see", "permissions", "move", "sleep", "clipboard"):
                self.assertIsNone(obs.look(tool, {}))
            obs.look("image", {"app_target": "screen:1"})
            self.assertEqual(c.call_args.args[1], {"display": 2, "ocr_only": True})

    def test_a_broken_engine_never_breaks_or_slows_every_reply(self):
        obs = proxy.Observer()
        with mock.patch.object(obs, "_call", side_effect=TimeoutError) as c:
            for _ in range(10):
                self.assertIsNone(obs.look("click", {}))
        self.assertEqual(c.call_count, 3)

    def test_replies_keep_their_id_and_original_content(self):
        with tempfile.TemporaryDirectory() as td:
            pboo = fake_bin(td, "pboo", ECHO)
            for observe in ("0", "1"):
                env = {**os.environ, "MAC_CONTROL_HUD": "0", "MAC_CONTROL_MODE": "drive", "MAC_CONTROL_POLITE_YIELD": "0", "MAC_CONTROL_OBSERVE": observe}
                with subprocess.Popen([sys.executable, script("peekaboo-mcp-proxy.py"), pboo], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as p:
                    for rid, args in (("a", {}), (2, {"fail": True})):
                        p.stdin.write(json.dumps(call("click", args, rid)).encode() + b"\n")
                        p.stdin.flush()
                        res = json.loads(p.stdout.readline())
                        self.assertEqual((res["id"], res["result"]["content"][0]["text"]), (rid, "done"))
                        self.assertLessEqual(len(res["result"]["content"]), 1 if observe == "0" or args else 2)
                    p.stdin.close()


@unittest.skipUnless(HAS_ENGINE, "needs macOS and swiftc")
class EngineObservation(unittest.TestCase):
    def test_capture_lists_text_unless_told_not_to(self):
        res = engine_rpc([call("capture"), call("capture", {"text": False}, 2), call("capture", {"ocr_only": True}, 3)])
        if res[1]["isError"]:
            self.skipTest("screen recording not permitted")
        first = payload(res[1])
        self.assertTrue(all(re.search(r" @-?\d+,-?\d+$", line) for line in first["screenText"]))
        self.assertNotIn("screenText", payload(res[2]))
        self.assertIn("ocrElements", payload(res[3]))

    def test_batch_schema_names_every_step_type(self):
        tools = {t["name"]: t for t in engine_rpc([{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}])[1]["tools"]}
        steps = tools["batch"]["inputSchema"]["properties"]["steps"]["items"]["properties"]["tool"]["enum"]
        self.assertNotIn("observe_front", tools)
        for step in steps:  # no advertised step may be rejected as unsupported
            out = payload(engine_rpc([call("batch", {"steps": [{"tool": step, "args": {"timeout_ms": 100}}]})], {"MAC_CONTROL_MODE": "dry_run"})[1])
            self.assertNotIn("Unsupported", json.dumps(out), step)


if __name__ == "__main__":
    unittest.main()
