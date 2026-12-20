# Virtual Machine Manager — Antigravity Plugin

Bundles a minimal (~70-token) **VM-First Routing Rule** (`rules/AGENTS.md`), a zero-token **`PreToolUse` Safety Hook** (`hooks.json`), and the on-demand **Virtual Machine Skill** (`skills/virtual-machine/SKILL.md`) for Google Antigravity so coding agents discover existing in-VM projects via `virtual_machine_list` (`memory.summary`) and build/test new code inside isolated Debian 13 VMs without wasting startup context tokens.

## Installation

Copy (`cp -RL`) or symlink this folder to `~/.gemini/config/plugins/virtual-machine-manager` and point Antigravity's MCP configuration at `virtual-machine-worker mcp`.
