"""Manifest, packaging, diagnostics and source-level safety checks."""
import json
import os
import re
import sys
import tempfile
import unittest
import zipfile
from unittest import mock

from tests.pbt_utils import ROOT, SCRIPTS_DIR, load_script_module, read, run, script

manifest = lambda name: json.loads(read(os.path.join(ROOT, name)))


class Plugin(unittest.TestCase):
    def test_manifest_meets_the_spec(self):
        m = manifest("plugin.json")
        self.assertEqual((m["$schema"], m["license"]), ("https://antigravity.google/schemas/v1/plugin.json", "MIT"))
        self.assertRegex(m["name"], r"^[a-z0-9]+(-[a-z0-9]+)*$")
        self.assertRegex(m["version"], r"^\d+\.\d+\.\d+")
        self.assertTrue(m["displayName"] and m["description"] and m["keywords"])
        self.assertLessEqual(len(m["suggestedPrompts"]), 3)
        self.assertTrue(os.path.isfile(os.path.join(ROOT, m["logo"])))

    def test_every_configured_script_exists_and_is_executable(self):
        text = read(os.path.join(ROOT, "hooks.json")) + read(os.path.join(ROOT, "mcp_config.json"))
        self.assertEqual(set(manifest("hooks.json")), {"mac-control-modifier-guard", "mac-control-hud-observer"})
        self.assertEqual(set(manifest("mcp_config.json")["mcpServers"]), {"peekaboo", "native"})
        wrappers = set(re.findall(r"scripts/([\w.-]+)", text))
        checked = load_script_module("doctor", "doctor.py").check_mcp_wrappers()
        self.assertEqual(checked, {w: True for w in wrappers})
        for name in os.listdir(SCRIPTS_DIR):
            if name.endswith((".sh", ".py")):
                self.assertTrue(os.access(script(name), os.X_OK), name)

    def test_skill_and_rules_document_delegation(self):
        skill, rules = read(os.path.join(ROOT, "skills/mac-control/SKILL.md")), read(os.path.join(ROOT, "rules/AGENTS.md"))
        self.assertRegex(skill, r"^---\n(?:.*\n)*?name: mac-control\n")
        for text in (skill, rules):
            self.assertIn("Gemini Helium (Low)", text)
            self.assertIn("invoke_subagent", text)

    def test_docs_and_rules_have_no_stale_or_conflicting_guidance(self):
        ver = manifest("plugin.json")["version"]
        rules = read(os.path.join(ROOT, "rules/AGENTS.md"))
        skill = read(os.path.join(ROOT, "skills/mac-control/SKILL.md"))
        routing = read(os.path.join(ROOT, "skills/mac-control/references/model-routing.md"))
        tier0 = read(os.path.join(ROOT, "skills/mac-control/references/tier0-bypass-cheatsheet.md"))
        eng = read(script("native", "MacControlEngine.swift"))

        # Version consistency across manifest, Swift serverInfo, and model-routing guide
        self.assertIn(f'"version": "{ver}"', eng)
        self.assertIn(f"v{ver}", routing)

        # No stale mandatory reset-modifiers.py rule after MCP calls
        for stale in ("Mandatory After GUI Input", "run it explicitly after any foreground GUI input batch", "4-slot multi-stream"):
            self.assertNotIn(stale, skill, f"Stale guidance still present in SKILL.md: {stale}")
        for doc_name, text in (("AGENTS.md", rules), ("SKILL.md", skill)):
            self.assertIn("reset-modifiers.py", text, doc_name)
            self.assertRegex(text, r"(?:do NOT|never)\s+(?:waste|spend)\s+an\s+extra.*reset-modifiers\.py", doc_name)

        # Remote-desktop fast native scancode path + subagent reuse documented consistently
        for doc_name, text in (("AGENTS.md", rules), ("SKILL.md", skill), ("model-routing.md", routing)):
            self.assertIn("key_mode", text, doc_name)
            self.assertIn("send_message", text, doc_name)
            self.assertIn("Fast Desktop Operator", text, doc_name)

        # No contradictory Google Chrome osascript example when SKILL.md warns against it
        self.assertNotIn('tell application "Google Chrome"', tier0)

    def test_package_contains_only_runtime_files(self):
        with tempfile.TemporaryDirectory() as td:
            out = os.path.join(td, "p.zip")
            self.assertEqual(run([script("package.sh"), out]).returncode, 0)
            with zipfile.ZipFile(out) as z:
                names = set(z.namelist())
        self.assertLessEqual({"plugin.json", "assets/logo.svg", "hooks.json", "mcp_config.json", "skills/mac-control/SKILL.md"}, names)
        self.assertFalse([n for n in names if re.search(r"\.git/|\.github|tests/|__pycache__|\.DS_Store|hero-banner|architecture-flow", n)])

    def test_doctor_reports_permission_errors(self):
        doctor = load_script_module("doctor2", "doctor.py")
        with mock.patch.object(doctor.subprocess, "run", return_value=mock.Mock(returncode=1, stdout="", stderr="TCC timeout")):
            self.assertEqual(doctor.check_peekaboo_permissions("/usr/bin/true"), ({}, "TCC timeout"))
        self.assertEqual(json.loads(run([script("run-native-mcp.sh"), "--print-config"]).stdout), json.loads(run([sys.executable, script("doctor.py"), "--print-config"]).stdout))

    def test_capture_cli(self):
        usage = run([script("capture.sh"), "--help"])
        self.assertEqual(usage.returncode, 2)
        for flag in ("--jpeg", "--quality", "--raw"):
            self.assertIn(flag, usage.stderr)
        if sys.platform == "darwin":
            with tempfile.TemporaryDirectory() as td:
                res = run([script("capture.sh"), "--jpeg", "--quality", "75", os.path.join(td, "x.jpg")])
                if res.returncode == 0:  # screen recording permitted
                    meta = json.loads(res.stdout)
                    self.assertEqual((meta["ok"], meta["format"], meta["sizeBytes"] > 1000, meta["logicalWidth"] > 0), (True, "jpeg", True, True))

    def test_source_level_safety_properties(self):
        eng, hud, cap = read(script("native", "MacControlEngine.swift")), read(script("hud", "MacControlHUD.swift")), read(script("capture.sh"))
        self.assertNotRegex(cap, r"python3.*screencapture")  # keeps the screen-recording permission attributed to the terminal
        self.assertIn("peekaboo list (item_type: application_windows)", cap)
        for needle in ("kAXHelpAttribute", "AXUIElementCopyElementAtPosition", 'at.subrole == "AXSecureTextField"', 'n.subrole == "AXSecureTextField"', "resetLocked(bumpGen: true)", "checkDestructiveKey(pid: tPid"):
            self.assertIn(needle, eng)
        for needle in ("flashWork?.cancel()", "maxActiveFx = 12", 'source: "interrupted"', "rename(tmp, dest)", "ev.quiet != true && isFxVisible"):
            self.assertIn(needle, hud)


if __name__ == "__main__":
    unittest.main()
