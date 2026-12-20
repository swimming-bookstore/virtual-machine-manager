#!/bin/sh
# Shared built-in plugin shim: dispatches `$(basename "$0")` to `virtual-machine-worker builtin <id>`.
set -eu
PLUGIN_ID="$(basename -- "$0")"
SELF_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PLUGIN_DIR="$(dirname "$SELF_DIR")"
REPO_ROOT="$(CDPATH= cd -- "$PLUGIN_DIR/../.." 2>/dev/null && pwd || true)"

for candidate in \
  "$PLUGIN_DIR/../../../MacOS/virtual-machine-worker" \
  "${REPO_ROOT:+$REPO_ROOT/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker}" \
  "${REPO_ROOT:+$REPO_ROOT/target/release/virtual-machine-worker}" \
  "${REPO_ROOT:+$REPO_ROOT/target/debug/virtual-machine-worker}" \
  "/Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker"
do
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    exec "$candidate" builtin "$PLUGIN_ID" "$@"
  fi
done

if command -v virtual-machine-worker >/dev/null 2>&1; then
  exec virtual-machine-worker builtin "$PLUGIN_ID" "$@"
fi

echo "virtual-machine-worker binary not found. Run ./build-macos.sh or cargo build --release." >&2
exit 1
