#!/bin/sh
# Retina-safe macOS screenshot helper invoking /usr/sbin/screencapture directly from /bin/sh
# (no Python wrapper around screencapture, preserving direct TCC attribution).
set -eu

usage() {
  echo "Usage: $0 [--window-app <AppName> | --display <n>] [--raw] <output.png>" >&2
  exit 2
}

json_escape() {
  _J="$1" awk 'BEGIN{s=ENVIRON["_J"]; gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); gsub(/\r/,"\\r",s); gsub(/\t/,"\\t",s); gsub(/\n/,"\\n",s); printf "%s",s}'
}

find_app_window_id() {
  pbin="$(command -v peekaboo 2>/dev/null || true)"
  [ -n "$pbin" ] || for c in /opt/homebrew/bin/peekaboo /usr/local/bin/peekaboo "$HOME/.local/bin/peekaboo"; do [ -x "$c" ] && pbin="$c" && break; done
  [ -n "$pbin" ] || return 1
  "$pbin" list windows --app "$1" --json 2>/dev/null | awk '
    { buf = buf " " $0 }
    END {
      pats[1]="\"window_id\"[[:space:]]*:[[:space:]]*[0-9]+"; pats[2]="\"windowID\"[[:space:]]*:[[:space:]]*[0-9]+"; pats[3]="\"id\"[[:space:]]*:[[:space:]]*[0-9]+";
      for (i=1; i<=3; i++) if (match(buf, pats[i])) { s=substr(buf,RSTART,RLENGTH); sub(/^[^0-9]+/,"",s); print s; exit 0 }
      exit 1
    }'
}

get_logical_display_size() {
  if command -v python3 >/dev/null 2>&1; then
    dims="$(python3 -c 'import ctypes; cg=ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics");
class P(ctypes.Structure): _fields_=[("x",ctypes.c_double),("y",ctypes.c_double)]
class S(ctypes.Structure): _fields_=[("w",ctypes.c_double),("h",ctypes.c_double)]
class R(ctypes.Structure): _fields_=[("o",P),("s",S)]
cg.CGMainDisplayID.restype=ctypes.c_uint32; cg.CGDisplayBounds.restype=R; cg.CGDisplayBounds.argtypes=[ctypes.c_uint32]
b=cg.CGDisplayBounds(cg.CGMainDisplayID()); print(int(round(b.s.w)), int(round(b.s.h)))' 2>/dev/null || true)"
    [ -n "$dims" ] && printf '%s\n' "$dims" && return 0
  fi
  /usr/sbin/system_profiler SPDisplaysDataType 2>/dev/null | awk '
    function flush(){w=(uiw!=""?uiw:rw); h=(uih!=""?uih:rh); if(w&&h){if(!fw){fw=w;fh=h} if(cm&&!mw){mw=w;mh=h}} uiw=uih=rw=rh=""; cm=0}
    /^[[:space:]]*Displays:[[:space:]]*$/ {ind=1; di=-1; next}
    ind {
      match($0,/^[[:space:]]*/); n=RLENGTH
      if ($0~/^[[:space:]]*[^[:space:]].*:[[:space:]]*$/){ if(di==-1)di=n; else if(n<di){flush();ind=0;next} else if(n==di){flush();next} }
      if ($0~/UI Looks like:[[:space:]]*[0-9]+[[:space:]]*x[[:space:]]*[0-9]+/){ s=$0; sub(/^.*UI Looks like:[[:space:]]*/,"",s); split(s,p,/[^0-9]+/); if(p[1]&&p[2]){uiw=p[1];uih=p[2]} }
      else if ($0~/Resolution:[[:space:]]*[0-9]+[[:space:]]*x[[:space:]]*[0-9]+/){ s=$0; sub(/^.*Resolution:[[:space:]]*/,"",s); split(s,p,/[^0-9]+/); if(p[1]&&p[2]){rw=p[1];rh=p[2]} }
      else if ($0~/Main Display:[[:space:]]*Yes/) cm=1
    }
    END { if(ind)flush(); if(mw)print mw,mh; else if(fw)print fw,fh }'
}

get_cached_logical_display_size() {
  pixel_w="${1:-0}"
  cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control"
  cache_file="$cache_dir/display-size.cache"
  now_ts="$(date +%s)"
  if [ -f "$cache_file" ] && read -r c_ts c_w c_h < "$cache_file" 2>/dev/null; then
    if [ -n "$c_ts" ] && [ -n "$c_w" ] && [ -n "$c_h" ] &&
       [ "$c_ts" -gt 0 ] 2>/dev/null && [ "$c_w" -gt 0 ] 2>/dev/null && [ "$c_h" -gt 0 ] 2>/dev/null &&
       [ "$now_ts" -ge "$c_ts" ] 2>/dev/null && [ $((now_ts - c_ts)) -lt 300 ] 2>/dev/null &&
       { [ -z "$pixel_w" ] || [ "$pixel_w" -le 0 ] 2>/dev/null || [ "$pixel_w" -ge "$c_w" ] 2>/dev/null; }; then
      printf '%s %s\n' "$c_w" "$c_h"
      return 0
    fi
  fi
  fresh="$(get_logical_display_size || true)"
  set -- $fresh
  if [ "$#" -ge 2 ] && [ "$1" -gt 0 ] 2>/dev/null && [ "$2" -gt 0 ] 2>/dev/null; then
    mkdir -p "$cache_dir" 2>/dev/null || true
    tmp_cache="$(mktemp "$cache_dir/display-size.XXXXXX" 2>/dev/null || true)"
    [ -n "$tmp_cache" ] && { printf '%s %s %s\n' "$now_ts" "$1" "$2" > "$tmp_cache" && mv -f "$tmp_cache" "$cache_file" 2>/dev/null || rm -f "$tmp_cache"; }
    printf '%s %s\n' "$1" "$2"
  fi
}

read_png_dims() {
  set -- $(od -An -N24 -tu1 "$1" 2>/dev/null || true)
  if [ "$#" -ge 24 ] && [ "$1" -eq 137 ] && [ "$2" -eq 80 ] && [ "$3" -eq 78 ] && [ "$4" -eq 71 ] 2>/dev/null; then
    pw=$((${17} * 16777216 + ${18} * 65536 + ${19} * 256 + ${20}))
    ph=$((${21} * 16777216 + ${22} * 65536 + ${23} * 256 + ${24}))
    [ "$pw" -gt 0 ] && [ "$ph" -gt 0 ] && printf '%s %s\n' "$pw" "$ph" && return 0
  fi
  /usr/bin/sips -g pixelWidth -g pixelHeight "$1" 2>/dev/null | awk '/pixelWidth:/{w=$2} /pixelHeight:/{h=$2} END{if(w&&h) print w,h}'
}

format_scale() {
  awk -v p="$1" -v l="$2" 'BEGIN{s=sprintf("%.4f",p/l); sub(/0+$/,"",s); if(s~/\.$/)s=s "0"; print s}'
}

WINDOW_APP="" DISPLAY_ID="" RAW_CAPTURE=0 OUT_ARG=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --window-app) [ "$#" -ge 2 ] || usage; WINDOW_APP="$2"; shift 2 ;;
    --window-app=*) WINDOW_APP="${1#--window-app=}"; shift ;;
    --display) [ "$#" -ge 2 ] || usage; DISPLAY_ID="$2"; shift 2 ;;
    --display=*) DISPLAY_ID="${1#--display=}"; shift ;;
    --raw) RAW_CAPTURE=1; shift ;;
    -h|--help|-*) usage ;;
    *) [ -z "$OUT_ARG" ] || usage; OUT_ARG="$1"; shift ;;
  esac
done
[ -n "$OUT_ARG" ] || usage

if [ -n "$WINDOW_APP" ] && [ -n "$DISPLAY_ID" ]; then
  printf '{"ok": false, "error": "--window-app and --display cannot be used together"}\n'; exit 2
fi
case "$DISPLAY_ID" in
  "") ;;
  *[!0-9]*|0*) printf '{"ok": false, "error": "Invalid --display value: %s (expected positive integer >= 1)"}\n' "$(json_escape "$DISPLAY_ID")"; exit 2 ;;
esac
[ "$(uname -s)" = "Darwin" ] || { printf '{"ok": false, "error": "macOS (darwin) only"}\n'; exit 1; }

case "$OUT_ARG" in /*) OUT_PATH="$OUT_ARG" ;; *) OUT_PATH="$(pwd)/$OUT_ARG" ;; esac
OUT_DIR="$(dirname "$OUT_PATH")"; mkdir -p "$OUT_DIR"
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
fi

[ -S "$HUD_SOCK" ] && [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1 && python3 "$HUD_SCRIPT" capture-prepare >/dev/null 2>&1 || true

if [ -n "$WINDOW_ID" ]; then /usr/sbin/screencapture -x -o -l "$WINDOW_ID" "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
elif [ -n "$DISPLAY_ID" ]; then /usr/sbin/screencapture -x -D "$DISPLAY_ID" "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
else /usr/sbin/screencapture -x "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
fi

CAP_EXIT="${CAP_EXIT:-0}"
if [ "$CAP_EXIT" -ne 0 ] || [ ! -f "$OUT_PATH" ]; then
  ERR_MSG="$(tr '\n' ' ' < "$ERR_FILE" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  [ -n "$ERR_MSG" ] || ERR_MSG="screencapture failed (exit $CAP_EXIT)"
  [ -z "$WINDOW_APP" ] || ERR_MSG="${ERR_MSG} (If the app window is minimized in the Dock, run 'open -a ${WINDOW_APP}' first.)"
  printf '{"ok": false, "error": "%s"}\n' "$(json_escape "$ERR_MSG")"; exit 1
fi

set -- $(read_png_dims "$OUT_PATH" || true)
PIXEL_W="${1:-}" PIXEL_H="${2:-}"
[ -n "$PIXEL_W" ] && [ -n "$PIXEL_H" ] || { printf '{"ok": false, "error": "Failed to read PNG dimensions"}\n'; exit 1; }

set -- $(get_cached_logical_display_size "$PIXEL_W" || true)
LOGICAL_W="${1:-}" LOGICAL_H="${2:-}"

RESAMPLED="false"
if [ "$RAW_CAPTURE" -eq 0 ] && [ -z "$WINDOW_ID" ] && { [ -z "$DISPLAY_ID" ] || [ "$DISPLAY_ID" = "1" ]; } &&
   [ -n "$LOGICAL_W" ] && [ "$LOGICAL_W" -gt 0 ] 2>/dev/null && [ "$PIXEL_W" -gt "$LOGICAL_W" ] 2>/dev/null; then
  /usr/bin/sips --resampleWidth "$LOGICAL_W" "$OUT_PATH" >/dev/null 2>&1 || true
  set -- $(read_png_dims "$OUT_PATH" || true)
  if [ -n "${1:-}" ] && [ -n "${2:-}" ]; then
    PIXEL_W="$1" PIXEL_H="$2"
    [ "$PIXEL_W" -eq "$LOGICAL_W" ] 2>/dev/null && RESAMPLED="true"
  fi
fi

SCALE_X="null" SCALE_Y="null"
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

CAP_DETAIL="${WINDOW_APP:-${DISPLAY_ID:+显示器 ${DISPLAY_ID}}}"
[ -n "$CAP_DETAIL" ] || CAP_DETAIL="全屏"
if [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
  (python3 "$HUD_SCRIPT" emit --event capture_flash --title "📸 已截屏" --detail "$CAP_DETAIL" </dev/null >/dev/null 2>&1 &) >/dev/null 2>&1 || true
fi

cat <<EOF
{
  "ok": true,
  "path": "$(json_escape "$OUT_PATH")",
  "windowId": ${WINDOW_ID:-null},
  "display": ${DISPLAY_ID:-null},
  "pixelWidth": ${PIXEL_W},
  "pixelHeight": ${PIXEL_H},
  "logicalWidth": ${LOGICAL_W:-null},
  "logicalHeight": ${LOGICAL_H:-null},
  "scaleX": ${SCALE_X},
  "scaleY": ${SCALE_Y},
  "resampled": ${RESAMPLED},
  "hint": "$(json_escape "$HINT")"
}
EOF
