"""Deterministic property-based testing helpers for mac-control (no external dependencies)."""
import contextlib
import functools
import importlib.util
import json
import os
import random
import shutil
import string
import subprocess
import sys
import tempfile
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS_DIR = os.path.join(ROOT, "scripts")
HAS_ENGINE = sys.platform == "darwin" and bool(shutil.which("swiftc"))
script = functools.partial(os.path.join, SCRIPTS_DIR)


def load_script_module(name, filename):
    spec = importlib.util.spec_from_file_location(name, script(filename))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def rand_ascii(rng, lo=0, hi=32, alphabet=string.ascii_letters + string.digits + "_-./"):
    return "".join(rng.choice(alphabet) for _ in range(rng.randint(lo, hi)))


def rand_unicode(rng, lo=1, hi=40):
    return rand_ascii(rng, lo, hi, string.ascii_letters + string.digits + '中文测试🚀⌘⇧"\n\r\t\\ ')


def forall(label, gen, prop, runs=50, seed=20261209):
    rng = random.Random(seed)
    for idx in range(runs):
        sample = gen(rng)
        try:
            prop(sample)
        except Exception as exc:
            raise AssertionError(f"[{label}] run {idx}, counterexample={sample!r}: {exc}") from exc


def run(args, stdin="", env=None, **kw):
    """Runs a script with the HUD off; returns the CompletedProcess."""
    base = {**os.environ, "MAC_CONTROL_HUD": "0", "PYTHONDONTWRITEBYTECODE": "1"}
    return subprocess.run(args, input=stdin, capture_output=True, text=isinstance(stdin, str), env={**base, **(env or {})}, timeout=kw.pop("timeout", 90), **kw)


@functools.lru_cache(maxsize=1)
def engine():
    res = run([script("run-native-mcp.sh"), "--build-only"])
    assert res.returncode == 0, res.stderr
    return res.stdout.strip()


def call(name, args=None, rid=1):
    return {"jsonrpc": "2.0", "id": rid, "method": "tools/call", "params": {"name": name, "arguments": args or {}}}


def engine_rpc(requests, env=None):
    """Sends requests to a fresh engine; returns {id: result}."""
    res = run([engine()], "".join(json.dumps(r) + "\n" for r in requests), env)
    assert res.returncode == 0, f"engine died with {res.returncode}: {res.stderr}"
    return {m["id"]: m["result"] for m in map(json.loads, res.stdout.splitlines())}


def payload(result):
    return json.loads(result["content"][-1]["text"])


def engine_eval(queries, env=None):
    """Evaluates the engine's own pure Swift functions."""
    res = run([engine(), "--eval"], "".join(json.dumps(q) + "\n" for q in queries), env=env)
    assert res.returncode == 0, res.stderr
    return [json.loads(line)["out"] for line in res.stdout.splitlines()]


@contextlib.contextmanager
def pipe_of(chunks):
    """A readable pipe that returns exactly one chunk per read."""
    r, w = os.pipe()
    pending = list(chunks)
    real_read = os.read

    def read(fd, size):
        if fd != r:
            return real_read(fd, size)
        return pending.pop(0) if pending else b""

    with os.fdopen(r, "rb", buffering=0) as stream, mock.patch.object(os, "read", read):
        yield stream
    os.close(w)


def fake_bin(directory, name, body):
    path = os.path.join(directory, name)
    with open(path, "w", encoding="utf-8") as f:
        f.write(body)
    os.chmod(path, 0o755)
    return path


def forwarded_by_proxy(wire, mode="drive", aborted=False):
    """Runs the real proxy; returns (bytes that reached Peekaboo, bytes answered to the client)."""
    with tempfile.TemporaryDirectory() as td:
        log = os.path.join(td, "log")
        pboo = fake_bin(td, "pboo", f'#!/bin/sh\ncat > "{log}"\n')
        env = {"MAC_CONTROL_MODE": mode, "XDG_CACHE_HOME": td, "MAC_CONTROL_POLITE_YIELD": "0"}
        if aborted:
            os.makedirs(os.path.join(td, "antigravity-mac-control"))
            open(os.path.join(td, "antigravity-mac-control", "abort.flag"), "w").close()
        res = run([sys.executable, script("peekaboo-mcp-proxy.py"), pboo], wire, env)
        with open(log, "rb") as f:
            return f.read(), res.stdout
