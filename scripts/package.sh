#!/bin/sh
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$PLUGIN_ROOT/plugin.json")"
OUT_PATH="${1:-$PLUGIN_ROOT/dist/mac-control-${VERSION}.zip}"
case "$OUT_PATH" in /*) ;; *) OUT_PATH="$(pwd)/$OUT_PATH" ;; esac

mkdir -p "$(dirname "$OUT_PATH")"
rm -f "$OUT_PATH"
(
  cd "$PLUGIN_ROOT"
  zip -r -q "$OUT_PATH" . \
    -x ".git/*" ".git" ".github/*" ".github" "tests/*" "tests" \
       "assets/hero-banner.svg" "assets/architecture-flow.svg" \
       "*.DS_Store" "__pycache__/*" "*/__pycache__/*" "*.pyc" "*.log" \
       ".env" ".env.*" "dist/*" "dist"
)
echo "Packaged mac-control plugin: $OUT_PATH"
