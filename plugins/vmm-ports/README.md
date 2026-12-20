# `vmm-ports` — Official Persisted Port Forwards Plugin

`vmm-ports` exposes **`virtual_machine_port_forward`** over MCP (with backwards-compatible alias `virtual_machine_ports`) so AI agents and users can list, add/open, toggle, and remove/close persisted (`ports.json`) or ephemeral (`persist: false`) `127.0.0.1:<hostPort> → <guestPort>` SSH tunnels that reconnect automatically whenever the virtual machine is running and SSH-ready.

- **Global toggle:** `Virtual Machine Manager ▸ Settings… (⌘,)` (`Plugins`)
- **Per-VM toggle & UI:** `Inspector ▸ Port Forwards (⌥⌘5)`
- **Storage:** `machines/<VM>/ports.json`
