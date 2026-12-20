#!/bin/sh
# Retina-aware macOS screen/window capture with logical-to-pixel scale metadata.
set -eu
usage() {
  cat >&2 <<'EOF'
Usage: capture.sh [--window-app <App>] [--window-id <ID>] [--display <N>] [--region <x,y,w,h>]
                  [--max-width <px>] [--jpeg|--png] [--quality <1-100>] [--raw] <output_path>
EOF
  exit 2
}
json_escape() {
  case "$1" in
    *[[:cntrl:]\"\\]*) printf '%s' "$1" | LC_ALL=C awk 'BEGIN{ORS=""}{gsub(/\\/,"\\\\");gsub(/"/,"\\\"");gsub(/\r/,"\\r");gsub(/\t/,"\\t");gsub(/[\001-\010\013\014\016-\037\177]/,"");printf "%s%s",(NR>1?"\\n":""),$0}' ;;
    *) printf '%s' "$1" ;;
  esac
}
find_app_window_id() {
  python3 - "$1" <<'PY'
import json, shutil, subprocess, sys
pboo = shutil.which("peekaboo")
if not pboo: sys.exit(1)
p = subprocess.run([pboo, "list", "windows", "--app", sys.argv[1], "--json"], capture_output=True, text=True)
if p.returncode != 0: sys.exit(1)
try: data = json.loads(p.stdout)
except Exception: sys.exit(1)
wins = data if isinstance(data, list) else (data.get("windows") or (data.get("data") or {}).get("windows") or [])
cands = []
for i, w in enumerate(wins):
    if not isinstance(w, dict): continue
    try: wid = int(w.get("window_id") or w.get("windowID") or w.get("id"))
    except Exception: continue
    if wid <= 0 or w.get("isMinimized") or w.get("minimized"): continue
    b = w.get("bounds"); bw = bh = 0.0
    if isinstance(b, list) and len(b) == 2 and isinstance(b[1], list) and len(b[1]) == 2: bw, bh = float(b[1][0] or 0), float(b[1][1] or 0)
    elif isinstance(b, dict): bw, bh = float(b.get("width") or b.get("w") or 0), float(b.get("height") or b.get("h") or 0)
    if (0 < bw < 20) or (0 < bh < 20): continue
    on_scr = w.get("isOnScreen") if "isOnScreen" in w else w.get("onScreen")
    if on_scr is False: continue
    cands.append((1 if (w.get("isMainWindow") or w.get("isMain")) else 0, 1 if on_scr is True else 0, bw * bh, -i, wid))
if not cands: sys.exit(1)
print(max(cands)[4])
PY
}
get_display_geometry() {
  python3 - "${1:-1}" <<'PY'
import ctypes, sys
class P(ctypes.Structure): _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]
class S(ctypes.Structure): _fields_ = [("w", ctypes.c_double), ("h", ctypes.c_double)]
class R(ctypes.Structure): _fields_ = [("o", P), ("s", S)]
cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
cg.CGGetActiveDisplayList.argtypes = [ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint32), ctypes.POINTER(ctypes.c_uint32)]
cg.CGDisplayBounds.restype, cg.CGDisplayBounds.argtypes, cg.CGMainDisplayID.restype = R, [ctypes.c_uint32], ctypes.c_uint32
arr, cnt, idx = (ctypes.c_uint32 * 16)(), ctypes.c_uint32(0), max(1, int(sys.argv[1]))
did = arr[idx - 1] if (cg.CGGetActiveDisplayList(16, arr, ctypes.byref(cnt)) == 0 and cnt.value > 0 and idx <= cnt.value) else (arr[0] if cnt.value > 0 else cg.CGMainDisplayID())
r = cg.CGDisplayBounds(did)
print(f"{int(round(r.o.x))} {int(round(r.o.y))} {int(round(r.s.w))} {int(round(r.s.h))}")
PY
}
get_logical_display_size() {
  geom="$(get_display_geometry "${1:-1}" 2>/dev/null || true)"; set -- $geom
  [ "$#" -ge 4 ] && printf '%s %s\n' "$3" "$4" || printf '0 0\n'
}
get_cached_logical_display_size() {
  if [ "$#" -ge 3 ]; then req_pw="$1"; req_ph="$2"; disp="${3:-1}"; else req_pw=""; req_ph=""; disp="${1:-1}"; fi
  cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control"; cache_file="$cache_dir/display-size.cache"; now="$(date +%s)"
  if [ -r "$cache_file" ] && read -r c_ts c_disp c_pw c_ph c_lw c_lh < "$cache_file" 2>/dev/null; then
    if [ -n "${c_lh:-}" ] && [ "$c_disp" = "$disp" ]; then
      age=$((now - c_ts))
      if [ "$age" -ge 0 ] && [ "$age" -lt 300 ] && [ -z "$req_pw" -o "$c_pw" = "$req_pw" ] && [ -z "$req_ph" -o "$c_ph" = "$req_ph" ]; then
        printf '%s %s\n' "$c_lw" "$c_lh"; return 0
      fi
    fi
  fi
  dims="$(get_logical_display_size "$disp" 2>/dev/null || echo '0 0')"; set -- $dims; lw="${1:-0}"; lh="${2:-0}"
  if [ "$lw" -gt 0 ] && [ "$lh" -gt 0 ]; then
    mkdir -p -m 700 "$cache_dir" 2>/dev/null || true; tmp="$cache_file.tmp.$$"
    printf '%s %s %s %s %s %s\n' "$now" "$disp" "${req_pw:-0}" "${req_ph:-0}" "$lw" "$lh" > "$tmp" 2>/dev/null && mv -f "$tmp" "$cache_file" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
  fi
  printf '%s %s\n' "$lw" "$lh"
}
read_png_dims() {
  img_path="$1"; set -- $(od -An -t u1 -j 0 -N 24 "$img_path" 2>/dev/null || true)
  if [ "$#" -ge 24 ] && [ "$1" -eq 137 ] && [ "$2" -eq 80 ] && [ "$3" -eq 78 ] && [ "$4" -eq 71 ]; then
    printf '%s %s\n' "$((((${17}<<24)|(${18}<<16)|(${19}<<8)|${20})))" "$((((${21}<<24)|(${22}<<16)|(${23}<<8)|${24})))"; return 0
  fi
  sips -g pixelWidth -g pixelHeight "$img_path" 2>/dev/null | awk '/pixelWidth:/{w=$2}/pixelHeight:/{h=$2}END{printf "%d %d\n",w+0,h+0}'
}
format_scale() {
  [ "$2" -le 0 ] || [ "$1" -eq "$2" ] && { printf '1.0\n'; return 0; }
  [ "$1" -eq "$(($2 * 2))" ] && { printf '2.0\n'; return 0; }
  awk -v p="$1" -v l="$2" 'BEGIN{printf "%.6f\n",p/l}'
}
read_dims() { [ "$1" = "png" ] && read_png_dims "$2" || sips -g pixelWidth -g pixelHeight "$2" 2>/dev/null | awk '/pixelWidth:/{w=$2}/pixelHeight:/{h=$2}END{printf "%d %d\n",w+0,h+0}'; }

WINDOW_APP="" WINDOW_ID="" DISPLAY_IDX="1" DISPLAY_SET="0" REGION="" MAX_WIDTH="1280" FORMAT="" QUALITY="80" OUT_PATH=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --window-app) [ "$#" -ge 2 ] || usage; WINDOW_APP="$2"; shift 2 ;;
    --window-id)  [ "$#" -ge 2 ] || usage; WINDOW_ID="$2"; shift 2 ;;
    --display)    [ "$#" -ge 2 ] || usage; DISPLAY_IDX="$2"; DISPLAY_SET="1"; shift 2 ;;
    --region)     [ "$#" -ge 2 ] || usage; REGION="$2"; shift 2 ;;
    --max-width)  [ "$#" -ge 2 ] || usage; MAX_WIDTH="$2"; shift 2 ;;
    --jpeg|--jpg) FORMAT="jpeg"; shift ;;
    --png)        FORMAT="png"; shift ;;
    --quality)    [ "$#" -ge 2 ] || usage; QUALITY="$2"; shift 2 ;;
    --raw)        MAX_WIDTH="0"; shift ;;
    -h|--help|-*) usage ;;
    *)            OUT_PATH="$1"; shift ;;
  esac
done
[ -n "$OUT_PATH" ] || usage
if [ "$DISPLAY_SET" = "1" ]; then
  case "$DISPLAY_IDX" in ''|*[!0-9]*) printf '{"ok":false,"error":"Invalid --display value"}\n'; exit 2 ;; esac
  [ "$DISPLAY_IDX" -ge 1 ] || { printf '{"ok":false,"error":"Invalid --display value"}\n'; exit 2; }
  [ -z "$WINDOW_APP$WINDOW_ID$REGION" ] || { printf '{"ok":false,"error":"--display cannot combine with --window-app/--window-id/--region"}\n'; exit 2; }
fi
case "$QUALITY" in ''|*[!0-9]*) printf '{"ok":false,"error":"Invalid --quality value (expected 1-100)"}\n'; exit 2 ;; esac
[ "$QUALITY" -ge 1 ] && [ "$QUALITY" -le 100 ] || { printf '{"ok":false,"error":"Invalid --quality value (expected 1-100)"}\n'; exit 2; }
if [ -z "$FORMAT" ]; then case "$OUT_PATH" in *.[Jj][Pp][Gg]|*.[Jj][Pp][Ee][Gg]) FORMAT="jpeg" ;; *) FORMAT="png" ;; esac; fi
mkdir -p "$(dirname "$OUT_PATH")"

if [ -n "$WINDOW_APP" ] && [ -z "$WINDOW_ID" ]; then
  WINDOW_ID="$(find_app_window_id "$WINDOW_APP" 2>/dev/null || true)"
  [ -n "$WINDOW_ID" ] || { printf '{"ok":false,"error":"No window ID found for app %s. Verify via peekaboo list (item_type: application_windows)."}\n' "$(json_escape "$WINDOW_APP")"; exit 1; }
fi
if [ "${MAC_CONTROL_HUD:-1}" != "0" ]; then
  HUD_SOCK="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control/hud.sock"
  [ "$(printf '%s' "$HUD_SOCK" | LC_ALL=C wc -c | tr -d ' ')" -ge 100 ] && HUD_SOCK="/tmp/ag-mc-$(id -u)/hud.sock"
  [ -S "$HUD_SOCK" ] && (python3 -c 'import socket,sys;s=socket.socket(socket.AF_UNIX,socket.SOCK_DGRAM);s.setblocking(False);s.sendto(sys.argv[2].encode(),sys.argv[1]);s.close()' "$HUD_SOCK" "{\"event\":\"capture_flash\",\"detail\":\"$(json_escape "${WINDOW_APP:-${REGION:-Display $DISPLAY_IDX}}")\"}" >/dev/null 2>&1 &) || true
fi

FMT_FLAG="png"; [ "$FORMAT" = "jpeg" ] && FMT_FLAG="jpg"
if [ -n "$WINDOW_ID" ]; then /usr/sbin/screencapture -x -t "$FMT_FLAG" -l "$WINDOW_ID" "$OUT_PATH"; MODE="window"
elif [ -n "$REGION" ]; then /usr/sbin/screencapture -x -t "$FMT_FLAG" -R "$REGION" "$OUT_PATH"; MODE="region"
else /usr/sbin/screencapture -x -t "$FMT_FLAG" -D "$DISPLAY_IDX" "$OUT_PATH"; MODE="display"; fi

set -- $(read_dims "$FORMAT" "$OUT_PATH"); ORIG_PW="${1:-0}"; ORIG_PH="${2:-0}"
if [ "$FORMAT" = "jpeg" ]; then
  if [ "$MAX_WIDTH" -gt 0 ] 2>/dev/null && [ "$ORIG_PW" -gt "$MAX_WIDTH" ]; then sips -s format jpeg -s formatOptions "$QUALITY" --resampleWidth "$MAX_WIDTH" "$OUT_PATH" --out "$OUT_PATH" >/dev/null 2>&1 || true
  elif [ "$QUALITY" -ne 80 ]; then sips -s format jpeg -s formatOptions "$QUALITY" "$OUT_PATH" --out "$OUT_PATH" >/dev/null 2>&1 || true; fi
elif [ "$MAX_WIDTH" -gt 0 ] 2>/dev/null && [ "$ORIG_PW" -gt "$MAX_WIDTH" ]; then
  sips --resampleWidth "$MAX_WIDTH" "$OUT_PATH" --out "$OUT_PATH" >/dev/null 2>&1 || true
fi
set -- $(read_dims "$FORMAT" "$OUT_PATH"); PW="${1:-0}"; PH="${2:-0}"
SIZE_BYTES="$(stat -f%z "$OUT_PATH" 2>/dev/null || echo 0)"
LOGICAL_W=0; LOGICAL_H=0; SCALE_X="1.0"; SCALE_Y="1.0"
if [ "$MODE" = "display" ]; then
  set -- $(get_cached_logical_display_size "$ORIG_PW" "$ORIG_PH" "$DISPLAY_IDX"); LOGICAL_W="${1:-0}"; LOGICAL_H="${2:-0}"
elif [ "$MODE" = "region" ]; then
  OLD_IFS="$IFS"; IFS=,; set -- $REGION; IFS="$OLD_IFS"; LOGICAL_W="${3:-0}"; LOGICAL_H="${4:-0}"
fi
if [ "$LOGICAL_W" -gt 0 ] && [ "$LOGICAL_H" -gt 0 ]; then SCALE_X="$(format_scale "$PW" "$LOGICAL_W")"; SCALE_Y="$(format_scale "$PH" "$LOGICAL_H")"; fi
printf '{"ok":true,"mode":"%s","path":"%s","format":"%s","sizeBytes":%s,"windowId":"%s","windowApp":"%s","pixelWidth":%s,"pixelHeight":%s,"logicalWidth":%s,"logicalHeight":%s,"scaleX":%s,"scaleY":%s}\n' \
  "$MODE" "$(json_escape "$OUT_PATH")" "$FORMAT" "$SIZE_BYTES" "$(json_escape "$WINDOW_ID")" "$(json_escape "$WINDOW_APP")" "$PW" "$PH" "$LOGICAL_W" "$LOGICAL_H" "$SCALE_X" "$SCALE_Y"
