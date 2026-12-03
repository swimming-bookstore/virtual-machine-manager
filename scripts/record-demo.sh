#!/bin/sh
# Record an isolated, window-only demo video of Virtual Machine Manager:
# Welcome -> Quick start -> full-size Installer (60x time-lapse) -> SSH verify & snapshot
# -> Create first machine -> Start VM & login as debian/debian -> Create & start two extra VMs -> Click all 3 top-to-bottom.
#
# Requirements: macOS 14+, Screen Recording & Accessibility permissions for the terminal.
# Usage: ./scripts/record-demo.sh [output.mp4]
set -eu

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$REPO_DIR/demo.mp4}"
APP_EXE="$REPO_DIR/virtual-machine-manager.app/Contents/MacOS/virtual-machine-manager"

if [ ! -x "$APP_EXE" ]; then
  echo "App not built at $APP_EXE. Run: cargo build --release && ./build-macos.sh" >&2
  exit 1
fi

BUILD_DIR="/tmp/vmm-demo-build"
RAW_MP4="/tmp/vmm-demo-raw.mp4"
TIMELINE_JSON="/tmp/vmm-demo-timeline.json"
mkdir -p "$BUILD_DIR"

echo "Compiling demo recorder and video processor..."
swiftc -disable-sandbox -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  -module-cache-path /tmp/swift-module-cache \
  -framework AppKit -framework CoreGraphics -framework ScreenCaptureKit \
  -framework AVFoundation -framework ApplicationServices \
  "$REPO_DIR/scripts/demo_recorder.swift" -o "$BUILD_DIR/demo_recorder"

swiftc -disable-sandbox -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  -module-cache-path /tmp/swift-module-cache \
  -framework AppKit -framework AVFoundation -framework CoreGraphics -framework CoreImage \
  "$REPO_DIR/scripts/polish_video.swift" -o "$BUILD_DIR/polish_video"

echo "Recording full Quick Start + VM login demo..."
"$BUILD_DIR/demo_recorder" "$APP_EXE" "$RAW_MP4" "$TIMELINE_JSON"

echo "Applying 60x install time-lapse and edge-to-edge full-screen framing..."
"$BUILD_DIR/polish_video" "$RAW_MP4" "$TIMELINE_JSON" "$OUT"

rm -rf "$RAW_MP4" "$TIMELINE_JSON" "$BUILD_DIR"
echo "Demo video ready: $OUT"
