---
name: virtual-machine
description: >-
  Create, fork, and control isolated Debian 13 Linux virtual machines and SQLite-safe
  app data backups on macOS via Virtual Machine Manager MCP tools (`virtual_machine_*`).
  Use this skill when the user wants an isolated app-specific VM (e.g. "My Debian Anki",
  Obsidian, GnuCash, Calibre, Vaultwarden), needs to back up or restore app databases,
  or needs a real Linux environment (`apt`, systemd, Docker, XFCE desktop) isolated from macOS.
---

# Virtual Machine Skill (`virtual_machine_*`)

Virtual Machine Manager runs OpenPGP-verified **Debian 13 (Trixie)** virtual machines on Apple's `Virtualization.framework` with:
- Full **XFCE graphical desktop** preinstalled (`debian` / `debian`, passwordless `sudo`, `python3`, `git`)
- Instant APFS copy-on-write cloning and VM-to-VM forking
- **SQLite-safe encrypted backups** using Borg + borgmatic (`repokey`) inside the VM (`/var/backups/vmm/borg`), preserved across VM forks
- VirtioFS shared host folders and localhost port forwarding

## Tool Overview

- `virtual_machine_list`: Check `snapshotReady` and inspect VMs (`name`, `key`, `state`, `ip`, `cpu`, `memoryGB`, `diskGB`, `sharedFolders`, `backup`, and per-VM `memory` status).
- `virtual_machine_create`: Clone a VM in ~10ms from the golden Debian snapshot (or fork an existing stopped/paused VM via `cloneFrom`), optionally booting quietly in the background (`start: true`).
- `virtual_machine_control`: `start`, `pause`, `resume`, `stop`, `rename`, `configure` (CPU/RAM/disk/shares while stopped), or `delete`.
- `virtual_machine_exec`: Run non-interactive commands over SSH (`command`, `cwd`, `env`, `stdin`, `timeoutMs`, or `background: true`).
- `virtual_machine_console`: Out-of-band VirtIO serial console (`/dev/hvc0`) requiring no SSH, `cloud-init`, or networking (`input`, `until`, `offset`, `waitMs`). Use to inspect boot logs, log into `serial-getty@hvc0` (`debian` / `debian`), or repair broken SSH/`cloud-init`.
- `virtual_machine_process`: Check `status`, tail `logs`, or `kill` a background process by `pid`.
- `virtual_machine_files`: `read`, `write`, `upload`, or `download` files and directories between macOS and Debian.
- `virtual_machine_port_forward`: `open`, `list`, or `close` `127.0.0.1:<hostPort>` tunnels to a guest port.
- `virtual_machine_backup`: `configure`, `create`, `restore`, `list`, `delete`, or `validate` encrypted **Borg + borgmatic** backups (`repokey`) stored inside the Linux VM (`/var/backups/vmm/borg` or a custom guest `destination`).
- `virtual_machine_gui`: Browser-tool-style semantic GUI control for **any** website or Linux desktop app inside the VM: `snapshot` (live PNG screenshot + AT-SPI2 interactive elements + open windows), `click_element` (find any button/link/input by `name`/`role`, auto-scroll it into view via AT-SPI2, and click), `wait_for` (wait for a window `title`, element `name`, or finished `download: true` in `~/Downloads`), plus `elements`, `screenshot`, `click`, `double_click`, `move`, `scroll`, `type`, `key`, `windows`, `focus`, `close`, and `open_url`. Always prefer `snapshot` → `click_element` → `wait_for` over hardcoded pixel coordinates or blind sleeps.
- `virtual_machine_memory` *(via bundled official `vmm-memory` plugin)*: Per-VM maintenance memory stored beside `disk.img` at `machines/<VM>/memory/` (`MEMORY.md`, `SOUL.md`, `skills/*.md`, `daily/YYYY-MM-DD.md`, and SQLite WAL + FTS5 BM25 search; actions: `bootstrap`, `search`, `get`, `write`, `log`, `forget`, `consolidate`, `list`). Before modifying an existing VM with `memory.enabled: true`, call `bootstrap` (or read auto-attached `vmMemory` on first `virtual_machine_exec`), and record installed apps, paths, backup setup, or fixes with `write` / `log`. Forking a VM via `cloneFrom` automatically forks its `memory/` directory.

---

## Playbook: Creating App-Specific VMs (e.g. `My Debian Anki`)

Users commonly create one dedicated VM per application (`My Debian Anki`, `My Debian GnuCash`, `My Debian Calibre`, `My Debian Vaultwarden`) for strong isolation and clean recovery. Follow this 4-step workflow whenever setting up an app-specific VM:

### 1. Create a Clearly Named VM
- Call `virtual_machine_list` first. If `snapshotReady` is `false` and no VMs exist, ask the user to run **Quick Start** once in `Virtual Machine Manager.app`.
- Call `virtual_machine_create` with a clear name such as `"My Debian Anki"` (default `2`+ CPUs and `2`–`4` GiB RAM for GUI apps).

### 2. Never Put Live App Databases on VirtioFS
- **Critical rule:** Keep all live application state and SQLite databases (such as Anki's `collection.anki2`, browser profiles, Signal/Obsidian vaults, or `/var/lib/...`) on the VM's **native `ext4` disk**—**never** symlink or point live SQLite databases onto a `VirtioFS` `sharedFolders` mount.
- *Why:* macOS VirtioFS translates file operations through FUSE, which breaks SQLite WAL/`mmap`/`fcntl` locking (`database is locked` / corruption) and ignores Linux `chown`. Use `sharedFolders` (`readOnly: true` preferred) only for sharing source code or static media, and use `virtual_machine_backup` for app databases.

### 3. Install the App Matching Guest Architecture (`uname -m`)
- Check `uname -m` (`aarch64` on Apple Silicon Macs, `x86_64` on Intel Macs) and install non-interactively (`sudo DEBIAN_FRONTEND=noninteractive apt-get ... -y`).
- **Verified Example — Installing Latest Official Anki on Debian 13 (`aarch64` / `x86_64`):**
  1. Create the VM with `diskGB: 16` (or larger for media-heavy decks like Kaishi 1.5k); Debian automatically expands its LVM root filesystem to fill the resized disk on boot.
  2. Install runtime dependencies (including `mpv` for audio and `fonts-noto-cjk` for Japanese/CJK decks):
     ```sh
     sudo DEBIAN_FRONTEND=noninteractive apt-get update && \
     sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
       curl ca-certificates zstd mpv fonts-noto-cjk libnss3 libegl1 libopengl0 libxkbcommon-x11-0 libasound2t64 \
       libxcb-cursor0 libxcb-xinerama0 libxcb-icccm4 libxcb-keysyms1 libxcb-shape0 libxcb-render-util0
     ```
  3. Download the latest official Anki tarball matching `uname -m` (`linux-aarch64.tar.zst` on `aarch64`, `linux-x86_64.tar.zst` or `linux-qt6.tar.zst` on `x86_64`) from `https://api.github.com/repos/ankitects/anki/releases/latest`, extract with `tar --zstd -xf`, and run `sudo ./install.sh` (or install via Flatpak `net.ankiweb.Anki` from Flathub if preferred).

### 4. Register App Data Paths with `virtual_machine_backup`
Immediately after installing an app, register its data paths so backups work both via AI tool calls and via the **Backups** pane in the VM window:

```json
{
  "action": "configure",
  "vm": "My Debian Anki",
  "app": "Anki",
  "paths": ["~/.local/share/Anki2"],
  "keep": 10
}
```

#### Common App Data Paths on Debian
| Application Type | Typical Paths to Register in `virtual_machine_backup` |
| :--- | :--- |
| **Anki (Official Tarball / APT)** | `["~/.local/share/Anki2"]` (`collection.anki2`, `collection.media/`, `addons21/`, `prefs21.db`) |
| **Anki (Flatpak)** | `["~/.var/app/net.ankiweb.Anki/data/Anki2"]` |
| **Standard XDG Desktop App** | `["~/.local/share/<app>", "~/.config/<app>"]` |
| **Flatpak Desktop App** | `["~/.var/app/<app-id>/data", "~/.var/app/<app-id>/config"]` |
| **System / Self-Hosted Service** | `["/var/lib/<service>", "/etc/<service>"]` (stop or rely on online SQLite backup) |

- **When to run `action: "create"`:** Whenever the user asks to back up their app data, or right before upgrading the app/OS. `virtual_machine_backup` runs **Borg + borgmatic** (`repokey`-encrypted, deduplicated, zstd-compressed) inside the running Debian guest into `/var/backups/vmm/borg` on native guest ext4, checkpointing SQLite WAL databases before archiving.
- **Forking a VM with its backups:** Because the Borg repository lives inside the VM's disk (and its passphrase/cache are copied beside `disk.img` on clone), forking a VM via `virtual_machine_create(cloneFrom: "<vm>")` preserves its backup history too.

---

## General Hygiene & Web Previews

- **Fork before risky experiments:** Pause or stop a VM and call `virtual_machine_create(cloneFrom: "<vm>")` for instant 10ms rollback capability.
- **Web apps inside a VM:** Start servers with `virtual_machine_exec(background: true)` and expose ports with `virtual_machine_port_forward(action: "open")` to get a local `http://127.0.0.1:<port>` URL.
- **Cleanup:** Pause app-specific VMs (`virtual_machine_control(action: "pause")`) when not in use to save Mac RAM, and `delete` disposable test VMs when finished.
