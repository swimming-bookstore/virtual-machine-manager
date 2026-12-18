+++
title = "VM Memory & Plugins"
description = "Give AI agents persistent per-VM maintenance memory (SOUL.md, MEMORY.md, SQLite FTS5) and build custom Virtual Machine Manager plugins."
weight = 70

[extra]
category = "Data Safety & Memory"
+++

## Why Virtual Machines Need Persistent Agent Memory

When different coding agents (Claude Code today, Cursor tomorrow, Codex next week) connect to a long-lived VM like `My Debian Anki` or `Work Postgres Sandbox`, a stateless agent would otherwise waste turns rediscovering where packages are installed, which systemd services exist, or what backup precautions are required.

Virtual Machine Manager ships with **`vmm-memory`** (`plugins/vmm-memory`), an official native Rust plugin that stores **human-readable Markdown memory** right beside each VM's `disk.img` and indexes it locally with macOS system `libsqlite3` (WAL + FTS5 BM25 ranking).

---

## Storage Layout (`machines/<VM>/memory/`)

```text
~/Library/Application Support/virtual-machine-manager/machines/My Debian Anki/
├── disk.img
├── hardware.json
└── memory/
    ├── SOUL.md                 # Invariant maintenance rules & safety guardrails for this VM
    ├── MEMORY.md               # Curated ~4 KB summary: installed apps, paths, ports, Borg config
    ├── skills/
    │   └── upgrade-anki.md     # Verified step-by-step maintenance runbooks specific to this VM
    ├── daily/
    │   └── 2026-12-16.md       # Append-only episodic log of fixes, upgrades, and observations
    └── memory.sqlite           # Local SQLite WAL + FTS5 BM25 search index (auto-synced)
```

<div class="callout tip">
<div class="callout-title">100% Human-Editable Markdown</div>

You can edit `SOUL.md`, `MEMORY.md`, or any file in `skills/` directly in your favorite text editor or **Inspector ▸ Memory (`⌥⌘5`)**. `vmm-memory` automatically detects external file changes and re-indexes `memory.sqlite` on the next read or search.

</div>

---

## Automatic Session Bootstrap & Fork Synchronization

1. **Zero Extra MCP Config:** `virtual-machine-worker mcp` automatically hosts `vmm-memory` and exposes `virtual_machine_memory` over the same stdio connection.
2. **Automatic First-Command Injection:** If an agent runs `virtual_machine_exec` (or sends input to `virtual_machine_console`) on a VM with memory enabled *without* calling `virtual_machine_memory(action: "bootstrap")` first, `McpServer` automatically attaches `"vmMemory"` (`SOUL.md`, `MEMORY.md`, and `skills` names) once on that first response.
3. **Lifecycle & Fork Sync:**
   - **Forking (`cloneFrom`):** Checkpoints `memory.sqlite` (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies `memory/` into the cloned VM so forks inherit the parent VM's exact runbooks and history.
   - **Renaming / Deleting:** Moves or removes `machines/<VM>/memory/` atomically alongside the VM folder.

---

## Using `virtual_machine_memory`

### Curating `SOUL.md`, `MEMORY.md`, and Runbooks (`write`)

```json
{
  "action": "write",
  "vm": "My Debian Anki",
  "target": "soul",
  "mode": "replace",
  "content": "# Maintenance Rules\n- Keep Anki SQLite databases on native ext4 (~/.local/share/Anki2).\n- Always run virtual_machine_backup(action: \"create\") before upgrading Anki."
}
```

Save a reusable runbook under `skills/upgrade-anki.md`:

```json
{
  "action": "write",
  "vm": "My Debian Anki",
  "target": "skill",
  "name": "upgrade-anki",
  "content": "# Upgrading Official Anki on Debian 13 (aarch64)\n1. Create Borg backup...\n2. Fetch latest linux-aarch64.tar.zst..."
}
```

### Logging Episodic Fixes & Searching with BM25 (`log` & `search`)

Record a fix or decision into `daily/YYYY-MM-DD.md`:

```json
{
  "action": "log",
  "vm": "My Debian Anki",
  "kind": "fix",
  "agent": "claude-code",
  "summary": "Installed fonts-noto-cjk and mpv to fix missing kanji glyphs and card audio",
  "tags": ["anki", "audio", "cjk"]
}
```

Search across semantic memory, skills, and daily logs using SQLite FTS5 BM25:

```json
{
  "action": "search",
  "vm": "My Debian Anki",
  "query": "kanji audio mpv",
  "layer": "all",
  "scope": "env"
}
```

### Enabling or Disabling Memory Per VM

Toggle **Memory** per VM in **Inspector ▸ Memory (`⌥⌘5`)**, or from the command line (for example, disabling memory on short-lived throwaway test VMs):

```bash
virtual-machine-worker plugin disable vmm-memory --vm "Disposable CI Sandbox"
virtual-machine-worker plugin enable vmm-memory --vm "My Debian Anki"
```

---

## Official Bundled Plugins

Out of the box, `virtual-machine-manager.app` ships four zero-daemon Rust plugins that can be toggled globally in **Settings… (`⌘,`)** or per virtual machine in the **Inspector**:

| Plugin ID | Inspector Tab | MCP Tool | Purpose |
| :--- | :--- | :--- | :--- |
| `vmm-memory` | **Memory (`⌥⌘5`)** | `virtual_machine_memory` | Human-editable `SOUL.md`, `MEMORY.md`, `skills/*.md`, and daily logs with SQLite FTS5 search. |
| `vmm-share` | **Shared Folders (`⌥⌘6`)** | `virtual_machine_share` | Zero-reboot live VirtioFS Mac folder sharing via `VZMultipleDirectoryShare` (`0 ms`). |
| `vmm-ports` | **Port Forwards (`⌥⌘7`)** | `virtual_machine_port_forward` | Persisted (`ports.json`) or ephemeral (`persist: false`) `127.0.0.1:<hostPort> → <guestPort>` SSH tunnels supervised automatically on VM boot/resume. |
| `vmm-checkpoints` | **Checkpoints (`⌥⌘8`)** | `virtual_machine_checkpoint` | Instant ~10ms APFS `clonefile(2)` full-VM disk + RAM-state snapshots & rollback. |

---

## Authoring Custom VMM Plugins

Virtual Machine Manager includes an extensible plugin host (`src/plugin.rs`) that discovers plugins from:
- **Bundled plugins:** `virtual-machine-manager.app/Contents/Resources/plugins/*` (or `<repo>/plugins/*`)
- **User plugins:** `~/Library/Application Support/virtual-machine-manager/plugins/*`

### 1. Plugin Manifest (`vmm-plugin.json`)

Every plugin directory contains a `vmm-plugin.json` manifest pointing to an executable binary:

```json
{
  "id": "my-custom-plugin",
  "name": "My Custom VMM Plugin",
  "version": "0.1.0",
  "description": "Adds custom MCP tools and lifecycle hooks to Virtual Machine Manager",
  "binary": "bin/my-custom-plugin"
}
```

### 2. Supported Plugin Subcommands

Your executable can implement either or both of two standard entrypoints:

1. **`<binary> mcp` (MCP Tool Aggregation):** Speaks standard JSON-RPC 2.0 MCP (`tools/list`, `tools/call`) over `stdio`. `virtual-machine-worker mcp` automatically merges your plugin's tools into the main MCP server tool list.
2. **`<binary> vmm-event` (VM Lifecycle Hooks):** Receives JSON lifecycle events (`clone`, `rename`, `delete`) on `stdin` with `VMM_DIR` set so your plugin can fork, move, or clean up per-VM sidecar state automatically.

### 3. Managing Plugins from the CLI

```bash
# List all discovered bundled and user plugins
virtual-machine-worker plugin list

# Install a plugin directory into ~/Library/Application Support/virtual-machine-manager/plugins/
virtual-machine-worker plugin install ./path/to/my-custom-plugin

# Enable or disable globally or for a specific VM
virtual-machine-worker plugin enable my-custom-plugin
virtual-machine-worker plugin disable my-custom-plugin --vm "Test VM"
```
