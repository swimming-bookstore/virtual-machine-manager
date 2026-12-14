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

For agents that support **Agent Skills**, this repository also ships a ready-to-use playbook at [`.agents/skills/virtual-machine/SKILL.md`](../.agents/skills/virtual-machine/SKILL.md).

---

## 2. Prerequisite: Golden Snapshot

Before an agent creates its first VM, check `virtual_machine_list`:
- If `snapshotReady` is `true`, `virtual_machine_create` clones new Debian 13 VMs in **~10ms** using APFS copy-on-write.
- If `snapshotReady` is `false`, run **Quick Start** once inside `Virtual Machine Manager.app` to download and OpenPGP-verify the base Debian 13 image.

---

## 3. Tool Reference (`virtual_machine_*`)

### Lifecycle & Cloning
- **`virtual_machine_list`** — Returns `snapshotReady` and all registered VMs (`name`, `key`, `state`, `ip`, `cpu`, `memoryGB`, `diskGB`, `sharedFolders`, `backup`).
- **`virtual_machine_create`** — Creates a VM in ~10ms from the golden Debian snapshot, or forks an existing stopped/paused VM via `cloneFrom`. Supports `cpu`, `memoryGB`, `diskGB` (auto-expands LVM root on boot), and `start: true`.
- **`virtual_machine_control`** — Lifecycle and hardware management: `start`, `pause`, `resume`, `stop`, `rename`, `configure` (CPU, RAM, disk size, VirtioFS shares while stopped), and `delete`.

### Execution, Files & Networking
- **`virtual_machine_exec`** — Executes non-interactive commands over SSH (`command`, `cwd`, `env`, `stdin`, `timeoutMs`, or `background: true` returning a `pid`).
- **`virtual_machine_process`** — Manages background commands started via `virtual_machine_exec`: check `status`, tail `logs`, or `kill` by `pid`.
- **`virtual_machine_files`** — Transfers data cleanly between macOS and Debian (`read`, `write`, `upload`, `download`).
- **`virtual_machine_port_forward`** — Manages `127.0.0.1:<hostPort>` TCP tunnels to guest services (`open`, `list`, `close`).
- **`virtual_machine_console`** — Out-of-band VirtIO serial console (`/dev/hvc0`) that works without SSH, networking, or `cloud-init`. Ideal for inspecting early boot output or repairing broken network/SSH configuration.

### Semantic Desktop GUI Automation (`virtual_machine_gui`)
Instead of fragile pixel-coordinate guessing, `virtual_machine_gui` exposes Linux's **AT-SPI2 accessibility tree** alongside live framebuffer screenshots—giving AI agents Playwright-like semantic control over **any** Linux desktop app or browser:

1. **`snapshot`** — Captures a live PNG screenshot together with open window titles and interactive AT-SPI2 elements (buttons, inputs, links, menus).
2. **`click_element`** — Locates an element by accessible `name` and/or `role`, scrolls it into view if needed, and clicks it.
3. **`wait_for`** — Waits deterministically for a window `title`, element `name`, or completed `download: true` in `~/Downloads`.
4. **Low-level actions** — `elements`, `screenshot`, `click`, `double_click`, `move`, `scroll`, `type`, `key`, `windows`, `focus`, `close`, and `open_url`.

### Encrypted App Backups (`virtual_machine_backup`)
- **`virtual_machine_backup`** — `configure`, `create`, `restore`, `list`, `delete`, or `validate` SQLite-safe **Borg + borgmatic** archives inside the VM. See [`docs/backups.md`](backups.md) for best practices.
