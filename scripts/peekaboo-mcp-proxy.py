#!/usr/bin/env python3
"""Transparent MCP stdio proxy for Peekaboo: HUD telemetry, abort/mode gate, broker L2 coordination & stuck-modifier guard."""
from collections import deque
import ctypes, importlib.util, json, os, re, select, signal, socket, stat, subprocess, sys, threading, time
from uuid import uuid4
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path: sys.path.insert(0, SCRIPT_DIR)
try: import hud
except Exception: hud = None
_MOD_RESET_MOD = _CG_LIB = _ACTIVE_BROKER = None
_LAST_AGENT_INPUT_TS = 0.0
_READ_ONLY_TOOLS = frozenset({"list", "permissions", "see", "image", "analyze", "sleep"})
_MAX_CONTENT_LEN = 64 * 1024 * 1024
_HDR_END_RE, _CLEN_RE = re.compile(rb"\r\n\r\n|\n\n"), re.compile(rb"(?im)^content-length[ \t]*:[ \t]*(\d{1,12})[ \t\r]*$")
_ID_RE = re.compile(rb'"id"\s*:\s*("[^"\\]*"|-?\d+)')
_ERR_RE = re.compile(rb'"(?:isError"\s*:\s*true|error"\s*:\s*\{)')
_JSON_ENCODE = json.JSONEncoder(ensure_ascii=False, separators=(",", ":")).encode
_B64_BYTES = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/="
_id_key = lambda v: str(v) if type(v) is int else json.dumps(v)
def _is_json_array(body):
    for b in body:
        if b not in (32, 9, 10, 13): return b == 91
    return False
def _fnv1a_hex(s):
    h = 14695981039346656037
    for b in s.encode("utf-8"): h = ((h ^ b) * 1099511628211) & 0xFFFFFFFFFFFFFFFF
    return f"{h & 0xFFFFFFFFFFFF:012x}"
def _resolve_broker_socket_path():
    cdir = os.path.normpath(getattr(hud, "CACHE_DIR", None) or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control"))
    cand = os.path.join(cdir, "broker.sock")
    if len(cand.encode("utf-8")) < 100: return cand
    base = None
    try: base = os.confstr(65537)
    except (OSError, ValueError): pass
    sdir = os.path.join((base or "/tmp").rstrip(os.sep), f"ag-mc-{os.getuid()}")
    try:
        st = os.lstat(sdir)
        if not stat.S_ISDIR(st.st_mode) or stat.S_ISLNK(st.st_mode) or st.st_uid != os.getuid(): return ""
    except OSError: return ""
    return os.path.join(sdir, f"b-{_fnv1a_hex(cdir)}.sock")

class BrokerClient:
    """Optional Unix-socket client to the shared MacControlEngine broker for L2 foreground leases and warm observation."""
    def __init__(self, role="peekaboo"):
        self._lock, self._sock, self._buf, self._seq, self._role = threading.Lock(), None, bytearray(), 0, role
        self._enabled = sys.platform == "darwin" and os.environ.get("MAC_CONTROL_BROKER", "1").strip().lower() not in ("0", "false", "off", "no")
    def _ensure_connected(self, timeout):
        if not self._enabled: return False
        if self._sock is not None: return True
        sp = _resolve_broker_socket_path()
        if not sp or not os.path.exists(sp): return False
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.settimeout(timeout); s.connect(sp)
            self._sock = s; self._buf.clear()
            cid = os.environ.get("MAC_CONTROL_AGENT_ID", "").strip()
            cid = f"{cid}-{self._role}-{os.getpid()}" if cid else f"{self._role}-{os.getpid()}"
            ack = self._rpc_locked("broker/hello", {"clientId": cid, "pid": os.getpid(), "env": {}}, timeout)
            if ack is None: self._close_locked(); return False
            return True
        except OSError:
            try: s.close()
            except OSError: pass
            self._sock = None; return False
    def _close_locked(self):
        if self._sock is not None:
            try: self._sock.close()
            except OSError: pass
            self._sock = None; self._buf.clear()
    def _rpc_locked(self, method, params, timeout):
        self._seq += 1; rid = f"pb-{self._seq}"
        wire = _JSON_ENCODE({"jsonrpc": "2.0", "id": rid, "method": method, "params": params}).encode("utf-8") + b"\n"
        try:
            self._sock.settimeout(timeout); self._sock.sendall(wire)
            scan = 0
            while (nl := self._buf.find(b"\n", scan)) < 0:
                scan = len(self._buf)
                chunk = self._sock.recv(65536)
                if not chunk: self._close_locked(); return None
                self._buf += chunk
                if len(self._buf) > _MAX_CONTENT_LEN: self._close_locked(); return None
            line = bytes(memoryview(self._buf)[:nl])
            del self._buf[:nl + 1]
            return json.loads(line).get("result")
        except Exception:
            self._close_locked(); return None
    def rpc(self, method, params, timeout=5.0):
        with self._lock:
            if not self._ensure_connected(min(1.0, timeout)): return None
            return self._rpc_locked(method, params, timeout)
    def last_agent_input_age_sec(self):
        res = self.rpc("broker/status", {}, timeout=0.25)
        if not isinstance(res, dict): return 999.0
        age_ms = res.get("lastAgentInputAgeMs", -1)
        return (age_ms / 1000.0) if isinstance(age_ms, (int, float)) and age_ms >= 0 else 999.0
    def fg_acquire(self, wait_ms=None):
        if wait_ms is None:
            try: wait_ms = max(0, min(30000, int(os.environ.get("MAC_CONTROL_LOCK_TIMEOUT_MS", "15000"))))
            except ValueError: wait_ms = 15000
        return self.rpc("broker/fg_acquire", {"wait_ms": wait_ms, "restore_app": False, "restore_cursor": False, "skip_yield": True}, timeout=max(2.0, wait_ms / 1000.0 + 2.0))
    def fg_release(self, token):
        if token: self.rpc("broker/fg_release", {"token": token, "restore_on_empty": False}, timeout=1.0)
    def close(self):
        with self._lock: self._close_locked()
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
    while time.monotonic() - _LAST_AGENT_INPUT_TS >= 0.6 and _seconds_since_last_input() < thresh and (_ACTIVE_BROKER is None or _ACTIVE_BROKER.last_agent_input_age_sec() >= 0.6):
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
def _json_bytes(obj):
    return _JSON_ENCODE(obj).encode("utf-8", "replace")

def _frame_response(use_content_length, *parts):
    if use_content_length:
        header = f"Content-Length: {sum(map(len, parts))}\r\n\r\n".encode("ascii")
        return b"".join((header, *parts))
    return b"".join((*parts, b"\n"))

def _encode_response(obj, use_content_length):
    return _frame_response(use_content_length, _json_bytes(obj))

def _find_large_b64_spans(body):
    spans, n, pos = [], len(body), 0
    if n <= 65536: return spans
    while (idx := body.find(b'"data"', pos)) >= 0:
        p = idx - 1
        while p >= 0 and body[p] in (32, 9, 10, 13): p -= 1
        if p < 0 or body[p] not in (123, 44): pos = idx + 6; continue
        i = idx + 6
        while i < n and body[i] in (32, 9, 10, 13): i += 1
        if i >= n or body[i] != 58: pos = i; continue
        i += 1
        while i < n and body[i] in (32, 9, 10, 13): i += 1
        if i >= n or body[i] != 34: pos = i; continue
        start = i + 1
        end = body.find(b'"', start)
        if end < 0: break
        if end - start >= 65536 and all(not body[c:min(c + 65536, end)].translate(None, _B64_BYTES) for c in range(start, end, 65536)):
            spans.append((start, end))
        pos = end + 1
    return spans

def _append_observation(body, seen, use_content_length):
    """Keep large unescaped base64 strings out of the JSON decoder and encoder."""
    spans = _find_large_b64_spans(body)
    if spans:
        base = uuid4().hex
        markers = [f"{base}{i}".encode("ascii") for i in range(len(spans))]
        mv = memoryview(body)
        env_parts, cur = [], 0
        for (start, end), marker in zip(spans, markers):
            env_parts.append(mv[cur:start]); env_parts.append(marker); cur = end
        env_parts.append(mv[cur:])
        envelope = b"".join(env_parts)
    else:
        envelope = body
    msg = json.loads(envelope)
    msg["result"]["content"].append({"type": "text", "text": seen})
    encoded = _json_bytes(msg)
    if not spans: return _frame_response(use_content_length, encoded)
    out_parts, rest = [], encoded
    for (start, end), marker in zip(spans, markers):
        prefix, found, rest = rest.partition(marker)
        if not found: return _frame_response(use_content_length, encoded)
        out_parts.append(prefix); out_parts.append(mv[start:end])
    out_parts.append(rest)
    return _frame_response(use_content_length, *out_parts)

class FrameReader:
    """Splits a stream into (raw, body) frames: Content-Length (any header order) or O(N) NDJSON."""
    def __init__(self, stream):
        self.stream, self.buf, self.pos, self.scan, self.eof, self.body = stream, bytearray(), 0, 0, False, None
    def _fill(self, size):
        chunk = os.read(self.stream.fileno(), size)
        self.eof = not chunk; self.buf += chunk
    def _take(self, end, start=None):
        raw = bytes(memoryview(self.buf)[self.pos:end]); body = raw.strip() if start is None else raw[start - self.pos:]
        self.pos = self.scan = end; self.body = None
        if self.pos == len(self.buf): self.buf.clear(); self.pos = self.scan = 0
        elif self.pos >= 65536 and self.pos * 2 >= len(self.buf): del self.buf[:self.pos]; self.pos = self.scan = 0
        return raw, body
    def _parse(self):
        while self.pos < len(self.buf):
            if self.body: return self._take(self.body[1], self.body[0]) if len(self.buf) >= self.body[1] else None
            if self.buf[self.pos] in (67, 99):
                if not (sep := _HDR_END_RE.search(self.buf, self.pos)): return None
                cl, end = _CLEN_RE.search(self.buf[self.pos:sep.start()]), sep.end()
                if cl and int(cl[1]) <= _MAX_CONTENT_LEN: self.body = (end, end + int(cl[1]))
                else: self.pos = self.scan = end
                if self.body and self.body[0] == self.body[1]: return self._take(end, end)
            elif (nl := self.buf.find(b"\n", self.scan)) < 0: self.scan = len(self.buf); return None
            elif (frame := self._take(nl + 1))[1]: return frame
        return None
    def next_frame(self):
        while (frame := self._parse()) is None:
            if self.eof: return self._take(len(self.buf)) if self.pos < len(self.buf) else (None, None)
            self._fill(min(1048576, max(65536, self.body[1] - len(self.buf) if self.body else 0)))
        return frame
def safe_json(data):
    try:
        o = json.loads(data)
        return o if isinstance(o, dict) else None
    except Exception: return None
def _extract_reply_meta(body):
    if len(body) <= 65536:
        m = safe_json(body)
        if not m or "id" not in m: return None, False
        r = m.get("result")
        return _id_key(m["id"]), bool(m.get("error")) or (isinstance(r, dict) and bool(r.get("isError")))
    head, tail = body[:4096], body[-4096:]
    mi = _ID_RE.search(head) or _ID_RE.search(tail)
    if not mi: return None, False
    return mi.group(1).decode("utf-8", "ignore"), bool(_ERR_RE.search(head) or _ERR_RE.search(tail))
_tool_of = lambda c: str(p.get("name") or "") if isinstance(p := c.get("params"), dict) else ""
def tool_calls(body):
    """Every tools/call in a message (single or batch); None when a message that may hold one cannot be parsed."""
    if b"tools/call" not in body and b"\\" not in body: return []  # any other spelling of the method needs a JSON escape
    try: msg = json.loads(body)
    except ValueError: return None
    return [m for m in (msg if isinstance(msg, list) else [msg]) if isinstance(m, dict) and m.get("method") == "tools/call"]
def gate(calls, aborted, mode):
    """Fail-closed decision: "forward", "aborted", or the execution mode that blocks the message."""
    if calls is not None and all(_tool_of(c) in _READ_ONLY_TOOLS for c in calls): return "forward"
    return "aborted" if aborted else ("forward" if mode == "drive" else mode)
_ACTING_TOOLS = frozenset(("click", "type", "paste", "hotkey", "scroll", "drag", "swipe", "press", "set_value", "perform_action", "menu", "dialog", "app", "window"))
class Observer:
    """Asks the native engine (or shared broker) what the screen shows, so the reply to an action already answers "what happened?"."""
    def __init__(self, broker=None): self.broker, self.proc, self.buf, self.tries = broker, None, bytearray(), 0 if os.environ.get("MAC_CONTROL_OBSERVE") == "0" else 3
    def _call(self, name, args, timeout):
        if self.broker is not None:
            bres = self.broker.rpc("tools/call", {"name": name, "arguments": args}, timeout=timeout)
            if isinstance(bres, dict) and isinstance(bres.get("content"), list) and bres["content"]:
                return json.loads(bres["content"][-1]["text"])
        if self.proc is None:
            self.proc = subprocess.Popen([os.path.join(SCRIPT_DIR, "run-native-mcp.sh")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
        self.proc.stdin.write(_JSON_ENCODE({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}).encode() + b"\n")
        deadline, scan = time.monotonic() + timeout, 0
        while (nl := self.buf.find(b"\n", scan)) < 0:
            scan = len(self.buf)
            if not select.select([self.proc.stdout], [], [], max(0, deadline - time.monotonic()))[0]: raise TimeoutError
            chunk = os.read(self.proc.stdout.fileno(), 1 << 20)
            if not chunk: raise EOFError
            self.buf += chunk
        line = bytes(memoryview(self.buf)[:nl])
        del self.buf[:nl + 1]
        return json.loads(json.loads(line)["result"]["content"][-1]["text"])
    def look(self, tool, args):
        """A short text for the reply, or None; never raises, and gives up after three failures."""
        if not self.tries or not (tool in _ACTING_TOOLS or tool == "image"): return None
        try:
            if tool == "image":
                target = str(args.get("app_target") or "")
                where = {"display": int(target[7:] or 0) + 1} if re.fullmatch(r"screen:\d*", target) else {} if target in ("", "frontmost") else {"app": target.split(":")[0]}
                res = self._call("capture", {**where, "ocr_only": True}, 4)
                lines = [f"{e['text']} @{e['cx']},{e['cy']}" for e in res.get("ocrElements", [])]
            else: res = self._call("observe_front", {}, 4); lines = res.get("screenText", [])
        except Exception: self.stop(); self.buf.clear(); self.tries -= 1; return None
        if not lines: return None
        head = "Text in this image" if tool == "image" else f"Screen after this action (frontmost app: {res.get('app', '')})"
        return head + ", as label @x,y in screen points. Continue from it; take or open a screenshot only for icons or layout:\n" + "\n".join(lines)
    def stop(self):
        if self.proc is not None: terminate_process(self.proc); self.proc = None
def terminate_process(proc, timeout=2.0):
    if proc is None or proc.poll() is not None: return
    try: proc.terminate()
    except OSError: return
    try: proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        try: proc.kill(); proc.wait(timeout=1.0)
        except Exception: pass

def main():
    global _ACTIVE_BROKER
    if len(sys.argv) < 2: sys.stderr.write("Usage: peekaboo-mcp-proxy.py <peekaboo-bin> [args...]\n"); sys.exit(2)
    proc = subprocess.Popen([sys.argv[1], "mcp", "serve", *sys.argv[2:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sys.stderr, bufsize=0)
    broker = BrokerClient(role="peekaboo"); obs_broker = BrokerClient(role="peekaboo-obs"); _ACTIVE_BROKER = broker
    observer = Observer(broker=obs_broker); pending, p_lock, out_lock, stop_ev, hud_q, hud_cv = {}, threading.Lock(), threading.Lock(), threading.Event(), deque(maxlen=32), threading.Condition()
    fg_cv, fg_state = threading.Condition(), {"inflight": 0}
    def release_fg_box(fg_box):
        if fg_box is None: return
        tok = None
        with p_lock:
            fg_box[1] -= 1
            if fg_box[1] <= 0 and fg_box[0] is not None:
                tok, fg_box[0] = fg_box[0], None
        if tok is not None:
            try:
                if tok != "__local__": broker.fg_release(tok)
            finally:
                with fg_cv:
                    fg_state["inflight"] = max(0, fg_state["inflight"] - 1)
                    fg_cv.notify_all()
    def hud_worker():
        while True:
            with hud_cv:
                while not hud_q and not stop_ev.is_set(): hud_cv.wait(timeout=1.0)
                if not hud_q and stop_ev.is_set(): return
                ev, st = hud_q.popleft()
            try:
                if hud is not None: hud.send_raw_event(ev, start_if_needed=st, block_on_start=False)
            except Exception: pass
    def enqueue_hud(ev, start=True):
        if hud is None or not hud.is_enabled(): return
        with hud_cv:
            hud_q.append((ev, start)); hud_cv.notify()
    def write_client(raw):
        with out_lock: sys.stdout.buffer.write(raw); sys.stdout.buffer.flush()
    def refuse(calls, verdict, batch, use_cl, custom_err=None):
        out = []
        for c in calls:
            tool, params = _tool_of(c), c.get("params") if isinstance(c.get("params"), dict) else {}
            args = params.get("arguments") if isinstance(params.get("arguments"), dict) else {}
            if custom_err is not None: res = custom_err
            elif verdict == "aborted": res = {"ok": False, "aborted": True, "error": "Aborted by user (Esc / Abort button)"}
            elif verdict == "background": res = {"ok": False, "blockedByMode": verdict, "error": f"Foreground tool '{tool}' blocked in background mode; use mac-control_native"}
            else:
                res = {"ok": True, "guided" if verdict == "guide" else "dryRun": True, "executed": False, "mode": verdict, "tool": tool, "arguments": args}
                if verdict == "guide" and hud is not None:
                    pt = next(filter(None, (hud.parse_coords(args.get(k)) for k in ("coords", "to", "coordinates", "from_coords"))), None)
                    enqueue_hud({"event": "annotate", "x": pt[0] - 26, "y": pt[1] - 26, "w": 52, "h": 52, "style": "circle", "title": f"👉 {tool}", "duration": 5.0} if pt else {"event": "action", "action": "guide", "title": f"👉 引导：{tool}", "detail": str(args.get("app") or args.get("query") or ""), "status": "active"}, True)
            if c.get("id") is not None: out.append({"jsonrpc": "2.0", "id": c["id"], "result": {"content": [{"type": "text", "text": _JSON_ENCODE(res)}], "isError": not res.get("ok", False)}})
        if out: write_client(_encode_response(out if batch else out[0], use_cl))
    def blocked(raw, body):
        """True when the message was answered here and must not reach Peekaboo."""
        global _LAST_AGENT_INPUT_TS
        calls = tool_calls(body)
        if calls == []: return False
        verdict = lambda: gate(calls, _is_abort_active(), hud.get_setting("execMode") if hud is not None else "drive")
        v = verdict()
        mutating = (v == "forward" and gate(calls, True, "drive") != "forward")
        if mutating:  # acts on the desktop
            _yield_if_user_active(enqueue_hud); _LAST_AGENT_INPUT_TS = time.monotonic(); v = verdict()  # Esc-Esc may arrive while yielding
        use_cl = raw[:1] in (b"C", b"c")
        if v != "forward": refuse(calls or [], v, _is_json_array(body), use_cl); return True
        fg_token, fg_reserved = None, False
        if mutating:
            # Wait locally until any earlier mutating call in this proxy finishes & releases its broker token
            # (prevents t_in blocking inside BrokerClient._lock while t_out needs fg_release!)
            with fg_cv:
                while fg_state["inflight"] > 0 and not stop_ev.is_set(): fg_cv.wait(timeout=0.25)
                if stop_ev.is_set(): return True
                fg_state["inflight"] += 1; fg_reserved = True
            try:
                fg_res = broker.fg_acquire()
                if isinstance(fg_res, dict):
                    if not fg_res.get("ok"):
                        with fg_cv: fg_state["inflight"] = max(0, fg_state["inflight"] - 1); fg_cv.notify_all()
                        refuse(calls or [], "broker_blocked", _is_json_array(body), use_cl, custom_err=fg_res); return True
                    fg_token = fg_res.get("token")
            except Exception:
                with fg_cv: fg_state["inflight"] = max(0, fg_state["inflight"] - 1); fg_cv.notify_all()
                raise
        fg_box = [fg_token if fg_token else ("__local__" if fg_reserved else None), 0] if fg_reserved else None
        tracked = 0
        try:
            for c in calls or []:
                tool, args = _tool_of(c), c["params"].get("arguments") or {}
                if c.get("id") is not None:
                    with p_lock:
                        if fg_box is not None: fg_box[1] += 1
                        pending[_id_key(c["id"])] = (tool, args, fg_box)
                    tracked += 1
                if hud is not None:
                    hud.mark_gui_activity()
                    if hud.is_enabled(): enqueue_hud(hud.format_peekaboo_event(tool, args), True)
        except Exception: pass  # telemetry only: the call itself is already allowed
        if fg_reserved and tracked == 0:
            if fg_token: broker.fg_release(fg_token)
            with fg_cv: fg_state["inflight"] = max(0, fg_state["inflight"] - 1); fg_cv.notify_all()
        return False
    def _finish_one(rid, is_err, msg_obj=None):
        with p_lock: (tool, args, fg_box), more = pending.pop(rid, (None, None, None)), bool(pending)
        if tool is None: return None
        try:
            if not is_err:
                if not more and tool in ("hotkey", "type", "paste"):
                    try:
                        if (m := _load_reset_mod()) is not None: m.check_and_reset(check_only=False, force=True)
                    except Exception: pass
                if more or not isinstance(args, dict) or not (seen := observer.look(tool, args)): return None  # only the last of parallel calls looks
                if msg_obj is not None and isinstance(msg_obj.get("result"), dict) and isinstance(msg_obj["result"].get("content"), list):
                    msg_obj["result"]["content"].append({"type": "text", "text": seen}); return msg_obj
                return seen
            if tool in ("hotkey", "type", "paste", "click", "drag", "swipe"):
                try:
                    if (m := _load_reset_mod()) is not None: m.check_and_reset(check_only=False, force=True)
                except Exception: pass
            enqueue_hud({"event": "action", "action": tool, "title": f"⚠️ {tool} 失败", "detail": "已自动检查修饰键", "status": "error"}, False)
            return None
        finally:
            release_fg_box(fg_box)
    def handle_server_msg(body, use_content_length):
        """Returns a framed reply with an observation, or None to pass it on unchanged."""
        with p_lock:
            if not pending: return None
        if _is_json_array(body):
            try: items = json.loads(body)
            except Exception: return None
            if not isinstance(items, list): return None
            modified = False
            for item in items:
                if not isinstance(item, dict) or "id" not in item: continue
                rid = _id_key(item["id"]); r = item.get("result")
                is_err = bool(item.get("error")) or (isinstance(r, dict) and bool(r.get("isError")))
                if _finish_one(rid, is_err, msg_obj=item) is not None: modified = True
            return _encode_response(items, use_content_length) if modified else None
        rid, is_err = _extract_reply_meta(body)
        if rid is None: return None
        seen = _finish_one(rid, is_err)
        if seen is None: return None
        return _append_observation(body, seen, use_content_length)
    def pump(src, dst, is_client):
        rdr = FrameReader(src)
        try:
            while True:
                raw, body = rdr.next_frame()
                if raw is None: break
                if is_client:
                    try:
                        if blocked(raw, body): continue
                    except Exception as e: sys.stderr.write(f"[mac-control] message refused, gate failed: {e!r}\n"); continue
                    dst.write(raw); dst.flush()
                else:
                    try: msg = handle_server_msg(body, raw[:1] in (b"C", b"c"))
                    except Exception: msg = None
                    write_client(raw if msg is None else msg)
        except Exception: pass
        finally:
            if is_client:
                try: dst.close()
                except Exception: pass
            else:
                stop_ev.set()
                with fg_cv: fg_cv.notify_all()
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
        stop_ev.set()
        with fg_cv: fg_cv.notify_all()
        terminate_process(proc); observer.stop(); obs_broker.close(); broker.close(); _ACTIVE_BROKER = None
        with hud_cv: hud_cv.notify_all()
        t_out.join(timeout=1.5); t_hud.join(timeout=0.5)
    sys.exit(rc if rc is not None else 0)
if __name__ == "__main__": main()
