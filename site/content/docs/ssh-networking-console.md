+++
title = "SSH, Ports & Serial Console"
description = "Connect from Ghostty, iTerm2, or VS Code Remote-SSH, expose guest web services on 127.0.0.1, and recover broken VMs out-of-band via /dev/hvc0."
weight = 80

[extra]
category = "System & Reference"
+++

## Direct SSH Access from macOS

Every Debian 13 VM boots onto Apple `Virtualization.framework`'s local NAT bridge (`192.168.64.0/24`, where `192.168.64.1` is your Mac host) and pre-authorizes Virtual Machine Manager's auto-generated `ed25519` host key.

- **Default User:** `debian` (password: `debian`, passwordless `sudo`)
- **Host Private Key:** `~/Library/Application Support/virtual-machine-manager/ssh/id_ed25519`

### Connect from Ghostty, iTerm2, or Terminal.app

Discover a running VM's IP address in the **Inspector (`⌥⌘I`)**, via `virtual_machine_list`, or from the CLI:

```bash
/Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker ip \
  --disk ~/Library/Application\ Support/virtual-machine-manager/machines/My\ Debian\ Anki/disk.img
```

Connect directly over SSH:

```bash
ssh -i ~/Library/Application\ Support/virtual-machine-manager/ssh/id_ed25519 \
  debian@192.168.64.2
```

You can also generate a ready-to-run SSH command string (with isolated `UserKnownHostsFile` flags so recycled guest IPs never trigger host-key warnings) using `ssh-command`:

```bash
/Applications/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker ssh-command \
  --disk ~/Library/Application\ Support/virtual-machine-manager/machines/My\ Debian\ Anki/disk.img
```

### Connect VS Code or Cursor Remote-SSH

Add a host block to `~/.ssh/config`:

```text
Host vmm-debian
    HostName 192.168.64.2
    User debian
    IdentityFile "~/Library/Application Support/virtual-machine-manager/ssh/id_ed25519"
    StrictHostKeyChecking accept-new
    UserKnownHostsFile /dev/null
```

Then run **Remote-SSH: Connect to Host… → `vmm-debian`** in VS Code or Cursor.

---

## Localhost Port Forwarding (`127.0.0.1`)

When running a web server, API, or database inside a VM (for example Zola on port `1111`, Vite on `5173`, or Postgres on `5432`), use `virtual_machine_port_forward` to bind a local port on `127.0.0.1` without exposing the service to your Wi-Fi/LAN network:

```json
{
  "action": "add",
  "vm": "web-dev-sandbox",
  "guestPort": 5173,
  "label": "Vite dev server"
}
```

- Omit `hostPort` to prefer `guestPort` if available on `127.0.0.1` (or auto-assign a free localhost port).
- Rules are persisted in `ports.json` by default (`persist: true`), appear in **Inspector ▸ Port Forwards (`⌥⌘5`)** as well as the centralized cross-VM **Settings… (`⌘,`) ▸ Port Forwards** table (with Mac port conflict detection), and reconnect automatically every time the VM starts or resumes. Pass `"persist": false` for an ephemeral session-only tunnel.
- Call `{"action": "list"}` to view all rules and active tunnels across VMs, or `{"action": "remove", "vm": "web-dev-sandbox", "guestPort": 5173}` to remove a forward.

---

## VirtioFS Shared Host Directories

When you configure `sharedFolders` on `virtual_machine_create` or live via `virtual_machine_share` (or in **Inspector ▸ Shared Folders `⌥⌘6`**), Virtual Machine Manager assigns deterministic VirtioFS tags (`vmmshare0`, `vmmshare1`, …) and mounts them automatically at your chosen `guestPath`:

```json
{
  "name": "rust-linux-test",
  "sharedFolders": [
    {
      "hostPath": "/Users/you/workspace/my-crate",
      "guestPath": "/mnt/my-crate",
      "readOnly": true
    }
  ]
}
```

<div class="callout important">
<div class="callout-title">Build Artifacts &amp; SQLite on Guest ext4</div>

Keep `readOnly: true` on host source mounts whenever practical, and place build output directories (`CARGO_TARGET_DIR=/tmp/target`, `--output-dir /tmp/public`) and all SQLite databases on native guest `ext4` for maximum I/O throughput and POSIX lock safety.

</div>

---

## Out-of-Band VirtIO Serial Console (`/dev/hvc0`)

If an experimental firewall script (`ufw` / `nftables`), broken `/etc/network/interfaces`, or misconfigured `sshd_config` cuts off SSH connectivity to a VM, you never lose access to the machine.

Every VM attaches a hardware VirtIO console device (`/dev/hvc0`) backed by `serial-getty@hvc0.service`. AI agents and operators can read early kernel boot output and log in directly over `virtual_machine_console` with **zero networking required**:

### 1. Wake the Login Prompt

```json
{
  "vm": "broken-firewall-vm",
  "input": "\n",
  "until": "login:"
}
```

### 2. Authenticate (`debian` / `debian`) and Repair Networking

```json
{
  "vm": "broken-firewall-vm",
  "input": "debian\n",
  "until": "Password:"
}
```

```json
{
  "vm": "broken-firewall-vm",
  "input": "debian\n",
  "until": "$ "
}
```

```json
{
  "vm": "broken-firewall-vm",
  "input": "sudo nft flush ruleset && sudo systemctl restart ssh\n",
  "until": "$ "
}
```
