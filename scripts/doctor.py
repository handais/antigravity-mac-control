#!/usr/bin/env python3
"""Environment and permissions doctor for the Antigravity mac-control plugin."""

import argparse
import ctypes
import importlib.util
import json
import os
import platform
import shutil
import subprocess
import sys


class CGPoint(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


class CGSize(ctypes.Structure):
    _fields_ = [("width", ctypes.c_double), ("height", ctypes.c_double)]


class CGRect(ctypes.Structure):
    _fields_ = [("origin", CGPoint), ("size", CGSize)]


def find_peekaboo():
    found = shutil.which("peekaboo")
    if found:
        return found
    for candidate in (
        "/opt/homebrew/bin/peekaboo",
        "/usr/local/bin/peekaboo",
        os.path.expanduser("~/.local/bin/peekaboo"),
    ):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def get_macos_version():
    try:
        return subprocess.check_output(["sw_vers", "-productVersion"], text=True, timeout=5).strip()
    except Exception:
        return None


def get_display_info():
    if sys.platform != "darwin":
        return None
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cg.CGMainDisplayID.restype = ctypes.c_uint32
    cg.CGDisplayBounds.restype = CGRect
    cg.CGDisplayBounds.argtypes = [ctypes.c_uint32]
    cg.CGDisplayCopyDisplayMode.restype = ctypes.c_void_p
    cg.CGDisplayCopyDisplayMode.argtypes = [ctypes.c_uint32]
    cg.CGDisplayModeGetPixelWidth.restype = ctypes.c_size_t
    cg.CGDisplayModeGetPixelWidth.argtypes = [ctypes.c_void_p]
    cg.CGDisplayModeGetPixelHeight.restype = ctypes.c_size_t
    cg.CGDisplayModeGetPixelHeight.argtypes = [ctypes.c_void_p]
    cg.CGDisplayModeRelease.argtypes = [ctypes.c_void_p]

    did = cg.CGMainDisplayID()
    bounds = cg.CGDisplayBounds(did)
    logical_w = int(round(bounds.size.width))
    logical_h = int(round(bounds.size.height))

    pixel_w = None
    pixel_h = None
    mode = cg.CGDisplayCopyDisplayMode(did)
    if mode:
        try:
            pixel_w = int(cg.CGDisplayModeGetPixelWidth(mode))
            pixel_h = int(cg.CGDisplayModeGetPixelHeight(mode))
        finally:
            cg.CGDisplayModeRelease(mode)

    scale = round(pixel_w / logical_w, 2) if (pixel_w and logical_w) else None
    return {
        "logicalWidth": logical_w,
        "logicalHeight": logical_h,
        "pixelWidth": pixel_w,
        "pixelHeight": pixel_h,
        "scale": scale,
    }


def check_peekaboo_permissions(peekaboo_bin):
    try:
        proc = subprocess.run(
            [peekaboo_bin, "permissions", "status", "--json"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        payload = json.loads(proc.stdout)
        perms = {}
        for item in payload.get("data", {}).get("permissions", []):
            name = item.get("name")
            if name:
                perms[name] = {
                    "granted": bool(item.get("isGranted")),
                    "required": bool(item.get("isRequired")),
                    "instructions": item.get("grantInstructions", ""),
                }
        return perms, None
    except Exception as exc:
        return {}, str(exc)


def check_modifiers():
    target = os.path.join(os.path.dirname(os.path.abspath(__file__)), "reset-modifiers.py")
    spec = importlib.util.spec_from_file_location("reset_modifiers", target)
    if spec is None or spec.loader is None:
        return True, {}
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    _, state = mod.read_modifier_state()
    return (not any(state.values())), state


def check_python_accessibility():
    """Check whether the current Python process is trusted for macOS Accessibility."""
    if sys.platform != "darwin":
        return None
    try:
        app_services = ctypes.CDLL(
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        )
        app_services.AXIsProcessTrusted.restype = ctypes.c_bool
        return bool(app_services.AXIsProcessTrusted())
    except Exception:
        return None


def check_capture_script():
    """Verify scripts/capture.sh and /usr/sbin/screencapture are executable."""
    cap = os.path.join(os.path.dirname(os.path.abspath(__file__)), "capture.sh")
    screencap = "/usr/sbin/screencapture"
    return bool(
        os.path.isfile(cap)
        and os.access(cap, os.X_OK)
        and os.path.isfile(screencap)
        and os.access(screencap, os.X_OK)
    )


def check_hud_status():
    """Inspect native macOS HUD status via scripts/hud.py."""
    hud_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "hud.py")
    if not os.path.isfile(hud_path):
        return {"ok": False, "error": "scripts/hud.py missing"}
    try:
        spec = importlib.util.spec_from_file_location("mac_control_hud", hud_path)
        if spec is None or spec.loader is None:
            return {"ok": False, "error": "failed to load scripts/hud.py"}
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod.get_status()
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def open_privacy_panes(missing_names):
    pane_map = {
        "Screen Recording": "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        "Accessibility": "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
    }
    for name in missing_names:
        url = pane_map.get(name)
        if url:
            subprocess.run(["open", url], check=False)


def main():
    parser = argparse.ArgumentParser(description="Diagnose mac-control plugin prerequisites.")
    parser.add_argument("--json", action="store_true", help="Output JSON report.")
    parser.add_argument(
        "--open-settings",
        action="store_true",
        help="Open System Settings privacy panes for missing required permissions.",
    )
    args = parser.parse_args()

    is_macos = sys.platform == "darwin"
    peekaboo_bin = find_peekaboo() if is_macos else None
    peekaboo_version = None
    permissions = {}
    perm_error = None

    if peekaboo_bin:
        try:
            peekaboo_version = subprocess.check_output(
                [peekaboo_bin, "--version"], text=True, timeout=5
            ).strip()
        except Exception:
            peekaboo_version = "unknown"
        permissions, perm_error = check_peekaboo_permissions(peekaboo_bin)

    screen_ok = permissions.get("Screen Recording", {}).get("granted", False)
    ax_ok = permissions.get("Accessibility", {}).get("granted", False)
    missing = [
        name
        for name, ok in (("Screen Recording", screen_ok), ("Accessibility", ax_ok))
        if not ok
    ]

    if args.open_settings and is_macos and missing:
        open_privacy_panes(missing)

    modifiers_ok, modifier_state = check_modifiers()
    python_ax_trusted = check_python_accessibility()
    capture_script_ok = check_capture_script() if is_macos else False
    hud_status = check_hud_status() if is_macos else {"enabled": False, "platform": sys.platform}
    feishu_remote_path = os.path.expanduser("~/.gemini/config/plugins/feishu-remote/plugin.json")
    feishu_remote_installed = os.path.isfile(feishu_remote_path)

    global_mcp_path = os.path.expanduser("~/.gemini/config/mcp_config.json")
    duplicate_global_peekaboo = False
    if os.path.isfile(global_mcp_path):
        try:
            with open(global_mcp_path, "r", encoding="utf-8") as f:
                global_mcp = json.load(f)
            duplicate_global_peekaboo = "peekaboo" in global_mcp.get("mcpServers", {})
        except Exception:
            pass

    next_steps = []
    if not is_macos:
        next_steps.append("mac-control only supports macOS (darwin).")
    else:
        if not peekaboo_bin:
            next_steps.append("Install Peekaboo: brew install steipete/tap/peekaboo")
        if missing:
            next_steps.append(
                f"Grant macOS privacy permissions ({', '.join(missing)}) in System Settings > Privacy & Security, or run doctor.py --open-settings."
            )
        if python_ax_trusted is False:
            next_steps.append(
                "Python process lacks Accessibility trust (AXIsProcessTrusted=false); reset-modifiers.py / stop-modifier-guard.py may not be able to release stuck modifier keys until granted."
            )
        if not capture_script_ok:
            next_steps.append("Make scripts/capture.sh executable: chmod +x ./scripts/capture.sh")
        if not modifiers_ok:
            next_steps.append("Release stuck modifier keys with: python3 ./scripts/reset-modifiers.py")
        if duplicate_global_peekaboo:
            next_steps.append(
                "Note: 'mcpServers.peekaboo' is also defined in ~/.gemini/config/mcp_config.json; calling the global server bypasses the mac-control HUD overlay. Prefer 'mac-control_peekaboo' or remove the duplicate global entry."
            )
        if hud_status.get("enabled") and not hud_status.get("swiftc") and not hud_status.get("binaryBuilt"):
            next_steps.append(
                "HUD visualization is enabled but swiftc is unavailable; install Xcode Command Line Tools (xcode-select --install) or disable HUD with hud.py disable."
            )

    overall_ok = bool(is_macos and peekaboo_bin and screen_ok and ax_ok)

    report = {
        "ok": overall_ok,
        "platform": sys.platform,
        "macosVersion": get_macos_version() if is_macos else None,
        "pythonVersion": platform.python_version(),
        "peekaboo": {
            "installed": bool(peekaboo_bin),
            "path": peekaboo_bin,
            "version": peekaboo_version,
            "permissions": permissions,
            "permissionError": perm_error,
        },
        "display": get_display_info(),
        "modifiersOk": modifiers_ok,
        "modifierState": modifier_state,
        "pythonAccessibilityTrusted": python_ax_trusted,
        "captureScriptOk": capture_script_ok,
        "hud": hud_status,
        "feishuRemoteInstalled": feishu_remote_installed,
        "remoteReady": bool(overall_ok and feishu_remote_installed),
        "duplicateGlobalPeekabooMcp": duplicate_global_peekaboo,
        "nextSteps": next_steps,
    }

    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        status = "READY" if overall_ok else "ACTION REQUIRED"
        print(f"[mac-control doctor] Status: {status}")
        print(f"  macOS: {report['macosVersion']} | Python: {report['pythonVersion']}")
        print(f"  Peekaboo: {peekaboo_bin or 'NOT FOUND'} ({peekaboo_version or '-'})")
        print(f"  Screen Recording: {screen_ok} | Accessibility: {ax_ok}")
        if report["display"]:
            d = report["display"]
            print(
                f"  Display: logical {d['logicalWidth']}x{d['logicalHeight']}, "
                f"pixel {d['pixelWidth']}x{d['pixelHeight']} (scale {d['scale']}x)"
            )
        print(f"  Python AX trusted: {python_ax_trusted} | capture.sh ready: {capture_script_ok}")
        print(
            f"  HUD: enabled={hud_status.get('enabled')} | built={hud_status.get('binaryBuilt')} | running={hud_status.get('running')}"
        )
        print(f"  Modifiers clean: {modifiers_ok} | feishu-remote paired: {feishu_remote_installed}")
        if next_steps:
            print("  Notes / Next steps:")
            for step in next_steps:
                print(f"    - {step}")

    sys.exit(0 if overall_ok else 1)


if __name__ == "__main__":
    main()
