#!/bin/sh
# Build and run isolated macOS SwiftUI visual snapshot regression tests.
# Usage:
#   ./scripts/test-ui-snapshots.sh               # Verify against golden PNGs in tests/__Snapshots__/
#   ./scripts/test-ui-snapshots.sh --record      # Re-record golden PNGs after approving docs/ui-spec.md
#   ./scripts/test-ui-snapshots.sh --build-only  # Compile without executing
set -eu
cd "$(dirname "$0")/.."

BUILD_ONLY=0
if [ "${1:-}" = "--build-only" ]; then
  BUILD_ONLY=1
  shift
fi

./scripts/swiftc-vmm.sh -o .build/vmm-ui-snapshots tests/ui_snapshots.swift

if [ "$BUILD_ONLY" -eq 1 ]; then
  exit 0
fi

exec .build/vmm-ui-snapshots "$@"
