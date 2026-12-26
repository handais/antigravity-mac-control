#!/usr/bin/env python3
"""Check and release stuck macOS modifier keys (Command, Shift, Control, Option)."""
import ctypes, json, sys, time
MODIFIERS = (("cmd", 0x100000, (55, 54)), ("shift", 0x20000, (56, 60)), ("ctrl", 0x40000, (59, 62)), ("opt", 0x80000, (58, 61)))
_AGENT_EVENT_MAGIC, _CG, _CF = 0x4D434147, None, None
if sys.platform == "darwin":
    _CG = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    for fn, rt, at in (
        ("CGEventSourceFlagsState", ctypes.c_uint64, [ctypes.c_int32]),
        ("CGEventCreateKeyboardEvent", ctypes.c_void_p, [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]),
        ("CGEventSetFlags", None, [ctypes.c_void_p, ctypes.c_uint64]),
        ("CGEventPost", None, [ctypes.c_uint32, ctypes.c_void_p]),
        ("CGEventSetIntegerValueField", None, [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int64]),
    ):
        f = getattr(_CG, fn); f.argtypes = at
        if rt is not None: f.restype = rt
def read_modifier_state():
    if sys.platform != "darwin" or _CG is None: return 0, {n: False for n, _, _ in MODIFIERS}
    flags = _CG.CGEventSourceFlagsState(1) | _CG.CGEventSourceFlagsState(0)
    return flags, {n: bool(flags & m) for n, m, _ in MODIFIERS}
def post_key(keycode, down):
    global _CF
    if _CG is None: return
    if _CF is None: _CF = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"); _CF.CFRelease.argtypes = [ctypes.c_void_p]
    if ev := _CG.CGEventCreateKeyboardEvent(None, keycode, down):
        _CG.CGEventSetFlags(ev, 0); _CG.CGEventSetIntegerValueField(ev, 42, _AGENT_EVENT_MAGIC); _CG.CGEventPost(0, ev); _CF.CFRelease(ev)
stuck_keycodes = lambda state, force=False: [kc for n, _, kcs in MODIFIERS if force or (isinstance(state, dict) and state.get(n)) for kc in kcs]
def check_and_reset(check_only=False, force=False):
    if sys.platform != "darwin": return {"ok": True, "skipped": True, "reason": "non-macOS"}
    fb, sb = read_modifier_state()
    if check_only: return {"ok": not any(sb.values()), "flags": hex(fb), "state": sb}
    rks = []
    if targets := stuck_keycodes(sb, force=force):
        for kc in targets: post_key(kc, False); rks.append({"keycode": kc, "action": "keyUp"})
        time.sleep(0.03)
        if still := stuck_keycodes(read_modifier_state()[1], force=False):
            for kc in still: post_key(kc, True); time.sleep(0.03); post_key(kc, False); rks.append({"keycode": kc, "action": "keyDown+keyUp"})
            time.sleep(0.05)
    fa, sa = read_modifier_state()
    return {"ok": not any(sa.values()), "before": {"flags": hex(fb), "state": sb}, "after": {"flags": hex(fa), "state": sa}, "resetKeys": rks}
if __name__ == "__main__":
    a = set(sys.argv[1:]); r = check_and_reset(check_only="--check" in a, force="--force" in a)
    print(json.dumps(r, indent=2)); sys.exit(0 if r.get("ok") else 1)
