#!/bin/sh
set -eu

find_peekaboo() {
  if command -v peekaboo >/dev/null 2>&1; then
    command -v peekaboo
    return 0
  fi

  for candidate in \
    /opt/homebrew/bin/peekaboo \
    /usr/local/bin/peekaboo \
    "$HOME/.local/bin/peekaboo"
  do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  return 1
}

PEEKABOO_BIN="$(find_peekaboo || true)"
if [ -z "$PEEKABOO_BIN" ]; then
  echo "[mac-control] Peekaboo binary not found in PATH, /opt/homebrew/bin, /usr/local/bin, or ~/.local/bin." >&2
  echo "[mac-control] Install on macOS with: brew install steipete/tap/peekaboo" >&2
  exit 127
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROXY_SCRIPT="$SCRIPT_DIR/peekaboo-mcp-proxy.py"

if [ "${MAC_CONTROL_DISABLE_PROXY:-0}" != "1" ] && [ -f "$PROXY_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
  exec python3 "$PROXY_SCRIPT" "$PEEKABOO_BIN"
fi

exec "$PEEKABOO_BIN" mcp serve
