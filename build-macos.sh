#!/bin/sh
# Build the native Mac app. SwiftUI, no third-party UI library. Run this on macOS 14+, not Linux.
set -eu
cd "$(dirname "$0")"
if [ "$(uname)" != "Darwin" ]; then
  echo "virtual-machine-manager.app is a Mac app. Run this on macOS 14+." >&2
  exit 1
fi
if ! command -v swiftc >/dev/null 2>&1; then
  echo "swiftc not found. Install the Xcode command line tools." >&2
  exit 1
fi
export MACOSX_DEPLOYMENT_TARGET=14.0
FINAL_APP="virtual-machine-manager.app"
APP=".vmm-build-stage-$$.app"
OLD_APP=".vmm-build-old-$$.app"
trap 'rm -rf "$APP" "$OLD_APP"' EXIT
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
ICTOOL="/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
if [ -x "$ICTOOL" ] && [ -d Resources/AppIcon.icon ] && { [ ! -f Resources/AppIcon.icns ] || [ ! -f Resources/AppIcon.png ] || [ Resources/AppIcon.icon/icon.json -nt Resources/AppIcon.icns ] || [ scripts/generate_icon.swift -nt Resources/AppIcon.icns ]; }; then
  ICTOOL_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vmm-ictool.XXXXXX")"
  ICTOOL_TMP="$ICTOOL_TMP_DIR/icon.png"
  if "$ICTOOL" Resources/AppIcon.icon --export-image \
    --output-file "$ICTOOL_TMP" \
    --platform macOS --rendition Default --width 512 --height 512 --scale 2 >/dev/null 2>&1; then
    mkdir -p target/swift-module-cache
    swiftc -parse-as-library -O -warnings-as-errors -disable-sandbox \
      -module-cache-path target/swift-module-cache \
      -target "$(uname -m)-apple-macosx14.0" \
      -framework AppKit \
      -framework CoreGraphics \
      -o "$APP/Contents/MacOS/generate-icon" \
      scripts/generate_icon.swift
    "$APP/Contents/MacOS/generate-icon" Resources/AppIcon.icns "$ICTOOL_TMP"
    rm -f "$APP/Contents/MacOS/generate-icon"
  fi
  rm -rf "$ICTOOL_TMP_DIR"
fi
if [ -d Resources/AppIcon.icon ] && xcrun --find actool >/dev/null 2>&1; then
  xcrun actool \
    --compile "$APP/Contents/Resources" \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --app-icon AppIcon \
    --output-partial-info-plist /dev/null \
    Resources/AppIcon.icon >/dev/null 2>&1 || true
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
WORKER=""
STATICLIB=""
if command -v cargo >/dev/null 2>&1; then
  NEED_CARGO=0
  if [ ! -x target/release/virtual-machine-worker ] || [ ! -f target/release/libvirtual_machine_worker.a ]; then
    NEED_CARGO=1
  else
    for src in Cargo.toml Cargo.lock debian.cfg $(find src -type f \( -name '*.rs' -o -name '*.py' \) | sort); do
      if [ -f "$src" ] && [ "$src" -nt target/release/libvirtual_machine_worker.a ]; then
        NEED_CARGO=1
        break
      fi
    done
  fi
  if [ "$NEED_CARGO" -eq 1 ]; then
    cargo build --release
  fi
fi
for profile in release debug; do
  if [ -f "target/$profile/libvirtual_machine_worker.a" ]; then
    STATICLIB="target/$profile/libvirtual_machine_worker.a"
    if [ -x "target/$profile/virtual-machine-worker" ]; then
      WORKER="target/$profile/virtual-machine-worker"
    fi
    break
  fi
done
if [ -z "$STATICLIB" ]; then
  echo "libvirtual_machine_worker.a not found. Install Rust and run: cargo build --release" >&2
  exit 1
fi
VMM_STATICLIB="$STATICLIB" ./scripts/swiftc-vmm.sh -parse-as-library -O \
  -o "$APP/Contents/MacOS/virtual-machine-manager" \
  Sources/App.swift
chmod +x "$APP/Contents/MacOS/virtual-machine-manager"
if [ -n "$WORKER" ] && [ -x "$WORKER" ]; then
  rm -f "$APP/Contents/MacOS/virtual-machine-worker"
  cp "$WORKER" "$APP/Contents/MacOS/virtual-machine-worker"
  chmod +x "$APP/Contents/MacOS/virtual-machine-worker"
else
  echo "No virtual-machine-worker binary. Quick start cannot download until: cargo build --release" >&2
fi
if [ -d plugins ]; then
  mkdir -p "$APP/Contents/Resources/plugins"
  for pdir in plugins/*; do
    if [ -d "$pdir" ] && [ -f "$pdir/vmm-plugin.json" ]; then
      pname="$(basename "$pdir")"
      mkdir -p "$APP/Contents/Resources/plugins/$pname"
      for item in "$pdir"/* "$pdir"/.[!.]*; do
        [ -e "$item" ] || continue
        iname="$(basename "$item")"
        [ "$iname" = "src" ] && continue
        cp -RL "$item" "$APP/Contents/Resources/plugins/$pname/$iname"
      done
    fi
  done
fi
if [ -d integrations/antigravity/virtual-machine-manager ]; then
  mkdir -p "$APP/Contents/Resources/antigravity"
  cp -RL integrations/antigravity/virtual-machine-manager "$APP/Contents/Resources/antigravity/virtual-machine-manager"
  chmod +x "$APP/Contents/Resources/antigravity/virtual-machine-manager/bin/virtual-machine-worker"
fi
# Sign inside-out without `--deep` so `virtual-machine-worker` never inherits the main app's
# restricted `com.apple.security.virtualization` entitlement (which triggers AMFI/-423 and
# synchronous `syspolicyd` scans on every CLI/MCP worker spawn under memory pressure).
for nested_bin in \
  "$APP"/Contents/Resources/plugins/*/bin/* \
  "$APP/Contents/Resources/antigravity/virtual-machine-manager/bin/virtual-machine-worker" \
  "$APP/Contents/MacOS/virtual-machine-worker"; do
  if [ -f "$nested_bin" ]; then
    codesign --force --sign - "$nested_bin"
  fi
done
codesign --force --sign - --entitlements virtual-machine-manager.entitlements "$APP"
if [ -e "$FINAL_APP" ]; then
  mv "$FINAL_APP" "$OLD_APP"
fi
mv "$APP" "$FINAL_APP"
rm -rf "$OLD_APP"
echo "Built $FINAL_APP. Open it with: open $FINAL_APP"
