#!/usr/bin/env python3
"""Transparent MCP stdio proxy for Peekaboo: HUD telemetry, abort/mode gate, broker L2 coordination & stuck-modifier guard."""
from collections import deque
from contextlib import suppress
import ctypes, itertools, json, operator, os, re, select, signal, socket, subprocess, sys, threading, time
from uuid import uuid4
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path: sys.path.insert(0, SCRIPT_DIR)
try: import hud
except Exception: hud = None
_CG_LIB = _ACTIVE_BROKER = None
_LAST_AGENT_INPUT_TS = 0.0
_READ_ONLY_TOOLS = frozenset({"list", "permissions", "see", "image", "analyze", "sleep"})
_ACTING_TOOLS = frozenset(("click", "type", "paste", "hotkey", "scroll", "drag", "swipe", "press", "set_value", "perform_action", "menu", "dialog", "app", "window"))
_MAX_CONTENT_LEN, _MAX_HEADER_LEN = 64 * 1024 * 1024, 16384
_HDR_NAME_RE, _STRUCT_RE = re.compile(rb"[A-Za-z][A-Za-z0-9-]*:"), re.compile(rb'["{}\[\]]')
_JSON_ENCODE = json.JSONEncoder(ensure_ascii=False, separators=(",", ":")).encode
_B64_BYTES, _WS, _SENTINEL = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=", (32, 9, 10, 13), object()
_HDR_BY_TLEN = [b"\xff"] * 4108
for _L in range(4096): _h = f"{_L}\r\n\r\n".encode("ascii"); _HDR_BY_TLEN[len(_h) + _L] = _h
_HDR_BY_TLEN = tuple(_HDR_BY_TLEN)
_get_hdr, _brem, _is_not = _HDR_BY_TLEN.__getitem__, bytes.removeprefix, operator.is_not
_id_key = lambda v: str(v) if type(v) is int else json.dumps(v)
_fnv1a_hex = hud.fnv1a_hex if hud is not None else (lambda s: f"{0:012x}")
_env_off = (hud.env_off if hud is not None else (lambda k: os.environ.get(k, "").strip().lower() in ("0", "false", "off", "no")))
_cache_dir = lambda: getattr(hud, "CACHE_DIR", None) or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "antigravity-mac-control")
_resolve_broker_socket_path = lambda: hud.resolve_socket_path(_cache_dir(), "broker.sock", create=False) if hud is not None else ""
_load_reset_mod = lambda: hud.load_reset_mod() if hud is not None else None
_json_bytes = lambda obj: _JSON_ENCODE(obj).encode("utf-8", "replace")
_frame_parts = lambda use_cl, *parts: (f"Content-Length: {sum(map(len, parts))}\r\n\r\n".encode("ascii"), *parts) if use_cl else (*parts, b"\n")
_encode_response = lambda obj, use_cl: b"".join(_frame_parts(use_cl, _json_bytes(obj)))
_tool_of = lambda c: str(p.get("name") or "") if isinstance(p := c.get("params"), dict) else ""
_call_args = lambda c: (_tool_of(c), p.get("arguments") if isinstance(p := c.get("params"), dict) and isinstance(p.get("arguments"), dict) else {})
_is_json_array = lambda body: next((b == 91 for b in body if b not in _WS), False)
def _read_ndjson_line(buf, recv_chunk):
    if hud is not None: return hud.read_ndjson_line(buf, recv_chunk, _MAX_CONTENT_LEN)
    scan = 0
    while (nl := buf.find(b"\n", scan)) < 0:
        scan = len(buf)
        if not (chunk := recv_chunk()) or len(buf) + len(chunk) > _MAX_CONTENT_LEN: return None
        buf += chunk
    line = bytes(memoryview(buf)[:nl]); del buf[:nl + 1]; return line
def _skip_ws(b, i, n):
    while i < n and b[i] in _WS: i += 1
    return i
def _skip_str(b, i):
    i, find = i + 1, b.find
    while (q := find(b'"', i)) >= 0:
        if b[q - 1] != 92: return q + 1
        p = q - 1
        while p >= i and b[p] == 92: p -= 1
        if ((q - 1 - p) & 1) == 0: return q + 1
        i = q + 1
    return -1
def _skip_val(b, i, n):
    if i >= n: return -1
    if b[i] == 34: return _skip_str(b, i)
    if b[i] in (123, 91):
        d, i, search = 1, i + 1, _STRUCT_RE.search
        while d > 0:
            if (m := search(b, i)) is None: return -1
            p, ch = m.start(), b[m.start()]
            if ch == 34:
                if (i := _skip_str(b, p)) < 0: return -1
            else: d += 1 if ch in (123, 91) else -1; i = p + 1
        return i
    while i < n and b[i] not in (32, 9, 10, 13, 44, 125, 93): i += 1
    return i
def _walk_obj(b, i, n, compact, on_kv):
    if i >= n or b[i] != 123: return -1
    i += 1
    while True:
        if not compact: i = _skip_ws(b, i, n)
        if i >= n: return -1
        if b[i] == 125: return i + 1
        if b[i] != 34 or (ke := _skip_str(b, i)) < 0: return -1
        j = ke if compact else _skip_ws(b, ke, n)
        if j >= n or b[j] != 58: return -1
        vs = j + 1 if compact else _skip_ws(b, j + 1, n)
        if vs >= n or (compact and b[vs] in _WS) or (ve := on_kv(i, ke, vs)) < 0: return -1
        i = ve if compact else _skip_ws(b, ve, n)
        if i < n and b[i] == 44:
            i += 1
            if compact and (i >= n or b[i] == 125): return -1
        elif i >= n or b[i] != 125: return -1
def _scan_reply(b, compact):
    n = len(b)
    if compact and (n < 25 or b[0] != 123 or b[-1] != 125): return None
    st = [False, None, False, False, 0, 0, None]  # has_id, rid, err, is_err, res_cnt, cnt_cnt, span
    def key_of(ks, ke):
        raw = b[ks:ke]
        if b"\\" not in raw: return raw
        try: return json.loads(raw)
        except Exception: return None
    def on_res(ks, ke, vs):
        if compact:
            if b[ks:ke] != b'"content"': return _skip_val(b, vs, n)
            st[5] += 1
            if st[5] > 1 or b[vs] != 91 or (ve := _skip_val(b, vs, n)) < 0 or b[ve - 1] != 93: return -1
            st[6] = (ve - 1, ve - 1 > vs + 1); return ve
        if (ve := _skip_val(b, vs, n)) < 0: return -1
        if (k := key_of(ks, ke)) is None: return -1
        if k in (b'"isError"', "isError"):
            try: st[3] = bool(json.loads(b[vs:ve]))
            except Exception: return -1
        return ve
    def on_top(ks, ke, vs):
        if compact:
            if b[ks:ke] != b'"result"': return _skip_val(b, vs, n)
            st[4] += 1
            return -1 if st[4] > 1 else _walk_obj(b, vs, n, True, on_res)
        if (k := key_of(ks, ke)) is None: return -1
        if k in (b'"result"', "result"): st[3] = False; return _walk_obj(b, vs, n, False, on_res) if b[vs] == 123 else _skip_val(b, vs, n)
        if (ve := _skip_val(b, vs, n)) < 0: return -1
        if k in (b'"id"', "id"):
            try: st[1], st[0] = _id_key(json.loads(b[vs:ve])), True
            except Exception: return -1
        elif k in (b'"error"', "error"):
            if ve - vs <= 4096:
                try: st[2] = bool(json.loads(b[vs:ve]))
                except Exception: return -1
            else: st[2] = _skip_ws(b, vs + 1, ve - 1) < ve - 1 if b[vs] in (123, 91) else True
        return ve
    end = _walk_obj(b, 0 if compact else _skip_ws(b, 0, n), n, compact, on_top)
    if compact: return st[6] if end == n and st[4] == 1 and st[5] == 1 else None
    return (st[1], st[2] or st[3]) if end >= 0 and _skip_ws(b, end, n) == n and st[0] else (None, False)
class BrokerClient:
    """Optional Unix-socket client to the shared MacControlEngine broker."""
    def __init__(self, role="peekaboo"):
        self._lock, self._sock, self._buf, self._seq, self._role = threading.Lock(), None, bytearray(), 0, role
        self._enabled = sys.platform == "darwin" and not _env_off("MAC_CONTROL_BROKER")
    def _close_locked(self):
        if self._sock is not None:
            with suppress(OSError): self._sock.close()
            self._sock = None; self._buf.clear()
    def _ensure_connected(self, timeout):
        if not self._enabled or self._sock is not None: return bool(self._sock)
        if not (sp := _resolve_broker_socket_path()) or not os.path.exists(sp): return False
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            s.settimeout(timeout); s.connect(sp); self._sock = s; self._buf.clear()
            aid = os.environ.get("MAC_CONTROL_AGENT_ID", "").strip()
            cid = f"{aid + '-' if aid else ''}{self._role}-{os.getpid()}"
            if self._rpc_locked("broker/hello", {"clientId": cid, "pid": os.getpid(), "env": {}}, timeout) is None: self._close_locked(); return False
            return True
        except OSError:
            with suppress(OSError): s.close()
            self._sock = None; return False
    def _rpc_locked(self, method, params, timeout):
        self._seq += 1
        try:
            self._sock.settimeout(timeout)
            self._sock.sendall(_JSON_ENCODE({"jsonrpc": "2.0", "id": f"pb-{self._seq}", "method": method, "params": params}).encode("utf-8") + b"\n")
            if (line := _read_ndjson_line(self._buf, lambda: self._sock.recv(65536))) is None: self._close_locked(); return None
            return json.loads(line).get("result")
        except Exception: self._close_locked(); return None
    def rpc(self, method, params, timeout=5.0):
        with self._lock: return self._rpc_locked(method, params, timeout) if self._ensure_connected(min(1.0, timeout)) else None
    def last_agent_input_age_sec(self):
        res = self.rpc("broker/status", {}, timeout=0.25)
        age = res.get("lastAgentInputAgeMs", -1) if isinstance(res, dict) else -1
        return age / 1000.0 if isinstance(age, (int, float)) and age >= 0 else 999.0
    def fg_acquire(self, wait_ms=None):
        if wait_ms is None:
            try: wait_ms = max(0, min(30000, int(os.environ.get("MAC_CONTROL_LOCK_TIMEOUT_MS", "15000"))))
            except ValueError: wait_ms = 15000
        return self.rpc("broker/fg_acquire", {"wait_ms": wait_ms, "restore_app": False, "restore_cursor": False, "skip_yield": True}, timeout=max(2.0, wait_ms / 1000.0 + 2.0))
    fg_release = lambda self, token: self.rpc("broker/fg_release", {"token": token, "restore_on_empty": False}, timeout=1.0) if token else None
    def close(self):
        with self._lock: self._close_locked()
def _seconds_since_last_input():
    global _CG_LIB
    if sys.platform != "darwin": return 999.0
    try:
        if _CG_LIB is None:
            lib = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
            lib.CGEventSourceSecondsSinceLastEventType.restype, lib.CGEventSourceSecondsSinceLastEventType.argtypes = ctypes.c_double, [ctypes.c_int32, ctypes.c_uint32]; _CG_LIB = lib
        return float(_CG_LIB.CGEventSourceSecondsSinceLastEventType(1, 0xFFFFFFFF))
    except Exception: return 999.0
def _yield_if_user_active(hud_enqueue=None):
    if sys.platform != "darwin" or _env_off("MAC_CONTROL_POLITE_YIELD"): return
    try: thresh, max_w = max(0.2, min(5.0, float(os.environ.get("MAC_CONTROL_YIELD_SEC", "0.8")))), max(0.3, min(10.0, float(os.environ.get("MAC_CONTROL_YIELD_MAX_WAIT", "3.0"))))
    except ValueError: thresh, max_w = 0.8, 3.0
    dl, noted = time.monotonic() + max_w, False
    while time.monotonic() - _LAST_AGENT_INPUT_TS >= 0.6 and _seconds_since_last_input() < thresh and (_ACTIVE_BROKER is None or _ACTIVE_BROKER.last_agent_input_age_sec() >= 0.6):
        if not noted:
            noted = True
            if hud_enqueue: hud_enqueue({"event": "action", "action": "wait", "title": "⏳ 等待用户操作完成", "detail": "检测到键鼠输入", "status": "active"}, True)
        if time.monotonic() >= dl: return
        time.sleep(0.12)
def _is_abort_active(ttl=15.0):
    flag = os.path.join(_cache_dir(), "abort.flag")
    try: age = time.time() - os.stat(flag).st_mtime
    except OSError: return False
    if -0.5 <= age <= ttl: return True
    if age > ttl:
        with suppress(OSError): os.unlink(flag)
    return False
def _find_large_b64_spans(body):
    spans, n, pos = [], len(body), 0
    if n <= 65536: return spans
    while (idx := body.find(b'"data"', pos)) >= 0:
        p = idx - 1
        while p >= 0 and body[p] in _WS: p -= 1
        if p < 0 or body[p] not in (123, 44): pos = idx + 6; continue
        if (i := _skip_ws(body, idx + 6, n)) >= n or body[i] != 58: pos = i; continue
        if (i := _skip_ws(body, i + 1, n)) >= n or body[i] != 34: pos = i; continue
        start, end = i + 1, body.find(b'"', i + 1)
        if end < 0: break
        if end - start >= 65536 and all(not body[c:min(c + 65536, end)].translate(None, _B64_BYTES) for c in range(start, end, 65536)): spans.append((start, end))
        pos = end + 1
    return spans
def _append_observation_parts(body, seen, use_content_length):
    if (sp := _scan_reply(body, True)) is not None:
        mv = memoryview(body)
        return _frame_parts(use_content_length, mv[:sp[0]], b"," if sp[1] else b"", _json_bytes({"type": "text", "text": seen}), mv[sp[0]:])
    spans = _find_large_b64_spans(body)
    if spans:
        base = uuid4().hex; base_b, mv, env_parts, cur = base.encode("ascii"), memoryview(body), [], 0
        markers = [f"{base}{i}".encode("ascii") for i in range(len(spans))]
        for (start, end), marker in zip(spans, markers): env_parts.extend((mv[cur:start], marker)); cur = end
        envelope = b"".join((*env_parts, mv[cur:]))
    else: envelope = body
    msg = json.loads(envelope); msg["result"]["content"].append({"type": "text", "text": seen}); encoded = _json_bytes(msg)
    if not spans: return _frame_parts(use_content_length, encoded)
    out_parts, rest = [], encoded
    for (start, end), marker in zip(spans, markers):
        prefix, found, after = rest.partition(marker)
        if found: out_parts.extend((prefix, mv[start:end])); rest = after
    out_parts.append(rest)
    if base_b in rest or any(base_b in p for p in out_parts[::2]):
        msg = json.loads(body); msg["result"]["content"].append({"type": "text", "text": seen}); return _frame_parts(use_content_length, _json_bytes(msg))
    return _frame_parts(use_content_length, *out_parts)
_append_observation = lambda body, seen, use_cl: b"".join(_append_observation_parts(body, seen, use_cl))
class FrameReader:
    """Splits a stream into (raw, body) frames: Content-Length (any header order) or O(N) NDJSON."""
    def __init__(self, stream):
        self.stream, self.buf, self.pos, self.scan, self.eof, self.body, self.last_cl = stream, bytearray(), 0, 0, False, None, False
        self._q = self._q_buf = None
        try: self._fd = stream.fileno() if stream is not None and hasattr(stream, "fileno") else None
        except Exception: self._fd = None
    def _fill(self, size):
        chunk = os.read(self._fd, size) if self._fd is not None else self.stream.read(size)
        self.eof = not chunk
        if chunk: self.buf += chunk
    def _take(self, end, start=None):
        raw = bytes(memoryview(self.buf)[self.pos:end])
        body = raw.strip() if start is None else raw[start - self.pos:]
        self.pos, self.scan, self.body, self.last_cl = end, end, None, start is not None
        if end == len(self.buf): self.buf.clear(); self.pos = self.scan = 0
        elif end >= 65536 and end * 2 >= len(self.buf): del self.buf[:end]; self.pos = self.scan = 0
        return raw, body
    def _burst_end(self):
        self._q = None; self.__dict__.pop("next_frame", None); return self.next_frame()
    def _try_burst(self, buf, pos, blen):
        i1 = buf.find(b"\r\n\r\n", pos, pos + 256)
        if i1 <= pos or buf.find(b"\n\n", pos, i1) >= 0: return None
        if buf.startswith(b"Content-Length: ", pos): pfx = b"Content-Length: "
        else:
            if (ci := buf.find(b"\nContent-Length: ", pos, i1)) < 0: return None
            pfx = bytes(memoryview(buf)[pos:ci + 17])
            if b"Content-Length:" in pfx[:-16] or (not pfx.startswith(b"Content-Type: ") and _HDR_NAME_RE.match(pfx) is None): return None
        parts = (bytes(buf) if pos == 0 else bytes(memoryview(buf)[pos:])).split(pfx)
        if len(parts) < 3 or parts[0]: return None
        tail = parts[1:]
        try: bodies = list(map(_brem, tail, map(_get_hdr, map(len, tail))))
        except IndexError: return None
        if not all(map(_is_not, tail, bodies)): return None
        buf.clear(); self.pos = self.scan = 0
        q = zip(map(pfx.__add__, tail), bodies); self._q, self._q_buf, self.last_cl = q, buf, True
        self.next_frame = itertools.chain(q, iter(self._burst_end, _SENTINEL)).__next__
        return next(q)
    def _parse(self):
        if (q := self._q) is not None and self._q_buf is self.buf:
            if (res := next(q, None)) is not None: return res
            self._q = None; self.__dict__.pop("next_frame", None)
        buf = self.buf
        while self.pos < (blen := len(buf)):
            if self.body: return self._take(self.body[1], self.body[0]) if blen >= self.body[1] else None
            pos, b0 = self.pos, buf[self.pos]
            if b0 == 67 and (fast := self._try_burst(buf, pos, blen)) is not None: return fast
            if (65 <= b0 <= 90) or (97 <= b0 <= 122):
                if _HDR_NAME_RE.match(buf, pos) is None:
                    if blen - pos < 128 and not self.eof and buf.find(b"\n", pos) < 0: return None
                else:
                    lim = min(blen, pos + _MAX_HEADER_LEN + 4); i1 = buf.find(b"\r\n\r\n", pos, lim); i2 = buf.find(b"\n\n", pos, i1 if i1 >= 0 else lim)
                    if i1 < 0 and i2 < 0:
                        if blen - pos > _MAX_HEADER_LEN: self.eof = True; buf.clear(); self.pos = self.scan = 0
                        return None
                    sep_s, sep_l = (i2, 2) if (i2 >= 0 and (i1 < 0 or i2 < i1)) else (i1, 4); end = sep_s + sep_l
                    if sep_s - pos > _MAX_HEADER_LEN: self.pos = self.scan = end; continue
                    cl = next((int(val) for line in bytes(memoryview(buf)[pos:sep_s]).split(b"\n") if (colon := line.find(b":")) > 0 and line[:colon].rstrip(b" \t").lower() == b"content-length" and 1 <= len(val := line[colon + 1:].strip(b" \t\r")) <= 12 and val.isdigit()), None)
                    if cl is not None and cl <= _MAX_CONTENT_LEN:
                        if blen >= end + cl: return self._take(end + cl, end)
                        self.body = (end, end + cl); return None
                    self.pos = self.scan = end; continue
            if (nl := buf.find(b"\n", self.scan)) < 0: self.scan = blen; return None
            if (frame := self._take(nl + 1))[1]: return frame
        return None
    def next_frame(self):
        while (frame := self._parse()) is None:
            if self.eof: return self._take(len(self.buf)) if self.pos < len(self.buf) else (None, None)
            self._fill(min(1048576, max(65536, self.body[1] - len(self.buf) if self.body else 0)))
        return frame
def safe_json(data):
    try: o = json.loads(data); return o if isinstance(o, dict) else None
    except Exception: return None
def _extract_reply_meta(body):
    if len(body) > 65536: return _scan_reply(body, False)
    if not (m := safe_json(body)) or "id" not in m: return None, False
    r = m.get("result")
    return _id_key(m["id"]), bool(m.get("error")) or (isinstance(r, dict) and bool(r.get("isError")))
def tool_calls(body):
    if b"tools/call" not in body and b"\\" not in body: return []
    try: msg = json.loads(body)
    except ValueError: return None
    return [m for m in (msg if isinstance(msg, list) else [msg]) if isinstance(m, dict) and m.get("method") == "tools/call"]
gate = lambda calls, aborted, mode: "forward" if (calls is not None and all(_tool_of(c) in _READ_ONLY_TOOLS for c in calls)) else ("aborted" if aborted else ("forward" if mode == "drive" else mode))
class Observer:
    """Asks the native engine (or shared broker) what the screen shows after an action."""
    def __init__(self, broker=None): self.broker, self.proc, self.buf, self.tries = broker, None, bytearray(), 0 if os.environ.get("MAC_CONTROL_OBSERVE") == "0" else 3
    def _call(self, name, args, timeout):
        if self.broker is not None and isinstance(bres := self.broker.rpc("tools/call", {"name": name, "arguments": args}, timeout=timeout), dict) and isinstance(bres.get("content"), list) and bres["content"]:
            return json.loads(bres["content"][-1]["text"])
        if self.proc is None: self.proc = subprocess.Popen([os.path.join(SCRIPT_DIR, "run-native-mcp.sh")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
        self.proc.stdin.write(_JSON_ENCODE({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args}}).encode() + b"\n")
        dl = time.monotonic() + timeout
        def _recv():
            if not select.select([self.proc.stdout], [], [], max(0, dl - time.monotonic()))[0]: raise TimeoutError
            if not (chunk := os.read(self.proc.stdout.fileno(), 1 << 20)): raise EOFError
            return chunk
        return json.loads(json.loads(_read_ndjson_line(self.buf, _recv))["result"]["content"][-1]["text"])
    def look(self, tool, args):
        if not self.tries or not (tool in _ACTING_TOOLS or tool == "image"): return None
        try:
            if tool == "image":
                target = str(args.get("app_target") or "")
                where = {"display": int(target[7:] or 0) + 1} if re.fullmatch(r"screen:\d*", target) else {} if target in ("", "frontmost") else {"app": target.split(":")[0]}
                res = self._call("capture", {**where, "ocr_only": True}, 4); lines = [f"{e['text']} @{e['cx']},{e['cy']}" for e in res.get("ocrElements", [])]
            else: res = self._call("observe_front", {}, 4); lines = res.get("screenText", [])
        except Exception: self.stop(); self.buf.clear(); self.tries -= 1; return None
        if not lines: return None
        head = "Text in this image" if tool == "image" else f"Screen after this action (frontmost app: {res.get('app', '')})"
        return head + ", as label @x,y in screen points. Continue from it; take or open a screenshot only for icons or layout:\n" + "\n".join(lines)
    def stop(self):
        if self.proc is not None: terminate_process(self.proc); self.proc = None
def terminate_process(proc, timeout=2.0):
    if proc is None or proc.poll() is not None: return
    with suppress(OSError): proc.terminate()
    try: proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        with suppress(Exception): proc.kill(); proc.wait(timeout=1.0)
def main():
    global _ACTIVE_BROKER
    if len(sys.argv) < 2: sys.stderr.write("Usage: peekaboo-mcp-proxy.py <peekaboo-bin> [args...]\n"); sys.exit(2)
    proc = subprocess.Popen([sys.argv[1], "mcp", "serve", *sys.argv[2:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sys.stderr, bufsize=0)
    broker, obs_broker = BrokerClient(role="peekaboo"), BrokerClient(role="peekaboo-obs")
    _ACTIVE_BROKER, observer = broker, Observer(broker=obs_broker)
    pending, p_lock, out_lock, stop_ev, hud_q, hud_cv, fg_cv, fg_state = {}, threading.Lock(), threading.Lock(), threading.Event(), deque(maxlen=32), threading.Condition(), threading.Condition(), {"inflight": 0}
    def dec_inflight():
        with fg_cv: fg_state["inflight"] = max(0, fg_state["inflight"] - 1); fg_cv.notify_all()
    def release_fg_box(fg_box):
        if fg_box is None: return
        tok = None
        with p_lock:
            fg_box[1] -= 1
            if fg_box[1] <= 0 and fg_box[0] is not None: tok, fg_box[0] = fg_box[0], None
        if tok is not None:
            try:
                if tok != "__local__": broker.fg_release(tok)
            finally: dec_inflight()
    def hud_worker():
        while True:
            with hud_cv:
                while not hud_q and not stop_ev.is_set(): hud_cv.wait(timeout=1.0)
                if not hud_q and stop_ev.is_set(): return
                ev, st = hud_q.popleft()
            with suppress(Exception):
                if hud is not None: hud.send_raw_event(ev, start_if_needed=st, block_on_start=False)
    def enqueue_hud(ev, start=True):
        if hud is not None and hud.is_enabled():
            with hud_cv: hud_q.append((ev, start)); hud_cv.notify()
    def write_client(raw_or_parts):
        with out_lock:
            for part in (raw_or_parts if isinstance(raw_or_parts, tuple) else (raw_or_parts,)):
                if part: sys.stdout.buffer.write(part)
            sys.stdout.buffer.flush()
    def refuse(calls, verdict, batch, use_cl, custom_err=None):
        out = []
        for c in calls:
            tool, args = _call_args(c)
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
    def blocked(raw, body, use_cl):
        global _LAST_AGENT_INPUT_TS
        if (calls := tool_calls(body)) == []: return False
        verdict = lambda: gate(calls, _is_abort_active(), hud.get_setting("execMode") if hud is not None else "drive")
        v = verdict(); mutating = (v == "forward" and gate(calls, True, "drive") != "forward")
        if mutating:
            _yield_if_user_active(enqueue_hud); _LAST_AGENT_INPUT_TS = time.monotonic(); v = verdict()  # Esc-Esc may arrive while yielding
        if v != "forward": refuse(calls or [], v, _is_json_array(body), use_cl); return True
        fg_token, fg_reserved = None, False
        if mutating:
            with fg_cv:
                while fg_state["inflight"] > 0 and not stop_ev.is_set(): fg_cv.wait(timeout=0.25)
                if stop_ev.is_set(): return True
                fg_state["inflight"] += 1; fg_reserved = True
            try:
                if isinstance(fg_res := broker.fg_acquire(), dict):
                    if not fg_res.get("ok"): dec_inflight(); refuse(calls or [], "broker_blocked", _is_json_array(body), use_cl, custom_err=fg_res); return True
                    fg_token = fg_res.get("token")
            except Exception: dec_inflight(); raise
        fg_box, stale = ([fg_token or "__local__", 0] if fg_reserved else None), []
        for c in calls or []:
            tool, args = _call_args(c)
            if c.get("id") is not None:
                rid = _id_key(c["id"])
                with p_lock:
                    prev = pending.get(rid)
                    if prev is None or prev[2] is not fg_box:
                        if prev is not None and prev[2] is not None: stale.append(prev[2])
                        if fg_box is not None: fg_box[1] += 1
                    pending[rid] = (tool, args, fg_box)
            if hud is not None:
                with suppress(Exception):
                    hud.mark_gui_activity()
                    if hud.is_enabled(): enqueue_hud(hud.format_peekaboo_event(tool, args), True)
        for sb in stale: release_fg_box(sb)
        if fg_reserved and fg_box[1] == 0:
            if fg_token: broker.fg_release(fg_token)
            dec_inflight()
        return False
    def _finish_one(rid, is_err, msg_obj=None):
        with p_lock: (tool, args, fg_box), more = pending.pop(rid, (None, None, None)), bool(pending)
        if tool is None: return None
        try:
            if (is_err and tool in ("hotkey", "type", "paste", "click", "drag", "swipe")) or (not is_err and not more and tool in ("hotkey", "type", "paste")):
                with suppress(Exception):
                    if (m := _load_reset_mod()) is not None: m.check_and_reset(check_only=False, force=True)
            if is_err:
                enqueue_hud({"event": "action", "action": tool, "title": f"⚠️ {tool} 失败", "detail": "已自动检查修饰键", "status": "error"}, False); return None
            if more or not isinstance(args, dict) or not (seen := observer.look(tool, args)): return None
            if msg_obj is not None and isinstance(msg_obj.get("result"), dict) and isinstance(msg_obj["result"].get("content"), list):
                msg_obj["result"]["content"].append({"type": "text", "text": seen}); return msg_obj
            return seen
        finally: release_fg_box(fg_box)
    def handle_server_msg(body, use_content_length):
        with p_lock:
            if not pending: return None
        if _is_json_array(body):
            try: items = json.loads(body)
            except Exception: return None
            if not isinstance(items, list): return None
            mod = sum(1 for it in items if isinstance(it, dict) and "id" in it and _finish_one(_id_key(it["id"]), bool(it.get("error")) or (isinstance(r := it.get("result"), dict) and bool(r.get("isError"))), msg_obj=it) is not None) > 0
            return _encode_response(items, use_content_length) if mod else None
        rid, is_err = _extract_reply_meta(body)
        return _append_observation_parts(body, seen, use_content_length) if rid is not None and (seen := _finish_one(rid, is_err)) is not None else None
    def pump(src, dst, is_client):
        rdr = FrameReader(src)
        try:
            while (frame := rdr.next_frame())[0] is not None:
                raw, body = frame
                if is_client:
                    try:
                        if blocked(raw, body, rdr.last_cl): continue
                    except Exception as e: sys.stderr.write(f"[mac-control] message refused, gate failed: {e!r}\n"); continue
                    dst.write(raw); dst.flush()
                else:
                    try: msg = handle_server_msg(body, rdr.last_cl)
                    except Exception: msg = None
                    write_client(raw if msg is None else msg)
        except Exception: pass
        finally:
            if is_client:
                with suppress(Exception): dst.close()
            else:
                stop_ev.set()
                with fg_cv: fg_cv.notify_all()
    def _sig_stop(_s, _f):
        stop_ev.set()
        with suppress(OSError): proc.terminate()
    signal.signal(signal.SIGTERM, _sig_stop); signal.signal(signal.SIGINT, _sig_stop)
    threads = [threading.Thread(target=hud_worker, daemon=True), threading.Thread(target=pump, args=(sys.stdin.buffer, proc.stdin, True), daemon=True), threading.Thread(target=pump, args=(proc.stdout, sys.stdout.buffer, False), daemon=True)]
    for t in threads: t.start()
    try: rc = proc.wait()
    except KeyboardInterrupt: rc = 130
    finally:
        stop_ev.set()
        with fg_cv: fg_cv.notify_all()
        terminate_process(proc); observer.stop(); obs_broker.close(); broker.close(); _ACTIVE_BROKER = None
        with hud_cv: hud_cv.notify_all()
        threads[2].join(timeout=1.5); threads[0].join(timeout=0.5)
    sys.exit(rc if rc is not None else 0)
if __name__ == "__main__": main()
