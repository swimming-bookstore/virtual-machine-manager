# `vmm-share` — Official Live VirtioFS Folder Sharing Plugin

`vmm-share` exposes **`virtual_machine_share`** over MCP so AI agents and users can list, add, toggle, and remove macOS VirtioFS shared folders (`VZMultipleDirectoryShare`) on the fly without restarting running virtual machines.

- **Global toggle:** `Virtual Machine Manager ▸ Settings… (⌘,)` (`Plugins`)
- **Per-VM toggle & UI:** `Inspector ▸ Shared Folders (⌥⌘6)`
- **Storage:** `machines/<VM>/shares.json` (mounts inside Debian via `/run/vmm-shares/<tag>` bind-mounted to `guestPath`)
