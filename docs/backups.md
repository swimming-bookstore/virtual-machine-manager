# Encrypted App Backups & SQLite Data Safety

Virtual Machine Manager is designed for running **isolated, single-purpose desktop and self-hosted Linux apps** on macOS (such as `My Debian Anki`, `My Debian GnuCash`, `My Debian Calibre`, or `My Debian Vaultwarden`) without risking database corruption or losing history when forking VMs.

---

## 1. Golden Rule: Keep Live SQLite Databases on Guest `ext4`

> [!WARNING]
> **Never store or symlink live application state or SQLite databases onto a VirtioFS (`sharedFolders`) mount.**

macOS `VirtioFS` translates guest filesystem calls across the host boundary, which breaks POSIX `fcntl`/WAL/`mmap` locking expected by SQLite and ignores Linux `chown` semantics—leading to `database is locked` errors or silent WAL corruption.

- **Use native guest `ext4`** (`~/.local/share/...`, `~/.var/app/...`, `/var/lib/...`) for all live databases, browser profiles, and app configs.
- **Use VirtioFS `sharedFolders`** (`readOnly: true` whenever possible) strictly for sharing host source code, static exports, or reference media into the VM.

---

## 2. How Built-in Borg + borgmatic Backups Work

Both the macOS **Inspector → Backups** pane and the `virtual_machine_backup` MCP tool manage **Borg + borgmatic** directly inside the Debian guest:

- **SQLite-Safe Snapshots:** Checkpoints active SQLite WAL databases cleanly before archiving.
- **Encrypted & Deduplicated:** Uses `repokey` authenticated encryption with `zstd` compression and content-defined chunking, so frequent incremental backups take minimal disk space and seconds to run.
- **Fork-Preserving Storage:** Archives live on native guest `ext4` at `/var/backups/vmm/borg` (or a custom guest destination), while the repository passphrase metadata is stored beside `disk.img` on macOS. When you fork a VM (`virtual_machine_create` with `cloneFrom`), the clone inherits its entire verifiable backup history automatically.

---

## 3. Common Application Paths

Register your app's data directories once right after installation so both one-click UI backups and AI agent backups track the right files:

| Application Type | Paths to Register |
| :--- | :--- |
| **Anki (Official Tarball / APT)** | `~/.local/share/Anki2` |
| **Anki (Flatpak)** | `~/.var/app/net.ankiweb.Anki/data/Anki2` |
| **Standard XDG Desktop App** | `~/.local/share/<app>`, `~/.config/<app>` |
| **Flatpak Desktop App** | `~/.var/app/<app-id>/data`, `~/.var/app/<app-id>/config` |
| **System / Self-Hosted Service** | `/var/lib/<service>`, `/etc/<service>` |

### Example MCP Configuration Call

```json
{
  "action": "configure",
  "vm": "My Debian Anki",
  "app": "Anki",
  "paths": ["~/.local/share/Anki2"],
  "keep": 10
}
```
