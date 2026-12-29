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

if [ -x /usr/libexec/PlistBuddy ] && [ -f "$APP/Contents/Info.plist" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP/Contents/Info.plist"
  if [ -z "${APPLE_SIGN_IDENTITY:-}" ]; then
    for nested_bin in \
      "$APP"/Contents/Resources/plugins/*/bin/* \
      "$APP/Contents/Resources/antigravity/virtual-machine-manager/bin/virtual-machine-worker" \
      "$APP/Contents/MacOS/virtual-machine-worker"; do
      if [ -f "$nested_bin" ]; then
        codesign --force --sign - "$nested_bin"
      fi
    done
    codesign --force --sign - --entitlements virtual-machine-manager.entitlements "$APP"
  fi
fi

if [ -n "${APPLE_SIGN_IDENTITY:-}" ]; then
  echo "Signing $APP inside-out with Developer ID: $APPLE_SIGN_IDENTITY"
  for nested_script in \
    "$APP"/Contents/Resources/plugins/*/bin/* \
    "$APP/Contents/Resources/antigravity/virtual-machine-manager/bin/virtual-machine-worker"; do
    if [ -f "$nested_script" ]; then
      codesign --force --options runtime --timestamp \
        --sign "$APPLE_SIGN_IDENTITY" \
        "$nested_script"
    fi
  done
  if [ -x "$APP/Contents/MacOS/virtual-machine-worker" ]; then
    codesign --force --options runtime --timestamp \
      --sign "$APPLE_SIGN_IDENTITY" \
      "$APP/Contents/MacOS/virtual-machine-worker"
  fi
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

if [ -n "${APPLE_SIGN_IDENTITY:-}" ] && [ -n "${APPLE_NOTARY_PROFILE:-}" ]; then
  echo "Submitting $APP for Apple notarization and stapling before archiving..."
  NOTARY_ZIP="$STAGE_DIR/notary-app.zip"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$NOTARY_ZIP"
  xcrun notarytool submit "$NOTARY_ZIP" \
    --keychain-profile "$APPLE_NOTARY_PROFILE" \
    --wait
  rm -f "$NOTARY_ZIP"
  xcrun stapler staple "$APP"
fi

echo "Creating $DIST_DIR/$ZIP_NAME..."
ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST_DIR/$ZIP_NAME"

cp -R "$APP" "$STAGE_DIR/$APP"
ln -s /Applications "$STAGE_DIR/Applications"

echo "Creating $DIST_DIR/$DMG_NAME..."
hdiutil create \
  -volname "Virtual Machine Manager" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  "$DIST_DIR/$DMG_NAME" >/dev/null

if [ -n "${APPLE_SIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$APPLE_SIGN_IDENTITY" "$DIST_DIR/$DMG_NAME"
fi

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
