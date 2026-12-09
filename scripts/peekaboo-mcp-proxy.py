#!/usr/bin/env python3
"""Transparent stdio JSON-RPC proxy around `peekaboo mcp serve` that drives the mac-control HUD."""

import json, os, re, subprocess, sys, threading

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)
try:
    import hud
except Exception:
    hud = None

_HDR_LINE_RE = re.compile(rb"^[A-Za-z0-9-]+:\s*[^\r\n]*\r?\n$")
_CL_RE = re.compile(rb"(?im)^content-length:\s*([+-]?\d+)\s*\r?$")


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
                    hdr_end, sep = self.buf.find(b"\r\n\r\n", self._pos), 4
                    if hdr_end == -1:
                        hdr_end, sep = self.buf.find(b"\n\n", self._pos), 2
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


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("Usage: peekaboo-mcp-proxy.py <peekaboo_bin> [extra_args...]\n")
        return 2

    proc = subprocess.Popen([sys.argv[1], "mcp", "serve", *sys.argv[2:]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=sys.stderr, bufsize=0)
    pending_lock, pending_calls = threading.Lock(), {}

    def on_client_message(msg):
        if hud is None or not hud.is_enabled() or msg.get("method") != "tools/call":
            return
        params = msg.get("params")
        if not isinstance(params, dict):
            return
        tool_name = str(params.get("name", "")).strip()
        raw_args = params.get("arguments")
        arguments = raw_args if isinstance(raw_args, dict) else {}
        req_id = msg.get("id")
        if req_id is not None:
            with pending_lock:
                if len(pending_calls) >= 512:
                    pending_calls.pop(next(iter(pending_calls)))
                pending_calls[str(req_id)] = (tool_name, arguments)
        if tool_name.lower() in ("see", "image"):
            hud.capture_prepare(wait_sec=0.04)
            return
        hud.send_raw_event(hud.format_peekaboo_event(tool_name, arguments), start_if_needed=True)

    def on_server_message(msg):
        if hud is None or not hud.is_enabled() or msg.get("id") is None:
            return
        with pending_lock:
            call_info = pending_calls.pop(str(msg.get("id")), None)
        if not call_info:
            return
        tool_name, arguments = call_info
        lname, result = tool_name.lower(), msg.get("result")
        if msg.get("error") or (isinstance(result, dict) and result.get("isError")):
            hud.send_raw_event({"event": "action", "action": lname, "title": f"⚠️ {tool_name} 异常", "status": "warning"}, start_if_needed=False)
            return
        if lname in ("see", "image"):
            hud.send_raw_event(hud.format_peekaboo_event(lname, arguments), start_if_needed=True)
            return
        if lname == "click" and not hud.parse_coords(arguments.get("coords")) and isinstance(result, dict):
            coords = hud.extract_coords_from_text("\n".join(i["text"] for i in result.get("content", []) if isinstance(i, dict) and isinstance(i.get("text"), str)))
            if coords:
                ev = hud.format_peekaboo_event("click", arguments)
                ev["x"], ev["y"], ev["detail"] = coords[0], coords[1], f"({int(round(coords[0]))}, {int(round(coords[1]))})"
                hud.send_raw_event(ev, start_if_needed=False)

    def pump(src, dst, handler, close_dst=False):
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
            pass
        finally:
            if close_dst:
                try:
                    dst.close()
                except Exception:
                    pass

    t_in = threading.Thread(target=pump, args=(sys.stdin.buffer, proc.stdin, on_client_message, True), daemon=True)
    t_out = threading.Thread(target=pump, args=(proc.stdout, sys.stdout.buffer, on_server_message, False), daemon=True)
    t_in.start()
    t_out.start()
    rc = proc.wait()
    t_out.join(timeout=1.0)
    return rc


if __name__ == "__main__":
    sys.exit(main())
