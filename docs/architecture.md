# Architecture & Testing

Virtual Machine Manager combines a native macOS **SwiftUI / AppKit** frontend on Apple's `Virtualization.framework` with a **Rust** systems worker compiled both as a static C-FFI library (`libvirtual_machine_worker.a`) and as a standalone CLI/MCP binary (`virtual-machine-worker`).

```mermaid
flowchart LR
    subgraph macOS["macOS Host (Virtual Machine Manager.app)"]
        UI["SwiftUI + AppKit UI<br/>(Sources/*.swift)"]
        VZ["Apple Virtualization.framework"]
        FFI["Static Rust Engine<br/>(libvirtual_machine_worker.a)"]
        MCP["MCP / CLI Worker<br/>(virtual-machine-worker)"]
    end

    subgraph Guest["Debian 13 Guest VM (APFS CoW Clone)"]
        XFCE["XFCE Desktop + AT-SPI2"]
        SSH["OpenSSH + cloud-init"]
        Borg["Borg + borgmatic<br/>(/var/backups/vmm/borg)"]
        HVC0["VirtIO Console (/dev/hvc0)"]
    end

    UI --> VZ
    UI <-->|C FFI Bridge.h| FFI
    MCP <-->|Control Socket & SSH| UI
    VZ <--> Guest
    MCP <-->|SSH / AT-SPI2 / Borg| Guest
    UI <-->|VirtIO Serial| HVC0
```

---

## 1. Repository Layout

| Directory / File | Responsibility |
| :--- | :--- |
| [`Sources/`](../Sources/) | Native macOS SwiftUI/AppKit application (`Welcome`, `QuickStart`, `Install`, `Guest`, `GuestSession`, `SidePanel`, `AppSettingsView`, `PortsPane`, `Shell`, `Backups`, `Updates`, `ControlServer`), `.userInitiated` App Nap protection, hysteresis-guarded `kern.memorystatus_level` / `DispatchSource` `virtio-balloon` controller, and Objective-C FFI header (`Bridge.h`). |
| [`src/`](../src/) | Rust engine handling OpenPGP verification (`verify.rs`), preseed/cloud-init (`preseed.rs`, `seed.rs`), APFS snapshots (`snapshot.rs`), SSH & terminal emulation (`ssh.rs`, `shell.rs`, `vt.rs`), Borg backups (`backup.rs`), AT-SPI2 GUI automation (`gui.rs`), VirtIO console (`console.rs`), plugin hosting (`plugin.rs`), and the MCP stdio server (`mcp.rs`). |
| [`plugins/`](../plugins/) | Official bundled plugins (starting with `plugins/vmm-memory/`, a native Rust per-VM maintenance memory engine storing `MEMORY.md`, `SOUL.md`, `skills/*.md`, `daily/*.md`, and SQLite FTS5 beside `disk.img` at `machines/<VM>/memory/`). |
| [`build-macos.sh`](../build-macos.sh) | Builds the release Rust staticlib + worker binary, compiles Swift with `-warnings-as-errors`, generates `AppIcon.icns`, and signs `virtual-machine-manager.app` with virtualization entitlements. |
| [`tests/`](../tests/) | Swift integration suite (`app_test.swift`), isolated UI visual snapshot tests (`ui_snapshots.swift` + `__Snapshots__/`), and Rust end-to-end tests (`e2e.rs`). |
| [`docs/ui-spec.md`](ui-spec.md) | Authoritative Apple HIG & Liquid Glass UI specification and storyboard. |

---

## 2. Security & Image Pipeline

1. **OpenPGP Verification (`src/verify.rs`)** — Official Debian 13 installer metadata and SHA-256 checksums are cryptographically verified against Debian's release keys before booting the installer.
2. **Automated Preseed & Golden Snapshot (`src/preseed.rs`, `src/snapshot.rs`)** — The first-run Quick Start installs Debian 13 with XFCE, injects a host-specific `ed25519` SSH public key, and seals a read-only golden base image.
3. **~10ms APFS Copy-on-Write Clones** — Every user or agent VM clones `disk.img` via APFS `clonefile(2)`, consuming zero duplicate base blocks on disk and resizing its LVM root automatically via `cloud-init` when configured with a larger disk.

---

## 3. Running Tests Safely

All automated tests run against an isolated temporary `VMM_DIR` under `/tmp` / `NSTemporaryDirectory()` and **never** touch real user VMs in `~/Library/Application Support/virtual-machine-manager`.

### Build the App Bundle
```sh
./build-macos.sh
```

### Run UI Visual Snapshot Tests
```sh
./scripts/test-ui-snapshots.sh
```

### Run Rust Tests
```sh
cargo test
```
