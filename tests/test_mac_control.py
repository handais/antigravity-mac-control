"""Automated unit tests for the Antigravity mac-control plugin."""

import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile

PLUGIN_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS_DIR = os.path.join(PLUGIN_ROOT, "scripts")


def load_script_module(name, filename):
    path = os.path.join(SCRIPTS_DIR, filename)
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class TestPluginManifestAndStructure(unittest.TestCase):
    def test_plugin_json_meets_official_spec(self):
        with open(os.path.join(PLUGIN_ROOT, "plugin.json"), encoding="utf-8") as f:
            manifest = json.load(f)

        self.assertEqual(manifest.get("$schema"), "https://antigravity.google/schemas/v1/plugin.json")
        self.assertRegex(manifest.get("name", ""), r"^[a-z0-9]+(-[a-z0-9]+)*$")
        self.assertTrue(manifest.get("displayName"))
        self.assertTrue(manifest.get("description"))
        self.assertRegex(manifest.get("version", ""), r"^\d+\.\d+\.\d+")
        self.assertEqual(manifest.get("license"), "MIT")
        self.assertIsInstance(manifest.get("keywords"), list)
        self.assertGreater(len(manifest["keywords"]), 0)

        prompts = manifest.get("suggestedPrompts", [])
        self.assertIsInstance(prompts, list)
        self.assertLessEqual(len(prompts), 3)

        logo_rel = manifest.get("logo", "")
        self.assertTrue(logo_rel)
        self.assertTrue(os.path.isfile(os.path.join(PLUGIN_ROOT, logo_rel)))

    def test_mcp_and_hooks_config(self):
        with open(os.path.join(PLUGIN_ROOT, "mcp_config.json"), encoding="utf-8") as f:
            mcp = json.load(f)
        self.assertIn("peekaboo", mcp.get("mcpServers", {}))
        args = mcp["mcpServers"]["peekaboo"].get("args", [])
        self.assertTrue(any("${PLUGIN_ROOT}/scripts/" in a for a in args))

        with open(os.path.join(PLUGIN_ROOT, "hooks.json"), encoding="utf-8") as f:
            hooks = json.load(f)
        self.assertIn("mac-control-modifier-guard", hooks)
        self.assertIn("mac-control-hud-observer", hooks)
        stop_handlers = hooks["mac-control-modifier-guard"]["Stop"]
        self.assertTrue(
            all(
                h["command"].startswith(("python3 ./scripts/", "/bin/sh ./scripts/"))
                for h in stop_handlers
            )
        )

    def test_skill_frontmatter_and_executable_bits(self):
        skill_path = os.path.join(PLUGIN_ROOT, "skills", "mac-control", "SKILL.md")
        with open(skill_path, encoding="utf-8") as f:
            content = f.read()
        m = re.match(r"^---\n(.*?)\n---", content, re.S)
        self.assertIsNotNone(m)
        self.assertIn("name: mac-control", m.group(1))
        self.assertTrue(os.path.isfile(os.path.join(PLUGIN_ROOT, "rules", "AGENTS.md")))

        for fn in os.listdir(SCRIPTS_DIR):
            if fn.endswith((".sh", ".py")):
                mode = os.stat(os.path.join(SCRIPTS_DIR, fn)).st_mode
                self.assertTrue(mode & stat.S_IXUSR, f"Script not executable: {fn}")

    def test_capture_script_syntax_and_flags(self):
        cap = os.path.join(SCRIPTS_DIR, "capture.sh")
        syn = subprocess.run(["sh", "-n", cap], capture_output=True, text=True)
        self.assertEqual(syn.returncode, 0, syn.stderr)
        hlp = subprocess.run([cap, "--help"], capture_output=True, text=True)
        self.assertEqual(hlp.returncode, 2)
        self.assertIn("--raw", hlp.stderr)


class TestHudHelpersAndPrivacy(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.hud = load_script_module("mac_control_hud", "hud.py")

    def test_parse_coords_and_hotkeys(self):
        self.assertEqual(self.hud.parse_coords("1045,856"), (1045.0, 856.0))
        self.assertEqual(self.hud.parse_coords(" -12.5 , 340 "), (-12.5, 340.0))
        self.assertIsNone(self.hud.parse_coords([120, 340]))
        self.assertIsNone(self.hud.parse_coords("invalid"))

        caps = self.hud.format_hotkey_keycaps("cmd,shift,v")
        self.assertEqual(caps, ["⌘", "⇧", "V"])

        coords = self.hud.extract_coords_from_text("Clicked at (697, 856)")
        self.assertEqual(coords, (697.0, 856.0))

    def test_paste_type_set_value_redact_secrets(self):
        secret = "SUPER_SECRET_TOKEN_12345"
        for tool, args in (
            ("paste", {"text": secret, "app": "Obsidian"}),
            ("type", {"text": secret}),
            ("set_value", {"value": secret}),
        ):
            ev = self.hud.format_peekaboo_event(tool, args)
            serialized = json.dumps(ev, ensure_ascii=False)
            self.assertNotIn(secret, serialized)
            self.assertIn(str(len(secret)), serialized)


class TestMcpProxyFraming(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.proxy = load_script_module("peekaboo_mcp_proxy", "peekaboo-mcp-proxy.py")

    def _read_frames_from_bytes(self, raw_bytes):
        r_fd, w_fd = os.pipe()
        try:
            os.write(w_fd, raw_bytes)
            os.close(w_fd)
            w_fd = None
            with os.fdopen(r_fd, "rb", buffering=0) as stream:
                reader = self.proxy.FrameReader(stream)
                frames = []
                while True:
                    raw, body = reader.next_frame()
                    if raw is None:
                        break
                    frames.append((raw, body))
                return frames
        finally:
            if w_fd is not None:
                os.close(w_fd)

    def test_content_length_and_ndjson_frames(self):
        msg1 = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).encode("utf-8")
        msg2 = json.dumps({"jsonrpc": "2.0", "id": 2, "method": "ping"}).encode("utf-8")
        stream_bytes = (
            f"Content-Length: {len(msg1)}\r\n\r\n".encode("ascii")
            + msg1
            + msg2
            + b"\n"
        )
        frames = self._read_frames_from_bytes(stream_bytes)
        self.assertEqual(len(frames), 2)
        self.assertEqual(self.proxy.safe_json(frames[0][1])["id"], 1)
        self.assertEqual(self.proxy.safe_json(frames[1][1])["id"], 2)


class TestHooksAndModifiers(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.hook = load_script_module("hud_command_hook", "hud-command-hook.py")
        cls.reset = load_script_module("reset_modifiers", "reset-modifiers.py")

    def test_detect_desktop_command(self):
        self.assertIsNotNone(self.hook._detect_desktop_command('open -a "Obsidian"'))
        self.assertIsNotNone(
            self.hook._detect_desktop_command("/Applications/Obsidian.app/Contents/MacOS/obsidian-cli version")
        )
        self.assertIsNotNone(self.hook._detect_desktop_command("peekaboo click --coords 10,20"))
        self.assertIsNone(self.hook._detect_desktop_command("git status"))
        self.assertIsNone(self.hook._detect_desktop_command("./scripts/capture.sh /tmp/a.png"))
        self.assertIsNone(self.hook._detect_desktop_command("python3 ./scripts/hud.py demo"))

    def test_hud_command_hook_emits_no_stdout(self):
        env = os.environ.copy()
        env["MAC_CONTROL_HUD"] = "0"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        payload = json.dumps({"tool_input": {"CommandLine": 'open -a "Obsidian"'}})
        res = subprocess.run(
            [sys.executable, os.path.join(SCRIPTS_DIR, "hud-command-hook.py")],
            input=payload,
            text=True,
            capture_output=True,
            env=env,
        )
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout, "")

    def test_stuck_keycodes_logic(self):
        clean = {"cmd": False, "shift": False, "ctrl": False, "opt": False}
        self.assertEqual(self.reset.stuck_keycodes(clean, force=False), [])
        self.assertEqual(len(self.reset.stuck_keycodes(clean, force=True)), 8)

        stuck_cmd = {"cmd": True, "shift": False, "ctrl": False, "opt": False}
        self.assertEqual(self.reset.stuck_keycodes(stuck_cmd, force=False), [55, 54])


class TestPackaging(unittest.TestCase):
    def test_package_script_builds_clean_zip(self):
        with tempfile.TemporaryDirectory() as tmpdir:
            out_zip = os.path.join(tmpdir, "mac-control-test.zip")
            env = os.environ.copy()
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            res = subprocess.run(
                [os.path.join(SCRIPTS_DIR, "package.sh"), out_zip],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertTrue(os.path.isfile(out_zip))

            with zipfile.ZipFile(out_zip) as z:
                names = z.namelist()
            self.assertIn("plugin.json", names)
            self.assertIn("assets/logo.svg", names)
            self.assertIn("hooks.json", names)
            self.assertIn("mcp_config.json", names)
            self.assertIn("skills/mac-control/SKILL.md", names)
            for excluded in (
                ".git/",
                ".github/",
                "tests/",
                "__pycache__",
                ".DS_Store",
                "hero-banner.svg",
                "architecture-flow.svg",
            ):
                self.assertFalse(any(excluded in n for n in names), f"Unexpected entry containing {excluded}")


if __name__ == "__main__":
    unittest.main()
