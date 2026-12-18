+++
title = "Per-App VMs & Borg Backups"
description = "Isolate desktop and self-hosted apps (Anki, GnuCash, Vaultwarden, Calibre) in dedicated VMs with SQLite-safe encrypted Borg + borgmatic backups."
weight = 60

[extra]
category = "Data Safety & Memory"
+++

## The Per-App VM Pattern

Instead of installing dozens of Python/Qt/Docker dependencies directly onto macOS—or dumping unrelated personal databases into one giant Linux VM—a popular Virtual Machine Manager workflow is **one lightweight VM per important application**:

- **`My Debian Anki`** — Spaced-repetition flashcards, audio (`mpv`), and CJK fonts (`fonts-noto-cjk`)
- **`My Debian GnuCash`** — Double-entry personal accounting isolated from your daily browser
- **`My Debian Vaultwarden`** — Self-hosted password vault with encrypted Borg snapshots
- **`My Debian Calibre`** — E-book library management with a read-only VirtioFS import folder

Because APFS copy-on-write shares the underlying Debian 13 base blocks across all clones, running 5 separate per-app VMs uses **almost zero duplicate OS disk space**, and pausing an idle VM drops its Mac CPU usage to **0.0%**.

---

## Golden Rule: Keep Live SQLite Databases on Guest `ext4`

<div class="callout danger">
<div class="callout-title">Never Put Live SQLite Databases on VirtioFS</div>

**Keep all live application state and SQLite databases on the VM's native `ext4` disk** (`~/.local/share/...`, `~/.var/app/...`, `/var/lib/...`). **Never** store or symlink live SQLite databases (like Anki's `collection.anki2`, Firefox/Chromium profiles, Obsidian vaults, or Vaultwarden `db.sqlite3`) onto a `VirtioFS` `sharedFolders` mount.

</div>

### Why VirtioFS Corrupts Live SQLite Databases

macOS `VirtioFS` bridges host APFS directories into Linux through a virtualized FUSE translation layer:
1. **Broken WAL & `mmap` Locking:** SQLite relies on strict POSIX byte-range `fcntl` locks and shared-memory `-shm` / `-wal` coherence. Across the VirtioFS boundary, concurrent readers/writers hit spurious `SQLITE_BUSY` (`database is locked`) errors or silent WAL desynchronization.
2. **Ownership Mismatches:** Host APFS permissions ignore guest `chown`/`chmod` transitions required by system services under `/var/lib/*`.

**The Safe Architecture:**
- Run live databases at full native speed on **guest `ext4`**.
- Use **VirtioFS `sharedFolders` (`readOnly: true`)** strictly for reading host source code, `.apkg` / PDF imports, or static media.
- Protect guest `ext4` application data with **`virtual_machine_backup`** (or **Inspector ▸ Backups `⌥⌘2`**).

---

## How Built-In Borg + borgmatic Backups Work

Virtual Machine Manager integrates **BorgBackup** and **borgmatic** (`src/backup.rs`, `src/backup_schema.rs`) directly inside every Debian 13 VM:

1. **Authenticated Encryption (`repokey`):** Archives are encrypted with a randomly generated high-entropy passphrase managed automatically beside `disk.img` on macOS.
2. **SQLite-Safe Online Checkpointing:** Active SQLite WAL journals are checkpointed cleanly (or dumped online via borgmatic's native `sqlite_databases` hook) before chunking.
3. **Content-Defined Deduplication & `zstd` Compression:** Only changed byte chunks are stored, so taking a snapshot before every upgrade takes seconds and megabytes.
4. **Fork-Preserving Repository (`/var/backups/vmm/borg`):** Because the encrypted Borg repository lives inside the VM's `ext4` filesystem (and its passphrase metadata copies alongside `disk.img`), **forking a VM via `cloneFrom` automatically carries its entire verifiable backup history into the clone**.

---

## Common Application Backup Paths

Register an app's data paths right after installing it so both the macOS **Backups (`⌥⌘2`)** UI and AI agents track the same directories:

| Application Type | Paths to Register in `paths` |
| :--- | :--- |
| **Anki (Official Tarball / APT)** | `["~/.local/share/Anki2"]` *(includes `collection.anki2`, `collection.media/`, `addons21/`)* |
| **Anki (Flatpak)** | `["~/.var/app/net.ankiweb.Anki/data/Anki2"]` |
| **GnuCash** | `["~/.local/share/gnucash", "~/Documents/Finances"]` |
| **Calibre** | `["~/Calibre Library", "~/.config/calibre"]` |
| **Standard XDG Desktop App** | `["~/.local/share/<app>", "~/.config/<app>"]` |
| **Flatpak Desktop App** | `["~/.var/app/<app-id>/data", "~/.var/app/<app-id>/config"]` |
| **Self-Hosted Service (e.g. Vaultwarden)** | `["/var/lib/vaultwarden", "/etc/vaultwarden"]` |

---

## Configuring & Running Backups via MCP

### 1. Register App Paths & SQLite Hooks (`configure`)

```json
{
  "action": "configure",
  "vm": "My Debian Anki",
  "app": "Anki",
  "paths": ["~/.local/share/Anki2"],
  "exclude_caches": true,
  "exclude_patterns": ["*.tmp", "*/crash.log"],
  "keep": 15
}
```

For continuously running background services (like Vaultwarden or Gitea), you can also register explicit borgmatic `sqlite_databases` online dumps:

```json
{
  "action": "configure",
  "vm": "My Debian Vaultwarden",
  "app": "Vaultwarden",
  "paths": ["/var/lib/vaultwarden/attachments", "/etc/vaultwarden"],
  "sqlite_databases": [
    {
      "name": "vaultwarden_db",
      "path": "/var/lib/vaultwarden/db.sqlite3"
    }
  ],
  "keep": 20
}
```

### 2. Create a Labeled Snapshot (`create`)

```json
{
  "action": "create",
  "vm": "My Debian Anki",
  "note": "before-anki-25-upgrade"
}
```

### 3. Inspect, Validate & Restore (`list`, `validate`, `restore`)

- **`action: "list"`** — Lists all encrypted archives with timestamps, notes, and archive IDs (omit `vm` to list backups across every VM at once).
- **`action: "validate"`** — Runs `borgmatic config validate` against `/etc/borgmatic/config.yaml`.
- **`action: "restore"`** — Restores `backupId` (defaults to `"latest"`). When `"preBackup": true` (the default), Virtual Machine Manager automatically captures a safety snapshot of current files before restoring so a rollback is itself reversible!
