#!/bin/sh
# Build and run isolated macOS Swift integration tests (auto-isolated to temp VMM_DIR).
# Usage:
#   ./scripts/test-app.sh               # Compile and run .build/vmm-app-tests
#   ./scripts/test-app.sh --build-only  # Compile .build/vmm-app-tests without executing
set -eu
cd "$(dirname "$0")/.."

BUILD_ONLY=0
if [ "${1:-}" = "--build-only" ]; then
  BUILD_ONLY=1
  shift
fi

./scripts/swiftc-vmm.sh -o .build/vmm-app-tests tests/app_test.swift

if [ "$BUILD_ONLY" -eq 1 ]; then
  exit 0
fi

exec .build/vmm-app-tests "$@"
