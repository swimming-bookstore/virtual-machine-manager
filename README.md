<div align="center">
  <img src="Resources/AppIcon.png" width="112" height="112" alt="Virtual Machine Manager">

  <h1>Virtual Machine Manager</h1>

  <p><b>Instant, isolated Debian 13 desktop VMs on macOS — built natively on <code>Virtualization.framework</code> with first-class MCP control for AI agents.</b></p>

  <p>
    <img src="https://img.shields.io/badge/macOS-14%2B%20(Sonoma%20%E2%86%92%20Tahoe)-111111?logo=apple&logoColor=white" alt="macOS 14+">
    <img src="https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-0071E3" alt="Apple Silicon & Intel">
    <img src="https://img.shields.io/badge/Stack-SwiftUI%20%2B%20Rust-F05138" alt="SwiftUI + Rust">
    <img src="https://img.shields.io/badge/Guest-Debian%2013%20(OpenPGP%20Verified)-A81D33?logo=debian&logoColor=white" alt="Debian 13">
    <img src="https://img.shields.io/badge/AI%20Ready-MCP%20Server-6E56CF" alt="MCP Ready">
  </p>

  <p>
    <a href="#-why-virtual-machine-manager">Features</a> ·
    <a href="#-quick-start">Quick Start</a> ·
    <a href="#-ai-agents-mcp">AI Agents (MCP)</a> ·
    <a href="#-per-app-isolation--encrypted-backups">App Backups</a> ·
    <a href="#-documentation">Docs</a>
  </p>

  <!--
    HERO VISUAL SLOT (Uncomment once hero assets are added — see Strategy Guide):
    1) Adaptive Light/Dark screenshot:
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/assets/hero-dark.png">
      <source media="(prefers-color-scheme: light)" srcset="docs/assets/hero-light.png">
      <img src="docs/assets/hero-light.png" alt="Virtual Machine Manager running Debian 13 on macOS" width="860">
    </picture>

    2) Or paste a GitHub user-attachments .mp4 URL on its own line for a native click-to-play video demo.
  -->
</div>

---

## ✨ Why Virtual Machine Manager?

Most macOS Linux setups force a trade-off between headless CLI containers without a real desktop and heavy cross-platform emulators. **Virtual Machine Manager** gives macOS users and AI agents **real, GUI-capable Debian 13 virtual machines** that clone in milliseconds and feel completely native to macOS.

- ⚡ **~10ms Instant Clones & VM Forking** — Copy-on-write APFS cloning spins up a fresh **Debian 13 (Trixie)** VM with XFCE desktop, SSH, `sudo`, `python3`, and `git` from a golden snapshot in milliseconds. Fork any stopped or paused VM before risky experiments for instant rollback.
- 🤖 **Built-in MCP Server & Semantic Desktop GUI Control** — Connect Claude Desktop, Cursor, or Antigravity directly to `virtual-machine-worker mcp`. Agents get 10 native tools including **AT-SPI2 semantic Linux GUI control** (`snapshot` → `click_element` → `wait_for`), SSH execution, file transfers, localhost port tunnels, and out-of-band VirtIO serial recovery.
- 🔐 **SQLite-Safe Encrypted App Backups** — Built-in **Borg + borgmatic** (`repokey` encrypted, deduplicated, `zstd` compressed) backs up application data (`Anki`, `GnuCash`, `Vaultwarden`, XDG/Flatpak apps) directly inside native Linux `ext4`, safely checkpointing SQLite WAL files and preserving backup history across VM forks.
- 🛡️ **Cryptographically Verified Supply Chain** — The Rust worker verifies official Debian release signatures with OpenPGP (`pgp`) and SHA-256 digests before building your base image.
- 🍎 **100% Native macOS Craftsmanship** — Pure `SwiftUI` + `AppKit` + Apple `Virtualization.framework` backed by a static Rust engine (`libvirtual_machine_worker.a`). Zero Electron, zero third-party UI frameworks, zero background daemon bloat.

---

## 🚀 Quick Start

### Prerequisites

- **macOS 14.0+** (Apple Silicon or Intel Mac)
- **Xcode Command Line Tools** (`xcode-select --install`)
- **Rust toolchain** ([rustup.rs](https://rustup.rs))

### Build & Launch

```sh
./build-macos.sh
open virtual-machine-manager.app
```

> `./build-macos.sh` automatically compiles the Rust worker (`cargo build --release`), builds the native SwiftUI app bundle, and ad-hoc signs it with `com.apple.security.virtualization` entitlements.

### First Run

1. Click **Quick Start** on first launch. The app downloads Debian 13, verifies its official OpenPGP signature, and seals a reusable golden APFS snapshot.
2. Every subsequent VM clones from that snapshot in **~10ms** and logs in automatically over SSH.

---

## 🤖 AI Agents (MCP)

Turn every task or untrusted workflow into its own disposable or app-specific Linux computer. Point any MCP client (**Claude Desktop**, **Cursor**, **Antigravity**) at the bundled worker binary:

```json
{
  "mcpServers": {
    "virtual-machine-manager": {
      "command": "/Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker",
      "args": ["mcp"]
    }
  }
}
```

### Exposed MCP Tools (`virtual_machine_*`)

| Tool | Capability |
| :--- | :--- |
| `virtual_machine_list` | Inspect golden snapshot readiness and all VMs (state, IP, CPU/RAM/disk, shares, backup status). |
| `virtual_machine_create` | Instant ~10ms APFS clone from the golden Debian snapshot or fork an existing VM (`cloneFrom`). |
| `virtual_machine_control` | `start`, `pause`, `resume`, `stop`, `rename`, `configure` (CPU/RAM/disk/VirtioFS shares), or `delete`. |
| `virtual_machine_gui` | Semantic AT-SPI2 desktop & browser automation (`snapshot`, `click_element`, `wait_for`, keyboard/mouse, window focus, URL launch). |
| `virtual_machine_exec` | Non-interactive SSH command execution with `cwd`, `env`, `stdin`, timeouts, or `background: true`. |
| `virtual_machine_process` | Inspect `status`, tail `logs`, or `kill` background guest processes by PID. |
| `virtual_machine_files` | `read`, `write`, `upload`, or `download` files and directories between macOS and Debian. |
| `virtual_machine_port_forward` | Open, list, or close `127.0.0.1:<hostPort>` tunnels to guest services. |
| `virtual_machine_backup` | Configure, create, restore, validate, and prune encrypted **Borg + borgmatic** app data archives. |
| `virtual_machine_console` | Out-of-band VirtIO serial console (`/dev/hvc0`) for boot diagnostics and zero-network recovery. |

👉 Full agent guide: **[`docs/mcp-agents.md`](docs/mcp-agents.md)** · Companion agent skill: **[`.agents/skills/virtual-machine/SKILL.md`](.agents/skills/virtual-machine/SKILL.md)**

---

## 🗄️ Per-App Isolation & Encrypted Backups

A popular pattern is dedicating **one lightweight VM per desktop or self-hosted app** (`My Debian Anki`, `My Debian GnuCash`, `My Debian Calibre`, `My Debian Vaultwarden`) and pausing it when idle:

- **Native `ext4` Speed & Safety:** Keep live SQLite databases on the VM's native `ext4` disk (never on FUSE/VirtioFS mounts, which break SQLite WAL/`mmap` locking) and use VirtioFS shared folders for read-only media or source trees.
- **One-Click & Agent-Driven Borg Backups:** Backups checkpoint SQLite cleanly and store encrypted, deduplicated archives at `/var/backups/vmm/borg` inside the VM—so forking a VM automatically carries its backup history along.

👉 Read the backup & data-safety guide: **[`docs/backups.md`](docs/backups.md)**

---

## 🔑 SSH & Guest Access

The built-in terminal and inspector connect automatically after boot. To connect from your own macOS terminal (`iTerm2`, `Ghostty`, `Terminal.app`, VS Code Remote SSH):

- **Default Guest Account:** `debian` (password: `debian`, passwordless `sudo`)
- **Host SSH Key:** Automatically generated and authorized at:
  ```text
  ~/Library/Application Support/virtual-machine-manager/ssh/id_ed25519
  ```
- **Manual SSH (`192.168.64.0/24` bridge — `.1` is the Mac host):**
  ```sh
  ssh -i ~/Library/Application\ Support/virtual-machine-manager/ssh/id_ed25519 debian@192.168.64.2
  ```
- **Reveal VM Data Directory in Finder:**
  ```sh
  open -R ~/Library/Application\ Support/virtual-machine-manager
  ```

---

## 📖 Documentation

We keep detailed documentation version-controlled inside [`docs/`](docs/) alongside the code:

- **[AI Agents & MCP Reference](docs/mcp-agents.md)** — Client configuration, all 10 MCP tools, and semantic Linux GUI automation patterns.
- **[Encrypted App Backups & Data Safety](docs/backups.md)** — SQLite WAL safety, VirtioFS rules, Borg + borgmatic encryption, and fork preservation.
- **[Architecture & Testing](docs/architecture.md)** — SwiftUI/`Virtualization.framework` + Rust FFI design, OpenPGP verification flow, and isolated test suites.
- **[macOS UI Specification](docs/ui-spec.md)** — Apple HIG & Liquid Glass design constitution and storyboard.
