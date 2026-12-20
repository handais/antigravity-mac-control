#!/usr/bin/env python3
"""Health check and permission diagnostics for the mac-control plugin."""
from concurrent.futures import ThreadPoolExecutor
import ctypes, json, os, platform, shutil, subprocess, sys
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
def find_bin(name, extra=()):
    return shutil.which(name) or next((c for c in extra if os.path.isfile(c) and os.access(c, os.X_OK)), None)
def check_python_accessibility():
    if sys.platform != "darwin": return None
    try:
        ax = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
        ax.AXIsProcessTrusted.restype = ctypes.c_bool
        return bool(ax.AXIsProcessTrusted())
    except Exception: return None
def get_display_info():
    if sys.platform != "darwin": return []
    try:
        class P(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
        class S(ctypes.Structure): _fields_ = [("w", ctypes.c_double), ("h", ctypes.c_double)]
        class R(ctypes.Structure): _fields_ = [("o", P), ("s", S)]
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cg.CGGetActiveDisplayList.argtypes = [ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32)]
        cg.CGDisplayBounds.restype, cg.CGDisplayBounds.argtypes = R, [ctypes.c_uint32]
        cg.CGDisplayPixelsWide.restype, cg.CGDisplayPixelsWide.argtypes = ctypes.c_size_t, [ctypes.c_uint32]
        cg.CGDisplayPixelsHigh.restype, cg.CGDisplayPixelsHigh.argtypes = ctypes.c_size_t, [ctypes.c_uint32]
        arr, cnt = (ctypes.c_uint32 * 16)(), ctypes.c_uint32(0)
        if cg.CGGetActiveDisplayList(16, arr, ctypes.byref(cnt)) != 0: return []
        out = []
        for i in range(cnt.value):
            did = int(arr[i]); r = cg.CGDisplayBounds(did)
            pw, ph, lw, lh = int(cg.CGDisplayPixelsWide(did)), int(cg.CGDisplayPixelsHigh(did)), int(round(r.s.w)), int(round(r.s.h))
            out.append({"index": i + 1, "displayId": did, "logicalWidth": lw, "logicalHeight": lh, "pixelWidth": pw, "pixelHeight": ph, "scaleFactor": round(pw / lw, 2) if lw > 0 else 1.0})
        return out
    except Exception: return []
def check_peekaboo_permissions(peekaboo_bin):
    if not peekaboo_bin: return {}, None
    try: p = subprocess.run([peekaboo_bin, "permissions", "status", "--json"], capture_output=True, text=True, timeout=10)
    except Exception as exc: return {}, f"peekaboo permissions error: {exc}"
    if p.returncode != 0: return {}, (p.stderr or p.stdout or f"exit {p.returncode}").strip()
    try: raw = json.loads(p.stdout)
    except Exception as exc: return {}, f"invalid JSON from peekaboo permissions: {exc}"
    perms = raw.get("permissions") or (raw.get("data") or {}).get("permissions") or raw
    if not isinstance(perms, dict): return {}, None
    out = {}
    for k, v in perms.items():
        if isinstance(v, bool): out[k] = v
        elif isinstance(v, dict):
            for f in ("granted", "authorized", "allowed", "isGranted", "enabled"):
                if isinstance(v.get(f), bool): out[k] = v[f]; break
    return out, None
def check_native_engine():
    launcher = os.path.join(SCRIPT_DIR, "run-native-mcp.sh")
    info = {"launcherExists": os.path.isfile(launcher) and os.access(launcher, os.X_OK), "swiftc": shutil.which("swiftc"), "built": False, "selfTest": None}
    if sys.platform != "darwin" or not info["launcherExists"] or not info["swiftc"]: return info
    try:
        p = subprocess.run([launcher, "--build-only"], capture_output=True, text=True, timeout=90)
        if p.returncode == 0:
            bp = p.stdout.strip(); info["built"], info["binary"] = os.path.isfile(bp), bp
            st = subprocess.run([bp, "--self-test"], capture_output=True, text=True, timeout=10)
            if st.returncode == 0: info["selfTest"] = json.loads(st.stdout)
    except Exception as exc: info["error"] = str(exc)
    return info
def check_mcp_wrappers():
    return {w: os.path.isfile(os.path.join(SCRIPT_DIR, w)) and os.access(os.path.join(SCRIPT_DIR, w), os.X_OK)
            for w in ("run-native-mcp.sh", "run-peekaboo-mcp.sh", "hud-command-hook.sh", "stop-modifier-guard.sh")}

def main():
    if "--print-config" in sys.argv[1:]:
        print(json.dumps({"mcpServers": {"mac-control-native": {"command": os.path.join(SCRIPT_DIR, "run-native-mcp.sh"), "args": []}, "mac-control-peekaboo": {"command": os.path.join(SCRIPT_DIR, "run-peekaboo-mcp.sh"), "args": []}}}, indent=2))
        return
    pboo = find_bin("peekaboo", ("/opt/homebrew/bin/peekaboo", "/usr/local/bin/peekaboo", os.path.expanduser("~/.local/bin/peekaboo")))
    obs = find_bin("obsidian-cli", ("/opt/homebrew/bin/obsidian-cli", "/usr/local/bin/obsidian-cli"))
    with ThreadPoolExecutor(max_workers=4) as ex:
        fn, fd, fa, fp = ex.submit(check_native_engine), ex.submit(get_display_info), ex.submit(check_python_accessibility), ex.submit(check_peekaboo_permissions, pboo)
        native_info, displays, py_ax, (pboo_perms, pboo_err) = fn.result(), fd.result(), fa.result(), fp.result()
    native_ready, pboo_ready = bool(native_info.get("built") and (native_info.get("selfTest") or {}).get("ok")), bool(pboo) and not pboo_err
    report = {"ok": native_ready or pboo_ready, "nativeReady": native_ready, "peekabooReady": pboo_ready, "platform": sys.platform, "macosVersion": platform.mac_ver()[0] if sys.platform == "darwin" else None, "binaries": {"peekaboo": pboo, "obsidian-cli": obs, "swiftc": native_info.get("swiftc")}, "nativeEngine": native_info, "wrappers": check_mcp_wrappers(), "accessibilityTrusted": py_ax, "peekabooPermissions": pboo_perms, "peekabooError": pboo_err, "displays": displays}
    if "--json" in sys.argv[1:]: print(json.dumps(report, indent=2, ensure_ascii=False)); return
    print(f"mac-control doctor (macOS {report['macosVersion'] or sys.platform})\n  nativeEngine : {'OK' if native_ready else 'NOT READY'} ({native_info.get('binary') or native_info.get('error') or 'unbuilt'})\n  peekaboo     : {pboo or 'NOT FOUND'}{f' [error: {pboo_err}]' if pboo_err else ''}\n  obsidian-cli : {obs or 'not installed (optional)'}\n  Accessibility: {py_ax} | displays: {len(displays)}")
    if not report["ok"]: sys.exit(1)
if __name__ == "__main__": main()
