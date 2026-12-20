#!/usr/bin/env bash
# Virtual Machine Manager — One-line macOS installer (https://vmm.whs.hk/install.sh)
# Usage:
#   curl -fsSL https://vmm.whs.hk/install.sh | bash
#   curl -fsSL https://vmm.whs.hk/install.sh | bash -s -- --version 0.1.0

set -euo pipefail

REPO="swimming-bookstore/virtual-machine-manager"
APP_NAME="virtual-machine-manager.app"
VERSION=""
INSTALL_DIR="/Applications"

bold="\033[1m"
dim="\033[2m"
green="\033[32m"
yellow="\033[33m"
red="\033[31m"
reset="\033[0m"

info()  { printf "${bold}==>${reset} %s\n" "$*"; }
ok()    { printf "${green}✓${reset} %s\n" "$*"; }
warn()  { printf "${yellow}!${reset} %s\n" "$*" >&2; }
err()   { printf "${red}error:${reset} %s\n" "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --version)
      [ $# -ge 2 ] || err "--version requires a value (e.g. 0.1.0)"
      VERSION="${2#v}"
      shift 2
      ;;
    --user)
      INSTALL_DIR="$HOME/Applications"
      shift
      ;;
    -h|--help)
      cat <<EOF
Virtual Machine Manager Installer (https://vmm.whs.hk)

Options:
  --version <ver>   Install a specific release version (default: latest)
  --user            Install into ~/Applications instead of /Applications
  -h, --help        Show this help message
EOF
      exit 0
      ;;
    *)
      err "Unknown option: $1"
      ;;
  esac
done

# 1. Verify macOS 14+ and detect architecture
if [ "$(uname -s)" != "Darwin" ]; then
  err "Virtual Machine Manager requires macOS 14.0 (Sonoma) or newer (built on Apple Virtualization.framework)."
fi

MACOS_MAJOR="$(sw_vers -productVersion | cut -d. -f1)"
if [ "${MACOS_MAJOR:-0}" -lt 14 ]; then
  err "macOS 14.0+ is required (detected macOS $(sw_vers -productVersion))."
fi

RAW_ARCH="$(uname -m)"
case "$RAW_ARCH" in
  arm64|aarch64) ARCH="arm64" ;;
  x86_64)        ARCH="x86_64" ;;
  *)             err "Unsupported Mac architecture: $RAW_ARCH" ;;
esac

# 2. Resolve release tag from GitHub API when --version is omitted
if [ -z "$VERSION" ]; then
  info "Checking latest release for macOS ($ARCH)..."
  RELEASE_JSON="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null || true)"
  TAG="$(printf '%s' "$RELEASE_JSON" | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)"
  if [ -z "$TAG" ]; then
    warn "No pre-built GitHub Release found yet at https://github.com/${REPO}/releases"
    printf "\nBuild from source in 30 seconds instead:\n"
    printf "  git clone https://github.com/%s.git\n" "$REPO"
    printf "  cd virtual-machine-manager && ./build-macos.sh && open %s\n\n" "$APP_NAME"
    exit 1
  fi
  VERSION="${TAG#v}"
else
  TAG="v${VERSION}"
fi

ZIP_NAME="Virtual-Machine-Manager-${VERSION}-${ARCH}.app.zip"
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
ZIP_URL="${BASE_URL}/${ZIP_NAME}"
SHA_URL="${ZIP_URL}.sha256"

TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

info "Downloading Virtual Machine Manager v${VERSION} (${ARCH})..."
curl -fL --progress-bar "$ZIP_URL" -o "${TMP_DIR}/${ZIP_NAME}"

# 3. Verify SHA-256 checksum (fail closed if missing or mismatched)
if ! curl -fsSL "$SHA_URL" -o "${TMP_DIR}/${ZIP_NAME}.sha256"; then
  err "Failed to download SHA-256 checksum from ${SHA_URL} (aborting unverified install)."
fi
EXPECTED_SHA="$(awk '{print tolower($1)}' "${TMP_DIR}/${ZIP_NAME}.sha256")"
ACTUAL_SHA="$(shasum -a 256 "${TMP_DIR}/${ZIP_NAME}" | awk '{print tolower($1)}')"
if [[ ! "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]]; then
  err "Invalid SHA-256 checksum file at ${SHA_URL}."
fi
if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
  err "SHA-256 checksum mismatch! Expected ${EXPECTED_SHA}, got ${ACTUAL_SHA}."
fi
ok "Verified SHA-256 checksum (${ACTUAL_SHA:0:12}…)"

# 4. Extract and install into /Applications (or ~/Applications if unwritable)
info "Extracting ${APP_NAME}..."
ditto -x -k "${TMP_DIR}/${ZIP_NAME}" "${TMP_DIR}/extracted"

if [ ! -d "${TMP_DIR}/extracted/${APP_NAME}" ]; then
  err "Archive did not contain ${APP_NAME}."
fi

if [ ! -w "$INSTALL_DIR" ]; then
  INSTALL_DIR="$HOME/Applications"
  mkdir -p "$INSTALL_DIR"
fi

DEST="${INSTALL_DIR}/${APP_NAME}"
if pgrep -x "virtual-machine-manager" >/dev/null 2>&1; then
  err "Virtual Machine Manager is currently running. Quit the app first so running VMs can pause cleanly, then re-run this installer."
fi
if [ -d "$DEST" ]; then
  info "Replacing existing installation at ${DEST}..."
  rm -rf "$DEST"
fi

mv "${TMP_DIR}/extracted/${APP_NAME}" "$DEST"
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

WORKER_BIN="${DEST}/Contents/MacOS/virtual-machine-worker"
ok "Installed Virtual Machine Manager to ${DEST}"

printf "\n${bold}Next steps:${reset}\n"
printf "  1. Launch & seal your Debian 13 golden snapshot:\n"
printf "     ${dim}open \"%s\"${reset}\n\n" "$DEST"
printf "  2. Connect Claude Code / Cursor / Claude Desktop over MCP:\n"
printf "     ${dim}claude mcp add virtual-machine-manager -- \"%s\" mcp${reset}\n\n" "$WORKER_BIN"
