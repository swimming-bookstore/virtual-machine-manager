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

VMM_BACKUPS_SRC=.build/Backups_offscreen.swift \
VMM_GLASS_SRC=.build/GlassComponents_offscreen.swift \
  ./scripts/swiftc-vmm.sh -o .build/vmm-generate-gallery scripts/generate_gallery_assets.swift

.build/vmm-generate-gallery
