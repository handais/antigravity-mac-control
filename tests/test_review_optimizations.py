"""Regression tests for P0/P1/P2 review optimizations in mac-control."""

import json
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from tests.pbt_utils import SCRIPTS_DIR, load_script_module


class TestCaptureAndDoctorOptimizations(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.capture_sh = os.path.join(SCRIPTS_DIR, "capture.sh")
        cls.doctor = load_script_module("rev_doctor", "doctor.py")

    def _source_capture_fn(self, body, env=None):
        script = f'sed -n "1,/^WINDOW_APP=/p" "{self.capture_sh}" | sed "$d" > "$TMP_LIB"\n. "$TMP_LIB"\n{body}'
        with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False) as tf:
            lib_path = tf.name
        try:
            merged = os.environ.copy()
            if env:
                merged.update(env)
            merged["TMP_LIB"] = lib_path
            return subprocess.run(["/bin/sh", "-c", script], capture_output=True, text=True, env=merged)
        finally:
            if os.path.exists(lib_path):
                os.unlink(lib_path)

    def test_find_app_window_id_skips_zero_and_minimized_prefers_main(self):
        with tempfile.TemporaryDirectory() as td:
            fake_pboo = os.path.join(td, "peekaboo")
            payload = {
                "data": {
                    "windows": [
                        {"window_id": 0, "isMainWindow": False, "bounds": [[0, 0], [0, 0]]},
                        {"window_id": 2001, "isMainWindow": True, "isMinimized": True, "bounds": [[0, 0], [800, 600]]},
                        {"window_id": 2002, "isMainWindow": False, "isOnScreen": True, "bounds": [[0, 0], [500, 500]]},
                        {"window_id": 14709, "isMainWindow": True, "isOnScreen": True, "bounds": [[10, 10], [400, 300]]},
                    ]
                }
            }
            with open(fake_pboo, "w", encoding="utf-8") as f:
                f.write(f"#!/bin/sh\ncat <<'JSON'\n{json.dumps(payload)}\nJSON\n")
            os.chmod(fake_pboo, 0o755)

            res = self._source_capture_fn(
                'find_app_window_id "Antigravity"',
                env={"PATH": f"{td}:{os.environ.get('PATH', '')}"},
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), "14709")

    def test_display_size_cache_invalidates_on_resolution_or_display_change(self):
        with tempfile.TemporaryDirectory() as td:
            cdir = os.path.join(td, "antigravity-mac-control")
            os.makedirs(cdir, mode=0o700)
            now_ts = int(time.time())
            with open(os.path.join(cdir, "display-size.cache"), "w", encoding="utf-8") as f:
                f.write(f"{now_ts} 1 3840 2160 1920 1080\n")

            hit = self._source_capture_fn("get_cached_logical_display_size 3840 2160 1", env={"XDG_CACHE_HOME": td})
            self.assertEqual(hit.returncode, 0)
            self.assertEqual(hit.stdout.strip(), "1920 1080")

            # Switched to 3024x1964 display: even though 3024 > 1920, cache must miss & rewrite
            miss = self._source_capture_fn("get_cached_logical_display_size 3024 1964 1", env={"XDG_CACHE_HOME": td})
            self.assertEqual(miss.returncode, 0)
            with open(os.path.join(cdir, "display-size.cache"), "r", encoding="utf-8") as f:
                cached_line = f.read().strip()
            self.assertIn(" 1 3024 1964 ", f" {cached_line} ")

    def test_capture_hint_mentions_peekaboo_list_not_window_list(self):
        with open(self.capture_sh, encoding="utf-8") as f:
            src = f.read()
        self.assertNotIn("peekaboo window list", src)
        self.assertIn("peekaboo list (item_type: application_windows)", src)

    def test_doctor_permissions_error_handling(self):
        with mock.patch.object(self.doctor.subprocess, "run") as m_run:
            m_run.return_value = mock.Mock(returncode=1, stdout="", stderr="TCC timeout")
            perms, err = self.doctor.check_peekaboo_permissions("/usr/bin/true")
            self.assertEqual(perms, {})
            self.assertIn("TCC timeout", err)


class TestProxyAndHudOptimizations(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.proxy = load_script_module("rev_proxy", "peekaboo-mcp-proxy.py")
        cls.hud = load_script_module("rev_hud", "hud.py")
        cls.hook = load_script_module("rev_hook", "hud-command-hook.py")
        cls.reset = load_script_module("rev_reset", "reset-modifiers.py")

    def test_frame_reader_lf_before_crlf_precedence(self):
        body1 = json.dumps({"jsonrpc": "2.0", "id": 1, "note": "first"}).encode("utf-8")
        body2 = json.dumps({"jsonrpc": "2.0", "id": 2, "note": "second"}).encode("utf-8")
        wire = (
            f"Content-Length: {len(body1)}\n\n".encode("ascii")
            + body1
            + f"Content-Length: {len(body2)}\r\n\r\n".encode("ascii")
            + body2
        )
        r_fd, w_fd = os.pipe()
        os.write(w_fd, wire)
        os.close(w_fd)
        with os.fdopen(r_fd, "rb", buffering=0) as f:
            rdr = self.proxy.FrameReader(f)
            _, b1 = rdr.next_frame()
            _, b2 = rdr.next_frame()
            raw3, _ = rdr.next_frame()
        self.assertEqual(self.proxy.safe_json(b1)["id"], 1)
        self.assertEqual(self.proxy.safe_json(b2)["id"], 2)
        self.assertIsNone(raw3)

    def test_see_and_image_read_app_target(self):
        ev_see = self.hud.format_peekaboo_event("see", {"app_target": "Obsidian"})
        self.assertEqual(ev_see["event"], "capture_flash")
        self.assertEqual(ev_see["detail"], "Obsidian")
        ev_img = self.hud.format_peekaboo_event("image", {"app_target": "Safari"})
        self.assertEqual(ev_img["detail"], "Safari")

    def test_sun_path_fallback_and_0700_permissions(self):
        with tempfile.TemporaryDirectory() as td:
            long_cache = os.path.join(td, "x" * 95, "antigravity-mac-control")
            resolved = self.hud._resolve_socket_dir(long_cache)
            self.assertLess(len(os.path.join(resolved, "hud.sock").encode("utf-8")), 100)
            self.assertEqual(stat.S_IMODE(os.stat(resolved).st_mode), 0o700)

    def test_send_raw_event_nonblocking_start_and_thread_safety(self):
        old_sock, old_env = self.hud.SOCKET_PATH, os.environ.get("MAC_CONTROL_HUD")
        try:
            with tempfile.TemporaryDirectory() as td:
                os.environ["MAC_CONTROL_HUD"] = "1"
                self.hud.SOCKET_PATH = os.path.join(td, "missing.sock")
                with mock.patch.object(self.hud, "_spawn_daemon_async") as m_spawn:
                    t0 = time.monotonic()
                    ok = self.hud.send_raw_event({"event": "action", "title": "test"}, start_if_needed=True, block_on_start=False)
                    elapsed = time.monotonic() - t0
                    self.assertFalse(ok)
                    self.assertLess(elapsed, 0.25)
                    if sys.platform == "darwin":
                        m_spawn.assert_called_once()

                # Concurrent _sendto_socket calls against live DGRAM server
                if sys.platform == "darwin":
                    live_sock = os.path.join(td, "live.sock")
                    self.hud.SOCKET_PATH = live_sock
                    srv = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
                    srv.bind(live_sock)
                    errs = []

                    def worker(idx):
                        try:
                            for j in range(15):
                                self.hud.send_raw_event({"event": "action", "title": f"w{idx}-{j}"}, start_if_needed=False)
                        except Exception as exc:
                            errs.append(exc)

                    threads = [threading.Thread(target=worker, args=(i,)) for i in range(4)]
                    for t in threads:
                        t.start()
                    for t in threads:
                        t.join(timeout=2.0)
                    srv.close()
                    with self.hud._SOCK_LOCK:
                        if self.hud._DGRAM_SOCK is not None:
                            self.hud._DGRAM_SOCK.close()
                            self.hud._DGRAM_SOCK = None
                    self.assertEqual(errs, [])
        finally:
            self.hud.SOCKET_PATH = old_sock
            if old_env is None:
                os.environ.pop("MAC_CONTROL_HUD", None)
            else:
                os.environ["MAC_CONTROL_HUD"] = old_env

    def test_proxy_sigterm_terminates_child(self):
        with tempfile.TemporaryDirectory() as td:
            fake_bin = os.path.join(td, "fake-pboo")
            pid_file = os.path.join(td, "child.pid")
            with open(fake_bin, "w", encoding="utf-8") as f:
                f.write(f"#!/usr/bin/env python3\nimport os, time\nopen({pid_file!r}, 'w').write(str(os.getpid()))\nwhile True:\n  time.sleep(0.2)\n")
            os.chmod(fake_bin, 0o755)

            env = os.environ.copy()
            env["MAC_CONTROL_HUD"] = "0"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            proxy_proc = subprocess.Popen(
                [sys.executable, os.path.join(SCRIPTS_DIR, "peekaboo-mcp-proxy.py"), fake_bin],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
            )
            deadline = time.monotonic() + 3.0
            child_pid = None
            try:
                while time.monotonic() < deadline:
                    if os.path.isfile(pid_file):
                        with open(pid_file, encoding="utf-8") as pf:
                            raw = pf.read().strip()
                        if raw.isdigit():
                            child_pid = int(raw)
                            break
                    time.sleep(0.03)
                self.assertIsNotNone(child_pid)
                proxy_proc.terminate()
                proxy_proc.wait(timeout=3.0)
                time.sleep(0.15)
                with self.assertRaises(ProcessLookupError):
                    os.kill(child_pid, 0)
            finally:
                for stream in (proxy_proc.stdin, proxy_proc.stdout, proxy_proc.stderr):
                    if stream is not None:
                        try:
                            stream.close()
                        except Exception:
                            pass

    def test_hook_ignores_readonly_and_mentions_in_strings(self):
        for cmd in (
            'grep "obsidian-cli" README.md',
            'cat scripts/reset-modifiers.py',
            'git commit -m "fix obsidian-cli and reset-modifiers.py"',
            "peekaboo --version",
            "peekaboo permissions status --json",
            "peekaboo list windows --app Finder --json",
            "python3 ./scripts/reset-modifiers.py --check",
        ):
            self.assertIsNone(self.hook._detect_desktop_command(cmd), f"False positive on: {cmd}")

        self.assertIsNotNone(self.hook._detect_desktop_command("VAR=1 obsidian-cli daily"))
        self.assertIsNotNone(self.hook._detect_desktop_command("python3 ./scripts/reset-modifiers.py"))
        self.assertIsNotNone(self.hook._detect_desktop_command("echo hi && peekaboo click --coords 10,10"))

    def test_stop_modifier_guard_gates_on_activity_and_continuation(self):
        with tempfile.TemporaryDirectory() as td:
            env = os.environ.copy()
            env["XDG_CACHE_HOME"] = td
            env["MAC_CONTROL_HUD"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"

            # Without activity marker, guard exits cleanly with {}\n and does NOT wake HUD
            res1 = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "stop-modifier-guard.py")],
                input=json.dumps({"fullyIdle": True}),
                text=True, capture_output=True, env=env,
            )
            self.assertEqual(res1.returncode, 0)
            self.assertEqual(res1.stdout, "{}\n")

            # With continuationActive=True, marker is NOT consumed
            cdir = os.path.join(td, "antigravity-mac-control")
            os.makedirs(cdir, mode=0o700, exist_ok=True)
            marker = os.path.join(cdir, "last-gui-activity")
            with open(marker, "w", encoding="utf-8"):
                pass
            res2 = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "stop-modifier-guard.py")],
                input=json.dumps({"continuationActive": True}),
                text=True, capture_output=True, env=env,
            )
            self.assertEqual(res2.returncode, 0)
            self.assertTrue(os.path.exists(marker))

            # Clean idle stop consumes marker
            res3 = subprocess.run(
                [sys.executable, os.path.join(SCRIPTS_DIR, "stop-modifier-guard.py")],
                input=json.dumps({"fullyIdle": True}),
                text=True, capture_output=True, env=env,
            )
            self.assertEqual(res3.returncode, 0)
            self.assertFalse(os.path.exists(marker))

    def test_reset_modifiers_check_and_reset_mocked(self):
        states = [
            (0x100000, {"cmd": True, "shift": False, "ctrl": False, "opt": False}),
            (0x0, {"cmd": False, "shift": False, "ctrl": False, "opt": False}),
            (0x0, {"cmd": False, "shift": False, "ctrl": False, "opt": False}),
        ]
        posted = []
        with mock.patch.object(self.reset, "read_modifier_state", side_effect=states), \
             mock.patch.object(self.reset, "post_key", side_effect=lambda kc, down: posted.append((kc, down))), \
             mock.patch.object(self.reset.time, "sleep"):
            res = self.reset.check_and_reset(check_only=False, force=False)
        self.assertTrue(res["ok"])
        self.assertEqual(posted, [(55, False), (54, False)])


if __name__ == "__main__":
    unittest.main()
