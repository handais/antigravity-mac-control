#!/bin/sh
# Retina-safe macOS screenshot helper invoking /usr/sbin/screencapture directly from /bin/sh
# (no Python wrapper around screencapture, preserving direct TCC attribution).
set -eu

usage() {
  echo "Usage: $0 [--window-app <AppName> | --display <n>] [--jpeg|--png] [--quality <1-100>] [--raw] <output>" >&2
  exit 2
}

json_escape() {
  _J="$1" awk 'BEGIN{
    s=ENVIRON["_J"];
    gsub(/\\/,"\\\\",s); gsub(/"/,"\\\"",s); gsub(/\r/,"\\r",s); gsub(/\t/,"\\t",s); gsub(/\n/,"\\n",s);
    gsub(/[\001-\010\013\014\016-\037]/,"",s);
    printf "%s",s
  }'
}

find_app_window_id() {
  pbin="$(command -v peekaboo 2>/dev/null || true)"
  [ -n "$pbin" ] || for c in /opt/homebrew/bin/peekaboo /usr/local/bin/peekaboo "$HOME/.local/bin/peekaboo"; do [ -x "$c" ] && pbin="$c" && break; done
  [ -n "$pbin" ] || return 1
  raw_json="$("$pbin" list windows --app "$1" --json 2>/dev/null || true)"
  [ -n "$raw_json" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    wid="$(printf '%s' "$raw_json" | python3 -c '
import json, sys
try:
    obj = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if isinstance(obj, dict):
    data = obj.get("data")
    wins = data.get("windows") if isinstance(data, dict) else obj.get("windows")
elif isinstance(obj, list):
    wins = obj
else:
    wins = None
if not isinstance(wins, list):
    sys.exit(1)
def parse_area(b):
    if b is None:
        return True, 1.0
    if isinstance(b, list):
        if len(b) == 2 and all(isinstance(x, (list, tuple)) and len(x) >= 2 for x in b):
            w, h = float(b[1][0]), float(b[1][1])
            return (w > 0 and h > 0), w * h
        if len(b) >= 4 and all(isinstance(x, (int, float)) for x in b[:4]):
            w, h = float(b[2]), float(b[3])
            return (w > 0 and h > 0), w * h
    if isinstance(b, dict):
        w = float(b.get("width", b.get("w", 0)) or 0)
        h = float(b.get("height", b.get("h", 0)) or 0)
        return (w > 0 and h > 0), w * h
    return True, 1.0
cands = []
for idx, w in enumerate(wins):
    if not isinstance(w, dict):
        continue
    raw_id = w.get("window_id", w.get("windowID", w.get("id")))
    try:
        wid_num = int(raw_id)
    except Exception:
        continue
    if wid_num <= 0:
        continue
    if w.get("isMinimized") is True or w.get("isOffScreen") is True:
        continue
    valid_bounds, area = parse_area(w.get("bounds"))
    if not valid_bounds:
        continue
    is_main = 1 if w.get("isMainWindow") is True else 0
    is_on = 1 if w.get("isOnScreen") is True else (0 if w.get("isOnScreen") is False else 1)
    cands.append((is_main, is_on, area, -idx, wid_num))
if not cands:
    sys.exit(1)
cands.sort(reverse=True)
print(cands[0][4])
' 2>/dev/null || true)"
    [ -n "$wid" ] && printf '%s\n' "$wid" && return 0
    return 1
  fi
  printf '%s\n' "$raw_json" | awk '
    { buf = buf " " $0 }
    END {
      pats[1]="\"window_id\"[[:space:]]*:[[:space:]]*[1-9][0-9]*"; pats[2]="\"windowID\"[[:space:]]*:[[:space:]]*[1-9][0-9]*"; pats[3]="\"id\"[[:space:]]*:[[:space:]]*[1-9][0-9]*";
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

get_display_geometry() {
  target_idx="${1:-1}"
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -c '
import ctypes, sys
idx = int(sys.argv[1])
if idx < 1:
    sys.exit(1)
cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
class P(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
class S(ctypes.Structure): _fields_ = [("w", ctypes.c_double), ("h", ctypes.c_double)]
class R(ctypes.Structure): _fields_ = [("o", P), ("s", S)]
cg.CGGetActiveDisplayList.argtypes = [ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32)]
cg.CGGetActiveDisplayList.restype = ctypes.c_int32
cg.CGDisplayBounds.restype = R
cg.CGDisplayBounds.argtypes = [ctypes.c_uint32]
ids = (ctypes.c_uint32 * 16)()
cnt = ctypes.c_uint32(0)
if cg.CGGetActiveDisplayList(16, ids, ctypes.byref(cnt)) != 0 or idx > cnt.value:
    sys.exit(1)
b = cg.CGDisplayBounds(ids[idx - 1])
print(int(round(b.o.x)), int(round(b.o.y)), int(round(b.s.w)), int(round(b.s.h)))
' "$target_idx" 2>/dev/null
}

get_cached_logical_display_size() {
  pixel_w="${1:-0}"
  pixel_h="${2:-0}"
  display_key="${3:-1}"
  cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control"
  cache_file="$cache_dir/display-size.cache"
  now_ts="$(date +%s)"
  if [ -f "$cache_file" ] && read -r c_ts c_did c_pw c_ph c_lw c_lh < "$cache_file" 2>/dev/null; then
    if [ -n "$c_ts" ] && [ -n "$c_did" ] && [ -n "$c_pw" ] && [ -n "$c_ph" ] && [ -n "$c_lw" ] && [ -n "$c_lh" ] &&
       [ "$c_ts" -gt 0 ] 2>/dev/null && [ "$c_lw" -gt 0 ] 2>/dev/null && [ "$c_lh" -gt 0 ] 2>/dev/null &&
       [ "$now_ts" -ge "$c_ts" ] 2>/dev/null && [ $((now_ts - c_ts)) -lt 300 ] 2>/dev/null &&
       [ "$c_did" = "$display_key" ] &&
       { [ "$pixel_w" -le 0 ] 2>/dev/null || [ "$c_pw" = "$pixel_w" ]; } &&
       { [ "$pixel_h" -le 0 ] 2>/dev/null || [ "$c_ph" = "$pixel_h" ]; }; then
      printf '%s %s\n' "$c_lw" "$c_lh"
      return 0
    fi
  fi
  fresh="$(get_logical_display_size || true)"
  set -- $fresh
  if [ "$#" -ge 2 ] && [ "$1" -gt 0 ] 2>/dev/null && [ "$2" -gt 0 ] 2>/dev/null; then
    mkdir -p "$cache_dir" 2>/dev/null || true
    chmod 700 "$cache_dir" 2>/dev/null || true
    tmp_cache="$(mktemp "$cache_dir/display-size.XXXXXX" 2>/dev/null || true)"
    [ -n "$tmp_cache" ] && { printf '%s %s %s %s %s %s\n' "$now_ts" "$display_key" "$pixel_w" "$pixel_h" "$1" "$2" > "$tmp_cache" && chmod 600 "$tmp_cache" 2>/dev/null && mv -f "$tmp_cache" "$cache_file" 2>/dev/null || rm -f "$tmp_cache"; }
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

read_image_dims() {
  case "${2:-png}" in
    png) read_png_dims "$1" ;;
    *) /usr/bin/sips -g pixelWidth -g pixelHeight "$1" 2>/dev/null | awk '/pixelWidth:/{w=$2} /pixelHeight:/{h=$2} END{if(w&&h) print w,h}' ;;
  esac
}

format_scale() {
  awk -v p="$1" -v l="$2" 'BEGIN{s=sprintf("%.4f",p/l); sub(/0+$/,"",s); if(s~/\.$/)s=s "0"; print s}'
}

WINDOW_APP="" DISPLAY_ID="" RAW_CAPTURE=0 OUT_ARG="" OUT_FMT="" QUALITY=80
while [ "$#" -gt 0 ]; do
  case "$1" in
    --window-app) [ "$#" -ge 2 ] || usage; WINDOW_APP="$2"; shift 2 ;;
    --window-app=*) WINDOW_APP="${1#--window-app=}"; shift ;;
    --display) [ "$#" -ge 2 ] || usage; DISPLAY_ID="$2"; shift 2 ;;
    --display=*) DISPLAY_ID="${1#--display=}"; shift ;;
    --jpeg|--jpg) OUT_FMT="jpeg"; shift ;;
    --png) OUT_FMT="png"; shift ;;
    --quality) [ "$#" -ge 2 ] || usage; QUALITY="$2"; shift 2 ;;
    --quality=*) QUALITY="${1#--quality=}"; shift ;;
    --raw) RAW_CAPTURE=1; shift ;;
    -h|--help|-*) usage ;;
    *) [ -z "$OUT_ARG" ] || usage; OUT_ARG="$1"; shift ;;
  esac
done
[ -n "$OUT_ARG" ] || usage
case "$QUALITY" in
  ""|*[!0-9]*) printf '{"ok": false, "error": "Invalid --quality value (expected 1-100)"}\n'; exit 2 ;;
  *) [ "$QUALITY" -ge 1 ] 2>/dev/null && [ "$QUALITY" -le 100 ] 2>/dev/null || { printf '{"ok": false, "error": "Invalid --quality value (expected 1-100)"}\n'; exit 2; } ;;
esac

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
if [ -z "$OUT_FMT" ]; then
  case "$(printf '%s' "$OUT_PATH" | tr '[:upper:]' '[:lower:]')" in
    *.jpg|*.jpeg) OUT_FMT="jpeg" ;;
    *) OUT_FMT="png" ;;
  esac
fi
ERR_FILE="$(mktemp "${TMPDIR:-/tmp}/mac-control-capture.XXXXXX")"
trap 'rm -f "$ERR_FILE"' EXIT

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HUD_SCRIPT="$SCRIPT_DIR/hud.py"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control"
HUD_SOCK="$CACHE_DIR/hud.sock"
if [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1 && [ "${#HUD_SOCK}" -ge 100 ]; then
  RESOLVED_SOCK="$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import hud; print(hud.SOCKET_PATH)' "$SCRIPT_DIR" 2>/dev/null || true)"
  [ -n "$RESOLVED_SOCK" ] && HUD_SOCK="$RESOLVED_SOCK"
fi

WINDOW_ID=""
if [ -n "$WINDOW_APP" ]; then
  WINDOW_ID="$(find_app_window_id "$WINDOW_APP" || true)"
  if [ -z "$WINDOW_ID" ]; then
    ESC_APP="$(json_escape "$WINDOW_APP")"
    printf '{"ok": false, "error": "No active window found for app: %s (If the app window is minimized in the Dock, run '\''open -a %s'\'' first.)"}\n' "$ESC_APP" "$ESC_APP"
    exit 1
  fi
fi

if [ "${MAC_CONTROL_HUD_CAPTURE_PREPARE:-0}" = "1" ] && [ -S "$HUD_SOCK" ] && [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
  python3 "$HUD_SCRIPT" capture-prepare >/dev/null 2>&1 || true
fi

CAP_TYPE_ARGS=""
[ "$OUT_FMT" = "jpeg" ] && CAP_TYPE_ARGS="-t jpg"

if [ -n "$WINDOW_ID" ]; then /usr/sbin/screencapture -x $CAP_TYPE_ARGS -o -l "$WINDOW_ID" "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
elif [ -n "$DISPLAY_ID" ]; then /usr/sbin/screencapture -x $CAP_TYPE_ARGS -D "$DISPLAY_ID" "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
else /usr/sbin/screencapture -x $CAP_TYPE_ARGS "$OUT_PATH" 2>"$ERR_FILE" || CAP_EXIT=$?
fi

CAP_EXIT="${CAP_EXIT:-0}"
if [ "$CAP_EXIT" -ne 0 ] || [ ! -f "$OUT_PATH" ]; then
  ERR_MSG="$(tr '\n' ' ' < "$ERR_FILE" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  [ -n "$ERR_MSG" ] || ERR_MSG="screencapture failed (exit $CAP_EXIT)"
  [ -z "$WINDOW_APP" ] || ERR_MSG="${ERR_MSG} (If the app window is minimized in the Dock, run 'open -a ${WINDOW_APP}' first.)"
  printf '{"ok": false, "error": "%s"}\n' "$(json_escape "$ERR_MSG")"; exit 1
fi

set -- $(read_image_dims "$OUT_PATH" "$OUT_FMT" || true)
PIXEL_W="${1:-}" PIXEL_H="${2:-}"
[ -n "$PIXEL_W" ] && [ -n "$PIXEL_H" ] || { printf '{"ok": false, "error": "Failed to read image dimensions"}\n'; exit 1; }

ORIGIN_X="" ORIGIN_Y="" LOGICAL_W="" LOGICAL_H=""
if [ -z "$WINDOW_ID" ]; then
  if [ -n "$DISPLAY_ID" ] && [ "$DISPLAY_ID" != "1" ]; then
    set -- $(get_display_geometry "$DISPLAY_ID" || true)
    ORIGIN_X="${1:-}" ORIGIN_Y="${2:-}" LOGICAL_W="${3:-}" LOGICAL_H="${4:-}"
  else
    set -- $(get_cached_logical_display_size "$PIXEL_W" "$PIXEL_H" "${DISPLAY_ID:-1}" || true)
    LOGICAL_W="${1:-}" LOGICAL_H="${2:-}"
  fi
fi

RESAMPLED="false"
if [ "$RAW_CAPTURE" -eq 0 ] && [ -z "$WINDOW_ID" ] && { [ -z "$DISPLAY_ID" ] || [ "$DISPLAY_ID" = "1" ]; } &&
   [ -n "$LOGICAL_W" ] && [ "$LOGICAL_W" -gt 0 ] 2>/dev/null && [ "$PIXEL_W" -gt "$LOGICAL_W" ] 2>/dev/null; then
  if [ "$OUT_FMT" = "jpeg" ]; then
    /usr/bin/sips -s format jpeg -s formatOptions "$QUALITY" --resampleWidth "$LOGICAL_W" "$OUT_PATH" >/dev/null 2>&1 || true
  else
    /usr/bin/sips --resampleWidth "$LOGICAL_W" "$OUT_PATH" >/dev/null 2>&1 || true
  fi
  set -- $(read_image_dims "$OUT_PATH" "$OUT_FMT" || true)
  if [ -n "${1:-}" ] && [ -n "${2:-}" ]; then
    PIXEL_W="$1" PIXEL_H="$2"
    [ "$PIXEL_W" -eq "$LOGICAL_W" ] 2>/dev/null && RESAMPLED="true"
  fi
fi

SIZE_BYTES="$(wc -c < "$OUT_PATH" | tr -d ' ')"

SCALE_X="null" SCALE_Y="null"
if [ -n "$LOGICAL_W" ] && [ -n "$LOGICAL_H" ] && [ "$LOGICAL_W" -gt 0 ] 2>/dev/null && [ "$LOGICAL_H" -gt 0 ] 2>/dev/null && [ -z "$WINDOW_ID" ]; then
  SCALE_X="$(format_scale "$PIXEL_W" "$LOGICAL_W")"
  SCALE_Y="$(format_scale "$PIXEL_H" "$LOGICAL_H")"
fi

if [ -n "$DISPLAY_ID" ] && [ "$DISPLAY_ID" != "1" ]; then
  if [ -n "$ORIGIN_X" ] && [ -n "$ORIGIN_Y" ] && [ "$SCALE_X" != "null" ] && [ "$SCALE_Y" != "null" ]; then
    HINT="Secondary display (-D ${DISPLAY_ID}): compute click coords as (round(image_x / ${SCALE_X}) + ${ORIGIN_X}, round(image_y / ${SCALE_Y}) + ${ORIGIN_Y})."
  else
    HINT="Secondary display capture (-D ${DISPLAY_ID}): inspect display bounds in System Settings or peekaboo list before clicking."
  fi
elif [ "$SCALE_X" = "1.0" ] && [ "$SCALE_Y" = "1.0" ]; then
  HINT="Scale is 1.0: image coordinates map 1:1 to peekaboo click coords."
elif [ "$SCALE_X" != "null" ]; then
  HINT="Divide full-screen image coordinates by scaleX (${SCALE_X}) / scaleY (${SCALE_Y}) before passing to peekaboo click."
else
  HINT="Window capture: use peekaboo list (item_type: application_windows) bounds or full-screen capture to compute absolute click coords."
fi

mkdir -p "$CACHE_DIR" 2>/dev/null || true
chmod 700 "$CACHE_DIR" 2>/dev/null || true
( : > "$CACHE_DIR/last-gui-activity" && chmod 600 "$CACHE_DIR/last-gui-activity" ) 2>/dev/null || true

CAP_DETAIL="${WINDOW_APP:-${DISPLAY_ID:+显示器 ${DISPLAY_ID}}}"
[ -n "$CAP_DETAIL" ] || CAP_DETAIL="全屏"
if [ -f "$HUD_SCRIPT" ] && command -v python3 >/dev/null 2>&1; then
  (python3 "$HUD_SCRIPT" emit --event capture_flash --title "📸 已截屏" --detail "$CAP_DETAIL" </dev/null >/dev/null 2>&1 &) >/dev/null 2>&1 || true
fi

cat <<EOF
{
  "ok": true,
  "path": "$(json_escape "$OUT_PATH")",
  "format": "${OUT_FMT}",
  "sizeBytes": ${SIZE_BYTES:-0},
  "windowId": ${WINDOW_ID:-null},
  "display": ${DISPLAY_ID:-null},
  "originX": ${ORIGIN_X:-null},
  "originY": ${ORIGIN_Y:-null},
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
