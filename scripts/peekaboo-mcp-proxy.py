#!/usr/bin/env python3
"""Transparent stdio JSON-RPC proxy around `peekaboo mcp serve` that drives the mac-control HUD."""

import ctypes, importlib.util, json, os, queue, re, signal, subprocess, sys, threading, time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
try:
    import hud
except Exception:
    hud = None

_HDR_LINE_RE = re.compile(rb"^[A-Za-z0-9-]+:\s*[^\r\n]*\r?\n$")
_CL_RE = re.compile(rb"(?im)^content-length:\s*([+-]?\d+)\s*\r?$")
_MODIFIER_SENSITIVE_TOOLS = {"hotkey", "paste", "type", "drag", "swipe"}
_FOREGROUND_MUTATING_TOOLS = {"click", "move", "drag", "swipe", "scroll", "type", "paste", "hotkey"}
_READ_ONLY_TOOLS = {"list", "permissions"}
_RESET_MOD = None
_RESET_MOD_LOCK = threading.Lock()
_CG_LIB = None
_LAST_AGENT_INPUT_TS = 0.0


class FrameReader:
    """Read Content-Length framed or newline-delimited JSON-RPC messages with O(1) cursor slicing."""

    def __init__(self, stream):
        self.stream, self.buf, self._pos, self.eof, self._pending_hdr = stream, bytearray(), 0, False, None

    def _compact(self):
        if self._pending_hdr is not None or self._pos == 0:
            return
        if self._pos >= len(self.buf):
            self.buf.clear()
            self._pos = 0
        elif self._pos >= 65536:
            del self.buf[: self._pos]
            self._pos = 0

    def next_frame(self):
        while True:
            if self._pending_hdr is not None:
                body_start, total_len = self._pending_hdr
                if len(self.buf) >= total_len:
                    raw, body = bytes(self.buf[self._pos : total_len]), bytes(self.buf[body_start:total_len])
                    self._pos, self._pending_hdr = total_len, None
                    self._compact()
                    return raw, body
            else:
                self._compact()
                nl = self.buf.find(b"\n", self._pos)
                if nl != -1:
                    first = bytes(self.buf[self._pos : nl + 1])
                    if not _HDR_LINE_RE.match(first):
                        self._pos = nl + 1
                        self._compact()
                        return first, first
                    crlf_end = self.buf.find(b"\r\n\r\n", self._pos)
                    lf_end = self.buf.find(b"\n\n", self._pos)
                    if crlf_end != -1 and (lf_end == -1 or crlf_end < lf_end):
                        hdr_end, sep = crlf_end, 4
                    elif lf_end != -1:
                        hdr_end, sep = lf_end, 2
                    else:
                        hdr_end, sep = -1, 0
                    if hdr_end != -1:
                        m = _CL_RE.search(self.buf[self._pos : hdr_end])
                        clen = int(m.group(1)) if m else -1
                        if clen < 0:
                            self._pos = hdr_end + sep
                            continue
                        body_start = hdr_end + sep
                        total_len = body_start + clen
                        if len(self.buf) >= total_len:
                            raw, body = bytes(self.buf[self._pos : total_len]), bytes(self.buf[body_start:total_len])
                            self._pos = total_len
                            self._compact()
                            return raw, body
                        self._pending_hdr = (body_start, total_len)

            if self.eof:
                if self._pos < len(self.buf):
                    rem = bytes(self.buf[self._pos :])
                    self.buf.clear()
                    self._pos, self._pending_hdr = 0, None
                    return rem, rem
                return None, None
            chunk = os.read(self.stream.fileno(), 65536)
            if not chunk:
                self.eof = True
            else:
                self.buf.extend(chunk)


def safe_json(body_bytes):
    text = body_bytes.strip()
    if not text:
        return None
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except Exception:
        return None


def _get_reset_modifiers_mod():
    global _RESET_MOD
    with _RESET_MOD_LOCK:
        if _RESET_MOD is not None:
            return _RESET_MOD
        spec = importlib.util.spec_from_file_location("reset_modifiers", os.path.join(SCRIPT_DIR, "reset-modifiers.py"))
        if spec and spec.loader:
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            _RESET_MOD = mod
        return _RESET_MOD


def _reset_stuck_modifiers_best_effort():
    if sys.platform != "darwin":
        return
    try:
        mod = _get_reset_modifiers_mod()
        if mod is not None:
            _, state = mod.read_modifier_state()
            if any(state.values()):
                mod.check_and_reset(check_only=False, force=False)
    except Exception:
        pass


def _seconds_since_last_input():
    global _CG_LIB
    if sys.platform != "darwin":
        return 999.0
    try:
        if _CG_LIB is None:
            cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
            cg.CGEventSourceSecondsSinceLastEventType.restype = ctypes.c_double
            cg.CGEventSourceSecondsSinceLastEventType.argtypes = [ctypes.c_int32, ctypes.c_uint32]
            _CG_LIB = cg
        return float(_CG_LIB.CGEventSourceSecondsSinceLastEventType(1, 0xFFFFFFFF))
    except Exception:
        return 999.0


def _yield_if_user_active(hud_enqueue=None):
    global _LAST_AGENT_INPUT_TS
    if sys.platform != "darwin":
        return
    if os.environ.get("MAC_CONTROL_POLITE_YIELD", "1").strip().lower() in ("0", "false", "off", "no"):
        return
    try:
        yield_sec = max(0.1, float(os.environ.get("MAC_CONTROL_YIELD_SEC", "0.8")))
        max_wait = max(0.2, float(os.environ.get("MAC_CONTROL_YIELD_MAX_WAIT", "2.0")))
    except ValueError:
        yield_sec, max_wait = 0.8, 2.0
    now = time.monotonic()
    if now - _LAST_AGENT_INPUT_TS <= yield_sec:
        _LAST_AGENT_INPUT_TS = now
        return
    deadline = now + max_wait
    notified = False
    while time.monotonic() < deadline:
        if _seconds_since_last_input() >= yield_sec:
            break
        if not notified and hud_enqueue is not None and hud is not None and hud.is_enabled():
            notified = True
            hud_enqueue(("event", {"event": "action", "action": "yield", "title": "⏸️ 礼让用户操作", "status": "active"}, False))
        time.sleep(0.15)
    _LAST_AGENT_INPUT_TS = time.monotonic()


def terminate_process(proc, wait_sec=1.0):
    if proc is None or proc.poll() is not None:
        return
    try:
        proc.terminate()
    except OSError:
        return
    try:
        proc.wait(timeout=wait_sec)
    except subprocess.TimeoutExpired:
        try:
            proc.kill()
            proc.wait(timeout=1.0)
        except Exception:
            pass


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("Usage: peekaboo-mcp-proxy.py <peekaboo_bin> [extra_args...]\n")
        return 2

    proc = subprocess.Popen(
        [sys.argv[1], "mcp", "serve", *sys.argv[2:]],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sys.stderr, bufsize=0,
    )
    pending_lock, pending_calls = threading.Lock(), {}
    hud_queue = queue.Queue(maxsize=128)
    stop_worker = threading.Event()
    sig_stop = False

    def _on_signal(_signum, _frame):
        nonlocal sig_stop
        sig_stop = True
        try:
            os.kill(proc.pid, signal.SIGTERM)
        except OSError:
            pass

    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            signal.signal(sig, _on_signal)
        except Exception:
            pass

    def enqueue_hud_task(task):
        try:
            hud_queue.put_nowait(task)
        except queue.Full:
            try:
                hud_queue.get_nowait()
            except queue.Empty:
                pass
            try:
                hud_queue.put_nowait(task)
            except queue.Full:
                pass

    def hud_worker():
        while not stop_worker.is_set() or not hud_queue.empty():
            try:
                task = hud_queue.get(timeout=0.2)
            except queue.Empty:
                continue
            if task is None:
                break
            try:
                kind = task[0]
                if kind == "event" and hud is not None:
                    _, payload, start_if_needed = task
                    hud.send_raw_event(payload, start_if_needed=start_if_needed, block_on_start=False)
                elif kind == "activity" and hud is not None:
                    hud.mark_gui_activity()
                elif kind == "reset_modifiers":
                    _reset_stuck_modifiers_best_effort()
            except Exception:
                pass

    t_hud = threading.Thread(target=hud_worker, daemon=True)
    t_hud.start()

    def on_client_message(msg):
        if msg.get("method") != "tools/call":
            return
        params = msg.get("params")
        if not isinstance(params, dict):
            return
        tool_name = str(params.get("name", "")).strip()
        raw_args = params.get("arguments")
        arguments = raw_args if isinstance(raw_args, dict) else {}
        lname = tool_name.lower()
        if lname in _FOREGROUND_MUTATING_TOOLS:
            _yield_if_user_active(enqueue_hud_task)
        if lname not in _READ_ONLY_TOOLS and hud is not None:
            enqueue_hud_task(("activity",))
        if hud is None or not hud.is_enabled():
            return
        req_id = msg.get("id")
        if req_id is not None:
            with pending_lock:
                if len(pending_calls) >= 512:
                    pending_calls.pop(next(iter(pending_calls)))
                pending_calls[str(req_id)] = (tool_name, arguments)
        if lname in ("see", "image"):
            if os.environ.get("MAC_CONTROL_HUD_CAPTURE_PREPARE", "0") == "1" and os.path.exists(hud.SOCKET_PATH):
                hud.capture_prepare(wait_sec=0.04)
            return
        enqueue_hud_task(("event", hud.format_peekaboo_event(tool_name, arguments), True))

    def on_server_message(msg):
        if msg.get("id") is None:
            return
        with pending_lock:
            call_info = pending_calls.pop(str(msg.get("id")), None)
        if not call_info:
            return
        tool_name, arguments = call_info
        lname, result = tool_name.lower(), msg.get("result")
        is_err = bool(msg.get("error") or (isinstance(result, dict) and result.get("isError")))
        if is_err and lname in _MODIFIER_SENSITIVE_TOOLS:
            enqueue_hud_task(("reset_modifiers",))
        if hud is None or not hud.is_enabled():
            return
        if is_err:
            enqueue_hud_task(("event", {"event": "action", "action": lname, "title": f"⚠️ {tool_name} 异常", "status": "warning"}, False))
            return
        if lname in ("see", "image"):
            enqueue_hud_task(("event", hud.format_peekaboo_event(lname, arguments), True))
            return
        if lname == "click" and not hud.parse_coords(arguments.get("coords")) and isinstance(result, dict):
            coords = hud.extract_coords_from_text("\n".join(i["text"] for i in result.get("content", []) if isinstance(i, dict) and isinstance(i.get("text"), str)))
            if coords:
                ev = hud.format_peekaboo_event("click", arguments)
                ev["x"], ev["y"], ev["detail"] = coords[0], coords[1], f"({int(round(coords[0]))}, {int(round(coords[1]))})"
                enqueue_hud_task(("event", ev, False))

    def pump(src, dst, handler, close_dst=False, terminate_on_exit=False):
        reader = FrameReader(src)
        try:
            while True:
                raw_frame, body_bytes = reader.next_frame()
                if raw_frame is None:
                    break
                try:
                    msg = safe_json(body_bytes)
                    if msg is not None:
                        handler(msg)
                except Exception:
                    pass
                dst.write(raw_frame)
                dst.flush()
        except (BrokenPipeError, OSError):
            if terminate_on_exit:
                terminate_process(proc, wait_sec=0.5)
        finally:
            if close_dst:
                try:
                    dst.close()
                except Exception:
                    pass
            if terminate_on_exit:
                terminate_process(proc, wait_sec=1.0)

    t_in = threading.Thread(target=pump, args=(sys.stdin.buffer, proc.stdin, on_client_message, True, True), daemon=True)
    t_out = threading.Thread(target=pump, args=(proc.stdout, sys.stdout.buffer, on_server_message, False, True), daemon=True)
    t_in.start()
    t_out.start()
    while True:
        try:
            rc = proc.wait(timeout=0.2)
            break
        except subprocess.TimeoutExpired:
            if sig_stop:
                terminate_process(proc, wait_sec=0.8)
                rc = proc.poll() if proc.poll() is not None else -15
                break
    if rc != 0:
        _reset_stuck_modifiers_best_effort()
    t_out.join(timeout=1.0)
    stop_worker.set()
    enqueue_hud_task(None)
    t_hud.join(timeout=0.5)
    return rc


if __name__ == "__main__":
    sys.exit(main())
