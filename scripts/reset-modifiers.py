#!/usr/bin/env python3
"""Check and release stuck macOS modifier keys (Command, Shift, Control, Option)."""

import ctypes
import json
import sys
import time

MODIFIERS = (
    ("cmd", 0x100000, (55, 54)),
    ("shift", 0x20000, (56, 60)),
    ("ctrl", 0x40000, (59, 62)),
    ("opt", 0x80000, (58, 61)),
)

if sys.platform == "darwin":
    _CG = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    _CF = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")

    _CG.CGEventSourceFlagsState.restype = ctypes.c_uint64
    _CG.CGEventSourceFlagsState.argtypes = [ctypes.c_int32]
    _CG.CGEventCreateKeyboardEvent.restype = ctypes.c_void_p
    _CG.CGEventCreateKeyboardEvent.argtypes = [ctypes.c_void_p, ctypes.c_uint16, ctypes.c_bool]
    _CG.CGEventSetFlags.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
    _CG.CGEventPost.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
    _CF.CFRelease.argtypes = [ctypes.c_void_p]
else:
    _CG = None
    _CF = None


def read_modifier_state():
    """Return raw HID event source flags and decoded modifier booleans."""
    if sys.platform != "darwin" or _CG is None:
        return 0, {name: False for name, _, _ in MODIFIERS}
    flags = _CG.CGEventSourceFlagsState(1)
    state = {name: bool(flags & mask) for name, mask, _ in MODIFIERS}
    return flags, state


def post_key(keycode, down):
    """Post a single keyboard event with zero modifier flags."""
    ev = _CG.CGEventCreateKeyboardEvent(None, keycode, down)
    _CG.CGEventSetFlags(ev, 0)
    _CG.CGEventPost(0, ev)
    _CF.CFRelease(ev)


def stuck_keycodes(state, force=False):
    """Return list of keycodes for currently stuck modifiers (or all if forced)."""
    codes = []
    for name, _, keycodes in MODIFIERS:
        if force or state[name]:
            codes.extend(keycodes)
    return codes


def check_and_reset(check_only=False, force=False):
    """Inspect and optionally release stuck modifier keys, returning a status dict."""
    if sys.platform != "darwin":
        return {"ok": True, "skipped": True, "reason": "non-macOS"}

    flags_before, state_before = read_modifier_state()
    if check_only:
        ok = not any(state_before.values())
        return {"ok": ok, "flags": hex(flags_before), "state": state_before}

    reset_keys = []
    targets = stuck_keycodes(state_before, force=force)
    if targets:
        for kc in targets:
            post_key(kc, False)
            reset_keys.append({"keycode": kc, "action": "keyUp"})
        time.sleep(0.15)

        _, state_mid = read_modifier_state()
        still_stuck = stuck_keycodes(state_mid, force=False)
        if still_stuck:
            for kc in still_stuck:
                post_key(kc, True)
                time.sleep(0.05)
                post_key(kc, False)
                reset_keys.append({"keycode": kc, "action": "keyDown+keyUp"})
            time.sleep(0.15)

    flags_after, state_after = read_modifier_state()
    ok = not any(state_after.values())
    return {
        "ok": ok,
        "before": {"flags": hex(flags_before), "state": state_before},
        "after": {"flags": hex(flags_after), "state": state_after},
        "resetKeys": reset_keys,
    }


def main():
    args = set(sys.argv[1:])
    result = check_and_reset(
        check_only="--check" in args,
        force="--force" in args,
    )
    print(json.dumps(result, indent=2))
    sys.exit(0 if result.get("ok") else 1)


if __name__ == "__main__":
    main()
