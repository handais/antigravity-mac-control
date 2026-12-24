"""One property per bug that was ever fixed in mac-control. Names state what must stay true."""
import json
import os
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from tests.pbt_utils import (HAS_ENGINE, SCRIPTS_DIR, call, engine, engine_eval, engine_rpc, fake_bin, forall, forwarded_by_proxy,
                             load_script_module, payload, pipe_of, rand_ascii, rand_unicode, read, run, script)

hud = load_script_module("hud", "hud.py")
proxy = load_script_module("proxy", "peekaboo-mcp-proxy.py")
hook = load_script_module("hook", "hud-command-hook.py")
reset = load_script_module("reset", "reset-modifiers.py")
guard = load_script_module("guard", "stop-modifier-guard.py")
CAPTURE = script("capture.sh")
needs_engine = unittest.skipUnless(HAS_ENGINE, "needs macOS and swiftc")
needs_mac = unittest.skipUnless(sys.platform == "darwin", "needs macOS")


def sh(body, **env):
    """Runs capture.sh functions (everything above its argument parsing) in isolation."""
    return run(["/bin/sh", "-c", f'eval "$(sed "/^WINDOW_APP=/,\\$d" "{CAPTURE}")"\n{body}'], env={"MAC_CONTROL_SCRIPTS_DIR": SCRIPTS_DIR, **env})


def read_frames(chunks):
    with pipe_of(chunks) as stream:
        reader, out = proxy.FrameReader(stream), []
        while (frame := reader.next_frame())[0] is not None:
            out.append(frame)
        return out


def frame(body, style, eol=b"\r\n"):
    if style == "ndjson":
        return body + b"\n"
    extra = b"Content-Type: application/json" + eol if style == "typed" else b""
    return extra + b"content-length: %d" % len(body) + eol * 2 + body


class CaptureScript(unittest.TestCase):
    def test_b01_scale_is_the_exact_ratio(self):
        def prop(pair):
            out = sh("format_scale %d %d" % pair).stdout.strip()
            self.assertAlmostEqual(float(out), pair[0] / pair[1], places=3)
            self.assertRegex(out, r"^\d+\.\d+$")
        forall("B01", lambda r: (lambda lw: (round(lw * r.choice([1, 2, 1.5, 1.25])), lw))(r.randint(800, 3840)), prop, runs=12)

    def test_b02_b20_window_choice_is_the_best_visible_candidate(self):
        def gen(rng):
            return [{"window_id": rng.choice([0, -1, i + 1]), "isMainWindow": rng.random() < .4, "isMinimized": rng.random() < .3,
                     **({"isOnScreen": rng.random() < .6} if rng.random() < .8 else {}), "bounds": {"width": rng.choice([10, 500, 900]), "height": rng.choice([10, 400, 800])}} for i in range(rng.randint(1, 6))]

        def prop(wins):
            ok = [w for w in wins if w["window_id"] > 0 and not w["isMinimized"] and w.get("isOnScreen") is not False and min(w["bounds"].values()) >= 20]
            rank = lambda w: (w["isMainWindow"], w.get("isOnScreen") is True, w["bounds"]["width"] * w["bounds"]["height"], -wins.index(w))
            want = str(max(ok, key=rank)["window_id"]) if ok else ""
            for shape in (wins, {"windows": wins}, {"data": {"windows": wins}}):
                with tempfile.TemporaryDirectory() as td:
                    fake_bin(td, "peekaboo", "#!/bin/sh\ncat <<'J'\n%s\nJ\n" % json.dumps(shape))
                    self.assertEqual(sh("find_app_window_id App", PATH=td + ":" + os.environ["PATH"]).stdout.strip(), want)
        forall("B02/B20", gen, prop, runs=8)

    def test_b03_b19_json_escape_round_trips(self):
        printable = lambda s: "".join(c for c in s if c in "\n\r\t" or (ord(c) >= 32 and ord(c) != 127))
        def prop(s):
            self.assertEqual(json.loads('"%s"' % sh('json_escape "$S"', S=s).stdout), printable(s))
        forall("B03", lambda r: rand_unicode(r, 0, 30) + "|", prop, runs=15)
        forall("B19", lambda r: rand_ascii(r, 1, 24, 'a"\\\n\r\t\x01\x07\x1f\x7f中') + "|", prop, runs=15)

    def test_b04_b22_invalid_arguments_exit_2_with_json(self):
        bad = [["--window-app", "Foo", "--display", "1"], ["--display", "0"], ["--display", "abc"]]
        forall("B22", lambda r: r.choice([str(r.randint(101, 9999)), str(-r.randint(1, 99)), "0", "", rand_ascii(r, 1, 5, "abcxyz")]), lambda q: bad.append(["--quality", q]), runs=12)
        for args in bad:
            res = run([CAPTURE, *args, "/nonexistent/x.png"])
            self.assertEqual((res.returncode, json.loads(res.stdout)["ok"]), (2, False), args)

    @needs_mac
    def test_b05_display_cache_hits_only_when_fresh_and_identical(self):
        def prop(c):
            age, disp, pw = c
            with tempfile.TemporaryDirectory() as td:
                os.makedirs(os.path.join(td, "antigravity-mac-control"))
                with open(os.path.join(td, "antigravity-mac-control", "display-size.cache"), "w") as f:
                    f.write(f"{int(time.time()) - age} {disp} {pw} 2160 77 55\n")
                hit = sh("get_cached_logical_display_size 3840 2160 1", XDG_CACHE_HOME=td).stdout.strip() == "77 55"
                self.assertEqual(hit, 0 <= age < 290 and disp == 1 and pw == 3840)
        for c in [(0, 1, 3840), (-3600, 1, 3840), (301, 1, 3840), (5, 2, 3840), (5, 1, 3024)]:
            prop(c)

    def test_b05_b21_image_dimensions_survive_any_header(self):
        with tempfile.TemporaryDirectory() as td:
            path = os.path.join(td, "x")
            def prop(dims):
                with open(path, "wb") as f:
                    f.write(b"\x89PNG\r\n\x1a\n" + struct.pack(">I4sII", 13, b"IHDR", *dims))
                self.assertEqual(sh(f'read_png_dims "{path}"').stdout.split(), [str(d) for d in dims])
            forall("B05", lambda r: (r.randint(1, 1 << r.randint(1, 30)), r.randint(1, 60000)), prop, runs=10)
            with open(path, "wb") as f:
                f.write(b"\xff\xd8\xff\xe0" + bytes(32))
            self.assertRegex(sh(f'read_png_dims "{path}"').stdout, r"^\d+ \d+\n$")

    @needs_engine
    def test_b06_logical_size_is_the_main_display_even_through_a_symlink(self):
        shot = payload(engine_rpc([call("capture", {"max_width": 64})])[1])
        want = f'{shot.get("logicalWidth")} {shot.get("logicalHeight")}'
        for index in ("1", "99"):  # an unknown display falls back to the main one
            got = sh(f"get_logical_display_size {index}").stdout.strip()
            self.assertEqual(got, want if shot.get("ok") else got)
        with tempfile.TemporaryDirectory() as td:
            os.symlink(CAPTURE, os.path.join(td, "cap"))
            res = run([os.path.join(td, "cap"), "--jpeg", os.path.join(td, "x.jpg")], env={"XDG_CACHE_HOME": td})
            if res.returncode == 0:
                meta = json.loads(res.stdout)
                self.assertEqual(f'{meta["logicalWidth"]} {meta["logicalHeight"]}', want)

    @needs_mac
    def test_b29_hud_socket_path_matches_hud_py_for_long_cache_paths(self):
        line = next(l for l in read(CAPTURE).splitlines() if "HUD_SOCK=" in l and "-ge 100" in l)
        out = run(["/bin/sh", "-c", f'HUD_SOCK=/{"x" * 120}/hud.sock\n{line}\nprintf %s "$HUD_SOCK"']).stdout
        self.assertEqual(out, os.path.join(hud._resolve_socket_dir("/" + "x" * 120), "hud.sock"))
        self.assertEqual(out, guard._resolve_socket_path_fast("/" + "x" * 120))
        self.assertNotRegex(out, "^/tmp/")  # the engine and HUD use the per-user temporary directory


class ProxyFraming(unittest.TestCase):
    def test_b07_b23_frames_and_bytes_survive_any_split_style_and_header_order(self):
        def prop(rng):
            bodies = [json.dumps({"id": i, "t": rand_unicode(rng, 0, 24)}, ensure_ascii=False).encode() for i in range(rng.randint(1, 10))]
            wire = b"".join(frame(b, rng.choice(["ndjson", "plain", "typed"]), rng.choice([b"\r\n", b"\n"])) for b in bodies)
            cuts = sorted(rng.sample(range(1, len(wire)), min(len(wire) - 1, rng.randint(0, 60))))
            got = read_frames([wire[a:b] for a, b in zip([0, *cuts], [*cuts, len(wire)])])
            self.assertEqual([b for _, b in got], bodies)
            self.assertEqual(b"".join(r for r, _ in got), wire)
        forall("B07/B23", lambda r: r, prop, runs=80)

    def test_b08_invalid_length_never_swallows_the_next_message(self):
        good = b'{"id":77}'
        for bad in (b"-5", b"x", b"", b"99999999999", b"9" * 40):
            self.assertEqual([b for _, b in read_frames([b"Content-Length: " + bad + b"\r\n\r\n" + good + b"\n"])], [good], bad)

    def test_b09_only_objects_are_messages(self):
        forall("B09", lambda r: r.choice([b"[1]", b"  ", b"{bad", b"1", b"null", b"\xff", b'"x"']), lambda d: self.assertIsNone(proxy.safe_json(d)), runs=20)

    def test_b30_reply_ids_keep_their_json_type(self):
        self.assertNotEqual(proxy._extract_reply_meta(b'{"id":1}')[0], proxy._extract_reply_meta(b'{"id":"1"}')[0])
        for rid in (1, "1", "a-b"):
            small = json.dumps({"id": rid, "result": {"isError": True}}).encode()
            big = json.dumps({"id": rid, "result": {"isError": True, "pad": "x" * 70000}}).encode()
            self.assertEqual(proxy._extract_reply_meta(small), proxy._extract_reply_meta(big))


class ProxyGate(unittest.TestCase):
    MUTATING = ("click", "move", "drag", "swipe", "scroll", "type", "paste", "hotkey", "set_value", "perform_action", "app", "window", "menu", "dock", "dialog", "space", "clipboard", "agent", "future_tool")

    def test_b24_abort_flag_is_active_only_while_fresh(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.object(proxy.hud, "CACHE_DIR", td):
            flag = os.path.join(td, "abort.flag")
            for age, active, kept in ((0, True, True), (14, True, True), (16, False, False), (-3600, False, True)):
                open(flag, "w").close()
                os.utime(flag, (time.time() - age,) * 2)
                self.assertEqual((proxy._is_abort_active(), os.path.exists(flag)), (active, kept), age)

    def test_b24_every_mutating_tool_is_refused_outside_drive(self):
        wire = b"".join(frame(json.dumps(call(t, rid=i)).encode(), "typed") for i, t in enumerate(self.MUTATING))
        for mode in ("background", "guide", "dry_run"):
            sent, answers = forwarded_by_proxy(wire, mode)
            self.assertEqual((sent, answers.count(b"Content-Length:")), (b"", len(self.MUTATING)), mode)

    def test_b31_no_json_spelling_of_a_call_bypasses_the_gate(self):
        plain = json.dumps(call("click", {"q": "x"})).encode()
        bs = b"\\"
        spellings = {"plain": plain, "escaped slash": plain.replace(b"tools/call", b"tools" + bs + b"/call"), "unicode escape": plain.replace(b"tools/call", bs + b"u0074ools/call"),
                     "batch": b"[" + plain + b"]", "mixed batch": b"[" + json.dumps(call("list", rid=2)).encode() + b"," + plain + b"]",
                     "lone surrogate": plain.replace(b'"x"', b'"' + bs + b'ud800"'), "list arguments": json.dumps(call("click", [1])).encode(),
                     "null params": plain.replace(b'"params": {', b'"params": null, "p": {'), "unparseable": plain[:-1]}
        for label, body in spellings.items():
            for kw in ({"mode": "dry_run"}, {"mode": "guide"}, {"mode": "background"}, {"aborted": True}):
                self.assertEqual(forwarded_by_proxy(body + b"\n", **kw)[0], b"", (label, kw))
        for body in (plain, json.dumps(call("see")).encode()):
            self.assertEqual(forwarded_by_proxy(body + b"\n")[0], body + b"\n")
        see = json.dumps(call("see")).encode() + b"\n"
        self.assertEqual(forwarded_by_proxy(see, "dry_run", True)[0], see)

    def test_b31_a_failing_gate_refuses_the_message(self):
        # Nesting beyond the JSON parser's recursion limit raises something other than a syntax error.
        deep = json.dumps(call("click", {"q": 0})).encode().replace(b'"q": 0', b'"q": ' + b"[" * 200000 + b"]" * 200000)
        self.assertEqual(forwarded_by_proxy(deep + b"\n", "dry_run")[0], b"")

    def test_b32_abort_during_the_polite_wait_stops_the_call(self):
        src = read(script("peekaboo-mcp-proxy.py"))
        self.assertRegex(src, r"_yield_if_user_active\(enqueue_hud\);.*v = verdict\(\)")

    @needs_mac
    def test_b33_guide_highlight_uses_fields_the_hud_decodes(self):
        swift = read(script("hud", "MacControlHUD.swift")).split("private func", 1)[0]
        with tempfile.TemporaryDirectory(dir="/tmp") as td:
            cache = os.path.join(td, "antigravity-mac-control")
            os.makedirs(cache)
            srv = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
            srv.bind(os.path.join(cache, "hud.sock"))
            srv.settimeout(5)
            pboo = fake_bin(td, "pboo", "#!/bin/sh\ncat >/dev/null; sleep 1\n")
            run([sys.executable, script("peekaboo-mcp-proxy.py"), pboo], json.dumps(call("click", {"coords": "100,200"})) + "\n", {"XDG_CACHE_HOME": td, "MAC_CONTROL_HUD": "1", "MAC_CONTROL_MODE": "guide"})
            ev = json.loads(srv.recv(4096))
            srv.close()
        self.assertEqual((ev["event"], ev["x"] + ev["w"] / 2, ev["y"] + ev["h"] / 2), ("annotate", 100, 200))
        for key in ev:
            self.assertRegex(swift, rf"\b{key}\b")

    def test_b34_sigterm_stops_the_child(self):
        with tempfile.TemporaryDirectory() as td:
            pid_file = os.path.join(td, "pid")
            pboo = fake_bin(td, "pboo", f'#!/bin/sh\necho $$ > "{pid_file}"\nexec sleep 30\n')
            p = subprocess.Popen([sys.executable, script("peekaboo-mcp-proxy.py"), pboo], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env={**os.environ, "MAC_CONTROL_HUD": "0"})
            try:
                deadline = time.monotonic() + 5
                while not (os.path.exists(pid_file) and os.path.getsize(pid_file)) and time.monotonic() < deadline:
                    time.sleep(0.02)
                p.send_signal(signal.SIGTERM)
                p.wait(timeout=5)
                with open(pid_file) as f, self.assertRaises(ProcessLookupError):
                    os.kill(int(f.read()), 0)
            finally:
                p.stdin.close()
                p.kill() if p.poll() is None else None

    @needs_mac
    def test_b35_polite_wait_lasts_while_the_user_is_active(self):
        for active in range(4):
            idle, sleeps = [0.1] * active + [9.0], []
            with mock.patch.object(proxy, "_seconds_since_last_input", side_effect=idle), mock.patch.object(proxy.time, "sleep", sleeps.append), mock.patch.object(proxy, "_LAST_AGENT_INPUT_TS", -99.0), mock.patch.dict(os.environ, {"MAC_CONTROL_POLITE_YIELD": "1"}):
                proxy._yield_if_user_active()
            self.assertEqual(len(sleeps), active)


class HudClient(unittest.TestCase):
    def test_b10_output_depends_only_on_secret_length(self):
        def prop(rng):
            n = rng.randint(1, 50)
            for tool, key in (("paste", "text"), ("type", "text"), ("set_value", "value")):
                a, b = (hud.format_peekaboo_event(tool, {key: rand_ascii(rng, n, n), "app": "Mail"}) for _ in range(2))
                self.assertEqual(a, b)
                self.assertIn(str(n), json.dumps(a))
        forall("B10", lambda r: r, prop, runs=40)

    def test_b10_b25_booleans_are_never_shown_as_numbers(self):
        for tool, args in (("type", {"tab": True}), ("scroll", {"direction": "down", "amount": True})):
            self.assertNotIn("True", json.dumps(hud.format_peekaboo_event(tool, args)))

    def test_b11_every_payload_is_valid_json_within_the_datagram_limit(self):
        def gen(rng):
            text = lambda: rand_ascii(rng, 0, 400, rng.choice(["a", "标", "🚀", "\x01", '"\\', chr(0xD800), "a标🚀\x01"]))
            return {"event": "action", "action": text(), "title": text(), "detail": text(), "toast": text(), "status": text(), "keycaps": [text() for _ in range(rng.randint(0, 12))], "x": rng.random()}
        def prop(ev):
            raw = hud._encode_payload(ev)
            self.assertLessEqual(len(raw), 1400)
            self.assertEqual(json.loads(raw)["event"], "action")
        forall("B11", gen, prop, runs=200)

    def test_b12_coordinates_and_keycaps_parse(self):
        forall("B12", lambda r: (round(r.uniform(-500, 3000), 2), round(r.uniform(-500, 2000), 2)), lambda p: self.assertEqual(hud.parse_coords(" %s , %s " % p), p))
        for bad in ([120, 340], "invalid", "1,2,3", None):
            self.assertIsNone(hud.parse_coords(bad))
        for sep in "+,":
            self.assertEqual(hud.format_hotkey_keycaps(sep.join(["cmd", "shift", "return", "v"])), ["⌘", "⇧", "⏎", "V"])

    def test_b13_cleanup_matches_only_finished_builds(self):
        def prop(h):
            self.assertTrue(hud._HUD_BIN_RE.match("mac-control-hud-" + h))
            self.assertFalse(hud._HUD_BIN_RE.match(f"mac-control-hud-{h}.tmp.12"))
        forall("B13", lambda r: rand_ascii(r, 12, 12, "0123456789abcdef"), prop)

    def test_b25_b36_config_round_trips_and_never_stores_environment(self):
        keys = {"enabled": (True, False), **{k: v[2] for k, v in hud._CHOICES.items()}}
        noise = {"MAC_CONTROL_HUD": "0", "MAC_CONTROL_MODE": "dry_run", "MAC_CONTROL_HUD_MODE": "quiet", "MAC_CONTROL_ACTION_SPEED": "slow"}
        with tempfile.TemporaryDirectory() as td, mock.patch.object(hud, "CONFIG_FILE", os.path.join(td, "c", "hud.json")):
            want = {"enabled": True, "mode": "full", "execMode": "drive", "actionSpeed": "balanced"}
            def prop(kv):
                with mock.patch.dict(os.environ, noise):
                    hud.set_config(**dict([kv]))
                want.update([kv])
                with open(hud.CONFIG_FILE, encoding="utf-8") as f:
                    self.assertEqual(json.load(f), want)
                self.assertEqual({k: hud._config()[k] for k in want}, want)
            forall("B25", lambda r: (lambda k: (k, r.choice(keys[k])))(r.choice(list(keys))), prop, runs=40)
            with self.assertRaises(ValueError):
                hud.set_config(mode="loud")
            for junk in ("", "[]", "{bad", '{"mode": 7, "execMode": null}'):
                with open(hud.CONFIG_FILE, "w") as f:
                    f.write(junk)
                self.assertEqual(hud._read_config(), {"enabled": True, "mode": "full", "execMode": "drive", "actionSpeed": "balanced"})
            threads = [threading.Thread(target=hud.set_config, kwargs=kw) for kw in ({"mode": "quiet"}, {"execMode": "guide"}, {"actionSpeed": "fast"}, {"enabled": False})]
            [t.start() for t in threads]
            [t.join() for t in threads]
            self.assertEqual(hud._read_config(), {"enabled": False, "mode": "quiet", "execMode": "guide", "actionSpeed": "fast"})

    def test_b27_b37_stop_hook_and_hud_agree_on_quiet_mode(self):
        for stored in ("quiet", "full", None):
            for env in ("quiet", "full", None):
                with tempfile.TemporaryDirectory() as td, mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": td}):
                    os.environ.pop("MAC_CONTROL_HUD_MODE", None)
                    if env:
                        os.environ["MAC_CONTROL_HUD_MODE"] = env
                    with mock.patch.object(hud, "CONFIG_FILE", hud.get_config_file()):
                        if stored:
                            hud.set_config(mode=stored)
                        self.assertEqual(guard._is_quiet_mode(), hud.get_setting("mode") == "quiet", (stored, env))

    @needs_mac
    def test_b38_pid_file_never_names_a_foreign_process(self):
        with tempfile.TemporaryDirectory() as td, mock.patch.object(hud, "PID_PATH", os.path.join(td, "pid")), mock.patch.object(hud, "SOCKET_PATH", os.path.join(td, "s")), mock.patch.object(hud.os, "kill") as kill:
            for content in ("0", "-1", "1", "", "x", str(os.getpid()), str(os.getppid()), "999999"):
                with open(hud.PID_PATH, "w") as f:
                    f.write(content)
                self.assertIsNone(hud.read_pid(), content)
                hud.stop_daemon()
            kill.assert_not_called()

    def test_b39_socket_directory_is_short_private_and_not_a_symlink(self):
        resolved = hud._resolve_socket_dir("/" + "x" * 120)
        self.assertLess(len(os.path.join(resolved, "hud.sock").encode()), 100)
        self.assertEqual(stat.S_IMODE(os.stat(resolved).st_mode), 0o700)
        with tempfile.TemporaryDirectory() as td, mock.patch.object(hud.os, "confstr", return_value=td):
            os.symlink("/nonexistent", os.path.join(td, f"ag-mc-{os.getuid()}"))
            self.assertEqual(hud._resolve_socket_dir("/" + "x" * 120), "/" + "x" * 120)

    @needs_mac
    def test_b40_sending_heals_after_restart_and_is_thread_safe(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as td, mock.patch.object(hud, "SOCKET_PATH", os.path.join(td, "s")), mock.patch.dict(os.environ, {"MAC_CONTROL_HUD": "1"}):
            for round_ in range(3):
                with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as srv:
                    srv.bind(hud.SOCKET_PATH)
                    srv.settimeout(1)
                    threads = [threading.Thread(target=hud.send_raw_event, args=({"event": "action", "title": f"{round_}"}, False)) for _ in range(4)]
                    [t.start() for t in threads]
                    [t.join() for t in threads]
                    self.assertEqual({json.loads(srv.recv(4096))["title"] for _ in threads}, {str(round_)})
                os.unlink(hud.SOCKET_PATH)
            with mock.patch.object(hud, "_spawn_daemon_async") as spawn:
                t0 = time.monotonic()
                self.assertFalse(hud.send_raw_event({"event": "action"}, block_on_start=False))
                self.assertLess(time.monotonic() - t0, 0.25)
                spawn.assert_called_once()

    def test_b41_screenshots_name_their_target(self):
        for tool in ("see", "image"):
            self.assertEqual(hud.format_peekaboo_event(tool, {"app_target": "Safari"})["detail"], "Safari")


class Hooks(unittest.TestCase):
    ACTIONS = ['open -a "Obsidian"', "/Applications/Obsidian.app/Contents/MacOS/obsidian-cli version", "peekaboo click --coords 1,2", "python3 ./scripts/reset-modifiers.py"]
    INERT = ["git status", "openssl rand -hex 16", "open README.md", "peekaboo see --app Finder", "peekaboo --version", "peekaboo list windows --json", "python3 ./scripts/reset-modifiers.py --check", "./scripts/capture.sh /tmp/a.png", "python3 scripts/hud.py demo", "cat scripts/reset-modifiers.py"]

    def test_b14_b26_only_executed_desktop_commands_are_detected(self):
        def prop(rng):
            act, inert = rng.choice(self.ACTIONS), rng.choice(self.INERT)
            prefix = rng.choice(["", "FOO=1 ", "env A=b sudo nohup "])
            sep = rng.choice([" && ", "; ", " | ", " || "])
            if not any(w in inert for w in ("capture.sh", "hud.py")):
                self.assertIsNotNone(hook._detect_desktop_command(inert + sep + prefix + act))
            self.assertIsNone(hook._detect_desktop_command(inert))
            self.assertIsNone(hook._detect_desktop_command("echo '" + "x" + sep + act.replace("'", "") + "'"))
        forall("B14/B26", lambda r: r, prop, runs=60)

    def test_b26_shell_prefilter_never_drops_a_detectable_command(self):
        with tempfile.TemporaryDirectory() as td:
            fake_bin(td, "python3", "#!/bin/sh\necho reached\n")
            for cmd in self.ACTIONS + self.INERT:
                reached = "reached" in run(["/bin/sh", script("hud-command-hook.sh")], json.dumps({"tool_input": {"command": cmd}}), {"PATH": td + ":" + os.environ["PATH"]}).stdout
                self.assertTrue(reached or hook._detect_desktop_command(cmd) is None, cmd)

    def test_b14_hook_is_silent_for_every_payload_schema(self):
        for p in ({"toolCall": {"args": {"CommandLine": "open -a Safari"}}}, {"tool_input": {"command": "peekaboo move"}}, {"toolInput": {"CommandLine": "obsidian-cli x"}}, {}, [], None):
            with tempfile.TemporaryDirectory() as td:
                res = run([sys.executable, script("hud-command-hook.py")], json.dumps(p), {"XDG_CACHE_HOME": td})
                self.assertEqual((res.returncode, res.stdout), (0, ""))

    def test_b15_released_keys_are_exactly_the_stuck_ones(self):
        table = {n: list(k) for n, _, k in reset.MODIFIERS}
        for bits in range(16):
            state = {n: bool(bits >> i & 1) for i, n in enumerate(table)}
            self.assertEqual(reset.stuck_keycodes(state), [k for n, on in state.items() if on for k in table[n]])
        self.assertEqual((reset.stuck_keycodes(None), len(reset.stuck_keycodes({}, force=True))), ([], 8))
        states, posted = [(0x100000, {"cmd": True}), (0, {}), (0, {})], []
        with mock.patch.object(reset, "read_modifier_state", side_effect=states), mock.patch.object(reset, "post_key", lambda k, d: posted.append((k, d))), mock.patch.object(reset.sys, "platform", "darwin"):
            self.assertTrue(reset.check_and_reset()["ok"])
        self.assertEqual(posted, [(55, False), (54, False)])

    def test_b16_stop_hook_always_answers_and_consumes_activity_only_when_idle(self):
        for stdin, consumed in (("", True), ("{bad", True), ('{"fullyIdle": true}', True), ('{"continuationActive": true}', False), ('{"fully_idle": false}', False)):
            with tempfile.TemporaryDirectory() as td:
                os.makedirs(os.path.join(td, "antigravity-mac-control"))
                marker = os.path.join(td, "antigravity-mac-control", "last-gui-activity")
                open(marker, "w").close()
                res = run([sys.executable, script("stop-modifier-guard.py")], stdin, {"XDG_CACHE_HOME": td})
                self.assertEqual((res.returncode, res.stdout), (0, "{}\n"))
                if sys.platform == "darwin":
                    self.assertEqual(os.path.exists(marker), not consumed, stdin)


@needs_engine
class Engine(unittest.TestCase):
    def test_b28_stale_build_lock_is_reclaimed(self):
        with tempfile.TemporaryDirectory() as td:
            cache = os.path.join(td, "antigravity-mac-control")
            lock = os.path.join(cache, "engine-build.lock.d")
            os.makedirs(lock)
            with open(os.path.join(lock, "pid"), "w") as f:
                f.write("999999\n")
            fake_bin(td, "swiftc", '#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done\nprintf "#!/bin/sh\\n" > "$2"\n')
            t0 = time.monotonic()
            res = run([script("run-native-mcp.sh"), "--build-only"], env={"XDG_CACHE_HOME": td, "PATH": td + ":" + os.environ["PATH"]})
            self.assertEqual((res.returncode, os.path.exists(lock)), (0, False), res.stderr)
            self.assertLess(time.monotonic() - t0, 10)

    def test_b42_extreme_numbers_never_crash_the_engine(self):
        nums = [1e300, -1e300, 10 ** 18, -10 ** 18, 0, -1, 2 ** 32, 0.5]
        def gen(rng):
            n = lambda: rng.choice(nums)
            region = {"x": n(), "y": n(), "width": n(), "height": n()}
            return rng.choice([call("bg_input", {"action": rng.choice(["click", "scroll"]), "app": "Finder", "x": n(), "y": n(), "delta_y": n(), "window_id": n()}),
                               call("capture", {"window_id": n(), "max_width": n(), "quality": n(), "scale": n(), "region": region}),
                               call("annotate", {**region, "duration_sec": n()}), call("ax_tree", {"pid": n(), "max_nodes": n(), "max_depth": n()}),
                               call("batch", {"steps": [{"tool": "wait_for_change", "args": {"region": region, "timeout_ms": 100, "poll_ms": n(), "min_hamming": n()}}]})])
        reqs = []
        forall("B42", gen, reqs.append, runs=40)
        res = engine_rpc([{**r, "id": i} for i, r in enumerate(reqs)], {"MAC_CONTROL_MODE": "dry_run"})
        self.assertEqual(len(res), len(reqs))

    def test_b43_preview_modes_execute_no_step(self):
        steps = [{"tool": "open_app", "args": {"app": "Finder", "path": "/nonexistent/path"}}, {"tool": "bg_input", "args": {"app": "Finder", "action": "key", "keys": "f19"}}]
        for mode in ("guide", "dry_run"):
            out = payload(engine_rpc([call("batch", {"steps": steps, "observe": True})], {"MAC_CONTROL_MODE": mode})[1])
            self.assertEqual([r["executed"] for r in out["results"]], [False, False])
            self.assertNotIn("tree", out)

    def test_b44_real_macos_labels_reach_the_confirm_gate(self):
        risky = ["清倒废纸篓", "清倒废纸篓…", "清空废纸篓", "立即删除…", "永久删除", "Empty Trash", "Empty Bin…", "DELETE IMMEDIATELY", "Confirm Payment"]
        safe = ["确定", "取消", "Save", "New Folder", "删除线", ""]
        self.assertEqual(engine_eval([{"fn": "destructive", "text": t} for t in risky + safe]), [True] * len(risky) + [False] * len(safe))

    def test_b45_fast_ocr_prefers_an_exact_match(self):
        def prop(rng):
            word = rand_ascii(rng, 3, 8, "abcdefgh")
            texts = [rand_ascii(rng, 1, 4, "xyz ") + word + "q", "zz", word.upper()]
            rng.shuffle(texts)
            hit, miss = engine_eval([{"fn": "match", "texts": texts, "query": word}, {"fn": "match", "texts": [t for t in texts if t != word.upper()], "query": word, "exact": True}])
            self.assertEqual((texts[hit], miss), (word.upper(), -1))
        forall("B45", lambda r: r, prop, runs=5)
        self.assertIn('exact: args.bool("exact") || !preferWarm', read(script("native", "MacControlEngine.swift")))

    def test_b46_slow_drift_is_eventually_reported(self):
        # Each step flips one bit: neighbours always look equal, but the model must not keep a frame 3+ bits old.
        steps = [(1 << i) - 1 for i in range(20)]
        out = engine_eval([{"fn": "frame", "hash": f"{h:x}", "skip": True} for h in steps])
        ref = None
        for h, (changed, content) in zip(steps, out):
            self.assertEqual(changed, ref is None or (h ^ ref).bit_count() > 2)
            self.assertEqual(content, h != ref)
            ref = h if changed else ref

    def test_b47_warm_wait_baseline_is_sampled_before_the_action(self):
        src = read(script("native", "MacControlEngine.swift"))
        self.assertLess(src.index("baseline = captureWaitBaseline("), src.index('case "ax_action": r = performAxAction'))

    def test_b48_wrong_pid_or_role_never_selects_another_element(self):
        res = engine_rpc([call("ax_tree", {"app": "Finder", "max_nodes": 5}, 1), call("ax_action", {"ref": "e1", "pid": 999999, "action": "focus"}, 2),
                          call("ax_action", {"app": "Finder", "query": "Finder", "role": "AXNope", "action": "focus"}, 3)])
        self.assertTrue(res[2]["isError"] and res[3]["isError"])

    def test_b49_engine_framer_recovers_like_the_proxy(self):
        ping = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}).encode()
        for junk in (b"Content-Length: -10\r\n\r\n", b"Content-Length: 999999999\r\n\r\n", b" \n" * 100000):
            for style in ("ndjson", "plain", "typed"):
                self.assertIn(b'"id":1', run([engine()], junk + frame(ping, style)).stdout, (junk[:20], style))


if __name__ == "__main__":
    unittest.main()
