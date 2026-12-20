#!/usr/bin/env python3
"""Transparent MCP stdio proxy for Peekaboo: HUD telemetry, abort/mode gate & stuck-modifier guard."""
import ctypes, importlib.util, json, os, re, signal, subprocess, sys, threading, time
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path: sys.path.insert(0, SCRIPT_DIR)
try: import hud
except Exception: hud = None
_MOD_RESET_MOD = _CG_LIB = None
_LAST_AGENT_INPUT_TS = 0.0
_READ_ONLY_TOOLS = frozenset({"list", "permissions", "see", "image", "analyze", "sleep"})
_MAX_CONTENT_LEN = 64 * 1024 * 1024
_ID_RE = re.compile(rb'"id"\s*:\s*("[^"\\]*"|-?\d+)')
_ERR_RE = re.compile(rb'"(?:isError"\s*:\s*true|error"\s*:\s*\{)')
def _load_reset_mod():
    global _MOD_RESET_MOD
    if _MOD_RESET_MOD is None:
        spec = importlib.util.spec_from_file_location("reset_modifiers", os.path.join(SCRIPT_DIR, "reset-modifiers.py"))
        if spec and spec.loader:
            m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); _MOD_RESET_MOD = m
    return _MOD_RESET_MOD
def _seconds_since_last_input():
    global _CG_LIB
    if sys.platform != "darwin": return 999.0
    try:
        if _CG_LIB is None:
            lib = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
            lib.CGEventSourceSecondsSinceLastEventType.restype, lib.CGEventSourceSecondsSinceLastEventType.argtypes = ctypes.c_double, [ctypes.c_int32, ctypes.c_uint32]
            _CG_LIB = lib
        return float(_CG_LIB.CGEventSourceSecondsSinceLastEventType(1, 0xFFFFFFFF))
    except Exception: return 999.0
def _yield_if_user_active(hud_enqueue=None):
    if sys.platform != "darwin" or os.environ.get("MAC_CONTROL_POLITE_YIELD", "1").strip().lower() in ("0", "false", "off", "no"): return
    try:
        thresh = max(0.2, min(5.0, float(os.environ.get("MAC_CONTROL_YIELD_SEC", "0.8"))))
        max_w = max(0.3, min(10.0, float(os.environ.get("MAC_CONTROL_YIELD_MAX_WAIT", "3.0"))))
    except ValueError: thresh, max_w = 0.8, 3.0
    deadline, notified = time.monotonic() + max_w, False
    while time.monotonic() - _LAST_AGENT_INPUT_TS >= 0.6 and _seconds_since_last_input() < thresh:
        if not notified:
            notified = True
            if hud_enqueue: hud_enqueue({"event": "action", "action": "wait", "title": "⏳ 等待用户操作完成", "detail": "检测到键鼠输入", "status": "active"}, True)
        if time.monotonic() >= deadline: return
        time.sleep(0.12)
def _is_abort_active(ttl=15.0):
    cdir = getattr(hud, "CACHE_DIR", None) or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
    flag = os.path.join(cdir, "abort.flag")
    try: age = time.time() - os.stat(flag).st_mtime
    except OSError: return False
    if -0.5 <= age <= ttl: return True
    if age > ttl:
        try: os.unlink(flag)
        except OSError: pass
    return False
def _encode_response(obj, use_content_length):
    body = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return (f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body) if use_content_length else (body + b"\n")

class FrameReader:
    """Zero-copy-friendly framed reader supporting Content-Length (any header order) & O(N) NDJSON."""
    def __init__(self, stream):
        self.stream, self.buf, self.pos, self.eof, self._pending_hdr, self._scan_pos = stream, bytearray(), 0, False, None, 0
        try: self._fd = stream.fileno()
        except Exception: self._fd = None
    def _read_chunk(self, size=65536):
        if self._fd is not None:
            while True:
                try: chunk = os.read(self._fd, size); break
                except InterruptedError: continue
        else: chunk = self.stream.read(size)
        if not chunk: self.eof = True; return False
        self.buf.extend(chunk); return True
    def _compact(self):
        if self.pos >= 65536 and self.pos * 2 >= len(self.buf):
            del self.buf[:self.pos]
            if self._pending_hdr is not None: self._pending_hdr = (self._pending_hdr[0] - self.pos, self._pending_hdr[1])
            self._scan_pos, self.pos = max(0, self._scan_pos - self.pos), 0
    def next_frame(self):
        buf = self.buf
        while True:
            if self._pending_hdr is not None:
                bstart, clen = self._pending_hdr; total = bstart + clen
                while len(buf) < total:
                    need = total - len(buf)
                    if not self._read_chunk(65536 if need < 65536 else min(need, 1048576)):
                        self._pending_hdr = None; rem = bytes(memoryview(buf)[self.pos:]); self.pos = len(buf)
                        return (rem, rem) if rem else (None, None)
                self._pending_hdr = None
                raw = bytes(memoryview(buf)[self.pos:total]); body = raw[bstart - self.pos:]
                self.pos = self._scan_pos = total; self._compact(); return raw, body
            avail = len(buf) - self.pos
            if avail > 0:
                b0 = buf[self.pos]
                if b0 == 123:  # '{' NDJSON fast path (O(N) incremental cursor)
                    nl = buf.find(b"\n", max(self.pos, self._scan_pos))
                    if nl != -1:
                        raw = bytes(memoryview(buf)[self.pos:nl + 1]); self.pos = self._scan_pos = nl + 1; self._compact(); return raw, raw.strip()
                    self._scan_pos = len(buf)
                elif b0 in (67, 99):  # 'C'/'c' header (Content-Length / Content-Type in any order)
                    if avail >= 4:
                        c, l = buf.find(b"\r\n\r\n", self.pos), buf.find(b"\n\n", self.pos)
                        sep, slen = (c, 4) if (c != -1 and (l == -1 or c < l)) else ((l, 2) if l != -1 else (-1, 0))
                        if sep != -1:
                            clen = None
                            for line in bytes(memoryview(buf)[self.pos:sep]).decode("ascii", errors="ignore").splitlines():
                                if ":" in line and line.split(":", 1)[0].strip().lower() == "content-length":
                                    try:
                                        v = int(line.split(":", 1)[1].strip())
                                        if 0 <= v <= _MAX_CONTENT_LEN: clen = v
                                    except ValueError: pass
                                    break
                            if clen is not None: self._pending_hdr = (sep + slen, clen); continue
                            self.pos = self._scan_pos = sep + slen; self._compact(); continue
                else:
                    nl = buf.find(b"\n", max(self.pos, self._scan_pos))
                    if nl != -1:
                        raw = bytes(memoryview(buf)[self.pos:nl + 1]); self.pos = self._scan_pos = nl + 1; self._compact()
                        if raw.strip(): return raw, raw.strip()
                        continue
                    self._scan_pos = len(buf)
            if self.eof:
                if self.pos < len(buf): rem = bytes(memoryview(buf)[self.pos:]); self.pos = len(buf); return rem, rem.strip()
                return None, None
            self._read_chunk()
def safe_json(data):
    try:
        o = json.loads(data.decode("utf-8"))
        return o if isinstance(o, dict) else None
    except Exception: return None
def _extract_reply_meta(body):
    if len(body) <= 65536:
        m = safe_json(body)
        if not m or "id" not in m: return None, False
        r = m.get("result")
        return str(m["id"]), bool(m.get("error")) or (isinstance(r, dict) and bool(r.get("isError")))
    head, tail = body[:4096], body[-4096:]
    mi = _ID_RE.search(head) or _ID_RE.search(tail)
    if not mi: return None, False
    rid = mi.group(1)
    return (rid[1:-1].decode("utf-8", errors="ignore") if rid.startswith(b'"') else rid.decode("ascii")), bool(_ERR_RE.search(head) or _ERR_RE.search(tail))
def terminate_process(proc, timeout=2.0):
    if proc is None or proc.poll() is not None: return
    try: proc.terminate()
    except OSError: return
    try: proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try: proc.kill(); proc.wait(timeout=1.0)
        except Exception: pass

def main():
    if len(sys.argv) < 2: sys.stderr.write("Usage: peekaboo-mcp-proxy.py <peekaboo-bin> [args...]\n"); sys.exit(2)
    proc = subprocess.Popen([sys.argv[1], "mcp", "serve", *sys.argv[2:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sys.stderr, bufsize=0)
    pending, p_lock, out_lock, stop_ev, hud_q, hud_cv = {}, threading.Lock(), threading.Lock(), threading.Event(), [], threading.Condition()
    def hud_worker():
        while True:
            with hud_cv:
                while not hud_q and not stop_ev.is_set(): hud_cv.wait(timeout=1.0)
                if not hud_q and stop_ev.is_set(): return
                ev, st = hud_q.pop(0)
            try:
                if hud is not None: hud.send_raw_event(ev, start_if_needed=st, block_on_start=False)
            except Exception: pass
    def enqueue_hud(ev, start=True):
        if hud is None or not hud.is_enabled(): return
        with hud_cv:
            if len(hud_q) >= 32: hud_q.pop(0)
            hud_q.append((ev, start)); hud_cv.notify()
    def write_client(raw):
        with out_lock: sys.stdout.buffer.write(raw); sys.stdout.buffer.flush()
    def reply_tool(req_id, payload, is_err, use_cl):
        if req_id is not None:
            write_client(_encode_response({"jsonrpc": "2.0", "id": req_id, "result": {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}], "isError": is_err}}, use_cl))
    def handle_client_msg(raw_frame, body):
        global _LAST_AGENT_INPUT_TS
        if b'"tools/call"' not in body: return False
        msg = safe_json(body)
        if not msg or msg.get("method") != "tools/call": return False
        params = msg.get("params") or {}
        tool, args, req_id = str(params.get("name") or ""), params.get("arguments") or {}, msg.get("id")
        use_cl = len(raw_frame) > len(body)
        if tool and tool not in _READ_ONLY_TOOLS:
            if _is_abort_active():
                reply_tool(req_id, {"ok": False, "aborted": True, "error": "Aborted by user (Esc / Abort button)"}, True, use_cl); return True
            mode = hud.get_exec_mode() if hud is not None else "drive"
            if mode in ("guide", "dry_run", "background"):
                if mode == "background":
                    reply_tool(req_id, {"ok": False, "blockedByMode": "background", "error": f"Foreground tool '{tool}' blocked in background mode; use mac-control_native"}, True, use_cl)
                else:
                    if mode == "guide" and hud is not None:
                        x, y = args.get("x"), args.get("y")
                        ev = {"event": "annotate", "x": float(x), "y": float(y), "width": 52, "height": 52, "style": "circle", "label": f"👉 {tool}", "duration": 5.0} if isinstance(x, (int, float)) and isinstance(y, (int, float)) else {"event": "action", "action": "guide", "title": f"👉 引导：{tool}", "detail": str(args.get("app") or args.get("query") or ""), "status": "active"}
                        enqueue_hud(ev, True)
                    reply_tool(req_id, {"ok": True, "guided" if mode == "guide" else "dryRun": True, "executed": False, "mode": mode, "tool": tool, "arguments": args}, False, use_cl)
                return True
            _yield_if_user_active(enqueue_hud); _LAST_AGENT_INPUT_TS = time.monotonic()
        if req_id is not None and tool:
            with p_lock: pending[str(req_id)] = (tool, args)
        if hud is not None:
            hud.mark_gui_activity()
            if hud.is_enabled(): enqueue_hud(hud.format_peekaboo_event(tool, args), True)
        return False
    def handle_server_msg(body):
        with p_lock:
            if not pending: return
        rid, is_err = _extract_reply_meta(body)
        if rid is None: return
        with p_lock: call = pending.pop(rid, None)
        if call is None or not is_err: return
        tool, _ = call
        if tool in ("hotkey", "type", "paste", "click", "drag", "swipe"):
            try:
                if (m := _load_reset_mod()) is not None: m.check_and_reset(check_only=False, force=False)
            except Exception: pass
        enqueue_hud({"event": "action", "action": tool, "title": f"⚠️ {tool} 失败", "detail": "已自动检查修饰键", "status": "error"}, False)
    def pump(src, dst, is_client):
        rdr = FrameReader(src)
        try:
            while True:
                raw, body = rdr.next_frame()
                if raw is None: break
                if is_client:
                    try:
                        if handle_client_msg(raw, body): continue
                    except Exception: pass
                    dst.write(raw); dst.flush()
                else:
                    try: handle_server_msg(body)
                    except Exception: pass
                    write_client(raw)
        except Exception: pass
        finally:
            if is_client:
                try: dst.close()
                except Exception: pass
    def _sig_stop(_s, _f):
        stop_ev.set()
        try: proc.terminate()
        except OSError: pass
    signal.signal(signal.SIGTERM, _sig_stop); signal.signal(signal.SIGINT, _sig_stop)
    t_hud = threading.Thread(target=hud_worker, daemon=True)
    t_in = threading.Thread(target=pump, args=(sys.stdin.buffer, proc.stdin, True), daemon=True)
    t_out = threading.Thread(target=pump, args=(proc.stdout, sys.stdout.buffer, False), daemon=True)
    t_hud.start(); t_in.start(); t_out.start()
    try: rc = proc.wait()
    except KeyboardInterrupt: rc = 130
    finally:
        terminate_process(proc); stop_ev.set()
        with hud_cv: hud_cv.notify_all()
        t_out.join(timeout=1.5); t_hud.join(timeout=0.5)
    sys.exit(rc if rc is not None else 0)
if __name__ == "__main__": main()
