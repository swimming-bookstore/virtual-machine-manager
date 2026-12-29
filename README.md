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
    <a href="https://vmm.whs.hk"><b>Website (vmm.whs.hk)</b></a> &nbsp;·&nbsp;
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

- 🍎 **100% Native macOS (`Virtualization.framework`)** — Pure `SwiftUI` + `AppKit` built directly on Apple's hypervisor framework for Apple Silicon and Intel Macs, with automatic `virtio-balloon` memory reclaim under macOS memory pressure. Zero Electron, zero QEMU emulation overhead, zero background daemon bloat.
- 🦀 **Rust Core Engine** — A static Rust library (`libvirtual_machine_worker.a`) and bundled CLI/MCP worker handle OpenPGP Debian signature verification, APFS copy-on-write cloning and VM forking, SSH/VT terminal emulation, VirtIO serial console, and Borg backups.
- 🌀 **OpenPGP-Verified Debian 13 (Trixie) Desktops** — Real Debian 13 XFCE desktops preconfigured with `sudo`, SSH, `python3`, `git`, and full Linux GUI app support (Anki, GnuCash, Vaultwarden, Firefox, Docker), isolated per app on native `ext4`.
- 🤖 **First-Class MCP Server for AI Agents** — Point Claude Code, Claude Desktop, Cursor, Codex, or Antigravity at `virtual-machine-worker mcp` to give agents **13 native tools** including **AT-SPI2 semantic Linux GUI control** (`snapshot` → `click_element` → `wait_for`), SSH execution, in-VM source editing, localhost port forwarding, per-VM memory, and out-of-band VirtIO serial recovery.
- 🔐 **SQLite-Safe Encrypted App Backups** — Built-in **Borg + borgmatic** (`repokey` encrypted, deduplicated, `zstd` compressed) checkpoints SQLite WAL databases cleanly inside guest `ext4` and preserves backup history across VM forks.

### 🖥️ Inside Virtual Machine Manager (macOS Light & Dark Mode)

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="site/static/assets/gallery/02-ssh-terminal-dark.png">
    <img src="site/static/assets/gallery/02-ssh-terminal-light.png" alt="3-Pane Native macOS Workspace — Live VM Sidebar, Debian 13 XFCE + Chromium, and Built-In Rust VT100 SSH Terminal" width="100%">
  </picture>
</div>

<table>
  <tr>
    <td width="50%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="site/static/assets/gallery/05-apfs-checkpoints-dark.png">
        <img src="site/static/assets/gallery/05-apfs-checkpoints-light.png" alt="Instant ~10ms APFS Checkpoints & Live Rollback" width="100%">
      </picture>
      <p align="center"><b>~10ms APFS Checkpoints</b> — Zero-copy full-VM disk + live RAM rollback</p>
    </td>
    <td width="50%">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="site/static/assets/gallery/03-borg-backups-dark.png">
        <img src="site/static/assets/gallery/03-borg-backups-light.png" alt="Encrypted Borg + borgmatic SQLite-Safe App Backups" width="100%">
      </picture>
      <p align="center"><b>Encrypted Borg Backups</b> — SQLite-safe <code>repokey</code> app archives on guest <code>ext4</code></p>
    </td>
  </tr>
</table>

<p align="center">
  👉 Browse all 10 interactive 2x Retina views on <a href="https://vmm.whs.hk/gallery/"><b>vmm.whs.hk/gallery</b></a>
</p>

### ⚖️ How It Compares

| Capability | Virtual Machine Manager | Docker / CLI Containers | QEMU / Heavy Emulators | Cloud Agent Sandboxes |
| :--- | :---: | :---: | :---: | :---: |
| **Real Linux GUI Desktop (XFCE)** | ✅ Native | ❌ Headless / X11 hacks | ✅ | ✅ |
| **Built-in MCP Server & Semantic GUI Control** | ✅ 13 tools + AT-SPI2 | ❌ | ❌ | ⚠️ Cloud API only |
| **100% Local & Private (`Virtualization.framework`)** | ✅ Near-native speed | ✅ | ⚠️ Emulation overhead | ❌ Paid per minute |
| **Instant APFS Copy-on-Write VM Forking** | ✅ Sub-second | ❌ Image rebuilds | ⚠️ Full disk copies | ⚠️ Cloud snapshots |
| **SQLite-Safe Encrypted App Backups (Borg)** | ✅ Built-in | ❌ Manual volumes | ❌ Full-disk images | ❌ Ephemeral |

---

## 📦 Installation & Quick Start

### Option 1: One-Line Install or Pre-built `.dmg` (macOS 14+)

Install directly to `/Applications` with SHA-256 verification:

```sh
curl -fsSL https://vmm.whs.hk/install.sh | bash
```

Or download the latest **`Virtual-Machine-Manager-<version>-<arch>.dmg`** for Apple Silicon (`arm64`) or Intel (`x86_64`) from [**vmm.whs.hk**](https://vmm.whs.hk) or [**GitHub Releases**](https://github.com/swimming-bookstore/virtual-machine-manager/releases), drag **`virtual-machine-manager.app`** into `/Applications`, and launch it.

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

Turn every task or untrusted workflow into its own disposable or app-specific Linux computer. Add the bundled zero-dependency Rust MCP server in **one command** with Claude Code:

```sh
claude mcp add virtual-machine-manager -- /Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker mcp
```

Or point **Claude Desktop**, **Cursor**, **Codex**, or **Antigravity** at the worker binary via JSON config:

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

### Exposed MCP Tools (13 `virtual_machine_*` Tools)

| Tool | Capability |
| :--- | :--- |
| `virtual_machine_list` | Inspect golden snapshot readiness and all VMs (state, IP, CPU/RAM/disk, `memoryBalloon`, shares, backup & memory summary). |
| `virtual_machine_create` | Clone a fresh Debian 13 VM in `~10ms` via APFS copy-on-write or fork an existing VM (`cloneFrom`). |
| `virtual_machine_control` | `start`, `pause`, `resume`, `stop`, `rename`, `configure` (CPU/RAM/disk + live `memoryBalloon`), `protect`/`unprotect`, or `delete`. |
| `virtual_machine_gui` | Semantic AT-SPI2 desktop & browser automation (`snapshot`, `click_element`, `wait_for`, keyboard/mouse, window focus, URL launch). |
| `virtual_machine_exec` | Non-interactive SSH command execution with `cwd`, `env`, `stdin`, timeouts, or `background: true`. |
| `virtual_machine_process` | Inspect `status`, tail `logs`, or `kill` background guest processes by PID. |
| `virtual_machine_files` | In-VM `write`, `write_batch`, `edit`, `read`, `list` on guest `ext4`, plus explicit `upload` / `download`. |
| `virtual_machine_console` | Out-of-band VirtIO serial console (`/dev/hvc0`) for boot diagnostics and zero-network recovery. |
| `virtual_machine_backup` | Configure, create, restore, validate, and prune encrypted **Borg + borgmatic** SQLite-safe app archives. |
| `virtual_machine_memory` | Bundled `vmm-memory` plugin: per-VM `SOUL.md`, `MEMORY.md`, `skills/*.md`, and daily logs with SQLite FTS5 search. |
| `virtual_machine_share` | Bundled `vmm-share` plugin: hot-share, toggle, or unmount Mac folders live (`VZMultipleDirectoryShare`, `0 ms`, zero reboot). |
| `virtual_machine_port_forward` | Bundled `vmm-ports` plugin: persisted (`ports.json`, auto-reconnects on boot/resume) or ephemeral (`persist: false`) `127.0.0.1:<hostPort>` SSH tunnels. |
| `virtual_machine_checkpoint` | Bundled `vmm-checkpoints` plugin: instant `~10ms` APFS copy-on-write full-VM disk + live RAM checkpoints & rollback. |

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

- **[AI Agents & MCP Reference](docs/mcp-agents.md)** — Client configuration, all 13 MCP tools, and semantic Linux GUI automation patterns.
- **[Encrypted App Backups & Data Safety](docs/backups.md)** — SQLite WAL safety, VirtioFS rules, Borg + borgmatic encryption, and fork preservation.
- **[Architecture & Testing](docs/architecture.md)** — SwiftUI/`Virtualization.framework` + Rust FFI design, OpenPGP verification flow, and isolated test suites.
- **[Releasing & Homebrew Packaging](docs/releasing.md)** — Local `.dmg` creation, Apple notarization variables, tag-based GitHub Releases, and Homebrew tap setup.
- **[macOS UI Specification](docs/ui-spec.md)** — Apple HIG & Liquid Glass design constitution and storyboard.

---

## 🤝 Contributing & License

Contributions are welcome! Please read **[`CONTRIBUTING.md`](CONTRIBUTING.md)** before submitting pull requests.

Distributed under the **[MIT License](LICENSE)**.
