#!/usr/bin/env python3
"""Environment and permissions doctor for the Antigravity mac-control plugin."""

import argparse, concurrent.futures, ctypes, hashlib, importlib.util, json, os, platform, shutil, subprocess, sys

_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


class CGPoint(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
class CGSize(ctypes.Structure): _fields_ = [("width", ctypes.c_double), ("height", ctypes.c_double)]
class CGRect(ctypes.Structure): _fields_ = [("origin", CGPoint), ("size", CGSize)]


def _load_sibling(mod_name, filename):
    spec = importlib.util.spec_from_file_location(mod_name, os.path.join(_SCRIPT_DIR, filename))
    if spec is None or spec.loader is None:
        return None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def find_peekaboo():
    if found := shutil.which("peekaboo"):
        return found
    return next((c for c in ("/opt/homebrew/bin/peekaboo", "/usr/local/bin/peekaboo", os.path.expanduser("~/.local/bin/peekaboo")) if os.path.isfile(c) and os.access(c, os.X_OK)), None)


def get_macos_version():
    try:
        return subprocess.check_output(["sw_vers", "-productVersion"], text=True, timeout=5).strip()
    except Exception:
        return None


def get_display_info():
    if sys.platform != "darwin":
        return None
    try:
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cg.CGMainDisplayID.restype, cg.CGDisplayBounds.restype, cg.CGDisplayBounds.argtypes = ctypes.c_uint32, CGRect, [ctypes.c_uint32]
        cg.CGDisplayCopyDisplayMode.restype, cg.CGDisplayCopyDisplayMode.argtypes = ctypes.c_void_p, [ctypes.c_uint32]
        cg.CGDisplayModeGetPixelWidth.restype, cg.CGDisplayModeGetPixelWidth.argtypes = ctypes.c_size_t, [ctypes.c_void_p]
        cg.CGDisplayModeGetPixelHeight.restype, cg.CGDisplayModeGetPixelHeight.argtypes = ctypes.c_size_t, [ctypes.c_void_p]
        cg.CGDisplayModeRelease.argtypes = [ctypes.c_void_p]
        did = cg.CGMainDisplayID()
        bounds = cg.CGDisplayBounds(did)
        lw, lh = int(round(bounds.size.width)), int(round(bounds.size.height))
        pw = ph = None
        if mode := cg.CGDisplayCopyDisplayMode(did):
            try:
                pw, ph = int(cg.CGDisplayModeGetPixelWidth(mode)), int(cg.CGDisplayModeGetPixelHeight(mode))
            finally:
                cg.CGDisplayModeRelease(mode)
        return {"logicalWidth": lw, "logicalHeight": lh, "pixelWidth": pw, "pixelHeight": ph, "scale": round(pw / lw, 2) if (pw and lw) else None}
    except Exception:
        return None


def check_peekaboo_permissions(peekaboo_bin):
    try:
        proc = subprocess.run([peekaboo_bin, "permissions", "status", "--json"], capture_output=True, text=True, timeout=10)
        if proc.returncode != 0 and not (proc.stdout or "").strip():
            return {}, (proc.stderr or f"peekaboo permissions exited {proc.returncode}").strip()
        payload = json.loads(proc.stdout)
        perms = {i["name"]: {"granted": bool(i.get("isGranted")), "required": bool(i.get("isRequired")), "instructions": i.get("grantInstructions", "")} for i in payload.get("data", {}).get("permissions", []) if i.get("name")}
        if proc.returncode != 0 and not perms:
            return {}, (proc.stderr or f"peekaboo permissions exited {proc.returncode}").strip()
        return perms, None
    except Exception as exc:
        return {}, str(exc)


def check_modifiers():
    mod = _load_sibling("reset_modifiers", "reset-modifiers.py")
    if mod is None:
        return True, {}
    _, state = mod.read_modifier_state()
    return (not any(state.values())), state


def check_python_accessibility():
    """Check whether the current Python process is trusted for macOS Accessibility."""
    if sys.platform != "darwin":
        return None
    try:
        ax = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
        ax.AXIsProcessTrusted.restype = ctypes.c_bool
        return bool(ax.AXIsProcessTrusted())
    except Exception:
        return None


check_capture_script = lambda: bool(os.path.isfile(os.path.join(_SCRIPT_DIR, "capture.sh")) and os.access(os.path.join(_SCRIPT_DIR, "capture.sh"), os.X_OK) and os.path.isfile("/usr/sbin/screencapture") and os.access("/usr/sbin/screencapture", os.X_OK))
check_mcp_wrappers = lambda: all(os.path.isfile(os.path.join(_SCRIPT_DIR, f)) and os.access(os.path.join(_SCRIPT_DIR, f), os.X_OK) for f in ("run-peekaboo-mcp.sh", "peekaboo-mcp-proxy.py"))


def check_hud_status():
    """Inspect native macOS HUD status via scripts/hud.py."""
    if not os.path.isfile(os.path.join(_SCRIPT_DIR, "hud.py")):
        return {"ok": False, "error": "scripts/hud.py missing"}
    try:
        mod = _load_sibling("mac_control_hud", "hud.py")
        return mod.get_status() if mod else {"ok": False, "error": "failed to load scripts/hud.py"}
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def check_native_engine():
    """Inspect v2.0 native Swift high-speed & background MCP engine readiness."""
    src = os.path.join(_SCRIPT_DIR, "native", "MacControlEngine.swift")
    launcher = os.path.join(_SCRIPT_DIR, "run-native-mcp.sh")
    src_ok = os.path.isfile(src)
    launcher_ok = os.path.isfile(launcher) and os.access(launcher, os.X_OK)
    swiftc = shutil.which("swiftc") if sys.platform == "darwin" else None
    bin_path = None
    if src_ok and sys.platform == "darwin":
        try:
            with open(src, "rb") as f:
                digest = hashlib.sha256(f.read()).hexdigest()[:12]
            cache_dir = os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
            bin_path = os.path.join(cache_dir, f"mac-control-engine-{digest}")
        except OSError:
            bin_path = None
    built = bool(bin_path and os.path.isfile(bin_path) and os.access(bin_path, os.X_OK))
    return {"sourcePresent": src_ok, "launcherOk": launcher_ok, "binaryBuilt": built, "binaryPath": bin_path, "swiftc": bool(swiftc)}


def open_privacy_panes(missing_names):
    panes = {"Screen Recording": "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture", "Accessibility": "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"}
    for name in missing_names:
        if url := panes.get(name):
            subprocess.run(["open", url], check=False)


def main():
    parser = argparse.ArgumentParser(description="Diagnose mac-control plugin prerequisites.")
    parser.add_argument("--json", action="store_true", help="Output JSON report.")
    parser.add_argument("--open-settings", action="store_true", help="Open System Settings privacy panes for missing required permissions.")
    args = parser.parse_args()

    is_macos = sys.platform == "darwin"
    peekaboo_bin = find_peekaboo() if is_macos else None
    macos_ver = peekaboo_version = perm_error = None
    permissions = {}
    modifiers_ok, modifier_state = (True, {})
    hud_status = {"enabled": False, "platform": sys.platform}

    if is_macos:
        with concurrent.futures.ThreadPoolExecutor(max_workers=5) as ex:
            f_os = ex.submit(get_macos_version)
            f_mod = ex.submit(check_modifiers)
            f_hud = ex.submit(check_hud_status)
            f_pver = ex.submit(lambda: subprocess.check_output([peekaboo_bin, "--version"], text=True, timeout=5).strip()) if peekaboo_bin else None
            f_perm = ex.submit(check_peekaboo_permissions, peekaboo_bin) if peekaboo_bin else None
            macos_ver = f_os.result()
            modifiers_ok, modifier_state = f_mod.result()
            hud_status = f_hud.result()
            if f_pver:
                try:
                    peekaboo_version = f_pver.result()
                except Exception:
                    peekaboo_version = "unknown"
            if f_perm:
                permissions, perm_error = f_perm.result()
    else:
        modifiers_ok, modifier_state = check_modifiers()

    screen_ok, ax_ok = permissions.get("Screen Recording", {}).get("granted", False), permissions.get("Accessibility", {}).get("granted", False)
    missing = [n for n, ok in (("Screen Recording", screen_ok), ("Accessibility", ax_ok)) if not ok]
    if args.open_settings and is_macos and missing:
        open_privacy_panes(missing)

    python_ax_trusted = check_python_accessibility()
    capture_script_ok = check_capture_script() if is_macos else False
    mcp_wrappers_ok = check_mcp_wrappers() if is_macos else False
    hud_status = check_hud_status() if not is_macos else hud_status
    native_engine = check_native_engine()
    feishu_remote_installed = os.path.isfile(os.path.expanduser("~/.gemini/config/plugins/feishu-remote/plugin.json"))
    feishu_remote_configured = os.path.isfile(os.path.expanduser("~/.config/antigravity-feishu/config.json"))
    global_mcp_path = os.path.expanduser("~/.gemini/config/mcp_config.json")
    duplicate_global_peekaboo = False
    if os.path.isfile(global_mcp_path):
        try:
            with open(global_mcp_path, "r", encoding="utf-8") as f:
                duplicate_global_peekaboo = "peekaboo" in json.load(f).get("mcpServers", {})
        except Exception:
            pass

    next_steps = []
    if not is_macos:
        next_steps.append("mac-control only supports macOS (darwin).")
    else:
        if not peekaboo_bin: next_steps.append("Install Peekaboo: brew install steipete/tap/peekaboo")
        if missing: next_steps.append(f"Grant macOS privacy permissions ({', '.join(missing)}) in System Settings > Privacy & Security, or run doctor.py --open-settings.")
        if python_ax_trusted is False: next_steps.append("Python process lacks Accessibility trust (AXIsProcessTrusted=false); reset-modifiers.py / stop-modifier-guard.py may not be able to release stuck modifier keys until granted.")
        if not capture_script_ok: next_steps.append("Make scripts/capture.sh executable: chmod +x ./scripts/capture.sh")
        if not mcp_wrappers_ok: next_steps.append("Make MCP wrapper scripts executable: chmod +x ./scripts/run-peekaboo-mcp.sh ./scripts/peekaboo-mcp-proxy.py")
        if not modifiers_ok: next_steps.append("Release stuck modifier keys with: python3 ./scripts/reset-modifiers.py")
        if hud_status.get("staleSocket"): next_steps.append("Stale HUD socket detected (daemon dead); run: python3 ./scripts/hud.py stop")
        if duplicate_global_peekaboo: next_steps.append("Note: 'mcpServers.peekaboo' is also defined in ~/.gemini/config/mcp_config.json; calling the global server bypasses the mac-control HUD overlay. Prefer 'mac-control_peekaboo' or remove the duplicate global entry.")
        if hud_status.get("enabled") and not hud_status.get("swiftc") and not hud_status.get("binaryBuilt"): next_steps.append("HUD visualization is enabled but swiftc is unavailable; install Xcode Command Line Tools (xcode-select --install) or disable HUD with hud.py disable.")

    overall_ok = bool(is_macos and peekaboo_bin and screen_ok and ax_ok and capture_script_ok and mcp_wrappers_ok)
    report = {
        "ok": overall_ok, "platform": sys.platform, "macosVersion": macos_ver, "pythonVersion": platform.python_version(),
        "peekaboo": {"installed": bool(peekaboo_bin), "path": peekaboo_bin, "version": peekaboo_version, "permissions": permissions, "permissionError": perm_error},
        "display": get_display_info(), "modifiersOk": modifiers_ok, "modifierState": modifier_state,
        "pythonAccessibilityTrusted": python_ax_trusted, "captureScriptOk": capture_script_ok, "mcpWrappersOk": mcp_wrappers_ok, "hud": hud_status,
        "nativeEngine": native_engine,
        "feishuRemoteInstalled": feishu_remote_installed, "feishuRemoteConfigured": feishu_remote_configured, "remoteReady": bool(overall_ok and feishu_remote_installed and feishu_remote_configured),
        "duplicateGlobalPeekabooMcp": duplicate_global_peekaboo, "nextSteps": next_steps,
    }
    if args.json:
        print(json.dumps(report, indent=2, ensure_ascii=False))
    else:
        print(f"[mac-control doctor] Status: {'READY' if overall_ok else 'ACTION REQUIRED'}")
        print(f"  macOS: {report['macosVersion']} | Python: {report['pythonVersion']}")
        print(f"  Peekaboo: {peekaboo_bin or 'NOT FOUND'} ({peekaboo_version or '-'})")
        print(f"  Screen Recording: {screen_ok} | Accessibility: {ax_ok}")
        if d := report["display"]:
            print(f"  Display: logical {d['logicalWidth']}x{d['logicalHeight']}, pixel {d['pixelWidth']}x{d['pixelHeight']} (scale {d['scale']}x)")
        print(f"  Python AX trusted: {python_ax_trusted} | capture.sh ready: {capture_script_ok}")
        print(f"  HUD: enabled={hud_status.get('enabled')} | mode={hud_status.get('mode', 'full')} | built={hud_status.get('binaryBuilt')} | running={hud_status.get('running')}")
        print(f"  Native Engine: launcher={native_engine.get('launcherOk')} | built={native_engine.get('binaryBuilt')}")
        print(f"  Modifiers clean: {modifiers_ok} | feishu-remote paired: {feishu_remote_installed}")
        if next_steps:
            print("  Notes / Next steps:")
            for step in next_steps: print(f"    - {step}")
    sys.exit(0 if overall_ok else 1)


if __name__ == "__main__":
    main()
