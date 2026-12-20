# `vmm-checkpoints` — Official Instant APFS Checkpoints Plugin

`vmm-checkpoints` exposes **`virtual_machine_checkpoint`** over MCP so AI agents and users can take ~10 ms zero-copy APFS full-VM checkpoints (`disk.img`, `nvram.bin`, hardware/share/port configs, and paused `.vzvmsave` RAM state) and roll back to a clean point in milliseconds.

- **Global toggle:** `Virtual Machine Manager ▸ Settings… (⌘,)` (`Plugins`)
- **Per-VM toggle & UI:** `Inspector ▸ Checkpoints (⌥⌘3)`
- **Storage:** `machines/<VM>/checkpoints/<id>/`
