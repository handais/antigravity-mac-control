#!/bin/sh
set -eu
PEEKABOO_BIN="$(command -v peekaboo 2>/dev/null || true)"
[ -n "$PEEKABOO_BIN" ] || for c in /opt/homebrew/bin/peekaboo /usr/local/bin/peekaboo "$HOME/.local/bin/peekaboo"; do
  [ -x "$c" ] && PEEKABOO_BIN="$c" && break
done
[ -n "$PEEKABOO_BIN" ] || { echo "[mac-control] Peekaboo not found (install: brew install steipete/tap/peekaboo)." >&2; exit 127; }
PROXY="$(cd "$(dirname "$0")" && pwd)/peekaboo-mcp-proxy.py"
if [ "${MAC_CONTROL_DISABLE_PROXY:-0}" != "1" ] && [ -f "$PROXY" ] && command -v python3 >/dev/null 2>&1; then
  exec python3 "$PROXY" "$PEEKABOO_BIN" "$@"
fi
exec "$PEEKABOO_BIN" mcp serve "$@"
