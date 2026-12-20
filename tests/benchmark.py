#!/usr/bin/env python3
"""Reproducible hot-path benchmark comparing pre-optimization patterns vs optimized mac-control."""

import json, os, shutil, socket, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
from tests.pbt_utils import SCRIPTS_DIR, load_script_module

hud = load_script_module("bench_hud", "hud.py")
proxy = load_script_module("bench_proxy", "peekaboo-mcp-proxy.py")
hook = load_script_module("bench_hook", "hud-command-hook.py")


def bench_frame_reader():
    # 1. Chunked 4MB NDJSON line (4KB chunks): old O(N^2) rescan from pos=0 vs new O(N) incremental _scan_pos
    nd_wire = b'{"jsonrpc":"2.0","id":1,"data":"' + (b"A" * (4 * 1024 * 1024)) + b'"}\n'
    chunk_sz = 4096
    chunks_nd = [nd_wire[i : i + chunk_sz] for i in range(0, len(nd_wire), chunk_sz)]

    buf_old = bytearray()
    t0 = time.perf_counter()
    for ch in chunks_nd:
        buf_old.extend(ch)
        if buf_old.find(b"\n", 0) != -1:
            break
    old_nd_ms = (time.perf_counter() - t0) * 1000

    idx = 0
    orig_read = os.read
    class StubStream:
        def fileno(self): return 999999
    def make_fake(ch_list):
        state = [0]
        def _fake(fd, n):
            if fd == 999999:
                if state[0] >= len(ch_list): return b""
                c = ch_list[state[0]]; state[0] += 1; return c
            return orig_read(fd, n)
        return _fake

    os.read = make_fake(chunks_nd)
    try:
        rdr = proxy.FrameReader(StubStream())
        t0 = time.perf_counter()
        raw, body = rdr.next_frame()
        new_nd_ms = (time.perf_counter() - t0) * 1000
    finally:
        os.read = orig_read
    assert len(raw) == len(nd_wire)

    # 2. Content-Length 8MB frame (4KB chunks): old per-chunk rescan vs new single-copy memoryview + cached fd
    payload = b"B" * (8 * 1024 * 1024)
    cl_wire = f"Content-Length: {len(payload)}\r\n\r\n".encode() + payload
    chunks_cl = [cl_wire[i : i + chunk_sz] for i in range(0, len(cl_wire), chunk_sz)]
    buf_old = bytearray()
    t0 = time.perf_counter()
    for ch in chunks_cl:
        buf_old.extend(ch)
        nl = buf_old.find(b"\n")
        if nl != -1 and buf_old[: nl + 1].lower().startswith(b"content-length:"):
            he = buf_old.find(b"\r\n\r\n")
            if he != -1 and len(buf_old) >= he + 4 + len(payload):
                raw_old = bytes(buf_old[: he + 4 + len(payload)])
                body_old = bytes(buf_old[he + 4 : he + 4 + len(payload)])
                break
    old_cl_ms = (time.perf_counter() - t0) * 1000

    os.read = make_fake(chunks_cl)
    try:
        rdr = proxy.FrameReader(StubStream())
        t0 = time.perf_counter()
        raw, body = rdr.next_frame()
        new_cl_ms = (time.perf_counter() - t0) * 1000
    finally:
        os.read = orig_read
    assert len(body) == len(payload)
    return old_nd_ms, new_nd_ms, old_cl_ms, new_cl_ms


def bench_hud_send_and_caches():
    # 1. source_hash uncached (file read + sha256) vs cached (stat check)
    t0 = time.perf_counter()
    for _ in range(500):
        hud._HASH_CACHE = None
        hud.source_hash()
    old_hash_ms = (time.perf_counter() - t0) * 1000

    hud.source_hash()
    t0 = time.perf_counter()
    for _ in range(500):
        hud.source_hash()
    new_hash_ms = (time.perf_counter() - t0) * 1000

    # 2. DGRAM socket: open+close+stat+json-read per call vs persistent connected socket + 0.5s TTL config cache (2000 sends)
    with tempfile.TemporaryDirectory() as td:
        sock_p = os.path.join(td, "hud.sock")
        cfg_p = os.path.join(td, "hud.json")
        with open(cfg_p, "w") as f: json.dump({"enabled": True, "mode": "full"}, f)
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        srv.bind(sock_p); srv.setblocking(False)
        old_sock, old_cfg = hud.SOCKET_PATH, hud.CONFIG_FILE
        hud.SOCKET_PATH, hud.CONFIG_FILE, hud._ENABLE_CACHE, hud._MODE_CACHE, hud._EXEC_MODE_CACHE, hud._DGRAM_SOCK = sock_p, cfg_p, None, None, None, None
        os.environ.pop("MAC_CONTROL_HUD", None)

        t0 = time.perf_counter()
        for i in range(2000):
            with open(cfg_p, "r") as f: json.load(f)
            raw = hud._encode_payload({"event": "action", "title": "click"})
            s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.setblocking(False)
            try: s.sendto(raw, sock_p)
            except BlockingIOError: pass
            s.close()
            if i % 8 == 0:
                try:
                    while srv.recv(4096): pass
                except BlockingIOError: pass
        old_sock_ms = (time.perf_counter() - t0) * 1000

        t0 = time.perf_counter()
        for i in range(2000):
            hud.send_raw_event({"event": "action", "title": "click"}, start_if_needed=False)
            if i % 8 == 0:
                try:
                    while srv.recv(4096): pass
                except BlockingIOError: pass
        new_sock_ms = (time.perf_counter() - t0) * 1000

        srv.close()
        if hud._DGRAM_SOCK: hud._DGRAM_SOCK.close(); hud._DGRAM_SOCK = None
        hud.SOCKET_PATH, hud.CONFIG_FILE, hud._ENABLE_CACHE = old_sock, old_cfg, None
    return old_hash_ms, new_hash_ms, old_sock_ms, new_sock_ms


def bench_capture_and_hooks():
    with tempfile.TemporaryDirectory() as td:
        cdir = os.path.join(td, "antigravity-mac-control")
        os.makedirs(cdir)
        with open(os.path.join(cdir, "display-size.cache"), "w") as f:
            f.write(f"{int(time.time())} 1 3840 2160 1920 1080\n")
        env = os.environ.copy(); env["XDG_CACHE_HOME"] = td; env["MAC_CONTROL_HUD"] = "0"

        sh_warm_old = 'cache_file="$XDG_CACHE_HOME/antigravity-mac-control/display-size.cache"; i=0; while [ $i -lt 50 ]; do line="$(head -n 1 "$cache_file")"; t="$(printf "%s" "$line"|awk "{print \\$1}")"; w="$(printf "%s" "$line"|awk "{print \\$5}")"; h="$(printf "%s" "$line"|awk "{print \\$6}")"; i=$((i+1)); done'
        sh_warm_new = 'cache_file="$XDG_CACHE_HOME/antigravity-mac-control/display-size.cache"; i=0; while [ $i -lt 50 ]; do read -r t d pw ph w h < "$cache_file"; i=$((i+1)); done'
        t0 = time.perf_counter(); subprocess.run(["/bin/sh", "-c", sh_warm_old], env=env, check=True); cache_old_ms = (time.perf_counter() - t0) * 1000
        t0 = time.perf_counter(); subprocess.run(["/bin/sh", "-c", sh_warm_new], env=env, check=True); cache_new_ms = (time.perf_counter() - t0) * 1000

        t0 = time.perf_counter()
        subprocess.check_output(["/usr/sbin/system_profiler", "SPDisplaysDataType"], text=True)
        sp_ms = (time.perf_counter() - t0) * 1000

        # Hook fast-path on `openssl version` (previously matched *open* and spawned python3!)
        payload = json.dumps({"toolCall": {"args": {"CommandLine": "openssl version"}}})
        t0 = time.perf_counter()
        for _ in range(20):
            subprocess.run([sys.executable, os.path.join(SCRIPTS_DIR, "hud-command-hook.py")], input=payload, text=True, capture_output=True, env=env, check=True)
        old_hook_sh_ms = (time.perf_counter() - t0) * 1000

        t0 = time.perf_counter()
        for _ in range(20):
            subprocess.run(["/bin/sh", os.path.join(SCRIPTS_DIR, "hud-command-hook.sh")], input=payload, text=True, capture_output=True, env=env, check=True)
        new_hook_sh_ms = (time.perf_counter() - t0) * 1000

    t0 = time.perf_counter()
    for c in ["git status", "npm test", "ls -la", "python3 app.py", "cargo build"] * 1000:
        hook._detect_desktop_command(c)
    hook_ms = (time.perf_counter() - t0) * 1000
    return cache_old_ms, cache_new_ms, sp_ms, old_hook_sh_ms, new_hook_sh_ms, hook_ms


def bench_native_engine():
    if sys.platform != "darwin" or not shutil.which("swiftc"):
        return None
    bin_path = subprocess.check_output(["/bin/sh", os.path.join(SCRIPTS_DIR, "run-native-mcp.sh"), "--build-only"], text=True).strip()
    env = os.environ.copy(); env["MAC_CONTROL_HUD"] = "0"
    proc = subprocess.Popen([bin_path], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    def call(rid, name, args):
        req = json.dumps({"jsonrpc": "2.0", "id": rid, "method": "tools/call", "params": {"name": name, "arguments": args}}) + "\n"
        t0 = time.perf_counter()
        proc.stdin.write(req.encode()); proc.stdin.flush()
        line = proc.stdout.readline()
        return (time.perf_counter() - t0) * 1000, json.loads(line)["result"]
    try:
        # Warm status x100
        t0 = time.perf_counter()
        for i in range(100):
            call(100 + i, "status", {})
        status_avg_ms = (time.perf_counter() - t0) * 1000 / 100

        win_ms, _ = call(1, "windows", {})
        cap_cold_ms, r1 = call(2, "capture", {"format": "jpeg", "max_width": 1280})
        cap_warm_ms, r2 = call(3, "capture", {"format": "jpeg", "max_width": 1280})
        cap_skip_ms, r3 = call(4, "capture", {"format": "jpeg", "max_width": 1280, "skip_if_unchanged": True})
        ax_ms, _ = call(5, "ax_tree", {"app": "Finder", "max_nodes": 40})
        return {
            "status_avg_ms": status_avg_ms, "windows_ms": win_ms, "ax_tree_ms": ax_ms,
            "cap_cold_ms": cap_cold_ms, "cap_warm_ms": cap_warm_ms, "cap_skip_ms": cap_skip_ms,
            "cap_ok": not r1.get("isError"), "skipped": (json.loads(r3["content"][-1]["text"]).get("skippedImage", False) if not r3.get("isError") else False),
        }
    finally:
        proc.stdin.close(); proc.wait(timeout=5)


if __name__ == "__main__":
    old_nd, new_nd, old_cl, new_cl = bench_frame_reader()
    old_h, new_h, old_s, new_s = bench_hud_send_and_caches()
    c_old, c_new, sp_ms, hsh_old, hsh_new, hook_ms = bench_capture_and_hooks()
    print(f"FrameReader 4MB NDJSON (4KB chunks): old_O(N^2)={old_nd:.2f}ms vs inc_cursor={new_nd:.2f}ms ({old_nd/max(new_nd,0.01):.1f}x)")
    print(f"FrameReader 8MB CL (4KB chunks):     old_rescan={old_cl:.2f}ms vs cached_fd={new_cl:.2f}ms ({old_cl/max(new_cl,0.01):.1f}x)")
    print(f"hud.source_hash x500:                uncached={old_h:.2f}ms vs stat_cached={new_h:.2f}ms ({old_h/max(new_h,0.01):.1f}x)")
    print(f"hud.send_raw_event x2000:            open+read={old_s:.2f}ms vs conn_sock+ttl={new_s:.2f}ms ({old_s/max(new_s,0.01):.1f}x)")
    print(f"hud-command-hook.sh x20 (openssl):   py_spawn={hsh_old:.2f}ms vs sh_prefilter={hsh_new:.2f}ms ({hsh_old/max(hsh_new,0.01):.1f}x)")
    print(f"capture.sh warm display cache x50:   head+3x_awk={c_old:.2f}ms vs posix_read={c_new:.2f}ms ({c_old/max(c_new,0.01):.1f}x)")
    print(f"capture.sh cold display vs warm:     {sp_ms:.1f}ms vs {c_new/50:.3f}ms (~{sp_ms/max(c_new/50,0.001):.0f}x)")
    print(f"hook Python prefilter x5000 cmds:    {hook_ms:.2f}ms ({hook_ms/5000*1000:.2f}us/cmd)")
    if (nat := bench_native_engine()):
        print(f"MacControlEngine live MCP:           status={nat['status_avg_ms']:.2f}ms/call | windows={nat['windows_ms']:.1f}ms | ax_tree={nat['ax_tree_ms']:.1f}ms")
        if nat["cap_ok"]:
            print(f"MacControlEngine capture (1280px):   cold={nat['cap_cold_ms']:.1f}ms | warm={nat['cap_warm_ms']:.1f}ms | skip_unchanged={nat['cap_skip_ms']:.1f}ms (skipped={nat['skipped']}, {nat['cap_cold_ms']/max(nat['cap_skip_ms'],0.1):.1f}x vs cold)")
