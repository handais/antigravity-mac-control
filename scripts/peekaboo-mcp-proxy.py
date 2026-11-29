#!/usr/bin/env python3
"""Transparent stdio JSON-RPC proxy around `peekaboo mcp serve` that drives the mac-control HUD."""

import json
import os
import subprocess
import sys
import threading
import time

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

try:
    import hud
except Exception:
    hud = None


class FrameReader:
    """Read either Content-Length framed or newline-delimited JSON-RPC messages losslessly."""

    def __init__(self, stream):
        self.stream = stream
        self.buf = bytearray()
        self.eof = False

    def next_frame(self):
        while True:
            # Skip leading blank lines between messages while preserving nothing broken
            if b"\n" in self.buf:
                line_end = self.buf.find(b"\n")
                first_line = bytes(self.buf[: line_end + 1])

                if first_line.lower().startswith(b"content-length:"):
                    header_end = self.buf.find(b"\r\n\r\n")
                    sep_len = 4
                    if header_end == -1:
                        header_end = self.buf.find(b"\n\n")
                        sep_len = 2

                    if header_end != -1:
                        header_bytes = bytes(self.buf[:header_end])
                        content_len = self._parse_content_length(header_bytes)
                        body_start = header_end + sep_len
                        if content_len is not None:
                            total_len = body_start + content_len
                            if len(self.buf) >= total_len:
                                raw_frame = bytes(self.buf[:total_len])
                                body_bytes = bytes(self.buf[body_start:total_len])
                                del self.buf[:total_len]
                                return raw_frame, body_bytes
                else:
                    del self.buf[: line_end + 1]
                    return first_line, first_line

            if self.eof:
                if self.buf:
                    rem = bytes(self.buf)
                    self.buf.clear()
                    return rem, rem
                return None, None

            chunk = os.read(self.stream.fileno(), 65536)
            if not chunk:
                self.eof = True
            else:
                self.buf.extend(chunk)

    @staticmethod
    def _parse_content_length(header_bytes):
        try:
            text = header_bytes.decode("ascii", errors="ignore")
            for line in text.splitlines():
                if ":" in line:
                    k, v = line.split(":", 1)
                    if k.strip().lower() == "content-length":
                        return int(v.strip())
        except Exception:
            pass
        return None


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

    peekaboo_bin = sys.argv[1]
    extra_args = sys.argv[2:]
    cmd = [peekaboo_bin, "mcp", "serve"] + extra_args

    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=sys.stderr,
        bufsize=0,
    )

    pending_lock = threading.Lock()
    pending_calls = {}

    def on_client_message(msg):
        if hud is None or not hud.is_enabled():
            return
        if msg.get("method") != "tools/call":
            return
        params = msg.get("params")
        if not isinstance(params, dict):
            return
        tool_name = str(params.get("name", "")).strip()
        arguments = params.get("arguments") or {}
        req_id = msg.get("id")

        if req_id is not None:
            with pending_lock:
                pending_calls[str(req_id)] = (tool_name, arguments)

        if tool_name.lower() in ("see", "image"):
            hud.capture_prepare(wait_sec=0.04)
            return

        event = hud.format_peekaboo_event(tool_name, arguments)
        hud.send_raw_event(event, start_if_needed=True)

    def on_server_message(msg):
        if hud is None or not hud.is_enabled():
            return
        req_id = msg.get("id")
        if req_id is None:
            return
        with pending_lock:
            call_info = pending_calls.pop(str(req_id), None)
        if not call_info:
            return

        tool_name, arguments = call_info
        lname = tool_name.lower()
        result = msg.get("result")
        is_error = bool(msg.get("error")) or (isinstance(result, dict) and bool(result.get("isError")))

        if is_error:
            hud.send_raw_event(
                {
                    "event": "action",
                    "action": lname,
                    "title": f"⚠️ {tool_name} 异常",
                    "status": "warning",
                },
                start_if_needed=False,
            )
            return

        if lname in ("see", "image"):
            hud.send_raw_event(hud.format_peekaboo_event(lname, arguments), start_if_needed=True)
            return

        if lname == "click" and not hud.parse_coords(arguments.get("coords")):
            texts = []
            if isinstance(result, dict):
                for item in result.get("content", []):
                    if isinstance(item, dict) and isinstance(item.get("text"), str):
                        texts.append(item["text"])
            coords = hud.extract_coords_from_text("\n".join(texts))
            if coords:
                ev = hud.format_peekaboo_event("click", arguments)
                ev["x"], ev["y"] = coords
                ev["detail"] = f"({int(round(coords[0]))}, {int(round(coords[1]))})"
                hud.send_raw_event(ev, start_if_needed=False)

    def pump_client_to_server():
        reader = FrameReader(sys.stdin.buffer)
        try:
            while True:
                raw_frame, body_bytes = reader.next_frame()
                if raw_frame is None:
                    break
                try:
                    msg = safe_json(body_bytes)
                    if msg is not None:
                        on_client_message(msg)
                except Exception:
                    pass
                proc.stdin.write(raw_frame)
                proc.stdin.flush()
        except (BrokenPipeError, OSError):
            pass
        finally:
            try:
                proc.stdin.close()
            except Exception:
                pass

    def pump_server_to_client():
        reader = FrameReader(proc.stdout)
        try:
            while True:
                raw_frame, body_bytes = reader.next_frame()
                if raw_frame is None:
                    break
                try:
                    msg = safe_json(body_bytes)
                    if msg is not None:
                        on_server_message(msg)
                except Exception:
                    pass
                sys.stdout.buffer.write(raw_frame)
                sys.stdout.buffer.flush()
        except (BrokenPipeError, OSError):
            pass

    t_in = threading.Thread(target=pump_client_to_server, daemon=True)
    t_out = threading.Thread(target=pump_server_to_client, daemon=True)
    t_in.start()
    t_out.start()

    rc = proc.wait()
    t_out.join(timeout=1.0)
    return rc


if __name__ == "__main__":
    sys.exit(main())
