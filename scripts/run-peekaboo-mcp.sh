#!/bin/sh
set -eu

PEEKABOO_BIN="$(command -v peekaboo 2>/dev/null || true)"
[ -n "$PEEKABOO_BIN" ] || for c in /opt/homebrew/bin/peekaboo /usr/local/bin/peekaboo "$HOME/.local/bin/peekaboo"; do
  [ -x "$c" ] && PEEKABOO_BIN="$c" && break
done

if [ -z "$PEEKABOO_BIN" ]; then
  echo "[mac-control] Peekaboo binary not found in PATH, /opt/homebrew/bin, /usr/local/bin, or ~/.local/bin." >&2
  echo "[mac-control] Install on macOS with: brew install steipete/tap/peekaboo" >&2
  exit 127
fi

PROXY_SCRIPT="$(cd "$(dirname "$0")" && pwd)/peekaboo-mcp-proxy.py"
if [ "${MAC_CONTROL_DISABLE_PROXY:-0}" != "1" ] && [ -f "$PROXY_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
  exec python3 "$PROXY_SCRIPT" "$PEEKABOO_BIN" "$@"
fi
exec "$PEEKABOO_BIN" mcp serve "$@"
