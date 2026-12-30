# AI Agents & MCP Server Guide

Virtual Machine Manager bundles a zero-dependency **Model Context Protocol (MCP)** stdio server inside `virtual-machine-worker`. Any MCP-compatible coding agent or desktop assistant can spin up isolated Debian 13 desktops, execute shell commands, transfer files, forward ports, automate GUI apps, and snapshot encrypted app data.

---

## 1. Client Configuration

Add `virtual-machine-worker` with the `mcp` subcommand to your MCP client config (such as Claude Desktop's `claude_desktop_config.json`, Cursor's `.cursor/mcp.json`, or Antigravity's MCP settings):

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

> [!TIP]
> If you run the app directly from your build folder rather than `/Applications`, point `"command"` to `<repo>/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker`.

For agents that support **Agent Skills** and **Antigravity Plugins**:
- Repository Agent Skill: [`.agents/skills/virtual-machine/SKILL.md`](../.agents/skills/virtual-machine/SKILL.md)
- Global Antigravity Plugin (enforces the **VM-First Isolated Sandbox Rule** globally across all sessions, even when no host workspace is open): copy (`cp -RL`) or symlink [`integrations/antigravity/virtual-machine-manager`](../integrations/antigravity/virtual-machine-manager) to `~/.gemini/config/plugins/virtual-machine-manager`.

---

## 2. Prerequisite: Golden Snapshot

Before an agent creates its first VM, check `virtual_machine_list`:
- If `snapshotReady` is `true`, `virtual_machine_create` clones new Debian 13 VMs in **~10ms** using APFS copy-on-write.
- If `snapshotReady` is `false`, run **Quick Start** once inside `Virtual Machine Manager.app` to download and OpenPGP-verify the base Debian 13 image.

---

## 3. Tool Reference (`virtual_machine_*`)

### Lifecycle & Cloning
- **`virtual_machine_list`** — Returns `snapshotReady` and all registered VMs (`name`, `key`, `state`, `ip`, `cpu`, `memoryGB`, `memoryBalloon`, `diskGB`, `deleteProtected`, `sharedFolders`, `backup`, and per-VM `memory` status when present).
- **`virtual_machine_create`** — Clones a VM disk in ~10ms via APFS copy-on-write from the shut-down golden Debian image (or forks an existing stopped/paused VM via `cloneFrom`) and cold-boots it cleanly. Supports any `cpu`, `memoryGB`, and `diskGB` (default `20` GiB; auto-expands LVM/`ext4` in early `bootcmd` before `waitForSsh` returns), `deleteProtected`, and `start: true`.
- **`virtual_machine_control`** — Lifecycle, hardware, memory-balloon, and delete-protection management: `start`, `pause`, `resume`, `stop`, `rename`, `configure` (CPU, RAM, disk size while stopped; `memoryBalloon` live-toggleable even while running or paused), `protect` / `unprotect`, and `delete`. (Use `virtual_machine_share` for folder sharing.)

### Execution, Files & Networking
- **`virtual_machine_exec`** — Executes non-interactive commands over SSH (`command`, `cwd`, `env`, `stdin`, `timeoutMs`, or `background: true` returning a `pid`). Automatically attaches `"vmMemory"` (`SOUL.md`, `MEMORY.md`, `skills`) on the first command of a session if maintenance memory is enabled and not yet bootstrapped.
- **`virtual_machine_process`** — Manages background commands started via `virtual_machine_exec`: check `status`, tail `logs`, or `kill` by `pid`.
- **`virtual_machine_files`** — In-VM source authoring, searching, refactoring, and transfer (`read` with optional `startLine`/`endLine`/`lineNumbers`, `grep` with regex/`contextLines`/`glob`/`maxMatches`, `write`, `write_batch`, `edit` with exact `target` or line-bounded `startLine`+`endLine`+optional `anchor`, `list` directly on guest `ext4`, plus explicit `upload` and `download` between macOS and Debian).
- **`virtual_machine_port_forward`** — Manages persisted (`ports.json`, auto-reconnecting on VM boot/resume) or ephemeral (`persist: false`) `127.0.0.1:<hostPort> → <guestPort>` TCP tunnels (`list`, `add`/`open`, `remove`/`close`, `toggle`, `enable_vm`, `disable_vm`).
- **`virtual_machine_console`** — Out-of-band VirtIO serial console (`/dev/hvc0`) that works without SSH, networking, or `cloud-init`. Ideal for inspecting early boot output or repairing broken network/SSH configuration.

### Semantic Desktop GUI Automation (`virtual_machine_gui`)
Instead of fragile pixel-coordinate guessing, `virtual_machine_gui` exposes Linux's **AT-SPI2 accessibility tree** alongside live framebuffer screenshots—giving AI agents Playwright-like semantic control over **any** Linux desktop app or browser:

1. **`snapshot`** — Captures a live PNG screenshot together with open window titles and interactive AT-SPI2 elements (buttons, inputs, links, menus).
2. **`click_element`** — Locates an element by accessible `name` and/or `role`, scrolls it into view if needed, and clicks it.
3. **`wait_for`** — Waits deterministically for a window `title`, element `name`, or completed `download: true` in `~/Downloads`.
4. **`batch`** — Executes an ordered sequence of GUI steps (`click_element`, `wait_ms`, `type`, `key`, `wait_for`, `screenshot`, etc.) in a single tool call using exact AT-SPI2 coordinates.
5. **Low-level actions** — `elements`, `screenshot`, `wait_ms`, `click`, `double_click`, `move`, `scroll`, `type`, `key`, `windows`, `focus`, `close`, and `open_url`.

### Encrypted App Backups (`virtual_machine_backup`)
- **`virtual_machine_backup`** — `configure`, `create`, `restore`, `list`, `delete`, or `validate` SQLite-safe **Borg + borgmatic** archives inside the VM. See [`docs/backups.md`](backups.md) for best practices.


---

## 4. Plugin Architecture & Official `vmm-memory` Plugin

Virtual Machine Manager includes a lightweight plugin host (`src/plugin.rs`) that discovers bundled plugins (`Contents/Resources/plugins/*` or `<repo>/plugins/*`) and user plugins (`<VMM_DIR>/plugins/*`). Each plugin declares a `vmm-plugin.json` manifest and an executable binary that can:

1. Expose standard **MCP tools over stdio** (`<binary> mcp`), aggregated automatically by `virtual-machine-worker mcp`.
2. Subscribe to **VM lifecycle events** (`clone`, `rename`, `delete`) via `<binary> vmm-event` on stdin.
3. Be managed globally or per-VM (`--vm <name>`) via `virtual-machine-worker plugin <list|enable|disable|install|uninstall|run>`.

### Official Plugin: Per-VM Maintenance Memory (`plugins/vmm-memory`)
Bundled out of the box, **`vmm-memory`** adds **`virtual_machine_memory`** so any connected MCP agent remembers how each virtual machine is set up and maintained:

- **Stored with the VM (`machines/<VM>/memory/`):** Human-editable `MEMORY.md` (~4 KB budget), `SOUL.md` (maintenance rules), `skills/*.md` (verified upgrade/maintenance runbooks), and `daily/YYYY-MM-DD.md` change logs indexed locally with SQLite WAL + FTS5 BM25 (`memory.sqlite`).
- **Automatic MCP discovery & session bootstrap:** `virtual_machine_list` surfaces each VM's `memory` summary, and `virtual_machine_exec` auto-injects `SOUL.md` + `MEMORY.md` once on first interaction if the agent did not call `virtual_machine_memory(action: "bootstrap")` first.
- **Per-VM toggle & fork sync:** Toggle per VM in **Inspector ▸ Memory (`⌥⌘7`)**; forking a VM checkpoints SQLite WAL and copies `memory/` into the clone. See [`plugins/vmm-memory/README.md`](../plugins/vmm-memory/README.md).

### Official Plugin: Live VirtioFS Folder Sharing (`plugins/vmm-share`)
Bundled out of the box, **`vmm-share`** adds **`virtual_machine_share`** (`list`, `add`, `remove`, `toggle`, `enable_vm`, `disable_vm`) backed by Apple `Virtualization.framework`'s `VZMultipleDirectoryShare` so Mac folders can be shared, toggled, or unshared **on the fly while a VM is running** without restarting:

- **Global & per-VM toggle:** Toggle globally in **Virtual Machine Manager ▸ Settings… (`⌘,`)** or per VM in **Inspector ▸ Shared Folders (`⌥⌘6`)**. When turned off, host directories are detached from the hypervisor (`0 ms`) and `virtual_machine_share` refuses new mounts. See [`plugins/vmm-share/README.md`](../plugins/vmm-share/README.md).

### Official Plugin: Persisted & Ephemeral Port Forwards (`plugins/vmm-ports`)
Bundled out of the box, **`vmm-ports`** exposes **`virtual_machine_port_forward`** (`list`, `add`/`open`, `remove`/`close`, `toggle`, `enable_vm`, `disable_vm`) storing persisted `127.0.0.1:<hostPort> → <guestPort>` rules in `machines/<VM>/ports.json` (or session-only tunnels when `persist: false`) and supervising background SSH tunnels automatically whenever the VM is running inside Virtual Machine Manager:

- **Global & per-VM toggle:** View and edit all machines' forwards centrally in **Virtual Machine Manager ▸ Settings… (`⌘,`) ▸ Port Forwards**, toggle globally in **Settings… (`⌘,`) ▸ Plugins**, or manage per VM in **Inspector ▸ Port Forwards (`⌥⌘5`)** (with one-click **Open in Browser**). See [`plugins/vmm-ports/README.md`](../plugins/vmm-ports/README.md).

### Official Plugin: Instant APFS Checkpoints (`plugins/vmm-checkpoints`)
Bundled out of the box, **`vmm-checkpoints`** adds **`virtual_machine_checkpoint`** (`list`, `create`, `restore`, `delete`, `enable_vm`, `disable_vm`) for `~10ms` zero-copy APFS `clonefile(2)` full-VM snapshots (`disk.img`, `nvram.bin`, `machine-id`, hardware/share/port sidecars, and live/paused `.vzvmsave` RAM state) and in-place rollback:

- **Works while running, paused, or stopped:** On running VMs, Rust flushes guest buffers over SSH (`sync`), coordinates a sub-second hypervisor freeze + RAM state save + ~10 ms APFS clone, and resumes automatically (and auto-resumes on live rollback). Toggle globally in **Virtual Machine Manager ▸ Settings… (`⌘,`)** or per VM in **Inspector ▸ Checkpoints (`⌥⌘3`)**. See [`plugins/vmm-checkpoints/README.md`](../plugins/vmm-checkpoints/README.md).
