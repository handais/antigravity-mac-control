#!/bin/sh
# Fast pre-filter for Antigravity PreToolUse run_command hook (0-Python fast exit).
set -eu
PAYLOAD="$(cat)"
case "$PAYLOAD" in
  *obsidian-cli*|*peekaboo*|*reset-modifiers.py*) ;;
  *open*) case "$PAYLOAD" in *-a*) ;; *) exit 0 ;; esac ;;
  *) exit 0 ;;
esac
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
printf '%s' "$PAYLOAD" | python3 "$SCRIPT_DIR/hud-command-hook.py" || true
