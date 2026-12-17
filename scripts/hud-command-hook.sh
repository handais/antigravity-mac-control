#!/bin/sh
# Fast pre-filter for Antigravity PreToolUse run_command hook:
# exits in ~1-2ms with zero stdout unless a desktop-control command keyword appears.
set -eu

PAYLOAD="$(cat)"
case "$PAYLOAD" in
  *open*|*obsidian-cli*|*peekaboo*|*reset-modifiers.py*)
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    printf '%s' "$PAYLOAD" | python3 "$SCRIPT_DIR/hud-command-hook.py"
    ;;
  *)
    exit 0
    ;;
esac
