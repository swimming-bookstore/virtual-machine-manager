+++
title = "Connect MCP Clients"
description = "Connect Claude Code, Claude Desktop, Cursor, Codex, and Antigravity to the zero-dependency Rust MCP stdio server in 15 seconds."
weight = 30

[extra]
category = "AI Agents & MCP"
+++

## How the Bundled MCP Server Works

Every copy of `virtual-machine-manager.app` contains a self-contained compiled Rust binary at:

```text
/Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker
```

Running `virtual-machine-worker mcp` starts a **Model Context Protocol (MCP)** server over `stdio` with **zero runtime dependencies** (no Node.js, no `npx`, no Python virtual environment, no background daemon). It also automatically discovers and aggregates enabled VMM plugins—including `virtual_machine_memory` from the bundled `vmm-memory` plugin—into a single MCP connection.

<div class="callout note">
<div class="callout-title">Custom Build Path</div>

If you built from source and did not move `virtual-machine-manager.app` into `/Applications`, replace `/Applications/virtual-machine-manager.app` below with `<path-to-repo>/virtual-machine-manager.app`.

</div>

---

## Client Configuration

### Claude Code (CLI)

Register the MCP server globally across your projects with one command:

```bash
claude mcp add --scope user virtual-machine-manager -- \
  /Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker mcp
```

Verify registration:

```bash
claude mcp list
```

### Claude Desktop

Add to `~/Library/Application Support/Claude/claude_desktop_config.json` and restart Claude Desktop:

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

### Cursor

Add to `~/.cursor/mcp.json` (global) or `.cursor/mcp.json` (workspace):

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

### OpenAI Codex CLI

Add to `~/.codex/config.toml`:

```toml
[mcp_servers.virtual-machine-manager]
command = "/Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker"
args = ["mcp"]
```

### Google Antigravity

Add to `~/.gemini/antigravity/mcp_config.json`:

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

---

## Companion Agent Skill (`SKILL.md`)

For agents that support the open **Agent Skills** standard (Claude Code, Cursor, Codex, Antigravity), this repository includes a battle-tested operational playbook at [`.agents/skills/virtual-machine/SKILL.md`](https://github.com/swimming-bookstore/virtual-machine-manager/blob/master/.agents/skills/virtual-machine/SKILL.md).

The skill teaches agents:
1. Checking `snapshotReady` via `virtual_machine_list` before creating VMs.
2. Keeping live SQLite databases on native guest `ext4` rather than VirtioFS mounts.
3. Preferring deterministic `AT-SPI2` GUI loops (`snapshot` → `click_element` → `wait_for`) over hardcoded pixel coordinates.
4. Bootstrapping and updating per-VM `SOUL.md` and `MEMORY.md` maintenance notes.

---

## Recommended Agent Workflows

### Pattern 1: Disposable Sandboxes for Untrusted Code or PR Verification

Give every task its own fresh Debian 13 computer that boots in seconds and leaves zero residue on macOS:

1. **Create & mount source read-only:**
   ```json
   {
     "name": "verify-pr-418",
     "cpu": 4,
     "memoryGB": 4,
     "sharedFolders": [
       {
         "hostPath": "/Users/you/project",
         "guestPath": "/mnt/project",
         "readOnly": true
       }
     ],
     "start": true
   }
   ```
2. **Copy or build inside native guest `ext4`:** Run `virtual_machine_exec` to install arbitrary system packages (`apt-get`), run compilers, start Docker services, or test Linux GUI apps.
3. **Preview web apps on macOS:** Use `virtual_machine_port_forward(action: "open")` to expose guest servers on `http://127.0.0.1:<port>`.
4. **Clean up:** Call `virtual_machine_control(action: "delete", vm: "verify-pr-418")` when done.

### Pattern 2: `~10ms` OS-Level Branching Before Risky Changes (`cloneFrom`)

Before an agent performs a database schema migration, major `apt` upgrade, or destructive experiment on an existing configured VM:

1. Pause or stop the source VM (`virtual_machine_control` with `action: "pause"`).
2. Fork the entire VM in `~10ms` via APFS copy-on-write:
   ```json
   {
     "name": "vaultwarden-migration-test",
     "cloneFrom": "My Debian Vaultwarden",
     "start": true
   }
   ```
3. Test the upgrade on the fork (which inherits all installed packages, Borg backup history, and `vmm-memory` runbooks). Delete the fork if it fails, or promote/apply the verified steps once proven.
