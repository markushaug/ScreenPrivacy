#!/bin/bash
# Build ScreenPrivacy, assemble ScreenPrivacy.app (including custom logo/AppIcon.icns),
# and sign with a stable local Apple certificate so macOS remembers permissions.
set -euo pipefail

CONFIG="${1:-release}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="ScreenPrivacy"
APP_DIR="$ROOT/build/$APP_NAME.app"
INSTALL_APP="${INSTALL_TO_APPLICATIONS:-0}"

echo "==> swift build ($CONFIG)"
swift build -c "$CONFIG" --package-path "$ROOT"

BIN_PATH="$(swift build -c "$CONFIG" --package-path "$ROOT" --show-bin-path)"

# Resolve logo source: prefer root ./logo.png if dropped there, else Resources/logo.png,
# else generate the clean minimal default logo once.
LOGO_SRC=""
if [ -f "$ROOT/logo.png" ]; then
  LOGO_SRC="$ROOT/logo.png"
elif [ -f "$ROOT/Resources/logo.png" ]; then
  LOGO_SRC="$ROOT/Resources/logo.png"
else
  swift "$ROOT/scripts/generate_icon.swift" "$ROOT/Resources/logo.png"
  LOGO_SRC="$ROOT/Resources/logo.png"
fi

# Build AppIcon.icns from LOGO_SRC if missing or older than LOGO_SRC.
ICNS_PATH="$ROOT/Resources/AppIcon.icns"
if [ ! -f "$ICNS_PATH" ] || [ "$LOGO_SRC" -nt "$ICNS_PATH" ]; then
  echo "==> building AppIcon.icns from $LOGO_SRC"
  ICONSET_DIR="$ROOT/.build/AppIcon.iconset"
  rm -rf "$ICONSET_DIR"
  mkdir -p "$ICONSET_DIR"
  for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$LOGO_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$LOGO_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"
fi

# Generate matching icons for the Chrome Extension if BrowserExtension/ exists.
if [ -d "$ROOT/BrowserExtension" ]; then
  mkdir -p "$ROOT/BrowserExtension/icons"
  for sz in 16 32 48 128; do
    if [ ! -f "$ROOT/BrowserExtension/icons/icon-${sz}.png" ] || [ "$LOGO_SRC" -nt "$ROOT/BrowserExtension/icons/icon-${sz}.png" ]; then
      sips -z "$sz" "$sz" "$LOGO_SRC" --out "$ROOT/BrowserExtension/icons/icon-${sz}.png" >/dev/null
    fi
  done
fi

echo "==> assembling $APP_DIR"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS"
mkdir -p "$APP_DIR/Contents/Resources"

cp "$BIN_PATH/$APP_NAME" "$APP_DIR/Contents/MacOS/$APP_NAME"
cp "$ROOT/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$ICNS_PATH" "$APP_DIR/Contents/Resources/AppIcon.icns"
cp "$LOGO_SRC" "$APP_DIR/Contents/Resources/logo.png"
if [ -d "$ROOT/BrowserExtension" ]; then
  ditto "$ROOT/BrowserExtension" "$APP_DIR/Contents/Resources/BrowserExtension"
fi

# Pick the best available stable code-signing identity from Keychain.
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -m1 'Developer ID Application:' \
    | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -m1 'Apple Development:' \
    | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="-"
fi

echo "==> code signing with: $SIGN_IDENTITY"
if [ "$SIGN_IDENTITY" = "-" ]; then
  codesign --force --deep --sign - \
    --identifier "com.markus.screenprivacy" \
    "$APP_DIR"
elif [[ "$SIGN_IDENTITY" == Developer\ ID\ Application:* ]] || [ "${HARDENED_RUNTIME:-0}" = "1" ]; then
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" \
    --identifier "com.markus.screenprivacy" \
    "$APP_DIR"
else
  codesign --force --deep --sign "$SIGN_IDENTITY" \
    --identifier "com.markus.screenprivacy" \
    --timestamp=none \
    "$APP_DIR"
fi

if [ "$INSTALL_APP" = "1" ]; then
  echo "==> installing to /Applications/$APP_NAME.app"
  mkdir -p "/Applications/$APP_NAME.app"
  rm -rf "/Applications/$APP_NAME.app/Contents"
  ditto "$APP_DIR" "/Applications/$APP_NAME.app"
  touch "/Applications/$APP_NAME.app"
fi

echo "==> done: $APP_DIR"
