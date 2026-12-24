"""Real multi-agent concurrency, broker daemon, L0/L1/L2/L3 scheduling, Peekaboo & Stop-hook coordination tests."""
import concurrent.futures
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

from tests.pbt_utils import HAS_ENGINE, call, engine, engine_eval, fake_bin, load_script_module, payload, run, script

proxy = load_script_module("ma_proxy", "peekaboo-mcp-proxy.py")
needs_engine = unittest.skipUnless(HAS_ENGINE, "needs macOS and swiftc")


def _unix_connect_allowed():
    if sys.platform != "darwin":
        return False
    with tempfile.TemporaryDirectory(dir="/tmp") as td:
        p = os.path.join(td, "probe.sock")
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        cli = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            srv.bind(p)
            srv.listen(1)
            cli.connect(p)
            return True
        except OSError:
            return False
        finally:
            cli.close()
            srv.close()


HAS_UNIX_SOCK = _unix_connect_allowed()
needs_broker = unittest.skipUnless(HAS_ENGINE and HAS_UNIX_SOCK, "needs macOS, swiftc, and AF_UNIX connect permission")


class LiveClient:
    """Persistent thin MCP client subprocess talking to the shared MacControlEngine broker."""

    def __init__(self, cache_home, extra_env=None):
        env = {
            **os.environ,
            "XDG_CACHE_HOME": cache_home,
            "MAC_CONTROL_HUD": "0",
            "MAC_CONTROL_BROKER": "1",
            "MAC_CONTROL_BROKER_IDLE_SEC": "15",
            "PYTHONDONTWRITEBYTECODE": "1",
            **(extra_env or {}),
        }
        self.proc = subprocess.Popen([engine()], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, bufsize=0)
        self._seq = 0

    def rpc(self, method, params=None):
        self._seq += 1
        req = {"jsonrpc": "2.0", "id": self._seq, "method": method, "params": params or {}}
        self.proc.stdin.write(json.dumps(req).encode("utf-8") + b"\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        assert line, f"client EOF; stderr={self.proc.stderr.read().decode(errors='ignore')}"
        return json.loads(line)["result"]

    def tool(self, name, args=None):
        return self.rpc("tools/call", {"name": name, "arguments": args or {}})

    def close(self):
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=2)
        for s in (self.proc.stdout, self.proc.stderr):
            try:
                if s:
                    s.close()
            except Exception:
                pass

    def kill(self):
        self.proc.kill()
        for s in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            try:
                if s:
                    s.close()
            except Exception:
                pass
        self.proc.wait(timeout=2)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


class RawBrokerConn:
    """Direct Unix socket connection to broker.sock for low-level broker/* RPC tests."""

    def __init__(self, sock_path, client_id):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            self.sock.settimeout(10.0)
            self.sock.connect(sock_path)
            self._buf = b""
            self._seq = 0
            ack = self.rpc("broker/hello", {"clientId": client_id, "pid": os.getpid(), "env": {"MAC_CONTROL_HUD": "0"}})
            assert ack and ack.get("ok"), ack
        except Exception:
            self.sock.close()
            raise

    def rpc(self, method, params=None):
        self._seq += 1
        self.sock.sendall(json.dumps({"jsonrpc": "2.0", "id": self._seq, "method": method, "params": params or {}}).encode("utf-8") + b"\n")
        while b"\n" not in self._buf:
            chunk = self.sock.recv(65536)
            assert chunk, "broker closed socket"
            self._buf += chunk
        line, self._buf = self._buf.split(b"\n", 1)
        return json.loads(line)["result"]

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()


def _shutdown_broker(cache_home):
    sock_path = os.path.join(cache_home, "antigravity-mac-control", "broker.sock")
    if not os.path.exists(sock_path):
        return
    try:
        with RawBrokerConn(sock_path, "test-cleanup") as c:
            c.rpc("broker/shutdown", {"force": True})
    except Exception:
        pass
    deadline = time.monotonic() + 2.0
    while os.path.exists(sock_path) and time.monotonic() < deadline:
        time.sleep(0.03)


@needs_engine
class LeaseConflictInvariants(unittest.TestCase):
    def test_lease_conflict_matrix_and_symmetry(self):
        specs = [
            ("foreground", 0, 0),
            ("app", 100, 0),
            ("app", 200, 0),
            ("window", 100, 1),
            ("window", 100, 2),
            ("window", 200, 3),
        ]
        queries = []
        pairs = []
        for a in specs:
            for b in specs:
                pairs.append((a, b))
                queries.append({"fn": "lease_conflict", "scope_a": a[0], "pid_a": a[1], "wid_a": a[2], "scope_b": b[0], "pid_b": b[1], "wid_b": b[2]})
        results = dict(zip(pairs, engine_eval(queries)))
        for a, b in pairs:
            self.assertEqual(results[(a, b)], results[(b, a)], f"asymmetric conflict: {a} vs {b}")
        self.assertTrue(results[(("foreground", 0, 0), ("foreground", 0, 0))])
        self.assertFalse(results[(("foreground", 0, 0), ("app", 100, 0))])
        self.assertFalse(results[(("foreground", 0, 0), ("window", 100, 1))])
        self.assertTrue(results[(("app", 100, 0), ("app", 100, 0))])
        self.assertTrue(results[(("app", 100, 0), ("window", 100, 1))])
        self.assertFalse(results[(("app", 100, 0), ("app", 200, 0))])
        self.assertFalse(results[(("app", 100, 0), ("window", 200, 3))])
        self.assertTrue(results[(("window", 100, 1), ("window", 100, 1))])
        self.assertFalse(results[(("window", 100, 1), ("window", 100, 2))])

    def test_standalone_mode_works_without_broker(self):
        with tempfile.TemporaryDirectory(dir="/tmp") as td:
            res = run([engine(), "--standalone"], json.dumps(call("status", {}, 1)) + "\n" + json.dumps(call("lease", {"action": "acquire", "scope": "foreground", "ttl_sec": 5}, 2)) + "\n" + json.dumps(call("lease", {"action": "list"}, 3)) + "\n", env={"XDG_CACHE_HOME": td})
            self.assertEqual(res.returncode, 0, res.stderr)
            msgs = {m["id"]: payload(m["result"]) for m in map(json.loads, res.stdout.splitlines())}
            self.assertFalse(msgs[1]["brokerMode"])
            self.assertTrue(msgs[2]["ok"])
            self.assertEqual(msgs[3]["count"], 1)
            self.assertFalse(os.path.exists(os.path.join(td, "antigravity-mac-control", "broker.sock")))


@needs_broker
class MultiAgentBrokerTests(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory(dir="/tmp")
        self.td = self._td.name
        self.sock_path = os.path.join(self.td, "antigravity-mac-control", "broker.sock")

    def tearDown(self):
        _shutdown_broker(self.td)
        self._td.cleanup()

    def test_multi_client_shares_single_broker_under_concurrent_cold_start(self):
        def spawn_and_status(idx):
            with LiveClient(self.td, {"MAC_CONTROL_AGENT_ID": f"agent{idx}"}) as c:
                return payload(c.tool("status"))

        with concurrent.futures.ThreadPoolExecutor(max_workers=5) as ex:
            statuses = list(ex.map(spawn_and_status, range(5)))

        broker_pids = {s["brokerPid"] for s in statuses}
        client_ids = {s["clientId"] for s in statuses}
        self.assertEqual(len(broker_pids), 1, f"expected 1 shared broker, got {broker_pids}")
        self.assertEqual(len(client_ids), 5)
        self.assertTrue(all(s["brokerMode"] for s in statuses))
        with open(os.path.join(self.td, "antigravity-mac-control", "broker.pid")) as f:
            self.assertEqual(int(f.read().strip()), next(iter(broker_pids)))

    def test_per_client_env_overrides_isolated_on_shared_broker(self):
        with LiveClient(self.td, {"MAC_CONTROL_MODE": "dry_run", "MAC_CONTROL_ACTION_SPEED": "slow"}) as a, \
             LiveClient(self.td, {"MAC_CONTROL_MODE": "background", "MAC_CONTROL_ACTION_SPEED": "fast"}) as b:
            sa, sb = payload(a.tool("status")), payload(b.tool("status"))
            self.assertEqual(sa["brokerPid"], sb["brokerPid"])
            self.assertEqual((sa["execMode"], sa["actionSpeed"]), ("dry_run", "slow"))
            self.assertEqual((sb["execMode"], sb["actionSpeed"]), ("background", "fast"))
            self.assertGreaterEqual(sa["connectedClients"], 2)

    def test_per_client_ax_store_isolation(self):
        with LiveClient(self.td) as a, LiveClient(self.td) as b:
            tree = payload(a.tool("ax_tree", {"app": "Finder", "max_nodes": 10}))
            if not tree.get("ok") or tree.get("count", 0) == 0:
                self.skipTest("accessibility not permitted or Finder has no AX nodes")
            self.assertGreater(payload(a.tool("status"))["cachedAxNodes"], 0)
            self.assertEqual(payload(b.tool("status"))["cachedAxNodes"], 0)
            # Client B must NOT be able to resolve Client A's ref "e1"
            res_b = b.tool("ax_action", {"ref": "e1", "action": "focus"})
            self.assertTrue(res_b["isError"])
            self.assertIn("Unknown or expired AX ref", payload(res_b)["error"])

    def test_per_client_frame_hash_cache_isolation(self):
        with LiveClient(self.td) as a, LiveClient(self.td) as b:
            ra = a.tool("capture", {"max_width": 320, "skip_if_unchanged": True, "text": False})
            if ra["isError"]:
                self.skipTest("screen recording not permitted")
            self.assertEqual(len(ra["content"]), 2)
            self.assertTrue(payload(ra)["changed"])
            # Client B has never seen this frame yet, so it MUST receive the image even right after Client A!
            rb1 = b.tool("capture", {"max_width": 320, "skip_if_unchanged": True, "text": False})
            self.assertEqual(len(rb1["content"]), 2)
            self.assertTrue(payload(rb1)["changed"])
            # Client B's second call immediately after should skip if unchanged
            rb2 = b.tool("capture", {"max_width": 320, "skip_if_unchanged": True, "text": False})
            if not payload(rb2)["changed"]:
                self.assertTrue(payload(rb2).get("skippedImage"))

    def test_l0_parallel_reads_run_concurrently(self):
        with LiveClient(self.td) as a, LiveClient(self.td) as b, LiveClient(self.td) as c:
            def worker(cli):
                out = []
                for _ in range(5):
                    w = payload(cli.tool("windows"))
                    self.assertTrue(w["ok"])
                    out.append(w["count"])
                return out

            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
                res = list(ex.map(worker, [a, b, c]))
            self.assertEqual(len(res), 3)

    def test_l1_same_pid_serialized_different_pids_parallel(self):
        # Harmless dummy background processes: never touch any user GUI app!
        p1 = subprocess.Popen(["/bin/sleep", "30"])
        p2 = subprocess.Popen(["/bin/sleep", "30"])
        try:
            def timed_batch(cli, pid):
                t0 = time.monotonic()
                # batch acquires L1(pid) up front for step 1 (ax_action on pid), holds it during step 0 (sleep 260ms),
                # then step 1 cleanly errors on missing ref without touching any real UI.
                cli.tool("batch", {
                    "steps": [
                        {"tool": "sleep", "args": {"ms": 260}},
                        {"tool": "ax_action", "args": {"pid": pid, "ref": "e999", "action": "focus"}},
                    ],
                    "observe": False,
                })
                t1 = time.monotonic()
                return t0, t1

            with LiveClient(self.td) as a, LiveClient(self.td) as b:
                # 1) Same PID -> MUST serialize (total >= 0.50s)
                t_start = time.monotonic()
                with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
                    fa = ex.submit(timed_batch, a, p1.pid)
                    fb = ex.submit(timed_batch, b, p1.pid)
                    ra, rb = fa.result(), fb.result()
                same_pid_elapsed = time.monotonic() - t_start
                self.assertGreaterEqual(same_pid_elapsed, 0.48, f"same-PID batches overlapped! elapsed={same_pid_elapsed:.3f}s, {ra}, {rb}")

                # 2) Different PIDs -> MUST run in parallel (total < 0.46s)
                t_start = time.monotonic()
                with concurrent.futures.ThreadPoolExecutor(max_workers=2) as ex:
                    fa = ex.submit(timed_batch, a, p1.pid)
                    fb = ex.submit(timed_batch, b, p2.pid)
                    fa.result(); fb.result()
                diff_pid_elapsed = time.monotonic() - t_start
                self.assertLess(diff_pid_elapsed, 0.46, f"different-PID batches serialized unexpectedly! elapsed={diff_pid_elapsed:.3f}s")
        finally:
            p1.terminate(); p2.terminate()
            p1.wait(timeout=2); p2.wait(timeout=2)

    def test_l2_foreground_fifo_serialization_and_queue_handoff(self):
        # Bootstrap broker via a quick client
        with LiveClient(self.td) as boot:
            self.assertTrue(payload(boot.tool("status"))["brokerMode"])

        events = []
        ev_lock = threading.Lock()
        c1_ready = threading.Event()
        c2_queued = threading.Event()

        def holder(name, hold_sec, wait_event=None, signal_event=None):
            if wait_event:
                wait_event.wait(timeout=3.0)
            with RawBrokerConn(self.sock_path, name) as conn:
                if signal_event and name == "fg-2":
                    # Let fg-2 enter the queue before fg-3 starts
                    threading.Timer(0.06, signal_event.set).start()
                res = conn.rpc("broker/fg_acquire", {"wait_ms": 5000, "restore_app": False, "restore_cursor": False, "skip_yield": True})
                self.assertTrue(res["ok"], res)
                t_acq = time.monotonic()
                with ev_lock:
                    events.append(("acquire", name, t_acq, res.get("handedOff", False)))
                if signal_event and name == "fg-1":
                    signal_event.set()
                time.sleep(hold_sec)
                t_rel = time.monotonic()
                with ev_lock:
                    events.append(("release", name, t_rel, None))
                conn.rpc("broker/fg_release", {"token": res["token"], "restore_on_empty": False})

        t1 = threading.Thread(target=holder, args=("fg-1", 0.25, None, c1_ready))
        t2 = threading.Thread(target=holder, args=("fg-2", 0.12, c1_ready, c2_queued))
        t3 = threading.Thread(target=holder, args=("fg-3", 0.08, c2_queued, None))
        t1.start(); t2.start(); t3.start()
        t1.join(timeout=6); t2.join(timeout=6); t3.join(timeout=6)

        order = [(kind, name) for kind, name, _, _ in events]
        self.assertEqual(order, [
            ("acquire", "fg-1"), ("release", "fg-1"),
            ("acquire", "fg-2"), ("release", "fg-2"),
            ("acquire", "fg-3"), ("release", "fg-3"),
        ])
        handoffs = {name: ho for kind, name, _, ho in events if kind == "acquire"}
        self.assertFalse(handoffs["fg-1"])
        self.assertTrue(handoffs["fg-2"])
        self.assertTrue(handoffs["fg-3"])

    def test_l3_lease_lifecycle_conflict_expiry_and_disconnect_cleanup(self):
        p1 = subprocess.Popen(["/bin/sleep", "30"])
        p2 = subprocess.Popen(["/bin/sleep", "30"])
        try:
            with LiveClient(self.td, {"MAC_CONTROL_LOCK_TIMEOUT_MS": "200"}) as a, \
                 LiveClient(self.td, {"MAC_CONTROL_LOCK_TIMEOUT_MS": "200"}) as b:
                # Acquire + idempotent renew
                l1 = payload(a.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "ttl_sec": 5, "reason": "editing"}))
                self.assertTrue(l1["ok"] and not l1["renewed"])
                l1_again = payload(a.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "ttl_sec": 8}))
                self.assertTrue(l1_again["ok"] and l1_again["renewed"] and l1_again["leaseId"] == l1["leaseId"])

                # Conflict on same PID for Client B (both lease & mutating batch)
                b_acq = b.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "wait_ms": 120})
                self.assertTrue(b_acq["isError"])
                self.assertTrue(payload(b_acq).get("leaseConflict"))

                b_batch = b.tool("batch", {"steps": [{"tool": "ax_action", "args": {"pid": p1.pid, "ref": "e1", "action": "focus"}}], "observe": False})
                self.assertTrue(b_batch["isError"])
                self.assertTrue(payload(b_batch).get("leaseConflict"))

                # Different PID succeeds immediately for Client B
                b_other = payload(b.tool("lease", {"action": "acquire", "scope": "app", "pid": p2.pid, "ttl_sec": 5}))
                self.assertTrue(b_other["ok"])

                # Release wakes/unblocks Client B
                rel = payload(a.tool("lease", {"action": "release", "lease_id": l1["leaseId"]}))
                self.assertEqual(rel["releasedCount"], 1)
                b_now = payload(b.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "ttl_sec": 1.0}))
                self.assertTrue(b_now["ok"])

                # TTL auto-expiry: Client A waits ~1.0s and acquires once B's 1.0s lease expires
                t0 = time.monotonic()
                a_after = payload(a.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "wait_ms": 2500, "ttl_sec": 5}))
                self.assertTrue(a_after["ok"])
                self.assertGreaterEqual(time.monotonic() - t0, 0.7)

            # Crash / SIGKILL auto-release test
            crasher = LiveClient(self.td)
            try:
                held = payload(crasher.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "ttl_sec": 30}))
                self.assertTrue(held["ok"])
                crasher.kill()
            finally:
                try:
                    crasher.proc.wait(timeout=2)
                except Exception:
                    pass

            with LiveClient(self.td) as survivor:
                t0 = time.monotonic()
                got = payload(survivor.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "wait_ms": 2000, "ttl_sec": 5}))
                self.assertTrue(got["ok"])
                self.assertLess(time.monotonic() - t0, 1.0, "lease was not promptly released on client crash!")
        finally:
            p1.terminate(); p2.terminate()
            p1.wait(timeout=2); p2.wait(timeout=2)

    def test_peekaboo_proxy_respects_broker_foreground_lease_and_shared_input_clock(self):
        echo = """#!/usr/bin/env python3
import json, sys
for line in sys.stdin:
    m = json.loads(line)
    print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": {"content": [{"type": "text", "text": "pboo-ok"}], "isError": False}}), flush=True)
"""
        pboo = fake_bin(self.td, "pboo", echo)
        with LiveClient(self.td) as holder:
            # 1) Holder acquires L3 foreground lease
            fg_lease = payload(holder.tool("lease", {"action": "acquire", "scope": "foreground", "ttl_sec": 15}))
            self.assertTrue(fg_lease["ok"])

            env = {
                **os.environ,
                "XDG_CACHE_HOME": self.td,
                "MAC_CONTROL_HUD": "0",
                "MAC_CONTROL_MODE": "drive",
                "MAC_CONTROL_POLITE_YIELD": "0",
                "MAC_CONTROL_OBSERVE": "0",
                "MAC_CONTROL_LOCK_TIMEOUT_MS": "200",
            }
            with subprocess.Popen([sys.executable, script("peekaboo-mcp-proxy.py"), pboo], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env) as p:
                # Mutating click MUST be blocked by broker L3 foreground lease!
                p.stdin.write(json.dumps(call("click", {"coords": "10,10"}, 1)).encode() + b"\n")
                p.stdin.flush()
                r1 = json.loads(p.stdout.readline())
                self.assertTrue(r1["result"]["isError"])
                self.assertTrue(payload(r1["result"]).get("leaseConflict"))

                # Read-only see MUST still pass through!
                p.stdin.write(json.dumps(call("see", {}, 2)).encode() + b"\n")
                p.stdin.flush()
                r2 = json.loads(p.stdout.readline())
                self.assertFalse(r2["result"]["isError"])
                self.assertEqual(r2["result"]["content"][0]["text"], "pboo-ok")

                # Release L3 foreground lease -> mutating click now succeeds!
                self.assertEqual(payload(holder.tool("lease", {"action": "release", "lease_id": fg_lease["leaseId"]}))["releasedCount"], 1)
                p.stdin.write(json.dumps(call("click", {"coords": "10,10"}, 3)).encode() + b"\n")
                p.stdin.flush()
                r3 = json.loads(p.stdout.readline())
                self.assertFalse(r3["result"]["isError"])
                self.assertEqual(r3["result"]["content"][0]["text"], "pboo-ok")
                p.stdin.close()

            # 2) Verify shared agent input clock prevents false yield in Peekaboo proxy
            with RawBrokerConn(self.sock_path, "native-inputter") as conn:
                conn.rpc("broker/record_input", {})
            bc = proxy.BrokerClient()
            try:
                with mock.patch.object(proxy.hud, "CACHE_DIR", os.path.join(self.td, "antigravity-mac-control")), \
                     mock.patch.object(proxy, "_ACTIVE_BROKER", bc), \
                     mock.patch.object(proxy, "_LAST_AGENT_INPUT_TS", -99.0), \
                     mock.patch.object(proxy, "_seconds_since_last_input", return_value=0.05), \
                     mock.patch.object(proxy.time, "sleep") as slp, \
                     mock.patch.dict(os.environ, {"MAC_CONTROL_POLITE_YIELD": "1"}):
                    proxy._yield_if_user_active()
                slp.assert_not_called()
            finally:
                bc.close()

    def test_stop_hook_defers_cleanup_while_another_agent_holds_lease(self):
        with LiveClient(self.td) as active_agent:
            ls = payload(active_agent.tool("lease", {"action": "acquire", "scope": "foreground", "ttl_sec": 15}))
            self.assertTrue(ls["ok"])
            marker = os.path.join(self.td, "antigravity-mac-control", "last-gui-activity")
            os.makedirs(os.path.dirname(marker), exist_ok=True)
            with open(marker, "w") as f:
                f.write(f"{time.time():.3f}\n")

            # Another agent's Stop hook fires -> MUST defer cleanup while active_agent holds lease!
            res1 = run([sys.executable, script("stop-modifier-guard.py")], '{"fullyIdle": true}', env={"XDG_CACHE_HOME": self.td})
            self.assertEqual((res1.returncode, res1.stdout), (0, "{}\n"))
            self.assertTrue(os.path.exists(marker), "Stop hook consumed activity while another agent still held a lease!")

            # Once active_agent releases the lease, Stop hook cleans up normally
            active_agent.tool("lease", {"action": "release", "lease_id": ls["leaseId"]})
            res2 = run([sys.executable, script("stop-modifier-guard.py")], '{"fullyIdle": true}', env={"XDG_CACHE_HOME": self.td})
            self.assertEqual((res2.returncode, res2.stdout), (0, "{}\n"))
            self.assertFalse(os.path.exists(marker), "Stop hook failed to clean up after all agents became idle!")

    def test_broker_idle_shutdown_and_cleanup(self):
        with LiveClient(self.td, {"MAC_CONTROL_BROKER_IDLE_SEC": "1"}) as c:
            st = payload(c.tool("status"))
            self.assertTrue(st["brokerMode"])
            bpid = st["brokerPid"]
        # After last client disconnects, broker should auto-exit after ~1-2s idle and clean up socket/pid
        deadline = time.monotonic() + 5.0
        while os.path.exists(self.sock_path) and time.monotonic() < deadline:
            time.sleep(0.1)
        self.assertFalse(os.path.exists(self.sock_path), "broker.sock was not cleaned up on idle exit")
        with self.assertRaises(ProcessLookupError):
            os.kill(bpid, 0)

    def test_broker_sigterm_cleans_up_socket_and_pid(self):
        with LiveClient(self.td) as c:
            st = payload(c.tool("status"))
            bpid = st["brokerPid"]
            self.assertTrue(os.path.exists(self.sock_path))
        os.kill(bpid, signal.SIGTERM)
        deadline = time.monotonic() + 3.0
        while os.path.exists(self.sock_path) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(os.path.exists(self.sock_path), "broker.sock was not cleaned up on SIGTERM")
        with self.assertRaises(ProcessLookupError):
            os.kill(bpid, 0)

    def test_active_mutating_ops_cleanup_on_fg_crash_and_bogus_release(self):
        with LiveClient(self.td) as observer:
            self.assertTrue(payload(observer.tool("status"))["brokerMode"])
            # 1) Crash while holding broker/fg_acquire -> activeMutatingOps MUST drop back to 0!
            crasher = RawBrokerConn(self.sock_path, "crasher-pb")
            acq = crasher.rpc("broker/fg_acquire", {"wait_ms": 1000, "restore_app": False, "restore_cursor": False, "skip_yield": True})
            self.assertTrue(acq["ok"], acq)
            self.assertEqual(payload(observer.tool("status"))["activeMutatingOps"], 1)
            crasher.close()
            deadline = time.monotonic() + 2.0
            while time.monotonic() < deadline:
                st = payload(observer.tool("status"))
                if st["activeMutatingOps"] == 0 and not st["activeForeground"]:
                    break
                time.sleep(0.03)
            st = payload(observer.tool("status"))
            self.assertEqual((st["activeMutatingOps"], st["activeForeground"]), (0, False))

            # 2) Bogus fg_release from another client MUST NOT decrement holder's activeMutatingOps!
            with RawBrokerConn(self.sock_path, "holder-pb") as holder, RawBrokerConn(self.sock_path, "rogue-pb") as rogue:
                h_acq = holder.rpc("broker/fg_acquire", {"wait_ms": 1000, "restore_app": False, "restore_cursor": False, "skip_yield": True})
                self.assertTrue(h_acq["ok"])
                bogus = rogue.rpc("broker/fg_release", {"token": h_acq["token"], "restore_on_empty": False})
                self.assertFalse(bogus["released"])
                self.assertEqual(payload(observer.tool("status"))["activeMutatingOps"], 1)
                dup_wrong = holder.rpc("broker/fg_release", {"token": "wrong-tok", "restore_on_empty": False})
                self.assertFalse(dup_wrong["released"])
                self.assertEqual(payload(observer.tool("status"))["activeMutatingOps"], 1)
                rel = holder.rpc("broker/fg_release", {"token": h_acq["token"], "restore_on_empty": False})
                self.assertTrue(rel["released"])
                self.assertEqual(payload(observer.tool("status"))["activeMutatingOps"], 0)

    def test_l3_acquire_waits_for_active_l2_and_l1_from_other_agents(self):
        p1 = subprocess.Popen(["/bin/sleep", "30"])
        try:
            with LiveClient(self.td) as a, LiveClient(self.td) as b:
                self.assertTrue(payload(a.tool("status"))["brokerMode"])
                # 1) L2 foreground active -> L3 foreground acquire from another agent MUST wait/conflict!
                with RawBrokerConn(self.sock_path, "fg-active") as fg_conn:
                    acq = fg_conn.rpc("broker/fg_acquire", {"wait_ms": 1000, "restore_app": False, "restore_cursor": False, "skip_yield": True})
                    self.assertTrue(acq["ok"])
                    denied = b.tool("lease", {"action": "acquire", "scope": "foreground", "wait_ms": 100, "ttl_sec": 5})
                    self.assertTrue(denied["isError"])
                    self.assertTrue(payload(denied).get("busy") and payload(denied).get("leaseConflict"))
                    fg_conn.rpc("broker/fg_release", {"token": acq["token"], "restore_on_empty": False})
                allowed = payload(b.tool("lease", {"action": "acquire", "scope": "foreground", "wait_ms": 500, "ttl_sec": 5}))
                self.assertTrue(allowed["ok"])
                b.tool("lease", {"action": "release", "lease_id": allowed["leaseId"]})

                # 2) L1 PID active inside batch -> L3 app lease on same PID MUST wait until batch finishes!
                batch_done = threading.Event()
                def run_slow_batch():
                    a.tool("batch", {"steps": [{"tool": "sleep", "args": {"ms": 300}}, {"tool": "ax_action", "args": {"pid": p1.pid, "ref": "e999", "action": "focus"}}], "observe": False})
                    batch_done.set()
                t = threading.Thread(target=run_slow_batch)
                t.start()
                time.sleep(0.06)
                denied_l1 = b.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "wait_ms": 80, "ttl_sec": 5})
                self.assertTrue(denied_l1["isError"])
                self.assertTrue(payload(denied_l1).get("busy"))
                t.join(timeout=3)
                self.assertTrue(batch_done.is_set())
                ok_l1 = payload(b.tool("lease", {"action": "acquire", "scope": "app", "pid": p1.pid, "wait_ms": 500, "ttl_sec": 5}))
                self.assertTrue(ok_l1["ok"])
        finally:
            p1.terminate(); p1.wait(timeout=2)

    def test_peekaboo_pipelined_calls_batch_release_and_broker_observer(self):
        slow_pboo = fake_bin(self.td, "pboo_slow", """#!/usr/bin/env python3
import json, sys, time
for line in sys.stdin:
    m = json.loads(line)
    if isinstance(m, list):
        out = [{"jsonrpc":"2.0","id":x["id"],"result":{"content":[{"type":"text","text":"pboo-batch-ok"}],"isError":False}} for x in m]
        print(json.dumps(out), flush=True)
    else:
        if m["id"] == 1:
            time.sleep(0.25)
        print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":{"content":[{"type":"text","text":"pboo-ok"}],"isError":False}}), flush=True)
""")
        with LiveClient(self.td) as obs:
            self.assertTrue(payload(obs.tool("status"))["brokerMode"])
            env = {
                **os.environ,
                "XDG_CACHE_HOME": self.td,
                "MAC_CONTROL_HUD": "0",
                "MAC_CONTROL_MODE": "drive",
                "MAC_CONTROL_POLITE_YIELD": "0",
                "MAC_CONTROL_OBSERVE": "0",
                "MAC_CONTROL_LOCK_TIMEOUT_MS": "900",
            }
            # 1) JSON-RPC batch request + response MUST release fg_token cleanly!
            with subprocess.Popen([sys.executable, script("peekaboo-mcp-proxy.py"), slow_pboo], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env) as p:
                p.stdin.write(json.dumps([call("click", {"coords": "1,1"}, 10), call("click", {"coords": "2,2"}, 11)]).encode() + b"\n")
                p.stdin.flush()
                batch_reply = json.loads(p.stdout.readline())
                self.assertEqual(len(batch_reply), 2)
                time.sleep(0.05)
                st = payload(obs.tool("status"))
                self.assertEqual((st["activeForeground"], st["activeMutatingOps"]), (False, 0))
                p.stdin.close()

            # 2) Pipelined Call 1 (0.25s) + Call 2 while another agent tries to acquire L3:
            #    Call 1 MUST finish in ~0.25s without stalling on BrokerClient._lock!
            with subprocess.Popen([sys.executable, script("peekaboo-mcp-proxy.py"), slow_pboo], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env) as p:
                t0 = time.monotonic()
                p.stdin.write(json.dumps(call("click", {"coords": "1,1"}, 1)).encode() + b"\n")
                p.stdin.flush()
                time.sleep(0.05)
                p.stdin.write(json.dumps(call("click", {"coords": "2,2"}, 2)).encode() + b"\n")
                p.stdin.flush()
                r1 = json.loads(p.stdout.readline())
                t_r1 = time.monotonic() - t0
                r2 = json.loads(p.stdout.readline())
                self.assertEqual((r1["id"], r2["id"]), (1, 2))
                self.assertLess(t_r1, 0.55, f"Call 1 stalled on pipelined Call 2! t_r1={t_r1:.3f}s")
                p.stdin.close()

            # 3) Observer with MAC_CONTROL_OBSERVE=1 routes observe_front via shared broker
            obs_env = {**env, "MAC_CONTROL_OBSERVE": "1"}
            with subprocess.Popen([sys.executable, script("peekaboo-mcp-proxy.py"), slow_pboo], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=obs_env) as p:
                p.stdin.write(json.dumps(call("click", {"coords": "5,5"}, 3)).encode() + b"\n")
                p.stdin.flush()
                r3 = json.loads(p.stdout.readline())
                self.assertEqual(r3["id"], 3)
                self.assertFalse(r3["result"]["isError"])
                p.stdin.close()

    def test_long_cache_path_trailing_slash_broker_socket_parity(self):
        stop_mod = load_script_module("ma_stop_long", "stop-modifier-guard.py")
        with tempfile.TemporaryDirectory(dir="/tmp") as base:
            long_home = os.path.join(base, "a" * 45, "b" * 45) + "/"
            os.makedirs(long_home, exist_ok=True)
            swift_sock = None
            try:
                with LiveClient(long_home) as c:
                    self.assertTrue(payload(c.tool("status"))["brokerMode"])
                    meta_path = os.path.join(long_home, "antigravity-mac-control", "broker.meta")
                    with open(meta_path) as f:
                        swift_sock = json.load(f)["socketPath"]
                    self.assertLess(len(swift_sock.encode("utf-8")), 100)
                    cdir = os.path.join(long_home, "antigravity-mac-control")
                    py_stop_sock = stop_mod._resolve_socket_path_fast(cdir, "broker.sock")
                    self.assertEqual(swift_sock, py_stop_sock)
                    with mock.patch.object(proxy.hud, "CACHE_DIR", cdir):
                        self.assertEqual(swift_sock, proxy._resolve_broker_socket_path())
                    # Verify Stop hook actually talks to the long-path broker & defers cleanup while leased!
                    ls = payload(c.tool("lease", {"action": "acquire", "scope": "foreground", "ttl_sec": 10}))
                    self.assertTrue(ls["ok"])
                    marker = os.path.join(cdir, "last-gui-activity")
                    with open(marker, "w") as f:
                        f.write(f"{time.time():.3f}\n")
                    res = run([sys.executable, script("stop-modifier-guard.py")], '{"fullyIdle": true}', env={"XDG_CACHE_HOME": long_home})
                    self.assertEqual((res.returncode, res.stdout), (0, "{}\n"))
                    self.assertTrue(os.path.exists(marker), "Stop hook missed long-path broker socket!")
            finally:
                if swift_sock and os.path.exists(swift_sock):
                    try:
                        with RawBrokerConn(swift_sock, "long-clean") as rc:
                            rc.rpc("broker/shutdown", {"force": True})
                    except Exception:
                        pass

    def test_background_mode_batch_rejects_fg_without_acquiring_foreground_lock(self):
        with LiveClient(self.td) as holder, LiveClient(self.td, {"MAC_CONTROL_MODE": "background", "MAC_CONTROL_LOCK_TIMEOUT_MS": "200"}) as bg:
            ls = payload(holder.tool("lease", {"action": "acquire", "scope": "foreground", "ttl_sec": 10}))
            self.assertTrue(ls["ok"])
            r = bg.tool("batch", {"steps": [{"tool": "bg_input", "args": {"app": "Finder", "action": "click", "x": 5, "y": 5, "fallback_foreground": True}}], "observe": False})
            self.assertTrue(r["isError"])
            body = payload(r)
            self.assertFalse(body.get("leaseConflict"), f"background mode batch wrongly waited on foreground lease: {body}")
            self.assertEqual(body["results"][0].get("blockedByMode"), "background")

    def test_bin_sig_auto_recycle_idle_vs_busy(self):
        with LiveClient(self.td, {"MAC_CONTROL_BIN_HASH": "hash_v1"}) as c1:
            pid1 = payload(c1.tool("status"))["brokerPid"]
            # While c1 is connected, c2 with new bin hash MUST NOT disrupt pid1
            with LiveClient(self.td, {"MAC_CONTROL_BIN_HASH": "hash_v2"}) as c2:
                self.assertEqual(payload(c2.tool("status"))["brokerPid"], pid1)
        # Once broker is idle, c3 with new bin hash MUST cleanly recycle broker
        with LiveClient(self.td, {"MAC_CONTROL_BIN_HASH": "hash_v2"}) as c3:
            st3 = payload(c3.tool("status"))
            self.assertTrue(st3["brokerMode"])
            self.assertNotEqual(st3["brokerPid"], pid1)

    def test_thin_client_auto_reconnects_after_broker_crash(self):
        with LiveClient(self.td) as c:
            st1 = payload(c.tool("status"))
            self.assertTrue(st1["brokerMode"])
            bpid1 = st1["brokerPid"]
            os.kill(bpid1, signal.SIGKILL)
            time.sleep(0.1)
            # 1) Idle crash: next RPC MUST transparently spawn a fresh broker and succeed!
            st2 = payload(c.tool("status"))
            self.assertTrue(st2["brokerMode"])
            bpid2 = st2["brokerPid"]
            self.assertNotEqual(bpid2, bpid1)

            # 2) In-flight crash: kill broker mid-sleep -> orphaned RPC MUST receive JSON-RPC error (no hang),
            #    and the following RPC MUST transparently reconnect to a 3rd broker!
            c.proc.stdin.write(json.dumps(call("batch", {"steps": [{"tool": "sleep", "args": {"ms": 2000}}], "observe": False}, 55)).encode() + b"\n")
            c.proc.stdin.flush()
            time.sleep(0.08)
            os.kill(bpid2, signal.SIGKILL)
            err_msg = json.loads(c.proc.stdout.readline())
            self.assertEqual(err_msg["id"], 55)
            self.assertIn("error", err_msg)
            st3 = payload(c.tool("status"))
            self.assertTrue(st3["brokerMode"])
            self.assertNotEqual(st3["brokerPid"], bpid2)

    def test_abort_flag_unblocks_waiting_lease_immediately(self):
        with LiveClient(self.td) as a, LiveClient(self.td) as b:
            ls = payload(a.tool("lease", {"action": "acquire", "scope": "foreground", "ttl_sec": 15}))
            self.assertTrue(ls["ok"])
            abort_path = os.path.join(self.td, "antigravity-mac-control", "abort.flag")
            def trigger_abort():
                time.sleep(0.12)
                with open(abort_path, "w") as f:
                    f.write(f"{time.time():.3f}\n")
            threading.Thread(target=trigger_abort, daemon=True).start()
            t0 = time.monotonic()
            res = b.tool("lease", {"action": "acquire", "scope": "foreground", "wait_ms": 5000})
            elapsed = time.monotonic() - t0
            self.assertTrue(res["isError"])
            self.assertTrue(payload(res).get("aborted"))
            self.assertLess(elapsed, 1.0, f"abort did not unblock waiting lease promptly: {elapsed:.2f}s")
            a.tool("status", {"clear_abort": True})


if __name__ == "__main__":
    unittest.main()
