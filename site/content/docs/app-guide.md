+++
title = "macOS App & Inspector Guide"
description = "Navigate multi-tab Liquid Glass VM windows, resize CPU/RAM/LVM storage, mount VirtioFS folders, and use the built-in SSH terminal, backups, updates, and memory inspector."
weight = 20

[extra]
category = "Getting Started"
+++

## Native macOS 3-Pane Workspace & Multi-Window Design

Virtual Machine Manager is written in **100% native SwiftUI and AppKit** (zero Electron, zero webviews). On macOS 26 Tahoe it adopts native **Liquid Glass** controls (`GlassEffectContainer`, `.glassProminent`) above a quiet grouped content layer, with clean `.ultraThinMaterial` fallbacks on macOS 14 Sonoma and macOS 15 Sequoia.

- **Collapsible Left Sidebar (`⌃⌘S`):** Fuzzy-search all VMs, view live `16:10` preview cards for `Running` and `Paused` VMs alongside compact `Stopped` rows, create a new VM (`+ New`), or open any VM in its own dedicated window (`⌘N`).
- **Unified Right Inspector (`⌥⌘I`):** Switch between 7 modular plugins and built-in `Settings` from the top Jump-Bar (`⌥⌘1`–`⌥⌘8`), with a stationary per-VM enable/disable switch on every plugin pane.
- **MCP Agent Automation:** AI agents connected over MCP can boot, exec into, and automate VMs directly inside Virtual Machine Manager (`start: true`), launching and presenting the app just like a manual start so macOS keeps the hypervisor out of background memory pressure.

---

## Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌃⌘S` | Show or hide the left **VM Library Sidebar** |
| `⌘N` | Open the active VM in a dedicated window |
| `⌥⌘I` | Show or hide the right-hand **Inspector** panel |
| `⌥⌘1` | Switch Inspector to **Terminal** (built-in SSH / Vsock VT emulator) |
| `⌥⌘2` | Switch Inspector to **Backups** (encrypted Borg snapshots) |
| `⌥⌘3` | Switch Inspector to **Checkpoints** (`vmm-checkpoints` instant ~10ms APFS full-VM snapshots) |
| `⌥⌘4` | Switch Inspector to **Updates** (one-click `apt` security & package updates) |
| `⌥⌘5` | Switch Inspector to **Port Forwards** (`vmm-ports` persisted `127.0.0.1` SSH tunnels) |
| `⌥⌘6` | Switch Inspector to **Shared Folders** (`vmm-share` zero-reboot live VirtioFS folder sharing) |
| `⌥⌘7` | Switch Inspector to **Memory** (`vmm-memory` `SOUL.md` / `MEMORY.md` toggle & viewer) |
| `⌥⌘8` | Switch Inspector to **Settings** (CPU, Memory, Storage, Memory Balloon, Delete Protection) |
| `⌘,` | Open **Settings** window (centralized cross-VM **Port Forwards** & global **Plugins** manager) |

---

## Inspector Panels

Press `⌥⌘I` (or click the **Inspector** button in the top-right toolbar) while viewing any VM to access eight dedicated panes:

### 1. Terminal (`⌥⌘1`)
Opens an instant, zero-configuration interactive shell session as `debian` powered by the Rust VT terminal engine (`src/vt.rs`, `src/shell.rs`), supporting multiple terminal tabs, copy/paste, resize, and full ANSI color.

### 2. Backups (`⌥⌘2`)
Configure which guest directories or SQLite databases (for example `~/.local/share/Anki2` or `/var/lib/vaultwarden`) should be protected by **Borg + borgmatic**. Take one-click encrypted snapshots, inspect archive history, or restore previous states safely (automatically creating a pre-restore safety backup first). See [Per-App VMs & Borg Backups](/docs/per-app-vms-backups/).

### 3. Checkpoints (`⌥⌘3`)
Backed by the bundled **`vmm-checkpoints`** plugin (`machines/<VM>/checkpoints/<id>/`), takes **~10ms zero-copy APFS** full-VM snapshots (`disk.img`, `nvram.bin`, hardware/share/port configs, and live/paused RAM state) **even while the VM is running** (automatically flushing guest buffers, micro-pausing to capture RAM + APFS-clone disk, and resuming without disconnecting SSH) so you can roll back an experimental `apt dist-upgrade` or agent session in milliseconds.

### 4. Updates (`⌥⌘4`)
Checks for pending Debian 13 security and package updates inside the guest (`src/apt.rs`) and applies them non-interactively with live progress feedback.

### 5. Port Forwards (`⌥⌘5`)
Backed by the bundled **`vmm-ports`** plugin (`machines/<VM>/ports.json`), lets you save `<hostPort> → <guestPort>` localhost tunnels on `127.0.0.1` (such as Zola `1111`, Vite `5173`, or Postgres `5432`) that connect automatically whenever the VM boots or resumes, with inline port editing, live listening-port detection, and one-click **Open in Browser**. To audit, filter (`All` / `Active` / `Conflicts`), or edit port forwards across **all** virtual machines in one Mac-port-sorted table, click **All…** in the `Forwards` header or open **Settings… (`⌘,`) ▸ Port Forwards**.

### 6. Shared Folders (`⌥⌘6`)
Backed by the bundled **`vmm-share`** plugin and Apple `Virtualization.framework`'s `VZMultipleDirectoryShare`, lets you toggle host folder sharing on or off per virtual machine and add, toggle, or remove Mac directories **live while the VM is running** with zero reboot (read-only by default for safety).

<div class="callout warning">
<div class="callout-title">VirtioFS Shared Folder Rule</div>

Use VirtioFS shared folders for **source code, static media, and read-only reference files**. Never store live SQLite databases (like Anki collections or browser profiles) on a VirtioFS mount—keep live app databases on the VM's native `ext4` filesystem so POSIX `fcntl` and WAL locking work reliably.

</div>

### 7. Memory (`⌥⌘7`)
Enable or disable the bundled **`vmm-memory`** plugin per virtual machine and inspect or edit the human-editable Markdown files (`MEMORY.md`, `SOUL.md`, `skills/*.md`, and read-only `daily/*.md` logs) that AI agents use to remember how that specific VM is configured.

### 8. Settings (`⌥⌘8`)
Configure virtual hardware (while stopped) and live runtime safety switches (editable at any time, even while running or paused):
- **CPU:** Adjust virtual core allocation.
- **Memory:** Scale guest RAM allocation (GB).
- **Storage:** Resize the guest `disk.img` capacity (GB). On the next boot, Debian automatically grows the partition and online-resizes the root `ext4` filesystem.
- **Memory Balloon:** Live-toggleable `virtio_balloon` memory reclaim (on by default). Pairs a macOS `.userInitiated` activity assertion (preventing App Nap background coalition swap-out) with hysteresis-guarded `kern.memorystatus_level` (`<= 20%` warning / `<= 10%` critical, accounting for reclaimable macOS file cache) and `DispatchSource` monitoring—reclaiming idle Linux page cache above an OOM-safe guest floor (`>= 1 GiB` on `>= 2 GiB` VMs, `>= 640 MiB` on `1 GiB` VMs) and restoring 100% guest RAM at `>= 25%` or immediately when toggled off.
- **Delete Protection:** Live-toggleable lock (on by default) preventing accidental VM deletion from the sidebar, keyboard shortcuts, Settings, or MCP until turned off.

---

## Pausing vs. Stopping a Virtual Machine

- **Pause (`Pause` toolbar button or `virtual_machine_control(action: "pause")`):** Freezes guest vCPU execution and saves machine state (`pause.rs`) in milliseconds. Paused VMs consume **0% Mac CPU** and resume instantaneously right where every GUI window and terminal process left off. Ideal for dedicated per-app VMs (`My Debian Anki`, `My Debian GnuCash`) between uses.
- **Stop (`Stop…` toolbar button or `virtual_machine_control(action: "stop")`):** Performs a clean guest shutdown and releases all host RAM. Required before changing CPU count, RAM allocation, disk capacity, or VirtioFS shared folders, or before using a VM as a `cloneFrom` source if you want a cold filesystem snapshot. (Paused VMs can also be forked cleanly!)
