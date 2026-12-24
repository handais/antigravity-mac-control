"""Implicit invariants of mac-control: exhaustive checks where the domain is finite, Z3 proofs where it is not.

The Z3 part needs `pip install z3-solver` and is skipped without it. Each theorem is a model of the named
function; the matching property test runs the real function, so model and code cannot drift apart unnoticed.
"""
import itertools
import json
import random
import sys
import unittest

from tests.pbt_utils import HAS_ENGINE, engine_eval, forall, load_script_module, pipe_of, rand_ascii

try:
    import z3
except ImportError:
    z3 = None

hud = load_script_module("inv_hud", "hud.py")
proxy = load_script_module("inv_proxy", "peekaboo-mcp-proxy.py")
reset = load_script_module("inv_reset", "reset-modifiers.py")
needs_engine = unittest.skipUnless(HAS_ENGINE, "needs macOS and swiftc")


class Exhaustive(unittest.TestCase):
    def test_gate_forwards_a_mutating_call_only_in_drive_without_abort(self):
        kinds = {"none": [], "read": ["see"], "mutate": ["click"], "mixed": ["see", "click"], "unnamed": [""], "unparseable": None}
        for (kind, tools), aborted, mode in itertools.product(kinds.items(), (False, True), hud._CHOICES["execMode"][2]):
            calls = None if tools is None else [{"params": {"name": t}} for t in tools]
            allowed = kind in ("none", "read") or (mode == "drive" and not aborted)
            self.assertEqual(proxy.gate(calls, aborted, mode) == "forward", allowed, (kind, aborted, mode))

    def test_framing_is_independent_of_every_possible_chunking(self):
        wire = b"C:1\n\n{}\n[1]\n{}"  # header without a length, two lines, unterminated tail
        def frames(cuts):
            with pipe_of([wire[a:b] for a, b in zip((0, *cuts), (*cuts, len(wire)))]) as s:
                r = proxy.FrameReader(s)
                return [f[1] for f in iter(r.next_frame, (None, None))]
        for n in range(len(wire)):
            for cuts in itertools.combinations(range(1, len(wire)), n):
                self.assertEqual(frames(cuts), [b"{}", b"[1]", b"{}"], cuts)

    def test_smallest_payload_fits_for_every_unicode_character(self):
        worst = max(len(json.dumps(chr(c), ensure_ascii=False).encode("utf-8", "replace")) - 2 for c in range(0x110000))
        self.assertLessEqual(len('{"event":"","action":"","status":""}') + 3 * 64 * worst, 1400)

    def test_modifier_masks_and_keycodes_are_disjoint(self):
        masks, codes = [m for _, m, _ in reset.MODIFIERS], [k for _, _, ks in reset.MODIFIERS for k in ks]
        self.assertTrue(all(a & b == 0 for a, b in itertools.combinations(masks, 2)))
        self.assertEqual((len(set(codes)), len(codes)), (8, 8))


@needs_engine
class EngineConformance(unittest.TestCase):
    def test_typed_chunks_rebuild_the_text_without_splitting_characters(self):
        texts = []
        forall("chunks", lambda r: rand_ascii(r, 0, 70, "a中🚀⌘1" + chr(0x1F9EA)), texts.append, runs=150)
        texts += ["a" * k + "🚀" * 20 for k in range(33)]
        for text, chunks in zip(texts, engine_eval([{"fn": "chunks", "text": t} for t in texts])):
            decoded = [b"".join(u.to_bytes(2, "little") for u in c).decode("utf-16-le") for c in chunks]  # raises on a split pair
            self.assertEqual("".join(decoded), text)
            self.assertTrue(all(1 <= len(c) <= 16 for c in chunks))

    def test_crop_stays_inside_the_image(self):
        rng, cases = random.Random(7), []
        for _ in range(1500):
            lw, lh = rng.randint(1, 4000), rng.randint(1, 3000)
            k = rng.choice([0.5, 2 / 3, 1, 1.5, 2])
            num = lambda hi: rng.choice([0, -5, 1e300, rng.uniform(0, hi * 1.2)])
            cases.append({"fn": "crop", "w": max(1, round(lw * k)), "h": max(1, round(lh * k)), "lw": lw, "lh": lh, "region": {"x": num(lw), "y": num(lh), "width": num(lw), "height": num(lh)}})
        for c, r in zip(cases, engine_eval(cases)):
            if r is not None:
                self.assertTrue(0 <= r[0] and 0 <= r[1] and r[2] >= 1 and r[3] >= 1 and r[0] + r[2] <= c["w"] and r[1] + r[3] <= c["h"], (c, r))

    def test_compact_nodes_only_drop_defaults(self):
        for enabled, focused, actions in itertools.product((True, False, None), (True, False, None), (["AXPress", "AXShowMenu"], ["AXShowMenu"])):
            node = {k: v for k, v in {"ref": "e1", "enabled": enabled, "focused": focused, "actions": actions, "cx": 1, "cy": 2, "frame": {"x": 0}}.items() if v is not None}
            small, full = engine_eval([{"fn": "compact", "nodes": [node]}, {"fn": "compact", "nodes": [node], "verbose": True}])
            self.assertEqual(full, [node])
            want = {"ref": "e1", "cx": 1, "cy": 2, **({"enabled": False} if enabled is False else {}), **({"focused": True} if focused else {}), **({"actions": ["AXPress"]} if "AXPress" in actions else {})}
            self.assertEqual(small, [want])


@unittest.skipUnless(z3, "pip install z3-solver")
class Proofs(unittest.TestCase):
    def prove(self, claim, *given):
        s = z3.Solver()
        s.set("timeout", 60000)
        s.add(*given, z3.Not(claim))
        res = s.check()
        self.assertEqual(res, z3.unsat, s.model() if res == z3.sat else "unknown")

    def refute(self, claim, *given):
        s = z3.Solver()
        s.add(*given, z3.Not(claim))
        self.assertEqual(s.check(), z3.sat)
        return s.model()

    def test_crop_never_leaves_the_image(self):
        """computeCropRect for one axis, any size: 0 <= p, 1 <= n, p + n <= W."""
        W, L, p, m = z3.Ints("W L p m")
        x, w, sx, sw = z3.Reals("x w sx sw")  # sx = x*W/L and sw = w*W/L; only their linear consequences are needed
        region = [W >= 1, L >= 1, x >= 0, x <= L - 1, w >= 1, w <= L - x]
        # Lemma: scaling by W/L keeps order (L > 0), so sx < W and sx + sw <= W.
        self.prove(z3.And(x * W < L * W, (x + w) * W <= L * W), *region)
        floor, rnd = [p <= sx, sx < p + 1], [m <= sw + 0.5, m >= sw - 0.5]
        n = z3.If(m < 1, 1, m)
        self.prove(z3.And(p >= 0, n >= 1, p + n <= W), W >= 1, sx >= 0, sw >= 0, sx < W, sx + sw <= W, *floor, *rnd)

    def test_dhash_samples_stay_inside_the_crop(self):
        o, n, size = z3.Ints("o n size")
        for cells, div in ((8, 16), (9, 18)):
            for g in range(cells):
                at = o + ((g * 2 + 1) * n) / div
                self.prove(z3.And(at >= 0, at < size), o >= 0, n >= 1, o + n <= size)

    def test_utf16_chunks_progress_and_never_split_a_pair(self):
        """One loop step of utf16Chunks on any valid UTF-16 string; termination and coverage follow by induction."""
        i, n, k = z3.Ints("i n k")
        hi, lo = z3.Function("hi", z3.IntSort(), z3.BoolSort()), z3.Function("lo", z3.IntSort(), z3.BoolSort())
        valid = [z3.ForAll(k, z3.Implies(z3.And(0 <= k, k < n), z3.And(z3.Not(z3.And(hi(k), lo(k))), z3.Implies(hi(k), z3.And(k + 1 < n, lo(k + 1))))))]
        e0 = z3.If(i + 16 < n, i + 16, n)
        end = z3.If(z3.And(e0 < n, e0 > i + 1, hi(e0 - 1)), e0 - 1, e0)
        self.prove(z3.And(end > i, end <= i + 16, end <= n, z3.Implies(end < n, z3.Not(hi(end - 1)))), 0 <= i, i < n, *valid)

    def test_skipped_frames_stay_close_to_what_the_model_saw(self):
        """FrameHashCache: the invariant ham(ref, seen) = 0 is inductive now and was not before the fix."""
        cur, ref, seen = z3.BitVecs("cur ref seen", 64)
        ham = lambda a, b: z3.Sum([z3.BV2Int(z3.Extract(j, j, a ^ b)) for j in range(64)])
        changed = ham(cur, ref) > 2
        self.prove(z3.If(changed, cur, ref) == z3.If(changed, cur, seen), ref == seen)
        self.prove(z3.Implies(z3.Not(changed), ham(cur, seen) <= 2), ref == seen)
        # Old rule: ref always became cur, so a skipped frame left ref != seen and the drift was unbounded.
        self.refute(cur == z3.If(changed, cur, seen), ref == seen)

    def test_abort_flag_window(self):
        """An abort is honoured for at most 15.5 s of clock, whatever the clock does; a future stamp cannot lock the user out."""
        now, t, later = z3.Reals("now t later")
        active = lambda clock: z3.And(clock - t >= -0.5, clock - t <= 15)
        self.prove(z3.Not(active(later)), active(now), later - now > 15.5)
        self.prove(z3.Not(active(now)), t > now + 0.5)
        self.prove(active(now), t == now)


if __name__ == "__main__":
    unittest.main()
