#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

mkdir -p .build target/swift-module-cache target/swift-pch

# macOS 26 `.glassEffect` / `.buttonStyle(.glass)` uses WindowServer Metal backdrop layers that
# AppKit offscreen `cacheDisplay` skips. For offscreen PNG rasterization ONLY, compile a build-dir
# copy of `GlassComponents.swift` that selects the standard `.ultraThinMaterial` + `.borderedProminent`
# offscreen-renderable capsule path without touching `Sources/GlassComponents.swift`.
sed 's/#available(macOS 26.0, \*)/#available(macOS 99.0, *)/g' \
  Sources/GlassComponents.swift > .build/GlassComponents_offscreen.swift

sed 's/store.attach(disk: disk)/let wantCfg = (store.status == "__gallery_configure__"); store.attach(disk: disk); if wantCfg { selectedSegment = .configure }/g' \
  Sources/Backups.swift > .build/Backups_offscreen.swift

swiftc -warnings-as-errors -disable-sandbox \
  -module-cache-path target/swift-module-cache \
  -pch-output-dir target/swift-pch \
  -target "$(uname -m)-apple-macosx14.0" \
  -import-objc-header Sources/Bridge.h \
  -framework SwiftUI -framework Combine -framework AppKit -framework Virtualization -lsqlite3 \
  -o .build/vmm-generate-gallery \
  Sources/LibraryModel.swift \
  Sources/Welcome.swift \
  Sources/QuickStart.swift \
  Sources/Guest.swift \
  Sources/GuestSession.swift \
  Sources/Install.swift \
  Sources/Shell.swift \
  .build/Backups_offscreen.swift \
  Sources/Updates.swift \
  .build/GlassComponents_offscreen.swift \
  Sources/SidePanel.swift \
  Sources/InspectorPanes.swift \
  Sources/ControlServer.swift \
  scripts/generate_gallery_assets.swift \
  target/release/libvirtual_machine_worker.a

.build/vmm-generate-gallery
