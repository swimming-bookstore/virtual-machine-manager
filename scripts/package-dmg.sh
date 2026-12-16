#!/bin/sh
# Package virtual-machine-manager.app into a distributable macOS .dmg and .app.zip with SHA-256 checksums.
#
# Usage:
#   ./scripts/package-dmg.sh [--skip-build] [version]
#
# Optional environment variables for signed & notarized releases:
#   APPLE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
#   APPLE_NOTARY_PROFILE="vmm-notary-profile"   # stored via `xcrun notarytool store-credentials`
set -eu

cd "$(dirname "$0")/.."

SKIP_BUILD=0
if [ "${1:-}" = "--skip-build" ]; then
  SKIP_BUILD=1
  shift
fi

VERSION="${1:-$(awk -F'"' '/^version = / { print $2; exit }' Cargo.toml)}"
ARCH="$(uname -m)"
APP="virtual-machine-manager.app"
DIST_DIR="dist"
DMG_NAME="Virtual-Machine-Manager-${VERSION}-${ARCH}.dmg"
ZIP_NAME="Virtual-Machine-Manager-${VERSION}-${ARCH}.app.zip"

if [ "$SKIP_BUILD" -eq 0 ] || [ ! -d "$APP" ]; then
  ./build-macos.sh
fi

if [ -n "${APPLE_SIGN_IDENTITY:-}" ]; then
  echo "Signing $APP with Developer ID: $APPLE_SIGN_IDENTITY"
  for helper in virtual-machine-worker vmm-memory; do
    if [ -x "$APP/Contents/MacOS/$helper" ]; then
      codesign --force --options runtime --timestamp \
        --sign "$APPLE_SIGN_IDENTITY" \
        "$APP/Contents/MacOS/$helper"
    fi
  done
  codesign --force --options runtime --timestamp \
    --entitlements virtual-machine-manager.entitlements \
    --sign "$APPLE_SIGN_IDENTITY" \
    "$APP"
fi

mkdir -p "$DIST_DIR"
rm -f "$DIST_DIR/$DMG_NAME" "$DIST_DIR/$DMG_NAME.sha256" \
      "$DIST_DIR/$ZIP_NAME" "$DIST_DIR/$ZIP_NAME.sha256"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vmm-dmg-stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT

cp -R "$APP" "$STAGE_DIR/$APP"
ln -s /Applications "$STAGE_DIR/Applications"

echo "Creating $DIST_DIR/$DMG_NAME..."
hdiutil create \
  -volname "Virtual Machine Manager" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DIST_DIR/$DMG_NAME" >/dev/null

echo "Creating $DIST_DIR/$ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST_DIR/$ZIP_NAME"

if [ -n "${APPLE_SIGN_IDENTITY:-}" ] && [ -n "${APPLE_NOTARY_PROFILE:-}" ]; then
  echo "Submitting $DMG_NAME for Apple notarization..."
  xcrun notarytool submit "$DIST_DIR/$DMG_NAME" \
    --keychain-profile "$APPLE_NOTARY_PROFILE" \
    --wait
  xcrun stapler staple "$DIST_DIR/$DMG_NAME"
fi

(
  cd "$DIST_DIR"
  shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256"
  shasum -a 256 "$ZIP_NAME" > "$ZIP_NAME.sha256"
)

echo "Packaged release artifacts:"
cat "$DIST_DIR/$DMG_NAME.sha256"
cat "$DIST_DIR/$ZIP_NAME.sha256"
