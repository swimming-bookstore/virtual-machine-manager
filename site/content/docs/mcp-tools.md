+++
title = "13-Tool MCP Reference"
description = "Exhaustive schema, parameter tables, and JSON payloads for all 13 MCP tools exposed by virtual-machine-worker mcp."
weight = 40

[extra]
category = "AI Agents & MCP"
+++

`virtual-machine-worker mcp` exposes **9 core VM lifecycle, execution, GUI, console, and backup tools** plus **4 official bundled plugin tools** (`virtual_machine_memory`, `virtual_machine_share`, `virtual_machine_port_forward`, and `virtual_machine_checkpoint`).

---

## 1. `virtual_machine_list`

Returns `snapshotReady` (whether the golden OpenPGP-verified Debian 13 base image exists) and all registered virtual machines with state, guest IP, hardware resources, VirtioFS shared folders, Borg backup summary, and `vmm-memory` status.

- **Parameters:** `{}` *(none)*

```json
{
  "appRunning": true,
  "snapshotReady": true,
  "machines": [
    {
      "name": "My Debian Anki",
      "key": "avlosmypr90q4acw",
      "state": "running",
      "sshReady": true,
      "ip": "192.168.64.2",
      "cpu": 2,
      "memoryGB": 4,
      "diskGB": 16,
      "sharedFolders": [],
      "backup": {
        "configured": true,
        "count": 4,
        "paths": ["/home/debian/.local/share/Anki2"],
        "repoPath": "/var/backups/vmm/borg"
      },
      "memory": {
        "enabled": true,
        "hasMemory": true,
        "hasSoul": true,
        "skills": ["upgrade-anki.md"]
      }
    }
  ]
}
```

---

## 2. `virtual_machine_create`

Creates a Debian 13 virtual machine using `~10ms` APFS copy-on-write disk cloning (`clonefile(2)`) from the shut-down golden Debian image (or forked from an existing stopped or paused VM) and cold-boots it with your chosen hardware.

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `name` | `string` | Auto-generated | Display name for the virtual machine (e.g. `"My Debian Anki"`). |
| `cloneFrom` | `string` | — | Optional name or key of an existing **stopped or paused** VM to fork instead of the golden snapshot. |
| `cpu` | `integer` | `2` | Virtual CPU core count (any supported core count cold-boots cleanly). |
| `memoryGB` | `integer` | `2` | Guest RAM allocation in GiB (any supported size cold-boots cleanly). |
| `diskGB` | `integer` | `20` | Disk size in GiB (sparse APFS image; Debian expands its LVM/`ext4` root volume in early `bootcmd` before `waitForSsh` returns). |
| `sharedFolders` | `array` | `[]` | Array of `{ hostPath, guestPath, readOnly? }` VirtioFS mounts (`readOnly` defaults to `true`). |
| `deleteProtected` | `boolean` | `true` | Lock the created VM against accidental `delete` calls (`false` for disposable test VMs). |
| `start` | `boolean` | `true` | Boot immediately in Virtual Machine Manager just like a manual start. |
| `waitForSsh` | `boolean` | `true` | Wait until SSH is authenticated and first-boot `cloud-init` / root expansion has settled, then return the guest IPv4 address. |

---

## 3. `virtual_machine_control`

Manages VM lifecycle state, renames machines, locks/unlocks delete protection, toggles dynamic VirtIO memory ballooning live, updates hardware while stopped, or deletes clones.

| Parameter | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `vm` | `string` | **Yes** | VM name, key, or `disk.img` path. |
| `action` | `string` | **Yes** | One of: `"start"`, `"pause"`, `"resume"`, `"stop"`, `"delete"`, `"rename"`, `"configure"`, `"protect"`, `"unprotect"`. |
| `waitForSsh` | `boolean` | No | Wait for SSH readiness on `"start"` or `"resume"` (default: `true`). |
| `name` | `string` | For `"rename"` | New display name (moves `machines/<name>/` and syncs plugins/memory). |
| `cpu` | `integer` | For `"configure"` | New CPU core count (**requires stopped VM**). |
| `memoryGB` | `integer` | For `"configure"` | New RAM in GiB (**requires stopped VM**). |
| `diskGB` | `integer` | For `"configure"` | New disk size in GiB (**requires stopped VM**; grows only). |
| `memoryBalloon` | `boolean` | For `"configure"` | Enable or disable dynamic `virtio_balloon` reclaim under macOS memory pressure (**live-toggleable while running, paused, or stopped**; default: `true`). |
| `sharedFolders` | `array` | For `"configure"` | Replace VirtioFS mounts `{ hostPath, guestPath, readOnly? }` (live on running VMs with `vmmshares`). |

---

## 4. `virtual_machine_exec`

Executes a non-interactive shell command inside a running Debian VM over SSH as `debian` (passwordless `sudo` enabled). If `vmm-memory` is enabled on the VM and has not been bootstrapped in the current MCP session, the first call automatically attaches `"vmMemory"` (`SOUL.md`, `MEMORY.md`, `skills`) to the response.

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `vm` | `string` | **Required** | VM name, key, or disk path. |
| `command` | `string` | **Required** | Shell command executed inside Debian. |
| `cwd` | `string` | `/home/debian` | Working directory inside the guest. |
| `env` | `object` | `{}` | Key-value map of environment variables (`{ "DEBIAN_FRONTEND": "noninteractive" }`). |
| `stdin` | `string` | — | Optional UTF-8 string piped to standard input. |
| `timeoutMs` | `integer` | `120000` | Execution timeout in milliseconds (max `600000`). |
| `background` | `boolean` | `false` | Detach immediately and return `{ pid, logPath }` for management via `virtual_machine_process`. |

---

## 5. `virtual_machine_process`

Inspects or terminates background guest commands launched with `virtual_machine_exec(background: true)`.

| Parameter | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `vm` | `string` | **Yes** | VM name, key, or disk path. |
| `action` | `string` | **Yes** | One of: `"status"`, `"logs"`, `"kill"`. |
| `pid` | `integer` | **Yes** | Guest PID returned by `virtual_machine_exec`. |
| `logPath` | `string` | No | Log file path returned by `virtual_machine_exec`. |
| `tailLines` | `integer` | No | Number of trailing log lines to return for `"logs"` (default: `80`). |

---

## 6. `virtual_machine_files`

Reads or writes UTF-8 files directly, or transfers arbitrary binary files and directories recursively between macOS and Debian over SFTP.

| Parameter | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `vm` | `string` | **Yes** | VM name, key, or disk path. |
| `action` | `string` | **Yes** | One of: `"read"`, `"write"`, `"upload"`, `"download"`. |
| `guestPath` | `string` | **Yes** | Absolute path inside Debian. |
| `content` | `string` | For `"write"` | UTF-8 text content to write to `guestPath`. |
| `hostPath` | `string` | For `"upload"` / `"download"` | File or directory path on the Mac host. |

---

## 7. `virtual_machine_port_forward`

Bundled via the official **`vmm-ports`** plugin. Manages persisted (`ports.json`, reconnecting automatically whenever the VM boots or resumes) or ephemeral (`persist: false`) `127.0.0.1:<hostPort> → <guestPort>` SSH port forwards.

| Parameter | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `action` | `string` | No | `"list"` (default), `"add"` (alias `"open"`), `"remove"` (alias `"close"`), `"toggle"`, `"enable_vm"`, `"disable_vm"`. |
| `vm` | `string` | Except cross-VM `"list"` | Target virtual machine name, key, or disk path. |
| `guestPort` | `integer` | For `"add"`/`"open"` | TCP port inside Debian (`1..65535`; defaults to `hostPort` when `hostPort` is given). |
| `hostPort` | `integer` | No | Local `127.0.0.1` port on macOS (`1..65535`; auto-assigned when omitted on `"add"`/`"open"`, preferring `guestPort` if free). |
| `label` | `string` | No | Optional short label (e.g. `"Zola preview"`, `"Postgres"`). |
| `persist` | `boolean` | No | Save rule in `ports.json` and show in **Inspector ▸ Port Forwards** (default `true`; pass `false` for an ephemeral session-only tunnel). |
| `enabled` | `boolean` | No | Explicit on/off state for `"add"` or `"toggle"` (flips current state if omitted on `"toggle"`). |

---

## 8. `virtual_machine_console`

Out-of-band VirtIO serial console (`/dev/hvc0`) that operates **without SSH, `cloud-init`, or guest networking**. Ideal for inspecting kernel boot logs or logging into `serial-getty@hvc0` (`debian` / `debian`) to repair broken firewall or `sshd` configs.

| Parameter | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `vm` | `string` | **Required** | VM name, key, or disk path. |
| `input` | `string` | — | Raw keystrokes sent to `/dev/hvc0` (append `\n` to submit a line). |
| `until` | `string` | — | Substring to wait for in new output (e.g. `"login:"`, `"Password:"`, `"$ "`). |
| `waitMs` | `integer` | `0` / `1500` / `10000` | Wait budget in ms (`1500` when `input` set, `10000` when `until` set, max `120000`). |
| `offset` | `integer` | Trailing log | Byte offset in `console.out` for incremental streaming. |
| `maxBytes` | `integer` | `16384` | Max bytes returned (max `262144`). |
| `stripAnsi` | `boolean` | `true` | Strip ANSI escape codes and normalize CR/LF. |

---

## 9. `virtual_machine_gui`

Playwright-style semantic GUI automation for **any Linux desktop app or browser** inside the XFCE session via `AT-SPI2` + live framebuffer capture. See the dedicated [AT-SPI2 GUI Automation Guide](/docs/gui-automation/) for patterns.

| Parameter | Type | Description |
| :--- | :--- | :--- |
| `vm` | `string` | **Required.** Target running VM. |
| `action` | `string` | **Required.** `"snapshot"`, `"elements"`, `"click_element"`, `"wait_for"`, `"screenshot"`, `"open_url"`, `"windows"`, `"focus"`, `"close"`, `"type"`, `"key"`, `"click"`, `"double_click"`, `"move"`, `"scroll"`. |
| `name` | `string` | Accessible label/text to match for `"click_element"` or `"wait_for"`. |
| `role` | `string` | Optional AT-SPI2 role filter (`"button"`, `"link"`, `"input"`, `"tab"`, `"menu"`, `"heading"`). |
| `app` | `string` | Optional application filter (`"Firefox"`, `"Anki"`). |
| `query` | `string` | Text substring filter for `"snapshot"` or `"elements"`. |
| `nth` | `integer` | 0-based match index when multiple elements match `"click_element"` (default `0`). |
| `title` | `string` | Window title substring for `"focus"`, `"close"`, or `"wait_for"`. |
| `download` / `filename` | `boolean` / `string` | For `"wait_for"`: wait until a file finishes downloading in `~/Downloads`. |
| `url` | `string` | HTTP(S) URL to launch in Firefox inside the VM (`action: "open_url"`). |
| `text` / `delayMs` | `string` / `integer` | Text to type for `"type"` (default `30` ms per keystroke). |
| `key` | `string` | X11 key or combo for `"key"` (`"Return"`, `"Tab"`, `"Escape"`, `"ctrl+l"`, `"alt+F10"`). |
| `x`, `y` | `integer` | Pixel coordinates (`0..1280`, `0..800`) for low-level `"click"`, `"double_click"`, `"move"`, `"scroll"`. |
| `screenshotAfter` | `boolean` | Capture and return a PNG screenshot right after an action (default `false`). |
| `savePath` | `string` | Optional macOS host file path to write the captured PNG screenshot. |

---

## 10. `virtual_machine_backup`

Configures, creates, lists, validates, and restores encrypted **Borg + borgmatic** (`repokey`) archives inside the Debian VM (`/var/backups/vmm/borg` by default). See [Per-App VMs & Borg Backups](/docs/per-app-vms-backups/).

| Parameter | Type | Description |
| :--- | :--- | :--- |
| `action` | `string` | `"configure"`, `"create"`, `"restore"`, `"list"`, `"delete"`, `"validate"`, `"get_yaml"`, `"set_yaml"`, `"generate_config"`. |
| `vm` | `string` | Target VM (optional on `"list"` to inspect backups across all VMs). |
| `app` | `string` | App label (e.g. `"Anki"`, `"Vaultwarden"`, `"GnuCash"`). |
| `paths` | `string[]` | Guest paths on native `ext4` to archive (e.g. `["~/.local/share/Anki2"]`). |
| `sqliteDatabases` | `object[]` | Native borgmatic SQLite online dump configs (`[{ name, path, restorePath? }]`). |
| `keep` | `integer` | Maximum snapshots retained (default `10`). |
| `label` | `string` | Optional label on `"create"` (e.g. `"before-upgrade"`; alias: `note`). |
| `backupId` | `string` | Archive ID for `"restore"` or `"delete"` (defaults to `"latest"` on restore; alias: `id`). |
| `preBackup` | `boolean` | Take a safety pre-restore snapshot before overwriting guest files (default `true`). |
| `excludePatterns` / `patterns` | `string[]` | Borgmatic exclude globs or ordered `+` / `-` / `!` pattern rules. |
| `destination` | `string` | Custom guest directory for the Borg repository (default `/var/backups/vmm/borg`). |

---

## 11. `virtual_machine_memory`

Bundled via the official **`vmm-memory`** plugin. Provides persistent, human-editable Markdown memory (`SOUL.md`, `MEMORY.md`, `skills/*.md`, `daily/YYYY-MM-DD.md`) with local SQLite WAL + FTS5 BM25 search per VM. See [VM Memory & Plugins](/docs/vm-memory-plugins/).

| Parameter | Type | Description |
| :--- | :--- | :--- |
| `action` | `string` | **Required.** `"bootstrap"`, `"search"`, `"get"`, `"write"`, `"log"`, `"forget"`, `"consolidate"`, `"list"`, `"enable_vm"`, `"disable_vm"`. |
| `vm` / `env` | `string` | Target VM name/key (e.g. `"My Debian Anki"`) or `"global"`. |
| `target` | `string` | For `"write"`: `"soul"`, `"memory"`, `"skill"`, or `"daily"`. |
| `name` | `string` | Skill slug (when `target: "skill"`) or `YYYY-MM-DD` (when `target: "daily"`). |
| `content` / `mode` | `string` | Markdown text for `"write"`; `mode` is `"replace"` (default) or `"append"`. |
| `query` / `layer` / `scope` | `string` | BM25 FTS5 query for `"search"`; `layer` (`"all"`, `"semantic"`, `"episodic"`, `"skills"`), `scope` (`"env"`, `"global"`, `"all"`). |
| `kind` / `summary` / `details` | `string` | For `"log"`: append an episodic `"observation"`, `"decision"`, `"fix"`, or `"session"` entry. |

---

## 12. `virtual_machine_share`

Bundled via the official **`vmm-share`** plugin. Adds, toggles, lists, or removes macOS VirtioFS shared folders (`VZMultipleDirectoryShare`) **on the fly while a VM is running** without restarting, and allows locking folder sharing on or off per VM.

| Parameter | Type | Description |
| :--- | :--- | :--- |
| `vm` | `string` | **Required.** Target VM name, key, or disk path. |
| `action` | `string` | **Required.** `"list"`, `"add"`, `"remove"`, `"toggle"`, `"enable_vm"`, `"disable_vm"`. |
| `hostPath` | `string` | Mac directory path to share (required for `"add"`). |
| `guestPath` | `string` | Guest mount path inside Debian (defaults to `"/mnt/<folder-name>"` on `"add"`, required on `"remove"` and `"toggle"`). |
| `readOnly` | `boolean` | Mount read-only inside Debian and hypervisor (default `true`). |
| `enabled` | `boolean` | Explicit on/off state for `"add"` or `"toggle"` (flips current state if omitted on `"toggle"`). |

---

## 13. `virtual_machine_checkpoint`

Bundled via the official **`vmm-checkpoints`** plugin. Creates, lists, restores, or deletes instant **~10ms APFS copy-on-write** full-VM checkpoints (`disk.img`, `nvram.bin`, hardware/share/port configs, and live/paused `.vzvmsave` RAM state). Works seamlessly while the VM is **running, paused, or stopped**—running VMs automatically flush guest buffers, micro-pause to capture RAM + APFS-clone disk, and resume.

| Parameter | Type | Description |
| :--- | :--- | :--- |
| `vm` | `string` | **Required.** Target VM name, key, or disk path. |
| `action` | `string` | **Required.** `"list"`, `"create"`, `"restore"`, `"delete"`, `"enable_vm"`, `"disable_vm"`. |
| `id` | `string` | Checkpoint ID (required for `"restore"` and `"delete"`; alias: `checkpointId`). |
| `label` | `string` | Optional checkpoint label for `"create"` (e.g. `"Before apt dist-upgrade"`; alias: `name`). |
| `preCheckpoint` | `boolean` | Take a safety `"auto-pre-restore"` checkpoint before rolling back on `"restore"` (default `true`). |
