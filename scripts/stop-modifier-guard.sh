#!/bin/sh
# Fast pre-filter for Antigravity Stop hook (0-Python fast exit if no GUI activity).
set -eu
CACHE_BASE="${XDG_CACHE_HOME:-$HOME/.cache}"
if [ ! -e "$CACHE_BASE/antigravity-mac-control/last-gui-activity" ]; then
  printf '{}\n'
  exit 0
fi
exec python3 "$(cd "$(dirname "$0")" && pwd)/stop-modifier-guard.py"
