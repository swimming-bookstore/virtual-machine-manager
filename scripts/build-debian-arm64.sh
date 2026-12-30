#!/usr/bin/env bash
# Build, boot-verify, sanitize, and package the preseeded Debian 13 (arm64) golden disk image
# using `virtual-machine-worker` + headless QEMU (AAVMF UEFI) on ARM64 Linux.
#
# Outputs in dist/:
#   dist/debian-13-arm64.tar.xz
#   dist/debian-13-arm64.tar.xz.sha256
#   dist/debian-13-arm64-manifest.json
#
# Environment overrides:
#   DIST_DIR               Output directory (default: dist)
#   QEMU_MEMORY_MB         Guest RAM in MiB during install/verify (default: 4096)
#   QEMU_SMP               Guest vCPU count (default: min(nproc, 4))
#   INSTALL_TIMEOUT_SECS   Max seconds for Phase 1 preseed install (default: 5400)
#   VERIFY_TIMEOUT_SECS    Max seconds for Phase 2 fresh-NVRAM SSH boot verify (default: 900)
set -euo pipefail

cd "$(dirname "$0")/.."
REPO_ROOT="$(pwd)"

HOST_ARCH="$(uname -m)"
if [ "$HOST_ARCH" != "aarch64" ] && [ "$HOST_ARCH" != "arm64" ]; then
  echo "error: scripts/build-debian-arm64.sh requires an arm64/aarch64 Linux host (got $HOST_ARCH)" >&2
  exit 1
fi

for cmd in cargo qemu-system-aarch64 ssh tar xz python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "error: required command '$cmd' is not installed" >&2
    exit 1
  fi
done

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  else
    shasum -a 256 "$1"
  fi
}

DIST_DIR="${DIST_DIR:-dist}"
QEMU_MEMORY_MB="${QEMU_MEMORY_MB:-4096}"
DETECTED_CORES="$(nproc 2>/dev/null || echo 4)"
if [ "$DETECTED_CORES" -gt 4 ]; then
  DEFAULT_SMP=4
else
  DEFAULT_SMP="$DETECTED_CORES"
fi
QEMU_SMP="${QEMU_SMP:-$DEFAULT_SMP}"
INSTALL_TIMEOUT_SECS="${INSTALL_TIMEOUT_SECS:-5400}"
VERIFY_TIMEOUT_SECS="${VERIFY_TIMEOUT_SECS:-900}"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/vmm-debian-arm64.XXXXXX")"
QEMU_PID=""
cleanup() {
  if [ -n "$QEMU_PID" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

resolve_aavmf_firmware() {
  local code_out="$1"
  local vars_template_out="$2"
  local found_code=""

  for candidate in \
    /usr/share/AAVMF/AAVMF_CODE.no-secboot.fd \
    /usr/share/AAVMF/AAVMF_CODE.fd \
    /usr/share/qemu-efi-aarch64/QEMU_EFI.fd; do
    if [ -f "$candidate" ]; then
      found_code="$candidate"
      break
    fi
  done

  if [ -z "$found_code" ]; then
    echo "error: AAVMF UEFI firmware not found (install qemu-efi-aarch64)" >&2
    exit 1
  fi

  cp "$found_code" "$code_out"
  truncate -s 64M "$code_out"

  if [ -f /usr/share/AAVMF/AAVMF_VARS.fd ]; then
    cp /usr/share/AAVMF/AAVMF_VARS.fd "$vars_template_out"
  else
    : > "$vars_template_out"
  fi
  truncate -s 64M "$vars_template_out"
}

AAVMF_CODE="$WORK_DIR/aavmf-code.fd"
AAVMF_VARS_TEMPLATE="$WORK_DIR/aavmf-vars-template.fd"
resolve_aavmf_firmware "$AAVMF_CODE" "$AAVMF_VARS_TEMPLATE"

if [ -e /dev/kvm ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  echo "==> KVM acceleration detected (/dev/kvm)"
  ACCEL_ARGS=(-accel kvm -cpu host)
else
  echo "==> /dev/kvm unavailable; using multi-threaded QEMU TCG (-accel tcg,thread=multi -cpu max)"
  ACCEL_ARGS=(-accel tcg,thread=multi -cpu max)
fi

echo "==> [1/4] Building virtual-machine-worker and preparing verified Debian 13 arm64 preseed media..."
cargo build --release --bin virtual-machine-worker
WORKER="$REPO_ROOT/target/release/virtual-machine-worker"

"$WORKER" download --dir "$WORK_DIR"

BOOT_ISO="$WORK_DIR/installer/boot.iso"
PRESEED_IMG="$WORK_DIR/installer/preseed.img"
DISK_IMG="$WORK_DIR/snapshots/debian/disk.img"
CIDATA_IMG="$WORK_DIR/snapshots/debian/cidata.img"
SSH_KEY="$WORK_DIR/ssh/id_ed25519"
CACHE_MANIFEST="$WORK_DIR/cache/manifest.json"

for required in "$BOOT_ISO" "$PRESEED_IMG" "$DISK_IMG" "$CIDATA_IMG" "$SSH_KEY" "$CACHE_MANIFEST"; do
  if [ ! -f "$required" ]; then
    echo "error: expected prepared file missing: $required" >&2
    exit 1
  fi
done

DEBIAN_VERSION="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$CACHE_MANIFEST")"
ISO_NAME="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["file"])' "$CACHE_MANIFEST")"
ISO_SHA512="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["sha512"])' "$CACHE_MANIFEST")"
echo "==> Verified Debian installer: $ISO_NAME (version $DEBIAN_VERSION)"

echo "==> [2/4] Booting unattended Debian 13 arm64 preseed installer in QEMU..."
VARS_INSTALL="$WORK_DIR/vars-install.fd"
cp "$AAVMF_VARS_TEMPLATE" "$VARS_INSTALL"
INSTALL_SERIAL_LOG="$WORK_DIR/install-serial.log"

# Attach virtio-gpu-pci (-display none) and omit any USB keyboard so debian-installer runs on tty0
# identically to Apple's Virtualization.framework (`Sources/Guest.swift`).
qemu-system-aarch64 \
  -M virt \
  "${ACCEL_ARGS[@]}" \
  -smp "$QEMU_SMP" \
  -m "$QEMU_MEMORY_MB" \
  -drive "if=pflash,format=raw,unit=0,file=$AAVMF_CODE,readonly=on" \
  -drive "if=pflash,format=raw,unit=1,file=$VARS_INSTALL" \
  -device virtio-gpu-pci \
  -display none \
  -serial "file:$INSTALL_SERIAL_LOG" \
  -device virtio-rng-pci \
  -netdev user,id=net0 \
  -device virtio-net-pci,netdev=net0 \
  -device qemu-xhci,id=xhci \
  -drive "if=none,id=bootiso,file=$BOOT_ISO,format=raw,readonly=on" \
  -device usb-storage,bus=xhci.0,drive=bootiso,bootindex=0 \
  -drive "if=none,id=preseed,file=$PRESEED_IMG,format=raw,readonly=on" \
  -device usb-storage,bus=xhci.0,drive=preseed \
  -drive "if=none,id=hd0,file=$DISK_IMG,format=raw,discard=unmap,detect-zeroes=unmap" \
  -device virtio-blk-pci,drive=hd0,bootindex=1 \
  -no-reboot &
QEMU_PID=$!

START_TS="$(date +%s)"
LAST_LOG_TS=0
while kill -0 "$QEMU_PID" 2>/dev/null; do
  NOW_TS="$(date +%s)"
  ELAPSED=$((NOW_TS - START_TS))
  if [ "$ELAPSED" -ge "$INSTALL_TIMEOUT_SECS" ]; then
    echo "error: Debian preseed installation timed out after ${ELAPSED}s" >&2
    tail -n 120 "$INSTALL_SERIAL_LOG" >&2 || true
    exit 1
  fi
  if [ $((NOW_TS - LAST_LOG_TS)) -ge 30 ]; then
    ALLOC_SIZE="$(du -h "$DISK_IMG" | awk '{print $1}')"
    echo "    [install ${ELAPSED}s] disk.img allocated: ${ALLOC_SIZE}"
    LAST_LOG_TS="$NOW_TS"
  fi
  sleep 10
done

if ! wait "$QEMU_PID"; then
  echo "error: QEMU installer exited with non-zero status" >&2
  tail -n 120 "$INSTALL_SERIAL_LOG" >&2 || true
  exit 1
fi
QEMU_PID=""

check_disk_installed() {
  local status_json
  status_json="$("$WORKER" status --dir "$WORK_DIR" --disk "$DISK_IMG")"
  python3 -c 'import json, sys; d = json.loads(sys.argv[1]); sys.exit(0 if d.get("installed") is True else 1)' "$status_json"
}

if ! check_disk_installed; then
  echo "error: installer exited before writing an installed partition table to disk.img" >&2
  tail -n 120 "$INSTALL_SERIAL_LOG" >&2 || true
  exit 1
fi

echo "==> Injecting ephemeral verification SSH key via offline ext4 patcher (prepare_boot)..."
"$WORKER" status --dir "$WORK_DIR" --disk "$DISK_IMG" --prepare >/dev/null

echo "==> [3/4] Booting installed disk with a blank UEFI variable store to verify EFI fallback & sanitize..."
VARS_VERIFY="$WORK_DIR/vars-verify.fd"
cp "$AAVMF_VARS_TEMPLATE" "$VARS_VERIFY"
VERIFY_SERIAL_LOG="$WORK_DIR/verify-serial.log"
SSH_PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"

qemu-system-aarch64 \
  -M virt \
  "${ACCEL_ARGS[@]}" \
  -smp "$QEMU_SMP" \
  -m "$QEMU_MEMORY_MB" \
  -drive "if=pflash,format=raw,unit=0,file=$AAVMF_CODE,readonly=on" \
  -drive "if=pflash,format=raw,unit=1,file=$VARS_VERIFY" \
  -device virtio-gpu-pci \
  -display none \
  -serial "file:$VERIFY_SERIAL_LOG" \
  -device virtio-rng-pci \
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  -device virtio-net-pci,netdev=net0 \
  -drive "if=none,id=hd0,file=$DISK_IMG,format=raw,discard=unmap,detect-zeroes=unmap" \
  -device virtio-blk-pci,drive=hd0,bootindex=0 \
  -drive "if=none,id=cidata,file=$CIDATA_IMG,format=raw,readonly=on" \
  -device virtio-blk-pci,drive=cidata &
QEMU_PID=$!

SSH_OPTS=(
  -i "$SSH_KEY"
  -p "$SSH_PORT"
  -o BatchMode=yes
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=10
  -o ConnectionAttempts=1
  -o IdentitiesOnly=yes
  -o LogLevel=ERROR
)

VERIFY_START_TS="$(date +%s)"
SSH_READY=0
while kill -0 "$QEMU_PID" 2>/dev/null; do
  NOW_TS="$(date +%s)"
  ELAPSED=$((NOW_TS - VERIFY_START_TS))
  if [ "$ELAPSED" -ge "$VERIFY_TIMEOUT_SECS" ]; then
    echo "error: timed out waiting for SSH login after ${ELAPSED}s" >&2
    tail -n 120 "$VERIFY_SERIAL_LOG" >&2 || true
    exit 1
  fi
  if ssh "${SSH_OPTS[@]}" debian@127.0.0.1 "true" >/dev/null 2>&1; then
    SSH_READY=1
    echo "    [verify ${ELAPSED}s] SSH login succeeded on blank-NVRAM boot"
    break
  fi
  sleep 5
done

if [ "$SSH_READY" -ne 1 ]; then
  echo "error: QEMU stopped before SSH verification succeeded" >&2
  tail -n 120 "$VERIFY_SERIAL_LOG" >&2 || true
  exit 1
fi

GUEST_KERNEL="$(ssh "${SSH_OPTS[@]}" debian@127.0.0.1 'uname -r')"
echo "    Booted guest kernel: $GUEST_KERNEL"

# Verify required packages + removable UEFI bootloader, install first-boot SSH host-key generator,
# and scrub build-time keys/logs/machine-id so every user gets unique host keys & clean cloud-init state.
ssh "${SSH_OPTS[@]}" debian@127.0.0.1 '
  set -eu
  test -f /boot/efi/EFI/BOOT/BOOTAA64.EFI
  dpkg -s linux-image-arm64-16k openssh-server cloud-init spice-vdagent xfce4-session >/dev/null

  sudo mkdir -p /etc/systemd/system/ssh.service.d
  printf "[Service]\nExecStartPre=/usr/bin/ssh-keygen -A\n" | sudo tee /etc/systemd/system/ssh.service.d/10-vmm-keygen.conf >/dev/null
  sudo systemctl daemon-reload

  sudo apt-get clean
  sudo rm -f /home/debian/.ssh/authorized_keys /root/.ssh/authorized_keys
  sudo rm -f /etc/ssh/ssh_host_*
  sudo rm -f /etc/ssh/sshd_config.d/99-vmm.conf
  sudo rm -f /etc/systemd/system/vmm-vsock-shell.service /etc/systemd/system/multi-user.target.wants/vmm-vsock-shell.service
  sudo rm -f /usr/local/libexec/vmm-vsock-shell
  sudo cloud-init clean --logs --machine-id
  sudo rm -rf /var/lib/cloud/*
  sudo rm -rf /var/log/installer /var/log/journal/* /tmp/* /var/tmp/*
  sudo rm -f /home/debian/.bash_history /root/.bash_history
  sudo fstrim -av || true
  sync
'

# Trigger clean guest shutdown and wait for QEMU to flush and exit cleanly.
ssh "${SSH_OPTS[@]}" debian@127.0.0.1 'sudo systemctl poweroff || sudo poweroff' >/dev/null 2>&1 || true

SHUTDOWN_START_TS="$(date +%s)"
while kill -0 "$QEMU_PID" 2>/dev/null; do
  if [ $(($(date +%s) - SHUTDOWN_START_TS)) -ge 180 ]; then
    echo "error: guest did not finish shutting down within 180s" >&2
    exit 1
  fi
  sleep 2
done
wait "$QEMU_PID"
QEMU_PID=""

if ! check_disk_installed; then
  echo "error: sanitized disk.img failed offline partition verification" >&2
  exit 1
fi

echo "==> [4/4] Packaging sparse disk.img into $DIST_DIR/debian-13-arm64.tar.xz..."
mkdir -p "$DIST_DIR"
ARCHIVE_NAME="debian-13-arm64.tar.xz"
MANIFEST_NAME="debian-13-arm64-manifest.json"
rm -f "$DIST_DIR/$ARCHIVE_NAME" "$DIST_DIR/$ARCHIVE_NAME.sha256" "$DIST_DIR/$MANIFEST_NAME"

STAGE_DIR="$WORK_DIR/package"
mkdir -p "$STAGE_DIR"
cp --sparse=always "$DISK_IMG" "$STAGE_DIR/disk.img"

DISK_LOGICAL_BYTES="$(stat -c '%s' "$STAGE_DIR/disk.img")"
BUILD_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
GIT_COMMIT="$(git rev-parse HEAD 2>/dev/null || echo "unknown")"

python3 - "$STAGE_DIR/manifest.json" "$DEBIAN_VERSION" "$ISO_NAME" "$ISO_SHA512" "$GUEST_KERNEL" "$DISK_LOGICAL_BYTES" "$BUILD_UTC" "$GIT_COMMIT" <<'PY'
import json, sys

dest, version, iso_name, iso_sha512, kernel, disk_bytes, built_at, commit = sys.argv[1:]
doc = {
    "os": "debian",
    "version": version,
    "arch": "arm64",
    "kernel": kernel,
    "installer": {
        "file": iso_name,
        "sha512": iso_sha512,
        "signature": "verified:SHA512SUMS.sign",
    },
    "disk": {
        "file": "disk.img",
        "format": "raw-sparse",
        "logicalBytes": int(disk_bytes),
        "efiFallback": "EFI/BOOT/BOOTAA64.EFI",
    },
    "builtAt": built_at,
    "commit": commit,
}
with open(dest, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
PY

cp "$STAGE_DIR/manifest.json" "$DIST_DIR/$MANIFEST_NAME"

tar -C "$STAGE_DIR" --format=pax --sparse -cf - disk.img manifest.json \
  | xz -T0 -6 > "$DIST_DIR/$ARCHIVE_NAME"

ARCHIVE_BYTES="$(stat -c '%s' "$DIST_DIR/$ARCHIVE_NAME")"
# GitHub Releases enforces a strict 2 GiB (2,147,483,648 bytes) per-asset limit.
MAX_GITHUB_RELEASE_BYTES=2100000000
if [ "$ARCHIVE_BYTES" -ge "$MAX_GITHUB_RELEASE_BYTES" ]; then
  echo "error: $ARCHIVE_NAME is $ARCHIVE_BYTES bytes, exceeding GitHub Releases' 2 GiB limit" >&2
  exit 1
fi

(
  cd "$DIST_DIR"
  sha256_file "$ARCHIVE_NAME" > "$ARCHIVE_NAME.sha256"
)

ARCHIVE_SHA256="$(awk '{print $1}' "$DIST_DIR/$ARCHIVE_NAME.sha256")"
python3 - "$DIST_DIR/$MANIFEST_NAME" "$ARCHIVE_NAME" "$ARCHIVE_BYTES" "$ARCHIVE_SHA256" <<'PY'
import json, sys

path, archive_name, archive_bytes, archive_sha256 = sys.argv[1:]
with open(path, "r", encoding="utf-8") as f:
    doc = json.load(f)
doc["archive"] = {
    "file": archive_name,
    "bytes": int(archive_bytes),
    "sha256": archive_sha256,
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(doc, f, indent=2)
    f.write("\n")
PY

echo "==> Successfully built preseeded Debian $DEBIAN_VERSION (arm64) release artifacts:"
ls -lh "$DIST_DIR/$ARCHIVE_NAME" "$DIST_DIR/$MANIFEST_NAME"
cat "$DIST_DIR/$ARCHIVE_NAME.sha256"
