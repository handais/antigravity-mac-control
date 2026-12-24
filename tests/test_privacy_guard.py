"""Repository-wide privacy and credential guard tests for mac-control."""

import json
import os
import re
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP_DIRS = {".git", "__pycache__", "dist"}
BINARY_EXTS = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".zip", ".svg", ".ico", ".pdf", ".db", ".pyc"}

PLACEHOLDER_HOME_NAMES = {
    "test", "demo", "user", "username", "yourname", "you", "me", "name",
    "alice", "bob", "example", "foo", "bar", "myuser", "runner", "runneradmin",
    "ubuntu", "admin", "administrator", "xxx", "dev", "ci", "user1", "u",
}

HOME_PATTERNS = [
    re.compile(r"/" + r"Users/([A-Za-z0-9._-]+)"),
    re.compile(r"/" + r"home/([A-Za-z0-9._-]+)"),
    re.compile(r"C:\\" + r"Users\\([A-Za-z0-9._-]+)", re.IGNORECASE),
]

SECRET_RULES = [
    ("secret-token", re.compile(r"\b(?:" + r"ghp_[A-Za-z0-9]{20,}|github_" + r"pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16})\b")),
    ("private-key", re.compile(r"BEGIN [A-Z ]*" + r"PRIVATE KEY")),
    ("feishu-hex-id", re.compile(r"\b(?:" + r"cli_[0-9a-f]{12,}|" + r"ou_[0-9a-f]{16,}|" + r"oc_[0-9a-f]{16,}|" + r"om_[0-9a-f]{16,})\b")),
    ("work-env-leak", re.compile(r"\b(?:" + r"et" + r"x|" + r"turbo" + r"x|" + r"fs" + r"db|" + r"sim" + r"wave|" + r"uvm" + r"_error)\b", re.IGNORECASE)),
]

FORBIDDEN_RUNTIME_FILES = ("hud.json", ".env", ".env.local", "hud.sock", "hud.pid")


class TestPrivacyGuard(unittest.TestCase):
    def test_no_personal_paths_ids_or_secrets_in_repo(self):
        local_user = os.path.basename(os.path.expanduser("~")).lower()
        findings = []

        for base in (REPO_ROOT, os.path.join(REPO_ROOT, "scripts")):
            for fn in FORBIDDEN_RUNTIME_FILES:
                target = os.path.join(base, fn)
                if os.path.exists(target):
                    findings.append(f"{os.path.relpath(target, REPO_ROOT)}: forbidden runtime/secret file inside repository")

        for root, dirs, files in os.walk(REPO_ROOT):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            for fn in files:
                if os.path.splitext(fn)[1].lower() in BINARY_EXTS:
                    continue
                fp = os.path.join(root, fn)
                rel = os.path.relpath(fp, REPO_ROOT)
                with open(fp, "r", encoding="utf-8", errors="ignore") as f:
                    for lineno, line in enumerate(f, 1):
                        for pat in HOME_PATTERNS:
                            for m in pat.finditer(line):
                                user = m.group(1).lower()
                                if user not in PLACEHOLDER_HOME_NAMES or (local_user and local_user not in PLACEHOLDER_HOME_NAMES and user == local_user):
                                    findings.append(f"{rel}:{lineno} [home-path] {m.group(0)}")
                        for rname, pat in SECRET_RULES:
                            if pat.search(line):
                                findings.append(f"{rel}:{lineno} [{rname}]")

        self.assertEqual(findings, [], "Privacy/credential leaks detected:\n" + "\n".join(findings))

    def test_mcp_prefix_within_tool_budget(self):
        with open(os.path.join(REPO_ROOT, "plugin.json"), encoding="utf-8") as f:
            plugin_name = json.load(f)["name"]
        with open(os.path.join(REPO_ROOT, "mcp_config.json"), encoding="utf-8") as f:
            servers = json.load(f).get("mcpServers", {})
        for server_name in servers:
            prefix = f"mcp_{plugin_name}_{server_name}_"
            self.assertLessEqual(len(prefix), 38, f"MCP prefix too long ({len(prefix)}): {prefix}")


if __name__ == "__main__":
    unittest.main()
