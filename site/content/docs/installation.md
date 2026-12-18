+++
title = "Installation & Quick Start"
description = "Install Virtual Machine Manager on Apple Silicon or Intel Macs, cryptographically verify Debian 13 with OpenPGP, and seal your reusable APFS golden snapshot."
weight = 10

[extra]
category = "Getting Started"
+++

## System Requirements

- **Operating System:** macOS 14.0 (Sonoma), macOS 15 (Sequoia), or macOS 26 (Tahoe) with native Liquid Glass controls
- **Architecture:** Apple Silicon (`arm64` — M1/M2/M3/M4) and Intel (`x86_64`) Macs supporting `Virtualization.framework`
- **Filesystem:** APFS (standard on all modern macOS volumes; enables `~10ms` copy-on-write `clonefile(2)` VM cloning)
- **Disk Space:** ~3.5 GB for the base OpenPGP-verified Debian 13 golden snapshot; subsequent VM clones share base blocks and only consume delta writes

---

## Install Virtual Machine Manager

### Option 1: One-Line Installer (Recommended)

Downloads the latest architecture-matched release archive (`arm64` or `x86_64`), verifies its published `.sha256` digest, and installs `virtual-machine-manager.app` into `/Applications`:

```bash
curl -fsSL https://vmm.whs.hk/install.sh | bash
```

To install into `~/Applications` without root permissions or pin a specific version:

```bash
curl -fsSL https://vmm.whs.hk/install.sh | bash -s -- --user --version 0.1.0
```

### Option 2: Pre-Built `.dmg` Release

1. Download **`Virtual-Machine-Manager-<version>-arm64.dmg`** (Apple Silicon) or **`Virtual-Machine-Manager-<version>-x86_64.dmg`** (Intel) from [GitHub Releases](https://github.com/swimming-bookstore/virtual-machine-manager/releases).
2. Open the `.dmg` and drag **`virtual-machine-manager.app`** into `/Applications`.
3. Launch **Virtual Machine Manager** from `/Applications` or Spotlight.

<div class="callout tip">
<div class="callout-title">Unsigned / Ad-Hoc Signed Builds on macOS Gatekeeper</div>

If you build locally or download an ad-hoc signed bundle that has not been notarized with an Apple Developer ID certificate, clear the quarantine attribute once before opening:

```bash
xattr -dr com.apple.quarantine /Applications/virtual-machine-manager.app
```

</div>

### Option 3: Homebrew Cask

Installs both the macOS app bundle and links the `virtual-machine-worker` CLI/MCP binary into your `PATH`:

```bash
brew install --cask swimming-bookstore/tap/virtual-machine-manager
```

### Option 4: Build from Source

Requires **Xcode Command Line Tools** (`xcode-select --install`) and a **Rust stable toolchain** ([rustup.rs](https://rustup.rs)):

```bash
git clone https://github.com/swimming-bookstore/virtual-machine-manager.git
cd virtual-machine-manager
./build-macos.sh
open virtual-machine-manager.app
```

`./build-macos.sh` performs four steps automatically:
1. Compiles the release Rust static library (`libvirtual_machine_worker.a`), the `virtual-machine-worker` CLI/MCP binary, and bundled plugins (`vmm-memory`).
2. Compiles all SwiftUI/AppKit sources under `Sources/` with `-warnings-as-errors`.
3. Generates `AppIcon.icns` and bundles resources into `virtual-machine-manager.app`.
4. Signs the bundle with `com.apple.security.virtualization` entitlements.

---

## First-Run Quick Start (Sealing the Golden Snapshot)

Before you or an AI agent can clone virtual machines in `~10ms`, run **Quick Start** once to build your local golden Debian 13 snapshot:

1. Launch **`virtual-machine-manager.app`**.
2. Click **Quick Start** on the welcome screen.
3. The bundled Rust engine downloads the official **Debian 13 (Trixie)** netinst image matching your Mac's CPU architecture (`arm64` on Apple Silicon, `amd64` on Intel) and cryptographically verifies `SHA512SUMS.sign` against Debian's official OpenPGP release keyring (`src/verify.rs`). **A missing or invalid signature aborts installation immediately.**
4. An automated preseed installation provisions:
   - **XFCE Desktop Environment** + LightDM graphical login (`1280×800` framebuffer + `AT-SPI2` accessibility bus enabled)
   - Default user **`debian`** (password: `debian`, passwordless `sudo`)
   - **OpenSSH server** pre-authorized with a freshly generated host `ed25519` keypair
   - Essential tools (`python3`, `git`, `curl`, `borgbackup`, `borgmatic`, `cloud-init`, `serial-getty@hvc0`)
5. Once complete, Virtual Machine Manager seals an immutable **golden snapshot** on APFS. Every future VM—created from the UI, CLI, or MCP—clones from that golden image in **~10 milliseconds**.

---

## Data Directory Layout on macOS

All VM disks, SSH keys, golden snapshots, and per-VM agent memories live cleanly inside a single standard macOS Application Support directory:

```text
~/Library/Application Support/virtual-machine-manager/
├── ssh/
│   ├── id_ed25519              # Auto-generated host private key for passwordless guest SSH
│   └── id_ed25519.pub          # Injected into every VM's /home/debian/.ssh/authorized_keys
├── snapshot/
│   └── disk.img                # Immutable OpenPGP-verified Debian 13 golden base image
├── plugins/                    # Optional user-installed VMM plugins
└── machines/
    └── My Debian Anki/
        ├── disk.img            # APFS copy-on-write clone (shares base blocks with snapshot)
        ├── hardware.json       # CPU core count & RAM GiB configuration
        ├── shares.json         # VirtioFS host-to-guest directory mounts
        ├── plugins.json        # Per-VM plugin enable/disable overrides
        ├── backup.json         # Borg repository passphrase & path metadata
        └── memory/             # Per-VM agent memory (SOUL.md, MEMORY.md, skills/, memory.sqlite)
```
