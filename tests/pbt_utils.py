"""Minimal deterministic property-based testing helpers for mac-control (zero external deps)."""

import importlib.util
import os
import random
import string

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPTS_DIR = os.path.join(ROOT, "scripts")


def load_script_module(name, filename):
    path = os.path.join(SCRIPTS_DIR, filename)
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def rand_ascii(rng, lo=0, hi=32, alphabet=string.ascii_letters + string.digits + "_-./"):
    return "".join(rng.choice(alphabet) for _ in range(rng.randint(lo, hi)))


def rand_unicode(rng, lo=1, hi=40):
    pool = list(string.ascii_letters + string.digits + '中文测试🚀⌘⇧"\n\r\t\\ ')
    return "".join(rng.choice(pool) for _ in range(rng.randint(lo, hi)))


def forall(label, gen_fn, prop_fn, runs=50, seed=20261209):
    rng = random.Random(seed)
    for idx in range(runs):
        sample = gen_fn(rng)
        try:
            prop_fn(sample)
        except Exception as exc:
            raise AssertionError(f"[{label}] failed at run {idx} with sample={sample!r}: {exc}") from exc
