"""Live contract tests for the native engine's MCP tools (read-only or preview modes only)."""
import base64
import json
import os
import tempfile
import time
import unittest

from tests.pbt_utils import HAS_ENGINE, ROOT, call, engine, engine_rpc, load_script_module, payload, read, run


@unittest.skipUnless(HAS_ENGINE, "needs macOS and swiftc")
class EngineContract(unittest.TestCase):
    def batch(self, *steps, env=None, **kw):
        return engine_rpc([call("batch", {"steps": [{"tool": t, "args": a} for t, a in steps], **kw})], env)[1]

    def captured(self, args):
        res = engine_rpc([call("capture", args)])[1]
        if res["isError"]:
            self.skipTest("screen recording not permitted")
        return res["content"], payload(res)

    def test_protocol_and_schema(self):
        self.assertTrue(json.loads(run([engine(), "--self-test"]).stdout)["ok"])
        res = engine_rpc([{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}, {"jsonrpc": "2.0", "method": "notifications/initialized"}, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}])
        self.assertEqual((set(res), res[1]["serverInfo"]["name"]), ({1, 2}, "mac-control-native"))
        props = {t["name"]: set(t["inputSchema"]["properties"]) for t in res[2]["tools"]}
        self.assertEqual(set(props), {"windows", "capture", "ax_tree", "ax_action", "bg_input", "batch", "annotate", "lease", "status"})
        for tool in ("ax_action", "bg_input", "batch"):
            self.assertIn("observe", props[tool])
        self.assertLessEqual({"action", "scope", "app", "pid", "window_id", "ttl_sec", "wait_ms", "lease_id"}, props["lease"])

    def test_status_reflects_environment(self):
        st = payload(engine_rpc([call("status")], {"MAC_CONTROL_MODE": "background", "MAC_CONTROL_ACTION_SPEED": "slow"})[1])
        self.assertEqual((st["execMode"], st["actionSpeed"]), ("background", "slow"))
        self.assertEqual(st["version"], json.loads(read(os.path.join(ROOT, "plugin.json")))["version"])

    def test_windows_filter_only_hides_ghosts(self):
        shown, every = (payload(r) for r in engine_rpc([call("windows"), call("windows", {"include_all": True}, 2)]).values())
        self.assertEqual(shown["filteredOut"], every["count"] - shown["count"])
        self.assertLessEqual({w["windowId"] for w in shown["windows"]}, {w["windowId"] for w in every["windows"]})

    def test_every_listed_window_resolves_by_id(self):
        wins = [w for w in payload(engine_rpc([call("windows")])[1])["windows"] if w["isOnScreen"]][:6]
        res = engine_rpc([call("capture", {"window_id": w["windowId"], "max_width": 160}, i) for i, w in enumerate(wins)])
        for i, w in enumerate(wins):
            if not res[i]["isError"]:  # the window may have closed meanwhile
                self.assertEqual(payload(res[i])["windowId"], w["windowId"])
                self.assertAlmostEqual(payload(res[i])["logicalWidth"], w["bounds"]["width"], delta=1)

    def test_capture_region_size_and_format(self):
        for fmt, magic in (("jpeg", b"\xff\xd8\xff"), ("png", b"\x89PNG")):
            content, meta = self.captured({"format": fmt, "max_width": 160, "region": {"x": 0, "y": 0, "width": 160, "height": 40}})
            self.assertTrue(base64.b64decode(content[0]["data"]).startswith(magic))
            self.assertEqual((meta["logicalWidth"], meta["logicalHeight"], meta["regionOrigin"]), (160, 40, {"x": 0, "y": 0}))
            self.assertLessEqual(meta["pixelWidth"], 160)

    def test_skip_if_unchanged_omits_only_unchanged_frames(self):
        res = engine_rpc([call("capture", {"max_width": 1280, "skip_if_unchanged": True}, i) for i in range(3)])
        for i, r in res.items():
            if not r["isError"]:
                meta = payload(r)
                self.assertEqual(len(r["content"]), 2 if meta["changed"] else 1)
                self.assertTrue(meta["changed"] or i > 0)

    def test_som_lists_what_it_draws(self):
        content, meta = self.captured({"max_width": 1280, "som": True, "som_max_nodes": 30})
        self.assertEqual((content[0]["type"], meta["somCount"]), ("image", len(meta["somElements"])))

    def test_ocr_only_returns_text_that_click_text_can_target(self):
        content, meta = self.captured({"ocr_only": True})
        self.assertEqual((len(content), meta["sizeBytes"]), (1, 0))
        for hit in meta["ocrElements"][:1]:
            self.assertLessEqual({"text", "cx", "cy", "frame", "confidence"}, set(hit))
            step = payload(self.batch(("click_text", {"query": hit["text"]}), env={"MAC_CONTROL_MODE": "dry_run"}))["results"][0]
            if step["ok"]:  # the live screen may have changed in between
                self.assertEqual((step["executed"], step["matchedText"].lower()), (False, hit["text"].lower()))

    def test_ax_tree_is_compact_and_never_leaks_empty_shells(self):
        small, full = (payload(r) for r in engine_rpc([call("ax_tree", {"app": "Finder", "max_nodes": 30}), call("ax_tree", {"app": "Finder", "max_nodes": 30, "verbose": True}, 2)]).values())
        if not small.get("ok"):
            self.skipTest("accessibility not permitted")
        for node in small["nodes"]:
            self.assertFalse("cx" in node and "frame" in node)
            if node["role"] in ("AXRow", "AXCell", "AXStaticText"):
                self.assertTrue({"title", "description", "value"} & set(node))
        for node in full["nodes"]:
            if node.get("frame", {}).get("w", 0) > 0 and node["frame"]["h"] > 0:
                self.assertEqual((node["cx"], node["cy"]), tuple(node["frame"][a] + node["frame"][b] // 2 for a, b in (("x", "w"), ("y", "h"))))

    def test_batch_waits_and_captures_in_one_reply(self):
        res = self.batch(("annotate", {"clear": True}), ("wait_for_change", {"timeout_ms": 180, "settle_ms": 50}), capture_after={"max_width": 640, "delay_ms": 0}, action_speed="fast")
        out = payload(res)
        self.assertEqual((out["completedSteps"], out["actionSpeed"]), (2, "fast"))
        if out["ok"] and out["capture"]["ok"]:
            self.assertEqual(res["content"][0]["type"], "image")

    def test_warm_stream_survives_wait_for_change(self):
        shot = {"format": "jpeg", "max_width": 1280}
        res = engine_rpc([call("capture", shot), call("batch", {"steps": [{"tool": "wait_for_change", "args": {"timeout_ms": 120, "settle_ms": 40}}], "capture_after": {**shot, "delay_ms": 0}}, 2)])
        if payload(res[1]).get("backend") in ("scstream_cold", "scstream_warm"):
            self.assertEqual(payload(res[2])["capture"]["backend"], "scstream_warm")

    def test_execution_modes(self):
        click = {"action": "click", "app": "Finder", "x": 5, "y": 5}
        for mode, flag in (("guide", "guided"), ("dry_run", "dryRun")):
            out = payload(engine_rpc([call("bg_input", {**click, "observe": True})], {"MAC_CONTROL_MODE": mode})[1])
            self.assertEqual((out[flag], out["executed"], "tree" in out), (True, False, False))
        res = engine_rpc([call("bg_input", {**click, "fallback_foreground": True})], {"MAC_CONTROL_MODE": "background"})[1]
        self.assertEqual((res["isError"], payload(res)["blockedByMode"]), (True, "background"))

    def test_abort_blocks_input_and_capture_until_cleared(self):
        for age, active in ((0, True), (60, False), (-3600, False)):
            with tempfile.TemporaryDirectory() as td:
                flag = os.path.join(td, "antigravity-mac-control", "abort.flag")
                os.makedirs(os.path.dirname(flag))
                open(flag, "w").close()
                os.utime(flag, (time.time() - age,) * 2)
                reqs = [call("status"), call("batch", {"steps": [{"tool": "sleep", "args": {"ms": 1}}], "capture_after": {}}, 2), call("status", {"clear_abort": True}, 3)]
                if active:
                    reqs.insert(1, call("bg_input", {"action": "click", "app": "Finder", "x": 5, "y": 5}, 4))
                res = engine_rpc(reqs, {"XDG_CACHE_HOME": td, "MAC_CONTROL_MODE": "dry_run"})
                self.assertEqual([payload(res[i]).get("aborted", False) for i in (1, 2, 3)], [active, active, False], age)
                if active:
                    self.assertTrue(payload(res[4])["aborted"])
                    self.assertEqual(len(res[2]["content"]), 1)
                    self.assertFalse(os.path.exists(flag))

    def test_b17_b18_hud_renders_every_snapshot(self):
        binary = load_script_module("engine_hud", "hud.py").ensure_binary()
        with tempfile.TemporaryDirectory() as out:
            self.assertEqual(run([binary, "--snapshot", out]).returncode, 0)
            sizes = {f: os.path.getsize(os.path.join(out, f)) for f in os.listdir(out)}
        self.assertEqual(set(sizes), {f"{n}.png" for n in ("pill-click", "pill-hotkey", "pill-paste", "pill-done", "toast-keycaps", "toast-paste", "fx-scene")})
        self.assertGreater(min(sizes.values()), 1000)


if __name__ == "__main__":
    unittest.main()
