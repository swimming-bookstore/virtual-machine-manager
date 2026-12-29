---
name: virtual-machine
description: >-
  VM-first isolated Debian 13 Linux development sandbox, semantic desktop GUI automation,
  and SQLite-safe app backups on macOS via Virtual Machine Manager MCP tools (`virtual_machine_*`).
  Use whenever writing, building, testing, or running new apps/code in an isolated sandbox,
  creating app-specific Linux VMs (e.g. Anki, GnuCash, Vaultwarden), or automating Linux GUI/web apps.
---

# Virtual Machine Skill (`virtual_machine_*`)

Virtual Machine Manager runs OpenPGP-verified **Debian 13 (Trixie)** virtual machines on Apple's `Virtualization.framework` with:
- Full **XFCE graphical desktop** preinstalled (`debian` / `debian`, passwordless `sudo`, `python3`, `git`, `firefox-esr`)
- Instant ~10ms APFS copy-on-write cloning, VM-to-VM forking, and live full-VM checkpoints (`virtual_machine_checkpoint`)
- Direct in-VM source authoring & surgical editing (`virtual_machine_files`: `write_batch`, `write`, `edit`, `read`, `list`)
- **SQLite-safe encrypted backups** using Borg + borgmatic (`repokey`) inside guest `ext4` (`/var/backups/vmm/borg`)

---

## Playbook 1: VM-First Sandboxed Coding, Building & Testing (Default for New Code)

Whenever asked to prototype, write, build, test, or run a new application, service, or untrusted code (when no existing Mac host repository is explicitly targeted):

1. **Discover Existing VMs or Clone an Isolated VM First (No Host Mounts):**
   - Call `virtual_machine_list` first to check `snapshotReady: true` and inspect existing VMs (`name` + `memory.summary`). If a matching project VM already exists, resume/start it (`virtual_machine_control`) and bootstrap its notes (`virtual_machine_memory(action: "bootstrap")`) rather than creating duplicate VMs.
   - Otherwise, call `virtual_machine_create(name: "<project-name>", start: true, waitForSsh: true)` **without `sharedFolders`** (defaults to `2 CPU / 2 GB RAM / 20 GB sparse disk`; pass `cpu: 4, memoryGB: 4` only for heavy builds like Rust or C++), keeping the Mac host filesystem 100% isolated from the build and runtime environment.
   - Note: `snapshots/debian` is a shut-down golden disk image (cloned in ~10ms via APFS CoW, then cold-booted with any `cpu`/`memoryGB`/`diskGB` while `cloud-init` expands LVM/`ext4` before `waitForSsh` returns; live `.vzvmsave` RAM state belongs to per-VM `pause`/`resume` and `virtual_machine_checkpoint`). If a cold boot is interrupted or still shows `sshReady: false`, call `virtual_machine_control(action: "start", vm: "<vm>", waitForSsh: true)` on that VM instead of deleting and recreating it.
2. **Author & Edit Code Directly Inside Guest `ext4` (`/home/debian/<project>`):**
   - Scaffold multiple files in one SSH round-trip using `virtual_machine_files(action: "write_batch", vm: "<vm>", files: [{guestPath: "/home/debian/<project>/...", content: "..."}])`.
   - Apply surgical edits in place using `virtual_machine_files(action: "edit", vm: "<vm>", guestPath: "...", target: "...", replacement: "...")` (or line-bounded `startLine` + `endLine` + optional `anchor`, or `edits: [...]`).
   - Inspect and search files with `virtual_machine_files(action: "read"` with optional `startLine`/`endLine`/`lineNumbers`, `action: "grep"`, or `action: "list")`.
   - **Never** write new project code to macOS `scratch/`, `/tmp`, or `~/...` folders and never mount read-write `sharedFolders` via VirtioFS as an editing shortcut unless the user explicitly asks to share a Mac folder.
3. **Compile, Test & Run Inside Debian:**
   - Install toolchains (`cargo`, `rustc`, `nodejs`, `pytest`, etc.), compile, and run tests strictly inside the VM via `virtual_machine_exec`.
   - Launch servers via `virtual_machine_exec(background: true)` (avoid Firefox-restricted ports like `4190` ManageSieve; prefer `8080` or `3000`).
   - Expose localhost previews via `virtual_machine_port_forward(action: "add", vm: "<vm>", guestPort: 8080, label: "Web preview")` (persisted in `ports.json` by default; pass `persist: false` for a session-only tunnel) and capture screenshots or automate browser flows inside the VM via `virtual_machine_gui(action: "open_url")` → `wait_for` → `snapshot` / `click_element`.
4. **Git History, Curated VM Memory & Explicit Host Export Only:**
   - Initialize `git init` inside `/home/debian/<project>` and commit milestones so in-VM source code has clean version history.
   - Whenever you create or modify a project, service, or port inside a VM, write a concise summary (<4 KB, starting with project path & stack) via `virtual_machine_memory(action: "write", target: "memory", vm: "<vm>")` so future `virtual_machine_list` calls immediately surface `memory.summary`.
   - Only export files to macOS via `virtual_machine_files(action: "download", vm: "<vm>", guestPath: "/home/debian/<project>", hostPath: "/Users/.../my-app")` when the user explicitly asks to save or copy files to a Mac host path.

---

## Tool Overview

- `virtual_machine_list`: Check `snapshotReady` and inspect VMs (`name`, `key`, `state`, `ip`, `cpu`, `memoryGB`, `memoryBalloon`, `diskGB`, `deleteProtected`, `sharedFolders`, `backup`, and per-VM `memory` status).
- `virtual_machine_create`: Clone a VM disk in ~10ms via APFS CoW from the shut-down golden Debian image (or fork via `cloneFrom`) and cold-boot cleanly in Virtual Machine Manager (`start: true`, `waitForSsh: true` waits for SSH + LVM/`ext4` expansion). Omit `sharedFolders` by default for sandbox isolation.
- `virtual_machine_control`: `start`, `pause`, `resume`, `stop`, `rename`, `configure` (CPU/RAM/disk while stopped; `memoryBalloon` live-toggleable while running, paused, or stopped), `protect` / `unprotect`, or `delete`.
- `virtual_machine_files`: `read` (full or `startLine`/`endLine`/`lineNumbers`), `grep`, `write`, `write_batch`, `edit` (exact `target` or line-bounded `startLine`+`endLine`+`anchor`), `list` directly on guest `ext4`, plus explicit `upload` / `download` between macOS and Debian.
- `virtual_machine_exec`: Run non-interactive commands over SSH (`command`, `cwd`, `env`, `stdin`, `timeoutMs`, or `background: true`).
- `virtual_machine_process`: Check `status`, tail `logs`, or `kill` a background process by `pid`.
- `virtual_machine_port_forward`: Persisted (`ports.json`, auto-reconnects on boot/resume) or ephemeral (`persist: false`) `127.0.0.1:<hostPort> → <guestPort>` tunnels (`list`, `add`/`open`, `remove`/`close`, `toggle`, `enable_vm`, `disable_vm`).
- `virtual_machine_gui`: Semantic AT-SPI2 desktop & browser control (`open_url` auto-unlocks XFCE desktop if at LightDM greeter, `snapshot`, `click_element`, `batch`, `wait_for`, `wait_ms`, `focus`, `screenshot`).
- `virtual_machine_checkpoint`: Instant ~10ms APFS copy-on-write full-VM checkpoints (`create`, `restore`, `list`, `delete`).
- `virtual_machine_share`: Live VirtioFS shared folder toggle (`list`, `add`, `remove`, `toggle`, `enable_vm`, `disable_vm`) when the user explicitly requests host folder sharing.
- `virtual_machine_backup`: Encrypted **Borg + borgmatic** (`repokey`) backups inside guest `ext4` (`/var/backups/vmm/borg`).
- `virtual_machine_memory`: Per-VM maintenance memory (`MEMORY.md`, `SOUL.md`, `skills/*.md`, `daily/YYYY-MM-DD.md`, SQLite FTS5 search, plus `enable_vm` / `disable_vm`).
- `virtual_machine_console`: Out-of-band VirtIO serial console (`/dev/hvc0`) requiring no SSH or networking.

---

## Playbook 2: Creating App-Specific VMs & SQLite-Safe Backups (e.g. `My Debian Anki`)

1. **Create a Clearly Named VM:** Call `virtual_machine_create(name: "My Debian Anki", diskGB: 16)`.
2. **Never Put Live App Databases on VirtioFS:** Keep all SQLite WAL databases (`collection.anki2`, browser profiles, `/var/lib/...`) on native guest `ext4`—macOS VirtioFS FUSE breaks SQLite WAL/`mmap` locking.
3. **Install App Matching `uname -m` (`aarch64` / `x86_64`)** via `virtual_machine_exec`.
4. **Register App Data Paths with `virtual_machine_backup`:**
   ```json
   { "action": "configure", "vm": "My Debian Anki", "app": "Anki", "paths": ["~/.local/share/Anki2"], "keep": 10 }
   ```
