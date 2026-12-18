+++
title = "macOS App & Inspector Guide"
description = "Navigate multi-tab Liquid Glass VM windows, resize CPU/RAM/LVM storage, mount VirtioFS folders, and use the built-in SSH terminal, backups, updates, and memory inspector."
weight = 20

[extra]
category = "Getting Started"
+++

## Native macOS Design & Multi-Tab Windows

Virtual Machine Manager is written in **100% native SwiftUI and AppKit** (zero Electron, zero webviews). On macOS 26 Tahoe it adopts native **Liquid Glass** controls (`GlassEffectContainer`, `.glassProminent`) above a quiet grouped content layer, with clean `.ultraThinMaterial` fallbacks on macOS 14 Sonoma and macOS 15 Sequoia.

- **Browser-Style VM Tabs:** Keep multiple Debian desktops open as tabs inside one window or tear any tab out into its own window (`⌘N`).
- **New Tab Launcher (`⌘T`):** Fuzzy-search all stopped, paused, and running VMs, toggle between 16:10 live preview cards and list rows, or create a new VM in one click.
- **Background Headless Execution:** AI agents connected over MCP can boot, exec into, and automate VMs completely headless in the background (`start: true`) without stealing window focus on your Mac.

---

## Keyboard Shortcuts

| Shortcut | Action |
| :--- | :--- |
| `⌘T` | Open **New Tab** launcher / fuzzy VM switcher |
| `⌘N` | Open a new Virtual Machine Manager browser window |
| `⌥⌘I` | Show or hide the right-hand **Inspector** panel |
| `⌥⌘1` | Switch Inspector to **Terminal** (built-in SSH VT emulator) |
| `⌥⌘2` | Switch Inspector to **Backups** (encrypted Borg snapshots) |
| `⌥⌘3` | Switch Inspector to **Updates** (one-click `apt` security & package updates) |
| `⌥⌘4` | Switch Inspector to **Settings** (CPU, Memory, Storage) |
| `⌥⌘5` | Switch Inspector to **Memory** (`vmm-memory` `SOUL.md` / `MEMORY.md` toggle & viewer) |
| `⌥⌘6` | Switch Inspector to **Shared Folders** (`vmm-share` zero-reboot live VirtioFS folder sharing) |
| `⌥⌘7` | Switch Inspector to **Port Forwards** (`vmm-ports` persisted `127.0.0.1` SSH tunnels) |
| `⌥⌘8` | Switch Inspector to **Checkpoints** (`vmm-checkpoints` instant ~10ms APFS full-VM snapshots) |
| `⌘,` | Open **Plugins** window (manage global & bundled plugins) |

---

## Inspector Panels

Press `⌥⌘I` (or click the **Inspector** button in the top-right toolbar) while viewing any VM tab to access five dedicated tools:

### 1. Terminal (`⌥⌘1`)
Opens an instant, zero-configuration interactive SSH session as `debian@<guest-ip>` powered by the Rust VT terminal engine (`src/vt.rs`, `src/shell.rs`). Copy/paste, resize, and full ANSI color work out of the box without opening a separate terminal app.

### 2. Backups (`⌥⌘2`)
Configure which guest directories (for example `~/.local/share/Anki2` or `/var/lib/vaultwarden`) should be protected by **Borg + borgmatic**. Take one-click encrypted snapshots, inspect archive history, or restore previous states safely (automatically creating a pre-restore safety backup first). See [Per-App VMs & Borg Backups](/docs/per-app-vms-backups/).

### 3. Updates (`⌥⌘3`)
Checks for pending Debian 13 security and package updates inside the guest (`src/apt.rs`) and applies them non-interactively with live progress feedback.

### 4. Settings (`⌥⌘4`)
Adjust virtual hardware and host folder mounts:
- **CPU Cores:** Adjust virtual core allocation while the VM is stopped.
- **Memory (GiB):** Scale guest RAM allocation while stopped.
- **Storage (GiB):** Expand the guest `disk.img` capacity while stopped. On the very next boot, Debian's `cloud-init` / LVM hooks automatically grow the partition and online-resize the root `ext4` filesystem to fill the new capacity.
- **Shared Folders (VirtioFS):** Mount host macOS directories inside Debian (read-only by default for safety).

<div class="callout warning">
<div class="callout-title">VirtioFS Shared Folder Rule</div>

Use VirtioFS shared folders for **source code, static media, and read-only reference files**. Never store live SQLite databases (like Anki collections or browser profiles) on a VirtioFS mount—keep live app databases on the VM's native `ext4` filesystem so POSIX `fcntl` and WAL locking work reliably.

</div>

### 5. Memory (`⌥⌘5`)
Enable or disable the bundled **`vmm-memory`** plugin per virtual machine and inspect the human-editable Markdown files (`SOUL.md`, `MEMORY.md`, `skills/*.md`) that AI agents use to remember how that specific VM is configured.

### 6. Shared Folders (`⌥⌘6`)
Backed by the bundled **`vmm-share`** plugin and Apple `Virtualization.framework`'s `VZMultipleDirectoryShare`, lets you toggle host folder sharing on or off per virtual machine and add, toggle, or remove Mac directories **live while the VM is running** with zero reboot. When more than two inspector plugins are enabled (or the inspector is narrowed), plugin tabs automatically collapse into a Liquid Glass plugin dropdown menu.

### 7. Port Forwards (`⌥⌘7`)
Backed by the bundled **`vmm-ports`** plugin (`machines/<VM>/ports.json`), lets you save `127.0.0.1:<hostPort> → <guestPort>` tunnels (such as Zola `1111`, Vite `5173`, or Postgres `5432`) that connect automatically whenever the VM boots or resumes, with one-click **Open in Browser**.

### 8. Checkpoints (`⌥⌘8`)
Backed by the bundled **`vmm-checkpoints`** plugin (`machines/<VM>/checkpoints/<id>/`), takes **~10ms zero-copy APFS** full-VM snapshots (`disk.img`, `nvram.bin`, hardware/share/port configs, and live/paused RAM state) **even while the VM is running** (automatically flushing guest buffers, micro-pausing to capture RAM + APFS-clone disk, and resuming without disconnecting SSH) so you can roll back an experimental `apt dist-upgrade` or agent session in milliseconds.

---

## Pausing vs. Stopping a Virtual Machine

- **Pause (`Pause` toolbar button or `virtual_machine_control(action: "pause")`):** Freezes guest vCPU execution and saves machine state (`pause.rs`) in milliseconds. Paused VMs consume **0% Mac CPU** and resume instantaneously right where every GUI window and terminal process left off. Ideal for dedicated per-app VMs (`My Debian Anki`, `My Debian GnuCash`) between uses.
- **Stop (`Stop…` toolbar button or `virtual_machine_control(action: "stop")`):** Performs a clean guest shutdown and releases all host RAM. Required before changing CPU count, RAM allocation, disk capacity, or VirtioFS shared folders, or before using a VM as a `cloneFrom` source if you want a cold filesystem snapshot. (Paused VMs can also be forked cleanly!)
