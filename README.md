<div align="center">
  <img src="docs/assets/hero.png" alt="Virtual Machine Manager for macOS — Give AI agents a real Debian Linux desktop sandbox via MCP (Apple Silicon &amp; Intel)" width="100%">

  <h1>Virtual Machine Manager — Linux Desktop Sandbox &amp; MCP Server for macOS</h1>

  <p>
    Spin up isolated, OpenPGP-verified <b>Debian 13 Linux desktop VMs</b> on <b>Apple Silicon &amp; Intel Macs</b> via Apple’s native <code>Virtualization.framework</code> and Rust — with a built-in <b>Model Context Protocol (MCP) server</b> for <b>Claude Code</b>, <b>Claude Desktop</b>, <b>Cursor</b>, <b>Codex</b>, and <b>Antigravity</b> computer-use agents.
  </p>

  <p>
    <a href="https://github.com/swimming-bookstore/virtual-machine-manager/actions/workflows/ci.yml"><img src="https://github.com/swimming-bookstore/virtual-machine-manager/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
    <img src="https://img.shields.io/badge/macOS-14%2B%20(Sonoma%20%E2%86%92%20Tahoe)-111111?logo=apple&logoColor=white" alt="macOS 14+">
    <img src="https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-0071E3" alt="Apple Silicon & Intel">
    <img src="https://img.shields.io/badge/Stack-SwiftUI%20%2B%20Rust-F05138" alt="SwiftUI + Rust">
    <img src="https://img.shields.io/badge/AI%20Ready-MCP%20Server-6E56CF" alt="MCP Ready">
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2EA043" alt="MIT License"></a>
  </p>

  <p>
    <a href="#-why-virtual-machine-manager"><b>Features</b></a> &nbsp;·&nbsp;
    <a href="#-how-it-compares"><b>Comparison</b></a> &nbsp;·&nbsp;
    <a href="#-installation--quick-start"><b>Install</b></a> &nbsp;·&nbsp;
    <a href="#-ai-agents-mcp"><b>AI Agents (MCP)</b></a> &nbsp;·&nbsp;
    <a href="#-per-app-isolation--encrypted-backups"><b>App Backups</b></a> &nbsp;·&nbsp;
    <a href="#-documentation"><b>Docs</b></a>
  </p>
</div>

---

## ✨ Why Virtual Machine Manager?

Most macOS Linux setups force a trade-off between headless CLI containers without a real desktop and heavy cross-platform emulators. **Virtual Machine Manager** pairs a **native macOS SwiftUI app** and a **Rust systems engine** to run real, OpenPGP-verified **Debian 13** desktop VMs with built-in **MCP** control for AI agents.

- 🍎 **100% Native macOS (`Virtualization.framework`)** — Pure `SwiftUI` + `AppKit` built directly on Apple's hypervisor framework for Apple Silicon and Intel Macs. Zero Electron, zero QEMU emulation overhead, zero background daemon bloat.
- 🦀 **Rust Core Engine** — A static Rust library (`libvirtual_machine_worker.a`) and bundled CLI/MCP worker handle OpenPGP Debian signature verification, APFS copy-on-write cloning and VM forking, SSH/VT terminal emulation, VirtIO serial console, and Borg backups.
- 🌀 **OpenPGP-Verified Debian 13 (Trixie) Desktops** — Real Debian 13 XFCE desktops preconfigured with `sudo`, SSH, `python3`, `git`, and full Linux GUI app support (Anki, GnuCash, Vaultwarden, Firefox, Docker), isolated per app on native `ext4`.
- 🤖 **First-Class MCP Server for AI Agents** — Point Claude Desktop, Cursor, or Antigravity at `virtual-machine-worker mcp` to give agents 10 native tools including **AT-SPI2 semantic Linux GUI control** (`snapshot` → `click_element` → `wait_for`), SSH execution, file transfers, localhost port forwarding, and out-of-band VirtIO serial recovery.
- 🔐 **SQLite-Safe Encrypted App Backups** — Built-in **Borg + borgmatic** (`repokey` encrypted, deduplicated, `zstd` compressed) checkpoints SQLite WAL databases cleanly inside guest `ext4` and preserves backup history across VM forks.

### ⚖️ How It Compares

| Capability | Virtual Machine Manager | Docker / CLI Containers | QEMU / Heavy Emulators | Cloud Agent Sandboxes |
| :--- | :---: | :---: | :---: | :---: |
| **Real Linux GUI Desktop (XFCE)** | ✅ Native | ❌ Headless / X11 hacks | ✅ | ✅ |
| **Built-in MCP Server & Semantic GUI Control** | ✅ 10 tools + AT-SPI2 | ❌ | ❌ | ⚠️ Cloud API only |
| **100% Local & Private (`Virtualization.framework`)** | ✅ Near-native speed | ✅ | ⚠️ Emulation overhead | ❌ Paid per minute |
| **Instant APFS Copy-on-Write VM Forking** | ✅ Sub-second | ❌ Image rebuilds | ⚠️ Full disk copies | ⚠️ Cloud snapshots |
| **SQLite-Safe Encrypted App Backups (Borg)** | ✅ Built-in | ❌ Manual volumes | ❌ Full-disk images | ❌ Ephemeral |

---

## 📦 Installation & Quick Start

### Option 1: Pre-built `.dmg` Release (macOS 14+)

Download the latest **`Virtual-Machine-Manager-<version>-<arch>.dmg`** for Apple Silicon (`arm64`) or Intel (`x86_64`) from [**GitHub Releases**](https://github.com/swimming-bookstore/virtual-machine-manager/releases), drag **`virtual-machine-manager.app`** into `/Applications`, and launch it.

*(Once the Homebrew tap is published — see [`docs/releasing.md`](docs/releasing.md):)*
```sh
brew install --cask swimming-bookstore/tap/virtual-machine-manager
```

### Option 2: Build from Source

Requires **macOS 14.0+**, **Xcode Command Line Tools** (`xcode-select --install`), and **Rust** ([rustup.rs](https://rustup.rs)):

```sh
git clone https://github.com/swimming-bookstore/virtual-machine-manager.git
cd virtual-machine-manager
./build-macos.sh
open virtual-machine-manager.app
```

> `./build-macos.sh` compiles the release Rust worker, builds the native SwiftUI app bundle (`-warnings-as-errors`), and ad-hoc signs it with `com.apple.security.virtualization` entitlements. Run `./scripts/package-dmg.sh` to build a distributable `.dmg`.

### First Run

1. Click **Quick Start** on first launch. The app downloads Debian 13, verifies its official OpenPGP signature, and seals a reusable golden APFS snapshot.
2. Every subsequent VM clones from that snapshot via APFS copy-on-write and logs in automatically over SSH.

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
| `virtual_machine_create` | Clone a fresh Debian 13 VM via APFS copy-on-write or fork an existing VM (`cloneFrom`). |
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

The built-in terminal and inspector connect automatically after boot. To connect from your own macOS terminal (`Ghostty`, `iTerm2`, `Terminal.app`, VS Code Remote SSH):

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

Detailed guides live inside [`docs/`](docs/), version-controlled alongside the code:

- **[AI Agents & MCP Reference](docs/mcp-agents.md)** — Client configuration, all 10 MCP tools, and semantic Linux GUI automation patterns.
- **[Encrypted App Backups & Data Safety](docs/backups.md)** — SQLite WAL safety, VirtioFS rules, Borg + borgmatic encryption, and fork preservation.
- **[Architecture & Testing](docs/architecture.md)** — SwiftUI/`Virtualization.framework` + Rust FFI design, OpenPGP verification flow, and isolated test suites.
- **[Releasing & Homebrew Packaging](docs/releasing.md)** — Local `.dmg` creation, Apple notarization variables, tag-based GitHub Releases, and Homebrew tap setup.
- **[macOS UI Specification](docs/ui-spec.md)** — Apple HIG & Liquid Glass design constitution and storyboard.

---

## 🤝 Contributing & License

Contributions are welcome! Please read **[`CONTRIBUTING.md`](CONTRIBUTING.md)** before submitting pull requests.

Distributed under the **[MIT License](LICENSE)**.
