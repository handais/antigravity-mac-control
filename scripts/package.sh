#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

VERSION="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$PLUGIN_ROOT/plugin.json")"
DEFAULT_OUT="$PLUGIN_ROOT/dist/mac-control-${VERSION}.zip"
OUT_PATH="${1:-$DEFAULT_OUT}"

case "$OUT_PATH" in
  /*) ;;
  *) OUT_PATH="$(pwd)/$OUT_PATH" ;;
esac

mkdir -p "$(dirname "$OUT_PATH")"
rm -f "$OUT_PATH"

(
  cd "$PLUGIN_ROOT"
  zip -r -q "$OUT_PATH" . \
    -x ".git/*" \
    -x ".git" \
    -x ".github/*" \
    -x ".github" \
    -x "tests/*" \
    -x "tests" \
    -x "assets/hero-banner.svg" \
    -x "assets/architecture-flow.svg" \
    -x "*.DS_Store" \
    -x "__pycache__/*" \
    -x "*/__pycache__/*" \
    -x "*.pyc" \
    -x "*.log" \
    -x ".env" \
    -x ".env.*" \
    -x "dist/*" \
    -x "dist"
)

echo "Packaged mac-control plugin: $OUT_PATH"
