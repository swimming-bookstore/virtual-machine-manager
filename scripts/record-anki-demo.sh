#!/bin/sh
# Record a window-only demo video of installing Anki 26.09.5, downloading & importing
# Kaishi 1.5k (https://ankiweb.net/shared/info/1196762551) inside a Debian 13 VM,
# and studying the first card in Virtual Machine Manager.
set -eu

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$REPO_DIR/anki-demo.mp4}"
WORKER="$REPO_DIR/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker"
SSH_KEY="$HOME/Library/Application Support/virtual-machine-manager/ssh/id_ed25519"
BUILD_DIR="/tmp/vmm-anki-demo-build"

if [ ! -x "$WORKER" ]; then
  echo "App not built. Run: cargo build --release && ./build-macos.sh" >&2
  exit 1
fi

mkdir -p "$BUILD_DIR"
echo "Compiling Anki demo recorder..."
swiftc -disable-sandbox -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  -module-cache-path /tmp/swift-module-cache \
  -framework AppKit -framework CoreGraphics -framework ScreenCaptureKit \
  -framework AVFoundation -framework ApplicationServices \
  "$REPO_DIR/scripts/anki_demo_recorder.swift" -o "$BUILD_DIR/anki_demo_recorder"

echo "Preparing fresh 16 GB 'My Debian Anki' VM..."
printf '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"virtual_machine_control","arguments":{"vm":"My Debian Anki","action":"delete"}}}\n' | "$WORKER" mcp >/dev/null 2>&1 || true

CREATE_JSON="$(printf '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"virtual_machine_create","arguments":{"name":"My Debian Anki","cpu":4,"memoryGB":4,"diskGB":16,"start":true,"waitForSsh":true}}}\n' | "$WORKER" mcp)"
VM_IP="$(printf '%s' "$CREATE_JSON" | python3 -c 'import sys, json; r=json.load(sys.stdin); d=json.loads(r["result"]["content"][0]["text"]); print(d["ip"])')"
echo "My Debian Anki is up at $VM_IP; waiting for cloud-init disk expansion..."
ssh -i "$SSH_KEY" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  "debian@$VM_IP" 'cloud-init status --wait >/dev/null 2>&1 || true'

echo "Recording demo video -> $OUT"
"$BUILD_DIR/anki_demo_recorder" "$VM_IP" "$SSH_KEY" "$WORKER" "$OUT"

echo "Configuring SQLite-safe Anki backup for 'My Debian Anki'..."
printf '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"virtual_machine_backup","arguments":{"action":"configure","vm":"My Debian Anki","app":"Anki","paths":["~/.local/share/Anki2"],"keep":10}}}\n' | "$WORKER" mcp >/dev/null

rm -rf "$BUILD_DIR"
echo "Anki demo video ready: $OUT"
