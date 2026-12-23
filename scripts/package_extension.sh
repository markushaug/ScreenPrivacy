#!/bin/bash
# Packages BrowserExtension/ into a clean Chrome Web Store uploadable .zip
# while keeping BrowserExtension/ unpacked in the repo for open-source users.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXT_DIR="$ROOT/BrowserExtension"
VERSION="$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$EXT_DIR/manifest.json" | head -n1 | sed -E 's/.*"([^"]+)".*/\1/')"
OUT_DIR="$ROOT/build"
ZIP_PATH="$OUT_DIR/ScreenPrivacy-Chrome-Extension-v${VERSION}.zip"

mkdir -p "$OUT_DIR"
rm -f "$ZIP_PATH"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp "$EXT_DIR/manifest.json" "$STAGE/"
cp "$EXT_DIR/service-worker.js" "$STAGE/"
cp "$EXT_DIR/content.js" "$STAGE/"
cp "$EXT_DIR/popup.html" "$STAGE/"
cp "$EXT_DIR/popup.css" "$STAGE/"
cp "$EXT_DIR/popup.js" "$STAGE/"
cp -R "$EXT_DIR/icons" "$STAGE/icons"
find "$STAGE" -name ".DS_Store" -delete

(cd "$STAGE" && zip -qr "$ZIP_PATH" .)
echo "==> Chrome Web Store package ready: $ZIP_PATH"
