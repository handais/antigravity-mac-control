"""v2.1 extreme optimization, Skydive collaboration & safety kill-switch tests."""

import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

from tests.pbt_utils import SCRIPTS_DIR, load_script_module


def _build_native_engine():
    launcher = os.path.join(SCRIPTS_DIR, "run-native-mcp.sh")
    res = subprocess.run([launcher, "--build-only"], capture_output=True, text=True, timeout=90)
    if res.returncode != 0:
        raise RuntimeError(f"Failed to build native engine: {res.stderr}")
    return res.stdout.strip()


class TestV21ExtremeEngine(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if sys.platform != "darwin" or not shutil.which("swiftc"):
            cls.bin_path = None
            return
        cls.bin_path = _build_native_engine()

    def _run_mcp(self, requests, env=None):
        run_env = os.environ.copy()
        run_env["MAC_CONTROL_HUD"] = "0"
        if env:
            run_env.update(env)
        stdin_blob = "\n".join(json.dumps(r) for r in requests) + "\n"
        res = subprocess.run([self.bin_path], input=stdin_blob, capture_output=True, text=True, timeout=30, env=run_env)
        self.assertEqual(res.returncode, 0, res.stderr)
        lines = [json.loads(line) for line in res.stdout.splitlines() if line.strip()]
        return {m["id"]: m["result"] for m in lines if "id" in m}

    def test_capture_warm_region_max_width_and_skip_unchanged(self):
        if not self.bin_path:
            return
        reg = {"x": 0, "y": 0, "width": 160, "height": 40}
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "capture", "arguments": {"format": "jpeg", "max_width": 160, "region": reg}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "capture", "arguments": {"format": "jpeg", "max_width": 160, "region": reg}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "capture", "arguments": {"format": "jpeg", "max_width": 160, "region": reg, "skip_if_unchanged": True}}},
        ]
        by_id = self._run_mcp(reqs)
        if by_id[2]["isError"]:
            return  # Skip pixel assertions on headless runners without screen capture permission

        c2 = by_id[2]["content"]
        self.assertEqual(c2[0]["type"], "image")
        self.assertTrue(base64.b64decode(c2[0]["data"]).startswith(b"\xff\xd8\xff"))
        m2 = json.loads(c2[1]["text"])
        self.assertTrue(m2["ok"])
        self.assertEqual(m2["logicalWidth"], 160)
        self.assertEqual(m2["logicalHeight"], 40)
        self.assertLessEqual(m2["pixelWidth"], 160)
        self.assertEqual(m2.get("regionOrigin"), {"x": 0, "y": 0})
        self.assertEqual(len(m2["frameHash"]), 16)
        self.assertTrue(m2["changed"])

        c3 = by_id[3]["content"]
        m3 = json.loads(c3[1]["text"])
        self.assertIn(m3["backend"], ("scstream_warm", "scstream_cold", "screencapturekit", "screencapture"))

        c4 = by_id[4]["content"]
        m4 = json.loads(c4[-1]["text"])
        self.assertTrue(m4["ok"])
        if not m4["changed"]:
            self.assertTrue(m4.get("skippedImage"))
            self.assertEqual(m4["sizeBytes"], 0)
            self.assertEqual(len(c4), 1)

    def test_ax_tree_and_batch_wait_for_change_and_annotate(self):
        if not self.bin_path:
            return
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "ax_tree", "arguments": {"app": "Finder", "max_nodes": 20}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "annotate", "arguments": {"x": 40, "y": 40, "width": 120, "height": 44, "label": "Target", "style": "box"}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "batch", "arguments": {
                "steps": [
                    {"tool": "annotate", "args": {"clear": True}},
                    {"tool": "wait_for_change", "args": {"timeout_ms": 180, "poll_ms": 40, "settle_ms": 50}},
                ],
            }}},
        ]
        by_id = self._run_mcp(reqs)
        ax_payload = json.loads(by_id[2]["content"][0]["text"])
        if ax_payload.get("ok"):
            self.assertIsInstance(ax_payload["nodes"], list)

        ann_payload = json.loads(by_id[3]["content"][0]["text"])
        self.assertTrue(ann_payload["ok"])
        self.assertFalse(ann_payload["clear"])

        batch_payload = json.loads(by_id[4]["content"][0]["text"])
        self.assertEqual(batch_payload["completedSteps"], 2)
        self.assertTrue(batch_payload["results"][0]["ok"])
        if batch_payload["results"][1]["ok"]:
            self.assertIn("frameHash", batch_payload["results"][1])
            self.assertIn("waitedMs", batch_payload["results"][1])

    def test_warm_stream_persists_across_wait_for_change_and_capture_after(self):
        if not self.bin_path:
            return
        reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "capture", "arguments": {"format": "jpeg", "max_width": 1280}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "batch", "arguments": {
                "steps": [{"tool": "wait_for_change", "args": {"timeout_ms": 120, "poll_ms": 40, "settle_ms": 40}}],
                "capture_after": {"format": "jpeg", "max_width": 1280, "delay_ms": 0},
            }}},
        ]
        by_id = self._run_mcp(reqs)
        if by_id[2]["isError"]:
            return
        cap1 = json.loads(by_id[2]["content"][-1]["text"])
        bat = json.loads(by_id[3]["content"][-1]["text"])
        self.assertTrue(bat["ok"])
        if cap1.get("backend") in ("scstream_cold", "scstream_warm"):
            self.assertEqual(bat["capture"]["backend"], "scstream_warm")

    def test_v22_som_capture_and_four_execution_modes(self):
        if not self.bin_path:
            return
        # 1. Set-of-Mark capture overlays AX refs onto image and reports somCount
        reqs_som = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "capture", "arguments": {"format": "jpeg", "max_width": 1280, "som": True, "som_max_nodes": 30}}},
        ]
        by_id = self._run_mcp(reqs_som)
        if not by_id[2]["isError"]:
            c2 = by_id[2]["content"]
            self.assertEqual(c2[0]["type"], "image")
            self.assertTrue(base64.b64decode(c2[0]["data"]).startswith(b"\xff\xd8\xff"))
            m2 = json.loads(c2[1]["text"])
            self.assertTrue(m2["som"])
            self.assertIsInstance(m2["somElements"], list)
            self.assertEqual(m2["somCount"], len(m2["somElements"]))

        # 2. guide & dry_run modes never execute real input
        for mode_name, flag_key in (("guide", "guided"), ("dry_run", "dryRun")):
            reqs_m = [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "status", "arguments": {}}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "bg_input", "arguments": {"action": "click", "app": "Finder", "x": 120, "y": 120}}},
            ]
            out = self._run_mcp(reqs_m, env={"MAC_CONTROL_MODE": mode_name})
            st = json.loads(out[1]["content"][0]["text"])
            self.assertEqual(st["execMode"], mode_name)
            self.assertFalse(out[2]["isError"])
            res = json.loads(out[2]["content"][0]["text"])
            self.assertTrue(res["ok"])
            self.assertTrue(res[flag_key])
            self.assertFalse(res["executed"])

        # 3. background mode strictly blocks fallback_foreground=True
        reqs_bg = [
            {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "bg_input", "arguments": {"action": "click", "app": "Finder", "x": 100, "y": 100, "fallback_foreground": True}}},
        ]
        out_bg = self._run_mcp(reqs_bg, env={"MAC_CONTROL_MODE": "background"})
        self.assertTrue(out_bg[1]["isError"])
        res_bg = json.loads(out_bg[1]["content"][0]["text"])
        self.assertEqual(res_bg["blockedByMode"], "background")

    def test_v22_print_config_and_hud_exec_mode_persistence(self):
        launcher = os.path.join(SCRIPTS_DIR, "run-native-mcp.sh")
        res = subprocess.run([launcher, "--print-config"], capture_output=True, text=True, timeout=10)
        self.assertEqual(res.returncode, 0, res.stderr)
        cfg = json.loads(res.stdout)
        self.assertIn("mac-control-native", cfg["mcpServers"])

        doc = os.path.join(SCRIPTS_DIR, "doctor.py")
        res_doc = subprocess.run([sys.executable, doc, "--print-config"], capture_output=True, text=True, timeout=10)
        self.assertEqual(res_doc.returncode, 0, res_doc.stderr)
        cfg_doc = json.loads(res_doc.stdout)
        self.assertIn("mac-control-native", cfg_doc["mcpServers"])

        hud = load_script_module("v22_hud", "hud.py")
        old_cfg, old_env = hud.CONFIG_FILE, os.environ.get("MAC_CONTROL_MODE")
        try:
            os.environ.pop("MAC_CONTROL_MODE", None)
            with tempfile.TemporaryDirectory() as td:
                hud.CONFIG_FILE = os.path.join(td, "hud.json")
                hud._ENABLE_CACHE = hud._MODE_CACHE = hud._EXEC_MODE_CACHE = None
                self.assertEqual(hud.get_exec_mode(), "drive")
                hud.set_exec_mode("dry_run")
                self.assertEqual(hud.get_exec_mode(), "dry_run")
                hud.set_mode("quiet")
                self.assertEqual(hud.get_exec_mode(), "dry_run")
                self.assertEqual(hud.get_mode(), "quiet")
                hud.set_exec_mode("background")
                self.assertEqual(hud.get_exec_mode(), "background")
        finally:
            hud.CONFIG_FILE = old_cfg
            hud._ENABLE_CACHE = hud._MODE_CACHE = hud._EXEC_MODE_CACHE = None
            if old_env is None:
                os.environ.pop("MAC_CONTROL_MODE", None)
            else:
                os.environ["MAC_CONTROL_MODE"] = old_env

    def test_abort_flag_blocks_mutating_tools_and_clears_via_status(self):
        if not self.bin_path:
            return
        with tempfile.TemporaryDirectory() as cache_root:
            mc_dir = os.path.join(cache_root, "antigravity-mac-control")
            os.makedirs(mc_dir, exist_ok=True)
            flag_path = os.path.join(mc_dir, "abort.flag")
            with open(flag_path, "w", encoding="utf-8") as f:
                f.write(f"{time.time():.3f}\n")

            reqs = [
                {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "status", "arguments": {}}},
                {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "bg_input", "arguments": {"action": "click", "app": "Finder", "x": 10, "y": 10}}},
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "batch", "arguments": {"steps": [{"tool": "sleep", "args": {"ms": 10}}]}}},
                {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "status", "arguments": {"clear_abort": True}}},
            ]
            by_id = self._run_mcp(reqs, env={"XDG_CACHE_HOME": cache_root})

            s1 = json.loads(by_id[1]["content"][0]["text"])
            self.assertTrue(s1["aborted"])

            self.assertTrue(by_id[2]["isError"])
            b2 = json.loads(by_id[2]["content"][0]["text"])
            self.assertTrue(b2["aborted"])

            self.assertTrue(by_id[3]["isError"])
            b3 = json.loads(by_id[3]["content"][0]["text"])
            self.assertTrue(b3["aborted"])

            s4 = json.loads(by_id[4]["content"][0]["text"])
            self.assertFalse(s4["aborted"])
            self.assertFalse(os.path.exists(flag_path))


class TestV21ProxyAbortAndHudSnapshots(unittest.TestCase):
    def test_proxy_abort_flag_ttl_and_response_encoding(self):
        proxy = load_script_module("v21_proxy", "peekaboo-mcp-proxy.py")
        with tempfile.TemporaryDirectory() as td:
            old_cache = getattr(proxy.hud, "CACHE_DIR", None) if proxy.hud else None
            try:
                if proxy.hud:
                    proxy.hud.CACHE_DIR = td
                self.assertFalse(proxy._is_abort_active(ttl=15.0))
                flag = os.path.join(td, "abort.flag")
                with open(flag, "w", encoding="utf-8") as f:
                    f.write("1\n")
                self.assertTrue(proxy._is_abort_active(ttl=15.0))

                stale_ts = time.time() - 60.0
                os.utime(flag, (stale_ts, stale_ts))
                self.assertFalse(proxy._is_abort_active(ttl=15.0))
                self.assertFalse(os.path.exists(flag))
            finally:
                if proxy.hud and old_cache is not None:
                    proxy.hud.CACHE_DIR = old_cache

        nd = proxy._encode_response({"jsonrpc": "2.0", "id": 7, "result": {}}, use_content_length=False)
        self.assertTrue(nd.endswith(b"\n"))
        cl = proxy._encode_response({"jsonrpc": "2.0", "id": 7, "result": {}}, use_content_length=True)
        self.assertTrue(cl.startswith(b"Content-Length: "))
        self.assertIn(b"\r\n\r\n{", cl)

    def test_hud_snapshot_renders_all_seven_pngs(self):
        if sys.platform != "darwin" or not shutil.which("swiftc"):
            return
        hud = load_script_module("v21_hud", "hud.py")
        bin_path = hud.ensure_binary()
        with tempfile.TemporaryDirectory() as out_dir:
            res = subprocess.run([bin_path, "--snapshot", out_dir], capture_output=True, text=True, timeout=20)
            self.assertEqual(res.returncode, 0, res.stderr)
            expected = {
                "pill-click.png",
                "pill-hotkey.png",
                "pill-paste.png",
                "pill-done.png",
                "toast-keycaps.png",
                "toast-paste.png",
                "fx-scene.png",
            }
            self.assertTrue(expected.issubset(set(os.listdir(out_dir))))


if __name__ == "__main__":
    unittest.main()
