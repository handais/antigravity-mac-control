#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SWIFT_SRC="$SCRIPT_DIR/native/MacControlEngine.swift"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/antigravity-mac-control"

if [ ! -f "$SWIFT_SRC" ]; then
  echo "[mac-control] Missing native engine source: $SWIFT_SRC" >&2
  exit 1
fi

HASH="$(shasum -a 256 "$SWIFT_SRC" | awk '{print substr($1, 1, 12)}')"
BIN_PATH="$CACHE_DIR/mac-control-engine-$HASH"

if [ -x "$BIN_PATH" ]; then
  if [ "${1:-}" = "--build-only" ]; then
    printf '%s\n' "$BIN_PATH"
    exit 0
  fi
  exec "$BIN_PATH" "$@"
fi

mkdir -p "$CACHE_DIR"
chmod 700 "$CACHE_DIR" 2>/dev/null || true

LOCK_DIR="$CACHE_DIR/engine-build.lock.d"
LOCK_ACQUIRED=0
cleanup_lock() {
  if [ "$LOCK_ACQUIRED" -eq 1 ]; then
    rmdir "$LOCK_DIR" 2>/dev/null || true
  fi
}
trap cleanup_lock EXIT INT TERM

WAITED=0
while ! mkdir "$LOCK_DIR" 2>/dev/null; do
  if [ -x "$BIN_PATH" ]; then
    if [ "${1:-}" = "--build-only" ]; then
      printf '%s\n' "$BIN_PATH"
      exit 0
    fi
    exec "$BIN_PATH" "$@"
  fi
  WAITED=$((WAITED + 1))
  if [ "$WAITED" -ge 150 ]; then
    echo "[mac-control] Timed out waiting for native engine build lock" >&2
    exit 1
  fi
  sleep 0.3
done
LOCK_ACQUIRED=1

if [ ! -x "$BIN_PATH" ]; then
  SWIFTC_BIN="$(command -v swiftc 2>/dev/null || true)"
  if [ -z "$SWIFTC_BIN" ]; then
    echo "[mac-control] swiftc not found; install Xcode Command Line Tools (xcode-select --install)." >&2
    exit 127
  fi
  TMP_BIN="${BIN_PATH}.tmp.$$"
  rm -f "$TMP_BIN"
  "$SWIFTC_BIN" -O -swift-version 5 \
    -framework AppKit \
    -framework CoreGraphics \
    -framework ApplicationServices \
    -framework ScreenCaptureKit \
    -framework ImageIO \
    -framework UniformTypeIdentifiers \
    "$SWIFT_SRC" -o "$TMP_BIN" >&2
  chmod 755 "$TMP_BIN"
  mv -f "$TMP_BIN" "$BIN_PATH"
  for OLD in "$CACHE_DIR"/mac-control-engine-*; do
    [ -e "$OLD" ] || continue
    case "$OLD" in
      "$BIN_PATH"|"$BIN_PATH".tmp.*) ;;
      *) rm -f "$OLD" 2>/dev/null || true ;;
    esac
  done
fi

cleanup_lock
LOCK_ACQUIRED=0

if [ "${1:-}" = "--build-only" ]; then
  printf '%s\n' "$BIN_PATH"
  exit 0
fi
exec "$BIN_PATH" "$@"
