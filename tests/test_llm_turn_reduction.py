"""Tests and benchmarks for LLM turn-reduction upgrades:
- Compact AX line protocol (ax_tree format='lines') & token/byte reduction
- Ref-agnostic incremental UI diff (observe_diff)
- Mini-DSL batch control flow (smart_click, scroll_until, if_element, if_text, optional, fallback)
- Local grayscale NCC icon/template matcher (click_template & --eval template_match)
- Parameterized self-healing recipes (save_recipe, recipe + params, list/delete, path-traversal guard)
"""
import json
import os
import tempfile
import unittest

from tests.pbt_utils import HAS_ENGINE, call, engine_eval, engine_rpc, payload


@unittest.skipUnless(HAS_ENGINE, "needs macOS and swiftc")
class LlmTurnReductionTests(unittest.TestCase):
    def _iso_env(self, td, **extra):
        env = {
            "XDG_CACHE_HOME": td,
            "XDG_CONFIG_HOME": td,
            "MAC_CONTROL_HUD": "0",
            "MAC_CONTROL_BROKER": "1",
        }
        env.update(extra)
        return env

    def test_compact_ax_lines_and_ref_agnostic_diff(self):
        sample_nodes = [
            {"ref": "e1", "role": "AXButton", "title": "Save", "cx": 420, "cy": 310, "enabled": True, "focused": False},
            {"ref": "e2", "role": "AXTextField", "title": "Search", "value": "hello", "cx": 200, "cy": 80, "focused": True},
            {"ref": "e3", "role": "AXStaticText", "title": "Status Ready", "cx": 100, "cy": 500, "enabled": False},
        ]
        res = engine_eval([
            {"fn": "compact", "nodes": sample_nodes},
            {"fn": "ax_lines", "nodes": sample_nodes},
        ])
        json_size = len(json.dumps(res[0]))
        lines_size = len(json.dumps(res[1]))
        self.assertEqual(res[1][0], 'e1 Button "Save" @420,310')
        self.assertEqual(res[1][1], 'e2 TextField "Search" =hello @200,80 [focused]')
        self.assertEqual(res[1][2], 'e3 Text "Status Ready" @100,500 [disabled]')
        self.assertLess(lines_size, json_size * 0.65, f"Expected >35% byte savings: lines={lines_size}, json={json_size}")

        # Ref-agnostic diff: e1/e2 shift to e2/e3 when a new banner e1 appears; unchanged widgets must NOT be reported as added/removed!
        prev = ['e1 Button "Save" @420,310', 'e2 TextField "Search" =hello @200,80', 'e3 Button "Old" @10,10']
        cur = ['e1 Button "Dismiss" @300,20', 'e2 Button "Save" @420,310', 'e3 TextField "Search" =hello @200,80']
        diff = engine_eval([{"fn": "obs_diff", "prev": prev, "cur": cur, "strip_ref": True}])[0]
        self.assertEqual(diff["unchanged"], 2)
        self.assertEqual(diff["added"], ['e1 Button "Dismiss" @300,20'])
        self.assertEqual(diff["removed"], ['e3 Button "Old" @10,10'])

    def test_live_ax_tree_format_lines_is_much_smaller_than_json(self):
        with tempfile.TemporaryDirectory() as td:
            env = self._iso_env(td)
            res = engine_rpc([
                call("ax_tree", {"app": "Finder", "max_nodes": 40, "format": "json"}, 1),
                call("ax_tree", {"app": "Finder", "max_nodes": 40, "format": "lines"}, 2),
            ], env)
            j_out, l_out = payload(res[1]), payload(res[2])
            if not j_out.get("ok") or j_out.get("count", 0) == 0:
                self.skipTest("accessibility not permitted or Finder has 0 nodes")
            self.assertIn("nodes", j_out)
            self.assertIn("lines", l_out)
            self.assertNotIn("nodes", l_out)
            self.assertEqual(len(l_out["lines"]), j_out["count"])
            self.assertLess(len(json.dumps(l_out["lines"])), len(json.dumps(j_out["nodes"])) * 0.65)

    def test_template_match_exact_and_no_match(self):
        # Build a 64x48 textured gradient haystack with a distinctive 12x12 checkerboard icon at (37, 21)
        hw, hh, nw, nh = 64, 48, 12, 12
        hay = [((x * 3 + y * 5) % 90) + 40 for y in range(hh) for x in range(hw)]
        needle = [230 if ((x // 3 + y // 3) % 2 == 0) else 20 for y in range(nh) for x in range(nw)]
        tx, ty = 37, 21
        for y in range(nh):
            for x in range(nw):
                hay[(ty + y) * hw + (tx + x)] = needle[y * nw + x]
        # Slightly noisy needle (+5 luma shift) to prove NCC handles slight rendering drift
        needle_shifted = [min(255, v + 5) for v in needle]
        unmatched = [200 if x < 6 else 40 for y in range(nh) for x in range(nw)]
        res = engine_eval([
            {"fn": "template_match", "haystack": hay, "hw": hw, "hh": hh, "needle": needle_shifted, "nw": nw, "nh": nh, "min_score": 0.90},
            {"fn": "template_match", "haystack": hay, "hw": hw, "hh": hh, "needle": unmatched, "nw": nw, "nh": nh, "min_score": 0.92},
        ])
        self.assertTrue(res[0]["matched"])
        self.assertEqual((res[0]["x"], res[0]["y"]), (tx, ty))
        self.assertGreaterEqual(res[0]["score"], 0.98)
        self.assertFalse(res[1]["matched"])

    def test_batch_optional_fallback_and_conditional_branching(self):
        with tempfile.TemporaryDirectory() as td:
            env = self._iso_env(td, MAC_CONTROL_MODE="dry_run")
            steps = [
                # Step 0: fails, but optional=True -> batch continues!
                {"tool": "ax_action", "args": {"app": "NonExistentApp_XYZ_999", "query": "OK", "action": "press"}, "optional": True},
                # Step 1: fails, but has fallback sleep -> succeeds via fallback!
                {"tool": "ax_action", "args": {"app": "NonExistentApp_XYZ_999", "query": "Cancel", "action": "press"},
                 "fallback": {"tool": "sleep", "args": {"ms": 1}}},
                # Step 2: if_element missing -> takes else branch!
                {"tool": "if_element", "args": {
                    "app": "NonExistentApp_XYZ_999", "query": "Popup",
                    "then": [{"tool": "sleep", "args": {"ms": 10}}],
                    "else": [{"tool": "sleep", "args": {"ms": 2}}],
                }},
                # Step 3: scroll_until preview in dry_run
                {"tool": "scroll_until", "args": {"app": "Finder", "query": "Applications", "max_scrolls": 3}},
                # Step 4: click_template preview in dry_run
                {"tool": "click_template", "args": {"template": "nonexistent_icon"}},
            ]
            out = payload(engine_rpc([call("batch", {"steps": steps})], env)[1])
            self.assertTrue(out["ok"], out)
            self.assertEqual(out["completedSteps"], 5)
            self.assertTrue(out["results"][0].get("skippedOptional"))
            self.assertTrue(out["results"][1].get("usedFallback"))
            self.assertEqual(out["results"][1].get("fallbackTool"), "sleep")
            self.assertEqual(out["results"][2].get("branch"), "else")
            self.assertFalse(out["results"][2].get("matched"))
            self.assertTrue(out["results"][3].get("dryRun"))
            self.assertTrue(out["results"][4].get("dryRun"))

    def test_recipe_save_list_run_interpolate_delete_and_path_guard(self):
        with tempfile.TemporaryDirectory() as td:
            env = self._iso_env(td, MAC_CONTROL_MODE="dry_run")
            # Interpolation unit check
            interp = engine_eval([{
                "fn": "interpolate",
                "value": [{"tool": "bg_input", "args": {"app": "{{app}}", "action": "type", "text": "run {{target}}"}}],
                "params": {"app": "Terminal", "target": "smoke_test"},
            }])[0]
            self.assertEqual(interp[0]["args"]["app"], "Terminal")
            self.assertEqual(interp[0]["args"]["text"], "run smoke_test")

            # Live recipe lifecycle via batch tool
            res = engine_rpc([
                # Path traversal rejected
                call("batch", {"save_recipe": "../escape", "save_only": True, "steps": [{"tool": "sleep", "args": {"ms": 1}}]}, 1),
                # Valid save_only
                call("batch", {
                    "save_recipe": "demo_flow",
                    "recipe_description": "Parameterized demo",
                    "save_only": True,
                    "action_speed": "fast",
                    "steps": [
                        {"tool": "sleep", "args": {"ms": 1}},
                        {"tool": "scroll_until", "args": {"app": "{{app}}", "query": "{{item}}", "max_scrolls": 2}},
                    ],
                }, 2),
                # List recipes
                call("batch", {"recipe_action": "list"}, 3),
                # Run recipe with params
                call("batch", {"recipe": "demo_flow", "params": {"app": "Finder", "item": "Desktop"}}, 4),
                # Delete recipe
                call("batch", {"recipe_action": "delete", "recipe": "demo_flow"}, 5),
                # List again -> empty
                call("batch", {"recipe_action": "list"}, 6),
            ], env)

            self.assertTrue(res[1]["isError"])
            self.assertEqual(payload(res[2])["savedRecipe"], "demo_flow")
            self.assertEqual(payload(res[3])["count"], 1)
            self.assertEqual(payload(res[3])["recipes"][0]["name"], "demo_flow")
            run_out = payload(res[4])
            self.assertTrue(run_out["ok"], run_out)
            self.assertEqual(run_out["recipe"], "demo_flow")
            self.assertEqual(run_out["results"][1]["query"], "Desktop")
            self.assertTrue(payload(res[5])["ok"])
            self.assertEqual(payload(res[6])["count"], 0)

    def test_remote_scancode_mapping_covers_all_printable_ascii_and_detects_remote_apps(self):
        all_ascii = "".join(chr(c) for c in range(0x20, 0x7F)) + "\n\t"
        shell_cmd = 'grep -rn "ERROR" build/run_01.log | tail -n 20 > /tmp/out.txt; echo $?'
        res = engine_eval([
            {"fn": "scancode", "text": all_ascii},
            {"fn": "scancode", "text": shell_cmd},
            {"fn": "scancode", "text": "中文输入"},
            {"fn": "is_remote_desktop", "app": "VNC Viewer"},
            {"fn": "is_remote_desktop", "app": "Finder"},
            {"fn": "is_remote_desktop", "app": "CustomPortalApp"},
        ])
        self.assertEqual(len(res[0]), len(all_ascii), "Every printable ASCII char + newline/tab must map to a hardware scancode")
        self.assertEqual(len(res[1]), len(shell_cmd))
        # Verify shifted shell symbols: '"' (kc=39, sh=True), '|' (kc=42, sh=True), '>' (kc=47, sh=True), '$' (kc=21, sh=True)
        by_char = {ch: entry for ch, entry in zip(shell_cmd, res[1])}
        self.assertEqual((by_char['"']["kc"], by_char['"']["sh"]), (39, True))
        self.assertEqual((by_char['|']["kc"], by_char['|']["sh"]), (42, True))
        self.assertEqual((by_char['>']["kc"], by_char['>']["sh"]), (47, True))
        self.assertEqual((by_char['$']["kc"], by_char['$']["sh"]), (21, True))
        self.assertEqual((by_char['-']["kc"], by_char['-']["sh"]), (27, False))
        self.assertEqual((by_char['_']["kc"], by_char['_']["sh"]), (27, True))
        self.assertIsNone(res[2], "Non-ASCII text must return nil so caller uses paste/unicode")
        self.assertTrue(res[3])
        self.assertFalse(res[4])
        self.assertFalse(res[5])

        # Verify custom remote-desktop app registration via MAC_CONTROL_REMOTE_APPS & remote-apps.json
        with tempfile.TemporaryDirectory() as td:
            cfg_dir = os.path.join(td, "antigravity-mac-control")
            os.makedirs(cfg_dir, exist_ok=True)
            with open(os.path.join(cfg_dir, "remote-apps.json"), "w", encoding="utf-8") as f:
                json.dump({"apps": ["CustomPortalApp"]}, f)
            custom_res = engine_eval(
                [{"fn": "is_remote_desktop", "app": "CustomPortalApp"}, {"fn": "is_remote_desktop", "app": "EnvRemoteApp"}],
                env={"XDG_CONFIG_HOME": td, "MAC_CONTROL_REMOTE_APPS": "EnvRemoteApp"},
            )
            self.assertEqual(custom_res, [True, True])


if __name__ == "__main__":
    unittest.main()
