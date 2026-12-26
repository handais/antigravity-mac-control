#!/bin/sh
# Retina-aware macOS screen/window capture with logical-to-pixel scale metadata.
set -eu
usage() { printf 'Usage: capture.sh [--window-app <App>] [--window-id <ID>] [--display <N>] [--region <x,y,w,h>]\n                  [--max-width <px>] [--jpeg|--png] [--quality <1-100>] [--raw] <output_path>\n' >&2; exit 2; }
fail() { printf '{"ok":false,"error":"%s"}\n' "$1"; exit "${2:-2}"; }
is_int() { case "${1#-}" in ''|*[!0-9]*) return 1 ;; esac; }
check_uint() { case "$1" in ''|*[!0-9]*) fail "$2" ;; esac; [ "$1" -ge "${3:-0}" ] && [ "$1" -le "${4:-999999999}" ] || fail "$2"; }
json_escape() {
  case "$1" in
    *[[:cntrl:]\"\\]*) printf '%sx' "$1" | LC_ALL=C awk 'BEGIN{ORS=""}{gsub(/\\/,"\\\\");gsub(/"/,"\\\"");gsub(/\r/,"\\r");gsub(/\t/,"\\t");gsub(/[\001-\010\013\014\016-\037\177]/,"");s=(NR>1?s"\\n"$0:$0)}END{print substr(s,1,length(s)-1)}' ;;
    *) printf '%s' "$1" ;;
  esac
}
find_app_window_id() {
  python3 - "$1" <<'PY'
import json, shutil, subprocess, sys
b = shutil.which("peekaboo")
p = subprocess.run([b, "list", "windows", "--app", sys.argv[1], "--json"], capture_output=True, text=True) if b else None
if not p or p.returncode: sys.exit(1)
try: d = json.loads(p.stdout)
except Exception: sys.exit(1)
wins = d if isinstance(d, list) else (d.get("windows") or (d.get("data") or {}).get("windows") or [])
cands = []
for i, w in enumerate(wins):
    if not isinstance(w, dict) or w.get("isMinimized") or w.get("minimized"): continue
    try: wid = int(w.get("window_id") or w.get("windowID") or w.get("id"))
    except Exception: continue
    b = w.get("bounds")
    bw, bh = (float(b[1][0] or 0), float(b[1][1] or 0)) if isinstance(b, list) and len(b) == 2 and isinstance(b[1], list) and len(b[1]) == 2 else ((float(b.get("width") or b.get("w") or 0), float(b.get("height") or b.get("h") or 0)) if isinstance(b, dict) else (0.0, 0.0))
    on_s = w.get("isOnScreen") if "isOnScreen" in w else w.get("onScreen")
    if wid > 0 and not (0 < bw < 20) and not (0 < bh < 20) and on_s is not False:
        cands.append((int(bool(w.get("isMainWindow") or w.get("isMain"))), int(on_s is True), bw * bh, -i, wid))
print(max(cands)[4]) if cands else sys.exit(1)
PY
}
get_logical_display_size() { python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import doctor; d = doctor.get_display_info(); i = int(sys.argv[2]) - 1; r = d[i if 0 <= i < len(d) else 0]; print(r["logicalWidth"], r["logicalHeight"])' "${MAC_CONTROL_SCRIPTS_DIR:-$(dirname "$(realpath "$0" 2>/dev/null || printf %s "$0")")}" "${1:-1}" 2>/dev/null || printf '0 0\n'; }
get_cached_logical_display_size() {
  if [ "$#" -ge 3 ]; then req_pw="$1" req_ph="$2" disp="${3:-1}"; else req_pw="" req_ph="" disp="${1:-1}"; fi
  cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control" cache_file="$cache_dir/display-size.cache" now="$(date +%s)"
  if [ -r "$cache_file" ] && read -r c_ts c_disp c_pw c_ph c_lw c_lh < "$cache_file" 2>/dev/null; then
    case "${c_ts:-}:${c_lw:-}:${c_lh:-}" in ''|*[!0-9:]*|:*|*::*|*:) ;; *)
      [ "${c_disp:-}" = "$disp" ] && [ "$c_lw" -gt 0 ] && [ "$c_lh" -gt 0 ] && [ $((now - c_ts)) -ge 0 ] && [ $((now - c_ts)) -lt 300 ] && [ -z "$req_pw" -o "${c_pw:-}" = "$req_pw" ] && [ -z "$req_ph" -o "${c_ph:-}" = "$req_ph" ] && { printf '%s %s\n' "$c_lw" "$c_lh"; return 0; } ;; esac
  fi
  set -- $(get_logical_display_size "$disp" 2>/dev/null || echo '0 0'); lw="${1:-0}" lh="${2:-0}"
  if [ "$lw" -gt 0 ] && [ "$lh" -gt 0 ]; then
    mkdir -p -m 700 "$cache_dir" 2>/dev/null || true; tmp="$cache_file.tmp.$$"
    printf '%s %s %s %s %s %s\n' "$now" "$disp" "${req_pw:-0}" "${req_ph:-0}" "$lw" "$lh" > "$tmp" 2>/dev/null && mv -f "$tmp" "$cache_file" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
  fi
  printf '%s %s\n' "$lw" "$lh"
}
sips_dims() { sips -g pixelWidth -g pixelHeight "$1" 2>/dev/null | awk '/pixelWidth:/{w=$2}/pixelHeight:/{h=$2}END{printf "%d %d\n",w+0,h+0}'; }
read_png_dims() {
  set -- $(od -An -t u1 -j 0 -N 24 "$1" 2>/dev/null || true)
  [ "$#" -ge 24 ] && [ "$1" -eq 137 ] && [ "$2" -eq 80 ] && [ "$3" -eq 78 ] && [ "$4" -eq 71 ] && { printf '%s %s\n' "$((((${17}<<24)|(${18}<<16)|(${19}<<8)|${20})))" "$((((${21}<<24)|(${22}<<16)|(${23}<<8)|${24})))"; return 0; }
  sips_dims "$1"
}
format_scale() { if [ "$2" -le 0 ] || [ "$1" -eq "$2" ]; then printf '1.0\n'; elif [ "$1" -eq "$(($2 * 2))" ]; then printf '2.0\n'; else awk -v p="$1" -v l="$2" 'BEGIN{printf "%.6f\n",p/l}'; fi; }
read_dims() { [ "$1" = "png" ] && read_png_dims "$2" || sips_dims "$2"; }

WINDOW_APP="" WINDOW_ID="" DISPLAY_IDX="1" DISPLAY_SET="0" REGION="" REGION_W="0" REGION_H="0" MAX_WIDTH="1280" FORMAT="" QUALITY="80" OUT_PATH=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --window-app|--window-id|--display|--region|--max-width|--quality)
      [ "$#" -ge 2 ] || usage
      case "$1" in --window-app) WINDOW_APP="$2" ;; --window-id) WINDOW_ID="$2" ;; --display) DISPLAY_IDX="$2" DISPLAY_SET="1" ;; --region) REGION="$2" ;; --max-width) MAX_WIDTH="$2" ;; --quality) QUALITY="$2" ;; esac
      shift 2 ;;
    --jpeg|--jpg) FORMAT="jpeg"; shift ;;
    --png) FORMAT="png"; shift ;;
    --raw) MAX_WIDTH="0"; shift ;;
    -h|--help|-*) usage ;;
    *) OUT_PATH="$1"; shift ;;
  esac
done
[ -n "$OUT_PATH" ] || usage
[ "$DISPLAY_SET" = "1" ] && { check_uint "$DISPLAY_IDX" "Invalid --display value" 1; [ -z "$WINDOW_APP$WINDOW_ID$REGION" ] || fail "--display cannot combine with --window-app/--window-id/--region"; }
check_uint "$QUALITY" "Invalid --quality value (expected 1-100)" 1 100
check_uint "$MAX_WIDTH" "Invalid --max-width value" 0
[ -z "$WINDOW_ID" ] || check_uint "$WINDOW_ID" "Invalid --window-id value" 1
if [ -n "$REGION" ]; then
  case "$REGION" in ,*|*,|*,,*) fail "Invalid --region value (expected x,y,w,h)" ;; esac
  OLD_IFS="$IFS"; IFS=,; set -f; set -- $REGION; set +f; IFS="$OLD_IFS"
  [ "$#" -eq 4 ] && is_int "$1" && is_int "$2" || fail "Invalid --region value (expected x,y,w,h)"
  check_uint "$3" "Invalid --region value (expected x,y,w,h)" 1; check_uint "$4" "Invalid --region value (expected x,y,w,h)" 1
  REGION_W="$3" REGION_H="$4"
fi
[ -n "$FORMAT" ] || case "$OUT_PATH" in *.[Jj][Pp][Gg]|*.[Jj][Pp][Ee][Gg]) FORMAT="jpeg" ;; *) FORMAT="png" ;; esac
mkdir -p "$(dirname "$OUT_PATH")"
if [ -n "$WINDOW_APP" ] && [ -z "$WINDOW_ID" ]; then
  WINDOW_ID="$(find_app_window_id "$WINDOW_APP" 2>/dev/null || true)"
  [ -n "$WINDOW_ID" ] || fail "No window ID found for app $(json_escape "$WINDOW_APP"). Verify via peekaboo list (item_type: application_windows)." 1
fi
if [ "${MAC_CONTROL_HUD:-1}" != "0" ]; then
  HUD_SOCK="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control/hud.sock"
  case "$HUD_SOCK" in *[!a-zA-Z0-9._/-]*) _bl=$(printf '%s' "$HUD_SOCK" | LC_ALL=C wc -c) ;; *) _bl="${#HUD_SOCK}" ;; esac; [ "$_bl" -ge 100 ] && { _td="$(getconf DARWIN_USER_TEMP_DIR)"; HUD_SOCK="${_td%/}/ag-mc-$(id -u)/hud.sock"; }
  [ -S "$HUD_SOCK" ] && (python3 -c 'import socket,sys;s=socket.socket(socket.AF_UNIX,socket.SOCK_DGRAM);s.setblocking(False);s.sendto(sys.argv[2].encode(),sys.argv[1]);s.close()' "$HUD_SOCK" "{\"event\":\"capture_flash\",\"detail\":\"$(json_escape "${WINDOW_APP:-${REGION:-Display $DISPLAY_IDX}}")\"}" >/dev/null 2>&1 &) || true
fi
FMT_FLAG="png"; [ "$FORMAT" = "jpeg" ] && FMT_FLAG="jpg"
MODE="display" SC_FLAG="-D" SC_VAL="$DISPLAY_IDX"
[ -n "$REGION" ] && MODE="region" SC_FLAG="-R" SC_VAL="$REGION"
[ -n "$WINDOW_ID" ] && MODE="window" SC_FLAG="-l" SC_VAL="$WINDOW_ID"
/usr/sbin/screencapture -x -t "$FMT_FLAG" "$SC_FLAG" "$SC_VAL" "$OUT_PATH"
set -- $(read_dims "$FORMAT" "$OUT_PATH"); ORIG_PW="${1:-0}" ORIG_PH="${2:-0}" RESIZED=0 SIPS_FMT=""
[ "$FORMAT" = "jpeg" ] && SIPS_FMT="-s format jpeg -s formatOptions $QUALITY"
if [ "$MAX_WIDTH" -gt 0 ] && [ "$ORIG_PW" -gt "$MAX_WIDTH" ]; then
  sips $SIPS_FMT --resampleWidth "$MAX_WIDTH" "$OUT_PATH" --out "$OUT_PATH" >/dev/null 2>&1 && RESIZED=1 || true
elif [ -n "$SIPS_FMT" ] && [ "$QUALITY" -ne 80 ]; then
  sips $SIPS_FMT "$OUT_PATH" --out "$OUT_PATH" >/dev/null 2>&1 || true
fi
PW="$ORIG_PW" PH="$ORIG_PH"
[ "$RESIZED" = "1" ] && { set -- $(read_dims "$FORMAT" "$OUT_PATH"); PW="${1:-0}" PH="${2:-0}"; }
SIZE_BYTES="$(stat -f%z "$OUT_PATH" 2>/dev/null || echo 0)" LOGICAL_W=0 LOGICAL_H=0 SCALE_X="1.0" SCALE_Y="1.0"
[ "$MODE" = "display" ] && { set -- $(get_cached_logical_display_size "$ORIG_PW" "$ORIG_PH" "$DISPLAY_IDX"); LOGICAL_W="${1:-0}" LOGICAL_H="${2:-0}"; }
[ "$MODE" = "region" ] && LOGICAL_W="$REGION_W" LOGICAL_H="$REGION_H"
[ "$LOGICAL_W" -gt 0 ] && [ "$LOGICAL_H" -gt 0 ] && SCALE_X="$(format_scale "$PW" "$LOGICAL_W")" SCALE_Y="$(format_scale "$PH" "$LOGICAL_H")"
printf '{"ok":true,"mode":"%s","path":"%s","format":"%s","sizeBytes":%s,"windowId":"%s","windowApp":"%s","pixelWidth":%s,"pixelHeight":%s,"logicalWidth":%s,"logicalHeight":%s,"scaleX":%s,"scaleY":%s}\n' "$MODE" "$(json_escape "$OUT_PATH")" "$FORMAT" "$SIZE_BYTES" "$(json_escape "$WINDOW_ID")" "$(json_escape "$WINDOW_APP")" "$PW" "$PH" "$LOGICAL_W" "$LOGICAL_H" "$SCALE_X" "$SCALE_Y"
