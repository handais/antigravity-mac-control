#!/bin/sh
# Retina-safe macOS screenshot helper using native /usr/sbin/screencapture directly
# (no Python wrapper, avoiding Python.framework TCC attribution prompts on macOS).
set -eu

usage() {
  echo "Usage: $0 [--window-app <AppName> | --display <n>] <output.png>" >&2
  exit 2
}

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

find_peekaboo() {
  if command -v peekaboo >/dev/null 2>&1; then
    command -v peekaboo
    return 0
  fi
  for candidate in /opt/homebrew/bin/peekaboo /usr/local/bin/peekaboo "$HOME/.local/bin/peekaboo"; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

find_app_window_id() {
  app_name="$1"
  peekaboo_bin="$(find_peekaboo 2>/dev/null || true)"
  [ -n "$peekaboo_bin" ] || return 1
  raw="$("$peekaboo_bin" list windows --app "$app_name" --json 2>/dev/null || true)"
  [ -n "$raw" ] || return 1
  wid="$(printf '%s' "$raw" | tr '\n' ' ' | sed -n 's/.*"window_id"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
  if [ -z "$wid" ]; then
    wid="$(printf '%s' "$raw" | tr '\n' ' ' | sed -n 's/.*"windowID"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
  fi
  if [ -z "$wid" ]; then
    wid="$(printf '%s' "$raw" | tr '\n' ' ' | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p')"
  fi
  [ -n "$wid" ] || return 1
  printf '%s\n' "$wid"
}

get_logical_display_size() {
  /usr/sbin/system_profiler SPDisplaysDataType 2>/dev/null | awk '
    BEGIN {
      in_displays = 0
      disp_indent = -1
      cur_ui_w = ""; cur_ui_h = ""
      cur_res_w = ""; cur_res_h = ""
      cur_main = 0
      first_w = ""; first_h = ""
      main_w = ""; main_h = ""
    }
    function flush_block(    w, h) {
      w = (cur_ui_w != "" ? cur_ui_w : cur_res_w)
      h = (cur_ui_h != "" ? cur_ui_h : cur_res_h)
      if (w != "" && h != "") {
        if (first_w == "") {
          first_w = w; first_h = h
        }
        if (cur_main == 1 && main_w == "") {
          main_w = w; main_h = h
        }
      }
      cur_ui_w = ""; cur_ui_h = ""
      cur_res_w = ""; cur_res_h = ""
      cur_main = 0
    }
    /^[[:space:]]*Displays:[[:space:]]*$/ {
      in_displays = 1
      next
    }
    in_displays {
      match($0, /^[[:space:]]*/)
      indent = RLENGTH
      if ($0 ~ /^[[:space:]]*[^[:space:]].*:[[:space:]]*$/) {
        if (disp_indent == -1) {
          disp_indent = indent
        } else if (indent < disp_indent) {
          flush_block()
          in_displays = 0
          next
        } else if (indent == disp_indent) {
          flush_block()
          next
        }
      }
      if ($0 ~ /UI Looks like:[[:space:]]*[0-9]+[[:space:]]*x[[:space:]]*[0-9]+/) {
        line = $0
        sub(/^.*UI Looks like:[[:space:]]*/, "", line)
        split(line, parts, /[[:space:]]*x[[:space:]]*|[^0-9]+/)
        if (parts[1] ~ /^[0-9]+$/ && parts[2] ~ /^[0-9]+$/) {
          cur_ui_w = parts[1]; cur_ui_h = parts[2]
        }
      } else if ($0 ~ /Resolution:[[:space:]]*[0-9]+[[:space:]]*x[[:space:]]*[0-9]+/) {
        line = $0
        sub(/^.*Resolution:[[:space:]]*/, "", line)
        split(line, parts, /[[:space:]]*x[[:space:]]*|[^0-9]+/)
        if (parts[1] ~ /^[0-9]+$/ && parts[2] ~ /^[0-9]+$/) {
          cur_res_w = parts[1]; cur_res_h = parts[2]
        }
      } else if ($0 ~ /Main Display:[[:space:]]*Yes/) {
        cur_main = 1
      }
    }
    END {
      if (in_displays) flush_block()
      if (main_w != "") print main_w, main_h
      else if (first_w != "") print first_w, first_h
    }
  '
}

format_scale() {
  awk -v p="$1" -v l="$2" 'BEGIN {
    s = sprintf("%.4f", p / l)
    sub(/0+$/, "", s)
    if (s ~ /\.$/) s = s "0"
    print s
  }'
}

WINDOW_APP=""
DISPLAY_ID=""
OUT_ARG=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --window-app)
      [ "$#" -ge 2 ] || usage
      WINDOW_APP="$2"
      shift 2
      ;;
    --window-app=*)
      WINDOW_APP="${1#--window-app=}"
      shift
      ;;
    --display)
      [ "$#" -ge 2 ] || usage
      DISPLAY_ID="$2"
      shift 2
      ;;
    --display=*)
      DISPLAY_ID="${1#--display=}"
      shift
      ;;
    -h|--help)
      usage
      ;;
    -*)
      usage
      ;;
    *)
      if [ -n "$OUT_ARG" ]; then
        usage
      fi
      OUT_ARG="$1"
      shift
      ;;
  esac
done

[ -n "$OUT_ARG" ] || usage

if [ -n "$WINDOW_APP" ] && [ -n "$DISPLAY_ID" ]; then
  printf '{"ok": false, "error": "--window-app and --display cannot be used together"}\n'
  exit 2
fi

if [ -n "$DISPLAY_ID" ]; then
  case "$DISPLAY_ID" in
    ""|*[!0-9]*|0*)
      printf '{"ok": false, "error": "Invalid --display value: %s (expected positive integer >= 1)"}\n' "$(json_escape "$DISPLAY_ID")"
      exit 2
      ;;
  esac
fi

if [ "$(uname -s)" != "Darwin" ]; then
  printf '{"ok": false, "error": "macOS (darwin) only"}\n'
  exit 1
fi

case "$OUT_ARG" in
  /*) OUT_PATH="$OUT_ARG" ;;
  *) OUT_PATH="$(pwd)/$OUT_ARG" ;;
esac

OUT_DIR="$(dirname "$OUT_PATH")"
mkdir -p "$OUT_DIR"
OUT_PATH="$(cd "$OUT_DIR" && pwd)/$(basename "$OUT_PATH")"

ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/mac-control-capture.XXXXXX")"
trap 'rm -f "$ERR_FILE"' EXIT

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HUD_SCRIPT="$SCRIPT_DIR/hud.py"
HUD_SOCK="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control/hud.sock"

WINDOW_ID=""
if [ -n "$WINDOW_APP" ]; then
  WINDOW_ID="$(find_app_window_id "$WINDOW_APP" || true)"
  if [ -z "$WINDOW_ID" ]; then
    ESC_APP="$(json_escape "$WINDOW_APP")"
    printf '{"ok": false, "error": "No active window found for app: %s (If the app window is minimized in the Dock, run '\''open -a %s'\'' first.)"}\n' "$ESC_APP" "$ESC_APP"
    exit 1
  fi
  if [ -S "$HUD_SOCK" ] && [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$HUD_SCRIPT" capture-prepare >/dev/null 2>&1 || true
  fi
  /usr/sbin/screencapture -x -o -l "$WINDOW_ID" "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
elif [ -n "$DISPLAY_ID" ]; then
  if [ -S "$HUD_SOCK" ] && [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$HUD_SCRIPT" capture-prepare >/dev/null 2>&1 || true
  fi
  /usr/sbin/screencapture -x -D "$DISPLAY_ID" "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
else
  if [ -S "$HUD_SOCK" ] && [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$HUD_SCRIPT" capture-prepare >/dev/null 2>&1 || true
  fi
  /usr/sbin/screencapture -x "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
fi

CAP_EXIT="${CAP_EXIT:-0}"
if [ "$CAP_EXIT" -ne 0 ] || [ ! -f "$OUT_PATH" ]; then
  ERR_MSG="$(tr '\n' ' ' < "$ERR_FILE" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  [ -n "$ERR_MSG" ] || ERR_MSG="screencapture failed (exit $CAP_EXIT)"
  if [ -n "$WINDOW_APP" ]; then
    ERR_MSG="${ERR_MSG} (If the app window is minimized in the Dock, run 'open -a ${WINDOW_APP}' first.)"
  fi
  printf '{"ok": false, "error": "%s"}\n' "$(json_escape "$ERR_MSG")"
  exit 1
fi

SIPS_OUT="$(/usr/bin/sips -g pixelWidth -g pixelHeight "$OUT_PATH" 2>/dev/null || true)"
PIXEL_W="$(printf '%s\n' "$SIPS_OUT" | awk '/pixelWidth:/ {print $2; exit}')"
PIXEL_H="$(printf '%s\n' "$SIPS_OUT" | awk '/pixelHeight:/ {print $2; exit}')"

if [ -z "$PIXEL_W" ] || [ -z "$PIXEL_H" ]; then
  printf '{"ok": false, "error": "Failed to read PNG dimensions via sips"}\n'
  exit 1
fi

LOGICAL_DIMS="$(get_logical_display_size || true)"
LOGICAL_W="$(printf '%s' "$LOGICAL_DIMS" | awk '{print $1}')"
LOGICAL_H="$(printf '%s' "$LOGICAL_DIMS" | awk '{print $2}')"

SCALE_X="null"
SCALE_Y="null"
if [ -n "$LOGICAL_W" ] && [ -n "$LOGICAL_H" ] && [ "$LOGICAL_W" -gt 0 ] 2>/dev/null && [ "$LOGICAL_H" -gt 0 ] 2>/dev/null && [ -z "$WINDOW_ID" ] && { [ -z "$DISPLAY_ID" ] || [ "$DISPLAY_ID" = "1" ]; }; then
  SCALE_X="$(format_scale "$PIXEL_W" "$LOGICAL_W")"
  SCALE_Y="$(format_scale "$PIXEL_H" "$LOGICAL_H")"
fi

if [ -n "$DISPLAY_ID" ] && [ "$DISPLAY_ID" != "1" ]; then
  HINT="Secondary display capture (-D ${DISPLAY_ID}): inspect display bounds in System Settings or peekaboo window bounds before clicking."
elif [ "$SCALE_X" = "1.0" ]; then
  HINT="Scale is 1.0: image coordinates map 1:1 to peekaboo click coords."
elif [ "$SCALE_X" != "null" ]; then
  HINT="Divide full-screen image coordinates by scaleX (${SCALE_X}) before passing to peekaboo click."
else
  HINT="Window capture: use peekaboo window list bounds or full-screen capture to compute absolute click coords."
fi

if [ -n "$WINDOW_APP" ]; then
  CAP_DETAIL="$WINDOW_APP"
elif [ -n "$DISPLAY_ID" ]; then
  CAP_DETAIL="显示器 ${DISPLAY_ID}"
else
  CAP_DETAIL="全屏"
fi
if [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
  (python3 "$HUD_SCRIPT" emit --event capture_flash --title "📸 已截屏" --detail "$CAP_DETAIL" </dev/null >/dev/null 2>&1 &) >/dev/null 2>&1 || true
fi

[ -n "$WINDOW_ID" ] && JSON_WID="$WINDOW_ID" || JSON_WID="null"
[ -n "$DISPLAY_ID" ] && JSON_DISPLAY="$DISPLAY_ID" || JSON_DISPLAY="null"
[ -n "$LOGICAL_W" ] && JSON_LW="$LOGICAL_W" || JSON_LW="null"
[ -n "$LOGICAL_H" ] && JSON_LH="$LOGICAL_H" || JSON_LH="null"

cat <<EOF
{
  "ok": true,
  "path": "$(json_escape "$OUT_PATH")",
  "windowId": ${JSON_WID},
  "display": ${JSON_DISPLAY},
  "pixelWidth": ${PIXEL_W},
  "pixelHeight": ${PIXEL_H},
  "logicalWidth": ${JSON_LW},
  "logicalHeight": ${JSON_LH},
  "scaleX": ${SCALE_X},
  "scaleY": ${SCALE_Y},
  "hint": "$(json_escape "$HINT")"
}
EOF
