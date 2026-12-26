#!/bin/sh
# Canonical Swift compiler wrapper for Virtual Machine Manager app, tests, and asset tools.
# Centralizes flags, frameworks, Rust staticlib lookup, and automatic discovery of Sources/*.swift.
#
# Usage:
#   ./scripts/swiftc-vmm.sh [extra swiftc flags & entrypoint files...]
#
# Optional overrides (used by offscreen gallery rasterization):
#   VMM_STATICLIB=path/to/libvirtual_machine_worker.a
#   VMM_BACKUPS_SRC=.build/Backups_offscreen.swift
#   VMM_GLASS_SRC=.build/GlassComponents_offscreen.swift
set -eu
cd "$(dirname "$0")/.."

export MACOSX_DEPLOYMENT_TARGET=14.0

STATICLIB="${VMM_STATICLIB:-}"
if [ -z "$STATICLIB" ]; then
  for profile in release debug; do
    if [ -f "target/$profile/libvirtual_machine_worker.a" ]; then
      STATICLIB="target/$profile/libvirtual_machine_worker.a"
      break
    fi
  done
fi
if [ -z "$STATICLIB" ] || [ ! -f "$STATICLIB" ]; then
  echo "libvirtual_machine_worker.a not found. Run: cargo build --release" >&2
  exit 1
fi

BACKUPS_SRC="${VMM_BACKUPS_SRC:-Sources/Backups.swift}"
GLASS_SRC="${VMM_GLASS_SRC:-Sources/GlassComponents.swift}"

mkdir -p .build target/swift-module-cache target/swift-pch

set -- \
  -warnings-as-errors -disable-sandbox \
  -module-cache-path target/swift-module-cache \
  -pch-output-dir target/swift-pch \
  -target "$(uname -m)-apple-macosx14.0" \
  -import-objc-header Sources/Bridge.h \
  -framework SwiftUI \
  -framework Combine \
  -framework AppKit \
  -framework Virtualization \
  -lsqlite3 \
  "$@"

# Discover all library Swift files in Sources/ (App.swift is passed by callers when building the app).
for f in Sources/*.swift; do
  case "$f" in
    Sources/App.swift) continue ;;
    Sources/Backups.swift) set -- "$@" "$BACKUPS_SRC" ;;
    Sources/GlassComponents.swift) set -- "$@" "$GLASS_SRC" ;;
    *) set -- "$@" "$f" ;;
  esac
done

exec swiftc "$@" "$STATICLIB"
