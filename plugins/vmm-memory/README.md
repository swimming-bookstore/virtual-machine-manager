# `vmm-memory` — Official Per-VM Maintenance Memory Plugin

`vmm-memory` gives AI agents connected to **Virtual Machine Manager** over MCP persistent, human-editable maintenance memory for each virtual machine (`machines/<VM>/memory/`).

## Storage Layout (`machines/<VM>/memory/`)

Stored beside `disk.img`, `hardware.json`, `shares.json`, and `plugins.json`:

- `MEMORY.md` (~4 KB budget) — Installed packages, services, ports, data paths, and Borg backup configuration for this VM.
- `SOUL.md` — Maintenance rules and guardrails for this VM (e.g. run `virtual_machine_backup` before upgrading packages or databases).
- `skills/*.md` — Verified step-by-step upgrade or maintenance runbooks specific to this VM.
- `daily/YYYY-MM-DD.md` — Timestamped maintenance change and bug-fix log.
- `memory.sqlite` — Local SQLite WAL + FTS5 BM25 index (linking macOS system `libsqlite3`, zero mutexes, zero external crates). Manual edits to any `.md` file automatically sync into FTS5.

## How MCP Agents Read & Update VM Memory

1. **Zero extra setup:** `virtual-machine-worker mcp` automatically hosts enabled plugins and exposes `virtual_machine_memory` alongside the 10 core `virtual_machine_*` tools.
2. **Visible in `virtual_machine_list`:** Whenever a VM has maintenance memory files, `virtual_machine_list` includes `"memory": { "enabled": true, "hasMemory": ..., "hasSoul": ..., "skills": [...], "summary": "..." }`.
3. **Automatic first-command bootstrap:** If an agent runs `virtual_machine_exec` (or `virtual_machine_console` with input) on a VM before calling `virtual_machine_memory(action: "bootstrap")`, `McpServer` automatically attaches `"vmMemory"` (`SOUL.md`, `MEMORY.md`, and `skills` names) once for that session.
4. **Automatic lifecycle sync:** Renaming or deleting a VM moves or deletes `machines/<VM>/memory/` automatically with the VM folder. Forking a VM via `cloneFrom` checkpoints SQLite WAL (`PRAGMA wal_checkpoint(TRUNCATE)`) and copies `memory/` into the forked VM.
5. **Per-VM toggle:** Toggle **Memory** per virtual machine in **Inspector ▸ Memory (`⌥⌘5`)** or via CLI:
   ```sh
   virtual-machine-worker plugin disable vmm-memory --vm "Disposable VM"
   virtual-machine-worker plugin enable vmm-memory --vm "My Debian Anki"
   ```
