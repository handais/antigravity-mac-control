"""Multi-sample latency benchmark of the native engine and Python hot paths.

Usage:
  python3 -m tests.benchmark                # native macOS engine (read-only)
  python3 -m tests.benchmark --python-only  # Linux/macOS Python hot-path latency gates
"""
import importlib.util
import io
import json
import os
import statistics
import subprocess
import sys
import time

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS_DIR = os.path.join(REPO_ROOT, "scripts")

JPEG = {"format": "jpeg", "max_width": 1280}
CASES = [
    ("status", "status", {}, 100),
    ("windows", "windows", {}, 30),
    ("ax_tree Finder", "ax_tree", {"app": "Finder", "max_nodes": 40}, 15),
    ("capture, first", "capture", JPEG, 1),
    ("capture, stream start", "capture", JPEG, 1),
    ("capture, warm", "capture", JPEG, 30),
    ("capture, unchanged", "capture", {**JPEG, "skip_if_unchanged": True}, 30),
    ("ocr_only", "capture", {"ocr_only": True}, 6),
    ("ocr_only fast", "capture", {"ocr_only": True, "ocr_fast": True}, 6),
]


def _load_script(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, os.path.join(SCRIPTS_DIR, filename))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _bench(fn, n: int) -> list[float]:
    for _ in range(min(5, n)):
        fn()
    out = []
    for _ in range(n):
        t0 = time.perf_counter_ns()
        fn()
        out.append((time.perf_counter_ns() - t0) / 1000.0)
    return out


def run_python_only() -> int:
    proxy = _load_script("bench_proxy", "peekaboo-mcp-proxy.py")
    hook = _load_script("bench_hook", "hud-command-hook.py")

    big_b64 = "A" * 524288
    compact_body = json.dumps(
        {"jsonrpc": "2.0", "id": 1, "result": {"content": [{"type": "image", "data": big_b64}]}},
        separators=(",", ":"),
    ).encode()
    pretty_body = json.dumps(
        {"jsonrpc": "2.0", "id": 1, "result": {"content": [{"type": "image", "data": big_b64}]}},
        indent=2,
    ).encode()
    seen = "Screen after this action:\nSave @100,200"
    quoted_cmd = 'echo "a && b" && open -a "Google Chrome" && ls -la'
    cl_frames = b"".join(
        (lambda b: f"Content-Length: {len(b)}\r\n\r\n".encode() + b)(
            json.dumps({"jsonrpc": "2.0", "id": i, "method": "ping"}).encode()
        )
        for i in range(100)
    )
    ct_frames = b"".join(
        (lambda b: f"Content-Type: application/vscode-jsonrpc; charset=utf-8\r\nContent-Length: {len(b)}\r\n\r\n".encode() + b)(
            json.dumps({"jsonrpc": "2.0", "id": i, "method": "ping"}).encode()
        )
        for i in range(100)
    )

    def _drain(data: bytes):
        r = proxy.FrameReader(io.BytesIO(data))
        c = 0
        while r.next_frame()[0] is not None:
            c += 1
        assert c == 100

    gates = [
        ("_append_observation_parts 512KB", lambda: proxy._append_observation_parts(compact_body, seen, True), 60, 50.0),
        ("_append_observation 512KB", lambda: proxy._append_observation(compact_body, seen, True), 60, 120.0),
        ("_append_observation pretty 512KB", lambda: proxy._append_observation(pretty_body, seen, True), 20, 2500.0),
        ("_detect_desktop_command quoted", lambda: hook._detect_desktop_command(quoted_cmd), 200, 15.0),
        ("FrameReader 100 CL frames", lambda: _drain(cl_frames), 80, 120.0),
        ("FrameReader 100 CT+CL frames", lambda: _drain(ct_frames), 80, 120.0),
    ]
    failed = 0
    for label, fn, n, limit_us in gates:
        samples = _bench(fn, n)
        p50 = statistics.median(samples)
        p95 = sorted(samples)[int(0.95 * (len(samples) - 1))]
        status = "PASS" if p50 <= limit_us else "FAIL"
        if status == "FAIL":
            failed += 1
        print(f"{label:34} n={n:<4} p50={p50:7.2f} us  p95={p95:7.2f} us  limit<={limit_us:6.1f} us  [{status}]")
    return 1 if failed else 0


def main():
    if "--python-only" in sys.argv[1:]:
        sys.exit(run_python_only())
    from tests.pbt_utils import call, engine, payload
    with subprocess.Popen([engine()], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env={**os.environ, "MAC_CONTROL_HUD": "0"}) as proc:
        for label, tool, args, runs in CASES:
            times = []
            for _ in range(runs):
                t0 = time.perf_counter()
                proc.stdin.write(json.dumps(call(tool, args)).encode() + b"\n")
                proc.stdin.flush()
                res = json.loads(proc.stdout.readline())["result"]
                times.append((time.perf_counter() - t0) * 1000)
            note = payload(res).get("error") or payload(res).get("backend", "")
            print(f"{label:24} n={runs:<4} p50={statistics.median(times):7.1f} ms  max={max(times):7.1f} ms  {note}")
        proc.stdin.close()


if __name__ == "__main__":
    main()
