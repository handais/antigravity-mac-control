"""v2.0 optimization & background engine regression tests for mac-control."""

import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from tests.pbt_utils import ROOT, SCRIPTS_DIR, load_script_module


class TestV2HooksAndCapture(unittest.TestCase):
    def test_hud_command_hook_sh_fast_exit_and_passthrough(self):
        hook_sh = os.path.join(SCRIPTS_DIR, "hud-command-hook.sh")
        self.assertTrue(os.path.isfile(hook_sh))

        env = os.environ.copy()
        env["MAC_CONTROL_HUD"] = "0"
        env["PYTHONDONTWRITEBYTECODE"] = "1"

        res_fast = subprocess.run(
            ["/bin/sh", hook_sh],
            input=json.dumps({"toolCall": {"args": {"CommandLine": "git status --short"}}}),
            text=True, capture_output=True, env=env,
        )
        self.assertEqual(res_fast.returncode, 0)
        self.assertEqual(res_fast.stdout, "")

        res_desktop = subprocess.run(
            ["/bin/sh", hook_sh],
            input=json.dumps({"toolCall": {"args": {"CommandLine": 'open -a "Safari"'}}}),
            text=True, capture_output=True, env=env,
        )
        self.assertEqual(res_desktop.returncode, 0)
        self.assertEqual(res_desktop.stdout, "")

    def test_capture_help_and_quality_validation(self):
        cap = os.path.join(SCRIPTS_DIR, "capture.sh")
        hlp = subprocess.run([cap, "--help"], capture_output=True, text=True)
        self.assertEqual(hlp.returncode, 2)
        self.assertIn("--jpeg", hlp.stderr)
        self.assertIn("--quality", hlp.stderr)
        self.assertIn("--raw", hlp.stderr)

        bad_q = subprocess.run([cap, "--quality", "999", "/tmp/x.jpg"], capture_output=True, text=True)
        self.assertEqual(bad_q.returncode, 2)
        self.assertFalse(json.loads(bad_q.stdout)["ok"])

    def test_capture_jpeg_live_if_authorized(self):
        if sys.platform != "darwin":
            return
        cap = os.path.join(SCRIPTS_DIR, "capture.sh")
        with tempfile.TemporaryDirectory() as td:
            out_jpg = os.path.join(td, "cap-test.jpg")
            res = subprocess.run([cap, "--jpeg", "--quality", "75", out_jpg], capture_output=True, text=True)
            if res.returncode == 0:
                meta = json.loads(res.stdout)
                self.assertTrue(meta["ok"])
                self.assertEqual(meta["format"], "jpeg")
                self.assertGreater(meta["sizeBytes"], 1000)
                self.assertTrue(os.path.isfile(out_jpg))


class TestV2ProxyAndHudQuiet(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.proxy = load_script_module("v2_proxy", "peekaboo-mcp-proxy.py")
        cls.hud = load_script_module("v2_hud", "hud.py")

    def test_proxy_polite_yield_waits_when_user_active(self):
        if sys.platform != "darwin":
            return
        old_env = {k: os.environ.get(k) for k in ("MAC_CONTROL_POLITE_YIELD", "MAC_CONTROL_YIELD_SEC", "MAC_CONTROL_YIELD_MAX_WAIT")}
        old_ts = self.proxy._LAST_AGENT_INPUT_TS
        try:
            os.environ["MAC_CONTROL_POLITE_YIELD"] = "1"
            os.environ["MAC_CONTROL_YIELD_SEC"] = "0.8"
            os.environ["MAC_CONTROL_YIELD_MAX_WAIT"] = "0.5"
            self.proxy._LAST_AGENT_INPUT_TS = 0.0
            sleeps = []
            # User was active 0.1s ago, then becomes idle >= 1.0s on second check
            with mock.patch.object(self.proxy, "_seconds_since_last_input", side_effect=[0.1, 1.0]), \
                 mock.patch.object(self.proxy.time, "sleep", side_effect=lambda s: sleeps.append(s)):
                self.proxy._yield_if_user_active(hud_enqueue=None)
            self.assertEqual(len(sleeps), 1)
        finally:
            self.proxy._LAST_AGENT_INPUT_TS = old_ts
            for k, v in old_env.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v

    def test_hud_quiet_and_full_mode_persistence(self):
        old_cfg, old_env = self.hud.CONFIG_FILE, os.environ.get("MAC_CONTROL_HUD_MODE")
        try:
            os.environ.pop("MAC_CONTROL_HUD_MODE", None)
            with tempfile.TemporaryDirectory() as td:
                self.hud.CONFIG_FILE = os.path.join(td, "hud.json")
                self.hud._ENABLE_CACHE = self.hud._MODE_CACHE = None
                self.assertEqual(self.hud.get_mode(), "full")
                self.hud.set_mode("quiet")
                self.assertEqual(self.hud.get_mode(), "quiet")
                self.hud.set_enabled(False)
                self.assertEqual(self.hud.get_mode(), "quiet")
                self.hud.set_mode("full")
                self.assertEqual(self.hud.get_mode(), "full")
                self.assertFalse(self.hud.is_enabled())
        finally:
            self.hud.CONFIG_FILE = old_cfg
            self.hud._ENABLE_CACHE = self.hud._MODE_CACHE = None
            if old_env is None:
                os.environ.pop("MAC_CONTROL_HUD_MODE", None)
            else:
                os.environ["MAC_CONTROL_HUD_MODE"] = old_env


class TestV2NativeSwiftEngine(unittest.TestCase):
    def test_native_engine_build_selftest_and_mcp_protocol(self):
        if sys.platform != "darwin" or not shutil.which("swiftc"):
            return
        launcher = os.path.join(SCRIPTS_DIR, "run-native-mcp.sh")
        self.assertTrue(os.path.isfile(launcher))

        build = subprocess.run([launcher, "--build-only"], capture_output=True, text=True, timeout=90)
        self.assertEqual(build.returncode, 0, build.stderr)
        bin_path = build.stdout.strip()
        self.assertTrue(os.path.isfile(bin_path) and os.access(bin_path, os.X_OK))

        st = subprocess.run([bin_path, "--self-test"], capture_output=True, text=True, timeout=15)
        self.assertEqual(st.returncode, 0, st.stderr)
        st_json = json.loads(st.stdout)
        self.assertTrue(st_json["ok"])
        self.assertEqual(st_json["status"]["version"], "2.2.0")
        self.assertEqual(st_json["toolCount"], 8)

        # Exercise NDJSON + Content-Length MCP JSON-RPC calls over stdio
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "method": "notifications/initialized"},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "status", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "windows", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "capture", "arguments": {"format": "jpeg", "quality": 0.7}}},
        ]
        stdin_blob = "\n".join(json.dumps(r) for r in reqs) + "\n"
        mcp_res = subprocess.run([bin_path], input=stdin_blob, capture_output=True, text=True, timeout=20)
        self.assertEqual(mcp_res.returncode, 0, mcp_res.stderr)

        lines = [json.loads(line) for line in mcp_res.stdout.splitlines() if line.strip()]
        by_id = {m["id"]: m["result"] for m in lines if "id" in m}
        self.assertEqual(by_id[1]["serverInfo"]["name"], "mac-control-native")
        tool_names = {t["name"] for t in by_id[2]["tools"]}
        self.assertEqual(tool_names, {"windows", "capture", "ax_tree", "ax_action", "bg_input", "batch", "annotate", "status"})

        st_payload = json.loads(by_id[3]["content"][0]["text"])
        self.assertEqual(st_payload["version"], "2.2.0")
        win_payload = json.loads(by_id[4]["content"][0]["text"])
        self.assertTrue(win_payload["ok"])

        cap_content = by_id[5]["content"]
        if not by_id[5]["isError"]:
            self.assertEqual(cap_content[0]["type"], "image")
            self.assertEqual(cap_content[0]["mimeType"], "image/jpeg")
            raw_jpg = base64.b64decode(cap_content[0]["data"])
            self.assertTrue(raw_jpg.startswith(b"\xff\xd8\xff"))
            cap_meta = json.loads(cap_content[1]["text"])
            self.assertTrue(cap_meta["ok"])
            self.assertEqual(cap_meta["format"], "jpeg")


if __name__ == "__main__":
    unittest.main()
