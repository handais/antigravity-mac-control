#!/bin/sh
# Build-on-demand launcher for the native Swift macOS Computer Use MCP server.
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
[ "${1:-}" = "--print-config" ] && exec python3 "$SCRIPT_DIR/doctor.py" --print-config
[ "$(uname -s)" = "Darwin" ] || { echo "[mac-control-native] macOS is required." >&2; exit 1; }
SRC="$SCRIPT_DIR/native/MacControlEngine.swift" CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control"
BIN_PATH="$CACHE_DIR/MacControlEngine" HASH_FILE="$CACHE_DIR/native-engine.sha256" STAT_FILE="$CACHE_DIR/native-engine.stat" LOCK_DIR="$CACHE_DIR/engine-build.lock.d"
mkdir -p -m 700 "$CACHE_DIR" 2>/dev/null || true
SRC_SIG="$(stat -f '%Fm:%z' "$SRC" 2>/dev/null || echo '0:0')" CACHED_SIG="" CACHED_HASH=""
[ -r "$STAT_FILE" ] && read -r CACHED_SIG CACHED_HASH < "$STAT_FILE" 2>/dev/null || true
if [ -n "$CACHED_HASH" ] && [ "$CACHED_SIG" = "$SRC_SIG" ]; then SRC_HASH="$CACHED_HASH"
else SRC_HASH="$(shasum -a 256 "$SRC" | awk '{print $1}')"; printf '%s %s\n' "$SRC_SIG" "$SRC_HASH" > "$STAT_FILE.tmp.$$" 2>/dev/null && mv -f "$STAT_FILE.tmp.$$" "$STAT_FILE" 2>/dev/null || true; fi
TMP_BIN="" LOCK_OWNED=0 BUILT_HASH=""
cleanup_lock() {
  [ -n "$TMP_BIN" ] && rm -f "$TMP_BIN" 2>/dev/null || true
  if [ "$LOCK_OWNED" = "1" ]; then _lp=""; [ -r "$LOCK_DIR/pid" ] && read -r _lp < "$LOCK_DIR/pid" 2>/dev/null || true; [ "$_lp" = "$$" ] && rm -rf "$LOCK_DIR" 2>/dev/null || true; LOCK_OWNED=0; fi
}
[ -r "$HASH_FILE" ] && read -r BUILT_HASH < "$HASH_FILE" 2>/dev/null || true
if [ ! -x "$BIN_PATH" ] || [ "$BUILT_HASH" != "$SRC_HASH" ]; then
  command -v swiftc >/dev/null 2>&1 || { echo "[mac-control-native] swiftc not found (install Xcode CLI tools)." >&2; exit 127; }
  WAITED=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    LPID=""; [ -r "$LOCK_DIR/pid" ] && read -r LPID < "$LOCK_DIR/pid" 2>/dev/null || true
    LOCK_MTIME="$(stat -f %m "$LOCK_DIR" 2>/dev/null || echo 0)"
    if { [ -n "$LPID" ] && ! kill -0 "$LPID" 2>/dev/null; } || [ $(( $(date +%s) - LOCK_MTIME )) -gt 120 ]; then mv "$LOCK_DIR" "$LOCK_DIR.stale.$$" 2>/dev/null && rm -rf "$LOCK_DIR.stale.$$" 2>/dev/null || true; continue; fi
    WAITED=$((WAITED + 1)); [ "$WAITED" -gt 300 ] && { echo "[mac-control-native] build lock timeout" >&2; exit 1; }
    sleep 0.1
  done
  LOCK_OWNED=1; trap cleanup_lock EXIT INT TERM
  printf '%s\n' "$$" > "$LOCK_DIR/pid.tmp.$$" 2>/dev/null && mv -f "$LOCK_DIR/pid.tmp.$$" "$LOCK_DIR/pid" 2>/dev/null || true
  BUILT_HASH=""; [ -r "$HASH_FILE" ] && read -r BUILT_HASH < "$HASH_FILE" 2>/dev/null || true
  if [ ! -x "$BIN_PATH" ] || [ "$BUILT_HASH" != "$SRC_HASH" ]; then
    TMP_BIN="$BIN_PATH.tmp.$$" FWS=""
    for fw in Foundation AppKit Carbon CoreGraphics ApplicationServices ScreenCaptureKit CoreMedia CoreVideo ImageIO UniformTypeIdentifiers Vision; do FWS="$FWS -framework $fw"; done
    CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$CACHE_DIR/clang-module-cache}" swiftc -O "$SRC" -o "$TMP_BIN" $FWS >&2
    chmod 700 "$TMP_BIN"; mv -f "$TMP_BIN" "$BIN_PATH"; TMP_BIN=""; printf '%s\n' "$SRC_HASH" > "$HASH_FILE"
    "$BIN_PATH" --warm-ocr </dev/null >/dev/null 2>&1 &
  fi
  cleanup_lock; trap - EXIT INT TERM
fi
[ "${1:-}" = "--build-only" ] && { printf '%s\n' "$BIN_PATH"; exit 0; }
export MAC_CONTROL_SCRIPTS_DIR="$SCRIPT_DIR" MAC_CONTROL_BIN_HASH="$SRC_HASH"
exec "$BIN_PATH" "$@"
