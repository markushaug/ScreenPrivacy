#!/bin/bash
# Builds a release ScreenPrivacy.app, creates a signed + Apple-notarized DMG,
# packages the Chrome Extension ZIP, computes SHA-256 checksums, and updates Casks/screenprivacy.rb.
#
# One-time Apple notarization setup:
#   xcrun notarytool store-credentials "ScreenPrivacyNotary" \
#     --apple-id "you@example.com" \
#     --team-id "YOUR_TEAM_ID" \
#     --password "app-specific-password"
#
# Usage:
#   ./scripts/release.sh                      # Full build + Developer ID sign + Apple notarize + staple
#   NOTARY_PROFILE=MyProfile ./scripts/release.sh
#   SKIP_NOTARIZE=1 ./scripts/release.sh      # Build signed DMG locally without notarization
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="ScreenPrivacy"
APP_DIR="$ROOT/build/$APP_NAME.app"
OUT_DIR="$ROOT/build"
NOTARY_PROFILE="${NOTARY_PROFILE:-ScreenPrivacyNotary}"
SKIP_NOTARIZE="${SKIP_NOTARIZE:-0}"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ROOT/Resources/Info.plist")"
DMG_NAME="${APP_NAME}-v${VERSION}.dmg"
DMG_PATH="$OUT_DIR/$DMG_NAME"
EXT_ZIP_PATH="$OUT_DIR/${APP_NAME}-Chrome-Extension-v${VERSION}.zip"
CHECKSUMS_PATH="$OUT_DIR/checksums-v${VERSION}.txt"
CASK_PATH="$ROOT/Casks/screenprivacy.rb"

echo "==> Building release bundle for ScreenPrivacy v${VERSION}"
HARDENED_RUNTIME=1 "$ROOT/scripts/bundle.sh" release

echo "==> Verifying app signature"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "==> Packaging Chrome Extension"
"$ROOT/scripts/package_extension.sh"

# Resolve Developer ID identity for DMG signing
SIGN_IDENTITY="${CODESIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -m1 'Developer ID Application:' \
    | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi

echo "==> Creating DMG: $DMG_PATH"
rm -f "$DMG_PATH"
DMG_STAGE="$(mktemp -d)"
trap 'rm -rf "$DMG_STAGE"' EXIT

ditto "$APP_DIR" "$DMG_STAGE/$APP_NAME.app"
ln -s /Applications "$DMG_STAGE/Applications"

hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null

if [ -n "$SIGN_IDENTITY" ]; then
  echo "==> Signing DMG with: $SIGN_IDENTITY"
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
else
  echo "!! Warning: No 'Developer ID Application' certificate found; DMG is unsigned."
fi

if [ "$SKIP_NOTARIZE" != "1" ]; then
  if [ -z "$SIGN_IDENTITY" ]; then
    echo "ERROR: Cannot notarize without a 'Developer ID Application' signing identity." >&2
    exit 1
  fi
  echo "==> Submitting DMG to Apple notarization service (profile: $NOTARY_PROFILE)"
  xcrun notarytool submit "$DMG_PATH" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait

  echo "==> Stapling notarization ticket to DMG"
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
  spctl -a -t open --context context:primary-signature -v "$DMG_PATH"
else
  echo "==> Skipping notarization (SKIP_NOTARIZE=1)"
fi

DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
EXT_SHA256=""
if [ -f "$EXT_ZIP_PATH" ]; then
  EXT_SHA256="$(shasum -a 256 "$EXT_ZIP_PATH" | awk '{print $1}')"
fi

{
  echo "${DMG_SHA256}  ${DMG_NAME}"
  if [ -n "$EXT_SHA256" ]; then
    echo "${EXT_SHA256}  $(basename "$EXT_ZIP_PATH")"
  fi
} > "$CHECKSUMS_PATH"

# Update Casks/screenprivacy.rb automatically with the release version and SHA-256
if [ -f "$CASK_PATH" ]; then
  echo "==> Updating $CASK_PATH (version ${VERSION}, sha256 ${DMG_SHA256})"
  /usr/bin/python3 - "$CASK_PATH" "$VERSION" "$DMG_SHA256" <<'PY'
import re, sys
path, version, sha = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path, "r", encoding="utf-8").read()
text = re.sub(r'version\s+"[^"]+"', f'version "{version}"', text, count=1)
text = re.sub(r'sha256\s+(?::no_check|"[^"]+")', f'sha256 "{sha}"', text, count=1)
open(path, "w", encoding="utf-8").write(text)
PY
fi

echo ""
echo "==> Release artifacts ready:"
echo "    DMG:       $DMG_PATH"
echo "    SHA-256:   $DMG_SHA256"
[ -f "$EXT_ZIP_PATH" ] && echo "    Extension: $EXT_ZIP_PATH"
echo "    Checksums: $CHECKSUMS_PATH"
echo ""
echo "==> Publish to GitHub Releases:"
echo "    gh release create v${VERSION} \"$DMG_PATH\" \"$EXT_ZIP_PATH\" \"$CHECKSUMS_PATH\" --title \"ScreenPrivacy v${VERSION}\" --generate-notes"
