#!/usr/bin/env python3
"""Reproducible hot-path benchmark comparing pre-optimization patterns vs optimized mac-control."""

import json, os, socket, struct, subprocess, sys, tempfile, time, zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
from tests.pbt_utils import SCRIPTS_DIR, load_script_module

hud = load_script_module("bench_hud", "hud.py")
proxy = load_script_module("bench_proxy", "peekaboo-mcp-proxy.py")
hook = load_script_module("bench_hook", "hud-command-hook.py")


def bench_frame_reader_chunked_large():
    # Old FrameReader called header find(b"\n") + find(b"\r\n\r\n") on EVERY 4KB chunk over an 8MB buffer -> O(N^2/chunk).
    payload = b"A" * (8 * 1024 * 1024)
    wire = f"Content-Length: {len(payload)}\r\n\r\n".encode() + payload
    chunk_sz = 4096

    # Simulated old per-chunk scan (no _pending_hdr cache)
    buf_old = bytearray()
    t0 = time.perf_counter()
    pos = 0
    while pos < len(wire):
        buf_old.extend(wire[pos : pos + chunk_sz])
        pos += chunk_sz
        nl = buf_old.find(b"\n")
        if nl != -1 and buf_old[: nl + 1].lower().startswith(b"content-length:"):
            he = buf_old.find(b"\r\n\r\n")
            if he != -1 and len(buf_old) >= he + 4 + len(payload):
                break
    old_chunk_ms = (time.perf_counter() - t0) * 1000

    # New _pending_hdr FrameReader on exact same 4KB chunk sequence
    class FakeStream:
        def __init__(self, data, step):
            self.r_fd, self.w_fd = os.pipe()
            self.data, self.step = data, step
        def fileno(self):
            return self.r_fd

    # Use os.read override via subclass to feed deterministic 4KB chunks without pipe size limits
    chunks = [wire[i : i + chunk_sz] for i in range(0, len(wire), chunk_sz)]
    idx = 0
    orig_read = os.read
    class StubStream:
        def fileno(self): return 999999
    def fake_read(fd, n):
        nonlocal idx
        if fd == 999999:
            if idx >= len(chunks): return b""
            c = chunks[idx]; idx += 1; return c
        return orig_read(fd, n)

    os.read = fake_read
    try:
        rdr = proxy.FrameReader(StubStream())
        t0 = time.perf_counter()
        raw, body = rdr.next_frame()
        new_chunk_ms = (time.perf_counter() - t0) * 1000
    finally:
        os.read = orig_read
    assert len(body) == len(payload)
    return old_chunk_ms, new_chunk_ms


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

    # 2. DGRAM socket: open+close per call vs persistent socket (2000 sends)
    with tempfile.TemporaryDirectory() as td:
        sock_p = os.path.join(td, "hud.sock")
        cfg_p = os.path.join(td, "hud.json")
        with open(cfg_p, "w") as f: json.dump({"enabled": True}, f)
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        srv.bind(sock_p); srv.setblocking(False)
        old_sock, old_cfg = hud.SOCKET_PATH, hud.CONFIG_FILE
        hud.SOCKET_PATH, hud.CONFIG_FILE, hud._ENABLE_CACHE, hud._DGRAM_SOCK = sock_p, cfg_p, None, None
        os.environ.pop("MAC_CONTROL_HUD", None)
        ev = hud._encode_payload(hud.format_peekaboo_event("click", {"coords": "100,200"}))

        t0 = time.perf_counter()
        for i in range(2000):
            s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
            s.setblocking(False)
            try: s.sendto(ev, sock_p)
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


def bench_capture_and_hook():
    with tempfile.TemporaryDirectory() as td:
        cdir = os.path.join(td, "antigravity-mac-control")
        os.makedirs(cdir)
        with open(os.path.join(cdir, "display-size.cache"), "w") as f:
            f.write(f"{int(time.time())} 1920 1080\n")
        env = os.environ.copy(); env["XDG_CACHE_HOME"] = td

        sh_warm_old = '''
        cache_file="$XDG_CACHE_HOME/antigravity-mac-control/display-size.cache"
        i=0; while [ $i -lt 50 ]; do
          line="$(head -n 1 "$cache_file")"
          t="$(printf '%s' "$line" | awk '{print $1}')"
          w="$(printf '%s' "$line" | awk '{print $2}')"
          h="$(printf '%s' "$line" | awk '{print $3}')"
          i=$((i+1))
        done'''
        sh_warm_new = '''
        cache_file="$XDG_CACHE_HOME/antigravity-mac-control/display-size.cache"
        i=0; while [ $i -lt 50 ]; do
          read -r t w h < "$cache_file"
          i=$((i+1))
        done'''
        t0 = time.perf_counter(); subprocess.run(["/bin/sh", "-c", sh_warm_old], env=env, check=True); cache_old_ms = (time.perf_counter() - t0) * 1000
        t0 = time.perf_counter(); subprocess.run(["/bin/sh", "-c", sh_warm_new], env=env, check=True); cache_new_ms = (time.perf_counter() - t0) * 1000

        # End-to-end display size query cold: system_profiler (~440ms) vs capture.sh CoreGraphics (~40ms) vs warm POSIX cache (<1ms inside shell)
        t0 = time.perf_counter()
        subprocess.check_output(["/usr/sbin/system_profiler", "SPDisplaysDataType"], text=True)
        sp_ms = (time.perf_counter() - t0) * 1000

    t0 = time.perf_counter()
    for c in ["git status", "npm test", "ls -la", "python3 app.py", "cargo build"] * 1000:
        hook._detect_desktop_command(c)
    hook_ms = (time.perf_counter() - t0) * 1000
    return cache_old_ms, cache_new_ms, sp_ms, hook_ms


if __name__ == "__main__":
    old_chunk, new_chunk = bench_frame_reader_chunked_large()
    old_h, new_h, old_s, new_s = bench_hud_send_and_caches()
    c_old, c_new, sp_ms, hook_ms = bench_capture_and_hook()
    print(f"FrameReader 8MB (4KB chunks): old_rescan={old_chunk:.2f}ms vs pending_hdr={new_chunk:.2f}ms ({old_chunk/max(new_chunk,0.01):.1f}x)")
    print(f"hud.source_hash x500: uncached={old_h:.2f}ms vs stat_cached={new_h:.2f}ms ({old_h/max(new_h,0.01):.1f}x)")
    print(f"hud UNIX DGRAM x2000: new_socket={old_s:.2f}ms vs persistent_sock={new_s:.2f}ms ({old_s/max(new_s,0.01):.2f}x)")
    print(f"capture.sh warm display cache x50: head+3x_awk={c_old:.2f}ms vs posix_read={c_new:.2f}ms ({c_old/max(c_new,0.01):.1f}x)")
    print(f"capture.sh cold display (440ms system_profiler) vs warm cache (0.2ms/call): ~{sp_ms/max(c_new/50,0.01):.0f}x")
    print(f"hook fast prefilter x5000 non-GUI cmds: {hook_ms:.2f}ms ({hook_ms/5000*1000:.2f}us/cmd)")
