//! MCP server instructions and built-in `virtual_machine_*` tool JSON schemas.

use std::collections::BTreeSet;

use serde_json::{json, Value};

/// Authoritative MCP server instructions delivered during `initialize` so MCP clients
/// (Antigravity, Claude Code, Cursor, Codex) treat Debian VMs as the default isolated sandbox
/// for writing, building, testing, and running code instead of leaking onto the Mac host.
pub const MCP_SERVER_INSTRUCTIONS: &str = "\
Virtual Machine Manager provides isolated Debian 13 Linux desktop VMs on Apple Virtualization.framework.\n\
\n\
## VM-First Isolated Sandbox Rule (Code, Build & Test Inside the VM)\n\
1. **Start or Clone a VM First:** Whenever asked to create, prototype, build, test, or run a new application, service, Linux workflow, or untrusted code (when no specific Mac host workspace is being edited), call `virtual_machine_list` and create/start an isolated VM via `virtual_machine_create` with **no `sharedFolders`** by default so the Mac host filesystem remains completely isolated.\n\
2. **Write & Edit Code Directly Inside the VM (`ext4`):** Write, batch-scaffold, and refactor project files directly inside Debian (e.g. `/home/debian/<project>`) using `virtual_machine_files` (`write`, `write_batch`, `edit`, `read`, `list`). Do **not** write project source code to macOS host directories (`scratch/`, `/tmp`, or `~/...`) and do **not** mount read-write `sharedFolders` into the VM unless the user explicitly asks to share or export a Mac host folder.\n\
3. **Compile, Test & Run Inside the VM:** Run package installs, compilers (`cargo`, `npm`, `pytest`, `go`), test suites, and background servers strictly inside Debian via `virtual_machine_exec` (never via macOS host shell commands). Expose web services with `virtual_machine_port_forward` and verify UIs/screenshots with `virtual_machine_gui`.\n\
4. **Explicit Host Export Only:** Only copy files out to macOS via `virtual_machine_files(action: 'download', guestPath, hostPath)` when the user explicitly requests saving or exporting files to a Mac host path.\n\
5. **SQLite & App Data Safety:** Keep live SQLite databases on native guest `ext4` (never VirtioFS) and use `virtual_machine_backup` / `virtual_machine_checkpoint` for snapshots.\n\
6. **Agent-Curated VM Memory & Git History:** Initialize `git init` inside `/home/debian/<project>` for source version history, and whenever you create or update a project, service, or port inside a VM, write a concise summary (<4 KB) via `virtual_machine_memory(action: 'write', target: 'memory')` so future chats immediately know what is in that VM.";


pub(super) fn builtin_tool_names() -> BTreeSet<String> {
    tool_definitions()
        .into_iter()
        .filter_map(|t| t.get("name").and_then(Value::as_str).map(str::to_string))
        .collect()
}

pub(super) fn tool_definitions() -> Vec<Value> {
    let share_schema = json!({
        "type": "array",
        "description": "Host Mac directories mounted inside Debian via VirtioFS on boot.",
        "items": {
            "type": "object",
            "properties": {
                "hostPath": { "type": "string", "description": "Absolute directory path on the Mac host." },
                "guestPath": { "type": "string", "description": "Absolute mount path inside Debian (e.g. '/mnt/project')." },
                "readOnly": { "type": "boolean", "description": "Mount read-only (default: true)." }
            },
            "required": ["hostPath", "guestPath"]
        }
    });

    vec![
        json!({
            "name": "virtual_machine_list",
            "description": "List Debian golden snapshot readiness and all virtual machines with state, IP address, CPU, memory, disk size, shared folders, backups, and per-VM maintenance memory status/summary. Call this first to discover existing in-VM projects before creating a new VM; when a VM has enabled maintenance memory, call virtual_machine_memory (action: 'bootstrap') before modifying it.",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        }),
        json!({
            "name": "virtual_machine_create",
            "description": "Create an isolated Debian 13 Linux virtual machine using ~10ms APFS copy-on-write disk cloning from the shut-down golden Debian image (or forked via cloneFrom) and cold-boot it cleanly with any cpu, memoryGB, and diskGB (auto-expanding the LVM/ext4 root volume before waitForSsh returns; live RAM state belongs to per-VM pause/resume and virtual_machine_checkpoint). Omit sharedFolders by default so code, builds, and tests stay sandboxed inside guest ext4 (/home/debian/<project>) isolated from the Mac host.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": { "type": "string", "description": "Display name for the virtual machine (optional; auto-generated if omitted)." },
                    "cloneFrom": { "type": "string", "description": "Optional name or key of an existing stopped/paused VM to fork instead of the golden Debian snapshot." },
                    "cpu": { "type": "integer", "description": "CPU core count (default: 2; any supported core count cold-boots cleanly)." },
                    "memoryGB": { "type": "integer", "description": "Memory in GiB (default: 2; any supported size cold-boots cleanly)." },
                    "diskGB": { "type": "integer", "description": "Disk size in GiB (default: 20 for fresh Debian clones; sparse APFS image uses zero extra host storage until written and expands LVM/ext4 on boot before waitForSsh completes)." },
                    "sharedFolders": share_schema,
                    "deleteProtected": { "type": "boolean", "description": "Enable delete protection on the created VM so accidental 'delete' calls are blocked (default: true; pass false for disposable test VMs)." },
                    "start": { "type": "boolean", "description": "Boot immediately in Virtual Machine Manager just like a manual start (default: true)." },
                    "waitForSsh": { "type": "boolean", "description": "When starting, wait until SSH is authenticated and first-boot cloud-init/root expansion has settled, then return the guest IP (default: true)." }
                }
            }
        }),
        json!({
            "name": "virtual_machine_control",
            "description": "Start, pause, resume, stop, rename, configure hardware (CPU/RAM/disk), protect/unprotect against deletion, or delete a virtual machine. Use virtual_machine_share to add, remove, or toggle shared folders.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "action": {
                        "type": "string",
                        "enum": ["start", "pause", "resume", "stop", "delete", "rename", "configure", "protect", "unprotect"],
                        "description": "Lifecycle, hardware configuration, or delete-protection action ('protect' locks a VM against deletion; 'unprotect' unlocks it)."
                    },
                    "name": { "type": "string", "description": "New display name when action is 'rename'." },
                    "cpu": { "type": "integer", "description": "CPU cores when action is 'configure' (requires stopped VM)." },
                    "memoryGB": { "type": "integer", "description": "Memory in GiB when action is 'configure' (requires stopped VM)." },
                    "diskGB": { "type": "integer", "description": "Disk size in GiB when action is 'configure' (requires stopped VM)." },
                    "memoryBalloon": { "type": "boolean", "description": "Enable or disable dynamic VirtIO memory ballooning when action is 'configure' (live-toggleable while running, paused, or stopped)." },
                    "waitForSsh": { "type": "boolean", "description": "When starting or resuming, wait until SSH is ready (default: true)." }
                },
                "required": ["vm", "action"]
            }
        }),
        json!({
            "name": "virtual_machine_exec",
            "description": "Execute a shell command inside a running Debian virtual machine over SSH (passwordless sudo is available for the 'debian' user). On the first command of a session, automatically includes the VM's maintenance memory (SOUL.md / MEMORY.md) if enabled and not yet bootstrapped via virtual_machine_memory.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "command": { "type": "string", "description": "Shell command to run inside Debian." },
                    "cwd": { "type": "string", "description": "Optional working directory inside the guest." },
                    "env": {
                        "type": "object",
                        "additionalProperties": { "type": "string" },
                        "description": "Optional environment variables."
                    },
                    "stdin": { "type": "string", "description": "Optional standard input string." },
                    "timeoutMs": { "type": "integer", "description": "Timeout in milliseconds (default: 120000, max: 600000)." },
                    "background": { "type": "boolean", "description": "Run detached in the background and return { pid, logPath } immediately (default: false)." }
                },
                "required": ["vm", "command"]
            }
        }),
        json!({
            "name": "virtual_machine_console",
            "description": "Read or send raw terminal input directly over the out-of-band VirtIO serial console (/dev/hvc0) without SSH, cloud-init, or networking. Use to inspect boot logs, log into serial-getty@hvc0 ('debian' / 'debian'), or bootstrap/repair SSH and cloud-init.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "input": { "type": "string", "description": "Optional raw text/keystrokes to send to /dev/hvc0 (include trailing '\\n' to submit a line, e.g. 'debian\\n' or '\\n' to wake login prompt)." },
                    "until": { "type": "string", "description": "Optional substring to wait for in new output (e.g. 'login:', 'Password:', '$ ', '# ')." },
                    "offset": { "type": "integer", "description": "Optional byte offset in console.out (defaults to end-of-log before writing input, or trailing maxBytes on pure read)." },
                    "waitMs": { "type": "integer", "description": "Optional wait budget in milliseconds (default: 1500 for input, 10000 when 'until' is set, 0 for pure read; max: 120000)." },
                    "maxBytes": { "type": "integer", "description": "Maximum bytes to return (default: 16384, max: 262144)." },
                    "stripAnsi": { "type": "boolean", "description": "Strip ANSI escape codes and normalize CR/LF (default: true)." }
                },
                "required": ["vm"]
            }
        }),
        json!({
            "name": "virtual_machine_process",
            "description": "Check status, tail logs, or kill a background process started by virtual_machine_exec(background: true).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "action": { "type": "string", "enum": ["status", "logs", "kill"] },
                    "pid": { "type": "integer", "description": "Process ID returned by virtual_machine_exec." },
                    "logPath": { "type": "string", "description": "Log file path returned by virtual_machine_exec." },
                    "tailLines": { "type": "integer", "description": "Number of trailing log lines to read (default: 80)." }
                },
                "required": ["vm", "action", "pid"]
            }
        }),
        json!({
            "name": "virtual_machine_files",
            "description": "Write, batch-write, surgically edit (exact target or line-bounded startLine..=endLine with optional anchor), read (full or startLine..=endLine with optional lineNumbers), grep, or list source files directly inside a running Debian VM's native ext4 disk (/home/debian/<project>) for isolated in-VM development, or explicitly upload/download files between macOS and Debian.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "action": {
                        "type": "string",
                        "enum": ["read", "grep", "write", "write_batch", "edit", "list", "upload", "download"],
                        "description": "File operation: 'read' (read full guest file or 1-indexed startLine..=endLine slice with optional lineNumbers), 'grep' (search file or directory by regex/literal pattern with optional contextLines/glob/maxMatches), 'write' (create/overwrite one guest file), 'write_batch' (atomically write multiple guest files in one SSH call), 'edit' (exact target->replacement or line-bounded startLine+endLine+optional anchor edit in place on guest ext4), 'list' (list guest directory), 'upload' (Mac -> VM), or 'download' (VM -> Mac when user explicitly asks to export)."
                    },
                    "guestPath": { "type": "string", "description": "Absolute path inside Debian (required for read/write/edit/upload/download; defaults to '/home/debian' on 'list' and 'grep'; omitted on 'write_batch')." },
                    "startLine": { "type": "integer", "description": "1-indexed inclusive start line for 'read' or line-bounded 'edit'." },
                    "endLine": { "type": "integer", "description": "1-indexed inclusive end line for 'read' or line-bounded 'edit'." },
                    "lineNumbers": { "type": "boolean", "description": "Prefix each returned line with '<n>: ' on 'read' (default: false)." },
                    "pattern": { "type": "string", "description": "Regex (or literal when fixedStrings=true) search pattern for 'grep'." },
                    "fixedStrings": { "type": "boolean", "description": "Treat 'pattern' as a literal string instead of a regex on 'grep' (default: false)." },
                    "ignoreCase": { "type": "boolean", "description": "Case-insensitive matching on 'grep' (default: false)." },
                    "contextLines": { "type": "integer", "description": "Lines of before/after context per match on 'grep' (default: 0, max: 20)." },
                    "maxMatches": { "type": "integer", "description": "Maximum matches returned by 'grep' (default: 50, max: 500)." },
                    "glob": { "type": "string", "description": "Optional filename glob filter for directory 'grep' (e.g. '*.rs', '*.ts')." },
                    "content": { "type": "string", "description": "UTF-8 file content (required for 'write')." },
                    "target": { "type": "string", "description": "Exact existing string to replace inside guestPath (for 'edit' when 'startLine'/'endLine' and 'edits' are not used)." },
                    "anchor": { "type": "string", "description": "Optional safety substring that must appear inside startLine..=endLine for line-bounded 'edit'." },
                    "replacement": { "type": "string", "description": "Replacement string for 'target' or 'startLine'..'endLine' (for 'edit')." },
                    "edits": {
                        "type": "array",
                        "description": "Multiple non-overlapping edits to apply atomically to guestPath (for 'edit'): each item uses either {target, replacement} or {startLine, endLine, replacement, anchor?}.",
                        "items": {
                            "type": "object",
                            "required": ["replacement"],
                            "properties": {
                                "target": { "type": "string" },
                                "startLine": { "type": "integer" },
                                "endLine": { "type": "integer" },
                                "anchor": { "type": "string" },
                                "replacement": { "type": "string" }
                            }
                        }
                    },
                    "files": {
                        "type": "array",
                        "description": "List of {guestPath, content} UTF-8 files to create/overwrite atomically in a single SSH round-trip (required for 'write_batch').",
                        "items": {
                            "type": "object",
                            "required": ["guestPath", "content"],
                            "properties": {
                                "guestPath": { "type": "string" },
                                "content": { "type": "string" }
                            }
                        }
                    },
                    "hostPath": { "type": "string", "description": "Path on the Mac host (required only for 'upload' and 'download')." }
                },
                "required": ["vm", "action"]
            }
        }),
        json!({
            "name": "virtual_machine_backup",
            "description": "Configure, create, list, restore, or delete encrypted Borg + borgmatic app-data and SQLite backups stored inside the Linux VM (/var/backups/vmm/borg by default), backed by /etc/borgmatic/config.yaml. Use virtual_machine_backup for deduplicated app-data archives, and virtual_machine_checkpoint for ~10ms full-VM disk + RAM rollback.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "action": {
                        "type": "string",
                        "enum": ["configure", "create", "restore", "list", "delete", "validate", "get_yaml", "set_yaml", "generate_config"],
                        "description": "Backup operation (default: 'list'). Use 'get_yaml'/'set_yaml'/'generate_config' to inspect, edit, or generate /etc/borgmatic/config.yaml inside the VM, and 'validate' to run `borgmatic config validate`."
                    },
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path (optional on 'list' to inspect backups across all VMs)." },
                    "app": { "type": "string", "description": "Optional app label (e.g. 'Anki', 'Vaultwarden', 'GnuCash')." },
                    "paths": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Guest paths inside Debian holding the app's important data (e.g. ['/home/debian/.local/share/Anki2'] or ['~/.local/share/Anki2']). Keep live SQLite databases on native guest ext4 and back them up with this tool rather than mounting VirtioFS."
                    },
                    "patterns": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Borgmatic/Borg ordered pattern rules: 'R <root>', 'P <sh|fm|pp|pf|re>', '+ <pattern>', '- <pattern>', '! <pattern>'."
                    },
                    "excludePatterns": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Borgmatic exclude patterns (globs or sh:/fm:/pp:/pf:/re: prefixes, e.g. ['*.pyc', '/home/*/.cache'])."
                    },
                    "excludeCaches": {
                        "type": "boolean",
                        "description": "Exclude directories containing a valid CACHEDIR.TAG file (default: false)."
                    },
                    "excludeIfPresent": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Exclude directories containing any of these sentinel filenames (e.g. ['.nobackup'])."
                    },
                    "keepExcludeTags": {
                        "type": "boolean",
                        "description": "Keep the CACHEDIR.TAG or excludeIfPresent tag file itself when excluding a directory (default: false)."
                    },
                    "sqliteDatabases": {
                        "type": "array",
                        "items": {
                            "type": "object",
                            "required": ["name", "path"],
                            "properties": {
                                "name": { "type": "string", "description": "Unique name for the SQLite dump." },
                                "path": { "type": "string", "description": "Path to the SQLite database file inside the VM." },
                                "label": { "type": "string", "description": "Optional label for the database dump." },
                                "restorePath": { "type": "string", "description": "Optional restore path (defaults to path)." },
                                "sqliteCommand": { "type": "string", "description": "Optional custom sqlite3 dump command." },
                                "sqliteRestoreCommand": { "type": "string", "description": "Optional custom sqlite3 restore command." }
                            }
                        },
                        "description": "SQLite databases to dump and restore natively via borgmatic's sqlite_databases data source."
                    },
                    "extraConfig": {
                        "type": "object",
                        "description": "Additional arbitrary borgmatic YAML top-level options to merge into /etc/borgmatic/config.yaml (e.g. keep_daily, keep_weekly, compression, checks, one_file_system, exclude_from, hooks). Set a key to null to remove it."
                    },
                    "yaml": {
                        "type": "string",
                        "description": "Raw borgmatic YAML content for 'set_yaml' or 'validate'."
                    },
                    "overwrite": {
                        "type": "boolean",
                        "description": "Overwrite existing /etc/borgmatic/config.yaml when action is 'generate_config' (default: false)."
                    },
                    "config": {
                        "type": "object",
                        "description": "Optional raw backup config object to validate when action is 'validate'."
                    },
                    "destination": { "type": "string", "description": "Optional custom guest directory inside the VM for the Borg repository (defaults to /var/backups/vmm/borg)." },
                    "keep": { "type": "integer", "description": "Maximum backup snapshots to retain (default: 10)." },
                    "label": { "type": "string", "description": "Optional label for 'create' (e.g. 'after-setup', 'before-upgrade'; alias: 'note')." },
                    "backupId": { "type": "string", "description": "Specific backup ID for 'restore' or 'delete' (defaults to 'latest' on 'restore'; alias: 'id')." },
                    "preBackup": { "type": "boolean", "description": "Take a safety pre-restore snapshot before overwriting existing guest paths (default: true)." }
                }
            }
        }),
        json!({
            "name": "virtual_machine_gui",
            "description": "Browser-tool-style semantic GUI control for any website or Linux desktop app inside a running Debian VM: 'snapshot' returns a live PNG screenshot + AT-SPI2 interactive element tree + open windows; 'click_element' finds any button/link/input by label & role, auto-scrolls it into view, and clicks it; 'wait_for' waits for a window title, UI element, or completed download in ~/Downloads; 'batch' executes a multi-step sequence (click_element, wait_ms, type, key, screenshot, etc.) in one tool call; plus low-level click/double_click/move/scroll/type/key/windows/focus/close/open_url.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "action": {
                        "type": "string",
                        "enum": ["snapshot", "screenshot", "elements", "click_element", "wait_for", "wait_ms", "batch", "click", "double_click", "move", "scroll", "type", "key", "windows", "focus", "close", "open_url"],
                        "description": "GUI action to perform inside the VM."
                    },
                    "steps": {
                        "type": "array",
                        "description": "Ordered sequence of GUI step objects for 'batch' (max 30). Each step uses {action, ...} (e.g. {action:'click_element', name:'Save'}, {action:'wait_ms', ms:300}, {action:'screenshot'}) or single-key shorthand ({click_element:{name:'Save'}}, {wait_ms:300}, {screenshot:true}).",
                        "items": { "type": "object" }
                    },
                    "stopOnError": { "type": "boolean", "description": "Stop executing remaining 'batch' steps on the first error (default: true)." },
                    "stepDelayMs": { "type": "integer", "description": "Default pause in ms between consecutive non-wait 'batch' steps (default: 150, max: 5000)." },
                    "ms": { "type": "integer", "description": "Sleep duration in ms for 'wait_ms' (default: 300, range: 10..30000)." },
                    "name": { "type": "string", "description": "Element label/text to match for 'click_element' or 'wait_for' (exact match preferred over substring)." },
                    "role": { "type": "string", "description": "Optional element role filter (e.g. 'button', 'link', 'input', 'tab', 'menu', 'heading')." },
                    "app": { "type": "string", "description": "Optional application name filter (e.g. 'Firefox', 'Anki')." },
                    "query": { "type": "string", "description": "Optional text filter for 'elements' or 'snapshot'." },
                    "nth": { "type": "integer", "description": "0-based match index when multiple elements match 'click_element' (default: 0)." },
                    "limit": { "type": "integer", "description": "Max elements returned by 'elements' or 'snapshot' (default: 120)." },
                    "download": { "type": "boolean", "description": "For 'wait_for': wait until a completed file finishes downloading in ~/Downloads." },
                    "filename": { "type": "string", "description": "Optional filename substring filter when 'wait_for' has download=true." },
                    "timeoutMs": { "type": "integer", "description": "Timeout in ms for 'wait_for' (default: 15000, max: 120000)." },
                    "x": { "type": "integer", "description": "Guest screen X coordinate in pixels (0..1280) for click/double_click/move/scroll." },
                    "y": { "type": "integer", "description": "Guest screen Y coordinate in pixels (0..800) for click/double_click/move/scroll." },
                    "button": { "type": "integer", "description": "Mouse button for click/click_element (1=left, 2=middle, 3=right; default: 1)." },
                    "count": { "type": "integer", "description": "Click repeat count (1..3; default: 1)." },
                    "direction": { "type": "string", "enum": ["down", "up"], "description": "Scroll direction for 'scroll' (default: 'down')." },
                    "clicks": { "type": "integer", "description": "Scroll wheel clicks for 'scroll' (default: 5)." },
                    "text": { "type": "string", "description": "Text to type for 'type'." },
                    "delayMs": { "type": "integer", "description": "Per-keystroke delay in ms for 'type' (default: 30)." },
                    "key": { "type": "string", "description": "X11 key or shortcut for 'key' (e.g. 'Return', 'Tab', 'Escape', 'space', 'ctrl+l', 'alt+F10', 'Page_Down')." },
                    "windowId": { "type": "string", "description": "X11 window ID from 'windows' for 'focus' or 'close'." },
                    "title": { "type": "string", "description": "Case-insensitive substring of window title for 'focus', 'close', 'wait_for', or optional wait before 'open_url' finishes." },
                    "maximize": { "type": "boolean", "description": "Maximize window when action is 'focus'." },
                    "url": { "type": "string", "description": "http:// or https:// URL to open in Firefox inside the VM for 'open_url' (combine with optional 'title', 'screenshotAfter: true', 'savePath', and 'returnImage: false' for one-shot capture)." },
                    "screenshotAfter": { "type": "boolean", "description": "Also capture and return a screenshot after performing an input/window action (default: false)." },
                    "savePath": { "type": "string", "description": "Optional macOS file path to also save the captured PNG screenshot." },
                    "returnImage": { "type": "boolean", "description": "Include base64 PNG image bytes in the tool response (default: true). Set to false with savePath to save a screenshot to disk without spending vision tokens." }
                },
                "required": ["vm", "action"]
            }
        }),
    ]
}

