"""Multi-sample latency benchmark of the native engine (read-only). Usage: python3 -m tests.benchmark"""
import json
import os
import statistics
import subprocess
import time

from tests.pbt_utils import call, engine, payload

JPEG = {"format": "jpeg", "max_width": 1280}
CASES = [("status", "status", {}, 100), ("windows", "windows", {}, 30), ("ax_tree Finder", "ax_tree", {"app": "Finder", "max_nodes": 40}, 15),
         ("capture, first", "capture", JPEG, 1), ("capture, stream start", "capture", JPEG, 1), ("capture, warm", "capture", JPEG, 30),
         ("capture, unchanged", "capture", {**JPEG, "skip_if_unchanged": True}, 30), ("ocr_only", "capture", {"ocr_only": True}, 6), ("ocr_only fast", "capture", {"ocr_only": True, "ocr_fast": True}, 6)]


def main():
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
