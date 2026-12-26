#!/usr/bin/env python3
"""Health check and permission diagnostics for the mac-control plugin."""
from concurrent.futures import ThreadPoolExecutor
import ctypes, json, os, platform, shutil, subprocess, sys
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_PERM_KEYS = ("granted", "authorized", "allowed", "isGranted", "enabled")
_is_exec = lambda p: os.path.isfile(p) and os.access(p, os.X_OK)
find_bin = lambda name, extra=(): shutil.which(name) or next((c for c in extra if _is_exec(c)), None)
def check_python_accessibility():
    if sys.platform != "darwin": return None
    try:
        ax = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"); ax.AXIsProcessTrusted.restype = ctypes.c_bool
        return bool(ax.AXIsProcessTrusted())
    except Exception: return None
def get_display_info():
    if sys.platform != "darwin": return []
    try:
        class R(ctypes.Structure): _fields_ = [(n, ctypes.c_double) for n in ("x", "y", "w", "h")]
        cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
        cg.CGGetActiveDisplayList.argtypes = [ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32)]
        cg.CGDisplayBounds.restype, cg.CGDisplayBounds.argtypes = R, [ctypes.c_uint32]
        for fn in ("CGDisplayPixelsWide", "CGDisplayPixelsHigh"): getattr(cg, fn).restype, getattr(cg, fn).argtypes = ctypes.c_size_t, [ctypes.c_uint32]
        arr, cnt = (ctypes.c_uint32 * 16)(), ctypes.c_uint32(0)
        if cg.CGGetActiveDisplayList(16, arr, ctypes.byref(cnt)) != 0: return []
        out = []
        for i in range(cnt.value):
            did = int(arr[i]); r = cg.CGDisplayBounds(did)
            pw, ph, lw, lh = int(cg.CGDisplayPixelsWide(did)), int(cg.CGDisplayPixelsHigh(did)), int(round(r.w)), int(round(r.h))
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
        elif isinstance(v, dict) and (b := next((v[f] for f in _PERM_KEYS if isinstance(v.get(f), bool)), None)) is not None: out[k] = b
    return out, None
def check_native_engine():
    launcher = os.path.join(SCRIPT_DIR, "run-native-mcp.sh")
    info = {"launcherExists": _is_exec(launcher), "swiftc": shutil.which("swiftc"), "built": False, "selfTest": None}
    if sys.platform != "darwin" or not info["launcherExists"] or not info["swiftc"]: return info
    try:
        p = subprocess.run([launcher, "--build-only"], capture_output=True, text=True, timeout=90)
        if p.returncode == 0:
            bp = p.stdout.strip(); info["built"], info["binary"] = os.path.isfile(bp), bp
            st = subprocess.run([bp, "--self-test"], capture_output=True, text=True, timeout=10)
            if st.returncode == 0: info["selfTest"] = json.loads(st.stdout)
    except Exception as exc: info["error"] = str(exc)
    return info
check_mcp_wrappers = lambda: {w: _is_exec(os.path.join(SCRIPT_DIR, w)) for w in ("run-native-mcp.sh", "run-peekaboo-mcp.sh", "hud-command-hook.sh", "stop-modifier-guard.sh")}
def main():
    if "--print-config" in sys.argv[1:]:
        print(json.dumps({"mcpServers": {k: {"command": os.path.join(SCRIPT_DIR, sh), "args": []} for k, sh in (("mac-control-native", "run-native-mcp.sh"), ("mac-control-peekaboo", "run-peekaboo-mcp.sh"))}}, indent=2)); return
    pboo = find_bin("peekaboo", ("/opt/homebrew/bin/peekaboo", "/usr/local/bin/peekaboo", os.path.expanduser("~/.local/bin/peekaboo")))
    obs = find_bin("obsidian-cli", ("/opt/homebrew/bin/obsidian-cli", "/usr/local/bin/obsidian-cli"))
    with ThreadPoolExecutor(max_workers=4) as ex:
        ni, disp, ax, (pp, pe) = (f.result() for f in (ex.submit(check_native_engine), ex.submit(get_display_info), ex.submit(check_python_accessibility), ex.submit(check_peekaboo_permissions, pboo)))
    nr, pr = bool(ni.get("built") and (ni.get("selfTest") or {}).get("ok")), bool(pboo) and not pe
    rep = {"ok": nr or pr, "nativeReady": nr, "peekabooReady": pr, "platform": sys.platform, "macosVersion": platform.mac_ver()[0] if sys.platform == "darwin" else None, "binaries": {"peekaboo": pboo, "obsidian-cli": obs, "swiftc": ni.get("swiftc")}, "nativeEngine": ni, "wrappers": check_mcp_wrappers(), "accessibilityTrusted": ax, "peekabooPermissions": pp, "peekabooError": pe, "displays": disp}
    if "--json" in sys.argv[1:]: print(json.dumps(rep, indent=2, ensure_ascii=False)); return
    print(f"mac-control doctor (macOS {rep['macosVersion'] or sys.platform})\n  nativeEngine : {'OK' if nr else 'NOT READY'} ({ni.get('binary') or ni.get('error') or 'unbuilt'})\n  peekaboo     : {pboo or 'NOT FOUND'}{f' [error: {pe}]' if pe else ''}\n  obsidian-cli : {obs or 'not installed (optional)'}\n  Accessibility: {ax} | displays: {len(disp)}")
    if not rep["ok"]: sys.exit(1)
if __name__ == "__main__": main()
