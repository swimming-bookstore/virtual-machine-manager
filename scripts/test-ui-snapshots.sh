#!/bin/sh
# Build and run isolated macOS SwiftUI visual snapshot regression tests.
# Usage:
#   ./scripts/test-ui-snapshots.sh           # Verify against golden PNGs in tests/__Snapshots__/
#   ./scripts/test-ui-snapshots.sh --record  # Re-record golden PNGs after approving docs/ui-spec.md
set -eu
cd "$(dirname "$0")/.."

STATICLIB=""
for profile in release debug; do
  if [ -f "target/$profile/libvirtual_machine_worker.a" ]; then
    STATICLIB="target/$profile/libvirtual_machine_worker.a"
    break
  fi
done
if [ -z "$STATICLIB" ]; then
  echo "libvirtual_machine_worker.a not found. Run: cargo build --release" >&2
  exit 1
fi

mkdir -p .build target/swift-module-cache target/swift-pch
swiftc -warnings-as-errors -disable-sandbox \
  -module-cache-path target/swift-module-cache \
  -pch-output-dir target/swift-pch \
  -target "$(uname -m)-apple-macosx14.0" \
  -import-objc-header Sources/Bridge.h \
  -framework SwiftUI \
  -framework Combine \
  -framework AppKit \
  -framework Virtualization \
  -lsqlite3 \
  -o .build/vmm-ui-snapshots \
  Sources/LibraryModel.swift Sources/Welcome.swift Sources/QuickStart.swift Sources/Guest.swift Sources/GuestSession.swift Sources/Install.swift \
  Sources/Shell.swift Sources/Backups.swift Sources/Updates.swift Sources/GlassComponents.swift Sources/SidePanel.swift Sources/InspectorPanes.swift \
  Sources/ControlServer.swift tests/ui_snapshots.swift \
  "$STATICLIB"

exec .build/vmm-ui-snapshots "$@"
