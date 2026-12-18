+++
title = "Worker CLI & Architecture"
description = "Complete virtual-machine-worker CLI subcommand reference, SwiftUI + Virtualization.framework + Rust FFI architecture, and isolated test suites."
weight = 90

[extra]
category = "System & Reference"
+++

## System Architecture

Virtual Machine Manager pairs a **native SwiftUI / AppKit** frontend (`Sources/*.swift`) running Apple's `Virtualization.framework` with a **Rust** systems engine (`src/*.rs`) compiled simultaneously into:
1. **`libvirtual_machine_worker.a`** — Linked directly into `virtual-machine-manager.app` via C-FFI (`Sources/Bridge.h`) for zero-IPC latency inside the GUI.
2. **`virtual-machine-worker`** — A standalone CLI and MCP `stdio` server bundled at `Contents/MacOS/virtual-machine-worker` that communicates with running VMs over the local control socket, SSH, VirtIO serial console, and `AT-SPI2`.

### Repository Module Map

| Path | Responsibility |
| :--- | :--- |
| `Sources/Welcome.swift`, `QuickStart.swift` | Multi-window Liquid Glass browser tabs, New Tab launcher, and first-run Quick Start wizard. |
| `Sources/Guest.swift`, `Install.swift` | `VZVirtualMachine` lifecycle, VirtioFS/network/console device configuration, and hardware settings. |
| `Sources/SidePanel.swift`, `Shell.swift`, `Backups.swift`, `Updates.swift` | Right-hand Inspector (`⌥⌘I`), interactive VT terminal, Borg backup UI, `apt` updates, and Memory toggle. |
| `Sources/ControlServer.swift`, `Bridge.h` | Local control socket allowing headless MCP calls and live GUI tabs to coordinate VM state cleanly. |
| `src/verify.rs`, `preseed.rs`, `seed.rs`, `snapshot.rs` | Cryptographic OpenPGP Debian 13 installer verification, preseed automation, `cloud-init`, and APFS `clonefile(2)` cloning. |
| `src/mcp.rs`, `plugin.rs` | JSON-RPC 2.0 MCP stdio server, session memory auto-bootstrap, and external plugin host. |
| `src/gui.rs` | Semantic `AT-SPI2` Linux desktop tree inspection, automatic scroll-into-view, X11 window control, and PNG capture. |
| `src/backup.rs`, `backup_schema.rs` | Borg + borgmatic YAML generation, SQLite WAL checkpointing, encrypted archive creation, validation, and restore. |
| `src/ssh.rs`, `shell.rs`, `vt.rs`, `console.rs` | Embedded SSH client, PTY session multiplexer, VT100/xterm emulator, and `/dev/hvc0` VirtIO serial stream. |
| `plugins/vmm-memory/` | Bundled per-VM maintenance memory plugin (`SOUL.md`, `MEMORY.md`, `skills/*.md`, SQLite WAL + FTS5 BM25). |

---

## `virtual-machine-worker` CLI Reference

Alias or add the bundled worker binary to your shell `PATH` for convenient CLI scripting:

```bash
export PATH="/Applications/virtual-machine-manager.app/Contents/MacOS:$PATH"
```

### Core Subcommands

| Subcommand | Usage & Description |
| :--- | :--- |
| `mcp` | `virtual-machine-worker mcp [--dir <VMM_DIR>]` — Start the Model Context Protocol stdio server (including all enabled plugins). |
| `status` | `virtual-machine-worker status [--dir <VMM_DIR>] [--disk <DISK>]` — Print JSON status of `snapshotReady` and all machines (or a single guest disk). |
| `download` | `virtual-machine-worker download [--dir <VMM_DIR>] [--rebuild]` — Download the official Debian 13 installer and verify `SHA512SUMS.sign` against Debian's OpenPGP keyring. |
| `snapshot` | `virtual-machine-worker snapshot [--dir <VMM_DIR>]` — Seal a finished base installation into the reusable golden snapshot. |
| `clone` | `virtual-machine-worker clone [--name "My VM"] [--from "Source VM"]` — Clone a new VM in `~10ms` from the golden snapshot or fork an existing VM (`--from`). |
| `rename` | `virtual-machine-worker rename --disk <DISK> --name "New Name"` — Rename a VM folder and notify lifecycle plugins. |
| `delete` | `virtual-machine-worker delete --disk <DISK>` — Remove a cloned VM directory (never deletes the golden snapshot). |
| `ip` | `virtual-machine-worker ip --disk <DISK>` — Resolve a running guest's IPv4 address from DHCP leases / ARP and check SSH port 22. |
| `ssh` | `virtual-machine-worker ssh --disk <DISK>` — Probe SSH authentication readiness for a guest disk. |
| `ssh-command` | `virtual-machine-worker ssh-command --disk <DISK> [--launcher]` — Print an isolated SSH command line (or write an executable `.command` launcher). |
| `shell` | `virtual-machine-worker shell --disk <DISK> [--cols 120 --rows 36]` — Open an interactive SSH PTY session over JSON lines. |
| `hardware` | `virtual-machine-worker hardware --disk <DISK> [--cpu 4 --memory-gb 8]` — Inspect or update virtual CPU cores and RAM GiB alongside `disk.img`. |
| `disk` | `virtual-machine-worker disk --disk <DISK> [--gb 32]` — Inspect or expand guest disk image capacity in GiB. |
| `pause` / `unpause` | `virtual-machine-worker pause --disk <DISK>` — Record or clear saved pause-state metadata beside `disk.img`. |
| `plugin` | `virtual-machine-worker plugin <list\|enable\|disable\|install\|uninstall\|run>` — Manage global and per-VM (`--vm <NAME>`) plugins. |

---

## Building, Testing & Packaging

<div class="callout important">
<div class="callout-title">Isolated Test Data Safety</div>

All automated tests in Virtual Machine Manager isolate `VMM_DIR` inside temporary directories under `/tmp` / `NSTemporaryDirectory()` and **never** modify real user VMs in `~/Library/Application Support/virtual-machine-manager`.

</div>

### 1. Build the Release macOS App Bundle

```bash
./build-macos.sh
```

### 2. Run Rust Unit & Integration Tests

```bash
cargo test
```

### 3. Run Isolated UI Visual Snapshot Tests

```bash
./scripts/test-ui-snapshots.sh
```

### 4. Package a Distributable `.dmg` & Notarize

```bash
# Local unsigned / ad-hoc DMG + SHA-256 checksums in dist/
./scripts/package-dmg.sh

# Developer ID signed + Apple notarized release DMG
APPLE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
APPLE_NOTARY_PROFILE="vmm-notary-profile" \
./scripts/package-dmg.sh 0.1.0
```
