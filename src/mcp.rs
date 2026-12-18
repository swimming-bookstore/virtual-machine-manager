//! Model Context Protocol (MCP) stdio server exposing `virtual_machine_*` tools.
//! Connects to `VirtualMachinesApp`'s loopback `ControlServer` (`control.json`) for live
//! `VZVirtualMachine` lifecycle operations, auto-launching the `.app` in background when needed,
//! and executes SSH commands, file transfers, and port forwards directly in Rust.

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde::de::DeserializeOwned;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::plugin::PluginHost;
use crate::remote::{self, TunnelManager};
use crate::{
    backup, base64_encode, console, gui, json_opt_str as opt_str, json_opt_u32 as opt_u32,
    json_opt_u64 as opt_u64, json_parse_shares as parse_shares_arg, pause, snapshot, support_dir,
};

const DEFAULT_PROTOCOL_VERSION: &str = "2024-11-05";
const SUPPORTED_VERSIONS: &[&str] = &["2025-06-18", "2025-03-26", "2024-11-05"];
/// Upper bound for one JSON-RPC message, so a bogus header or runaway line cannot exhaust memory.
const MAX_FRAME_BYTES: u64 = 64 * 1024 * 1024;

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

#[derive(Deserialize)]
struct ControlInfo {
    port: u16,
    token: String,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Framing {
    Line,
    ContentLength,
}

pub struct McpServer {
    support: PathBuf,
    tunnels: TunnelManager,
    plugins: PluginHost,
    bootstrapped_vms: BTreeSet<String>,
}

impl McpServer {
    pub fn new(support: PathBuf) -> Self {
        Self {
            support,
            tunnels: TunnelManager::default(),
            plugins: PluginHost::default(),
            bootstrapped_vms: BTreeSet::new(),
        }
    }

    pub fn handle_message(&mut self, msg: &Value) -> Option<Value> {
        let method = msg.get("method").and_then(Value::as_str)?;
        // JSON-RPC notifications have no `id` and expect no response.
        let id = msg.get("id").cloned()?;
        let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

        match method {
            "initialize" => {
                let requested = params
                    .get("protocolVersion")
                    .and_then(Value::as_str)
                    .unwrap_or(DEFAULT_PROTOCOL_VERSION);
                let version = if SUPPORTED_VERSIONS.contains(&requested) {
                    requested
                } else {
                    DEFAULT_PROTOCOL_VERSION
                };
                Some(ok_rpc(
                    id,
                    json!({
                        "protocolVersion": version,
                        "capabilities": {
                            "tools": {}
                        },
                        "serverInfo": {
                            "name": "virtual-machine-manager",
                            "version": env!("CARGO_PKG_VERSION")
                        },
                        "instructions": MCP_SERVER_INSTRUCTIONS
                    }),
                ))
            }
            "ping" => Some(ok_rpc(id, json!({}))),
            "tools/list" => {
                let mut tools = tool_definitions();
                let reserved: BTreeSet<String> = tools
                    .iter()
                    .filter_map(|t| t.get("name").and_then(Value::as_str).map(str::to_string))
                    .collect();
                tools.extend(self.plugins.list_tools(&self.support, &reserved));
                Some(ok_rpc(id, json!({ "tools": tools })))
            }
            "tools/call" => {
                let Some(name) = params.get("name").and_then(Value::as_str) else {
                    return Some(err_rpc(id, -32602, "Missing tool name"));
                };
                let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
                let outcome = match self.call_tool_content(name, &args) {
                    Ok(content) => json!({
                        "content": content,
                        "isError": false
                    }),
                    Err(err) => json!({
                        "content": [{ "type": "text", "text": format!("Error: {err}") }],
                        "isError": true
                    }),
                };
                Some(ok_rpc(id, outcome))
            }
            _ => Some(err_rpc(id, -32601, &format!("Method not found: {method}"))),
        }
    }

    fn call_tool_content(&mut self, name: &str, args: &Value) -> Result<Vec<Value>> {
        if name == "virtual_machine_gui" {
            let outcome = self.tool_gui(args)?;
            let text =
                serde_json::to_string_pretty(&outcome.data).unwrap_or_else(|_| "{}".to_string());
            let mut content = vec![json!({ "type": "text", "text": text })];
            if let Some(png) = outcome.png_bytes {
                content.push(json!({
                    "type": "image",
                    "data": base64_encode(&png),
                    "mimeType": "image/png"
                }));
            }
            return Ok(content);
        }
        if matches!(name, crate::ports::TOOL_NAME | crate::ports::LEGACY_TOOL_NAME) {
            let ports_enabled = crate::plugin::discover(&self.support)
                .into_iter()
                .find(|p| p.id == crate::ports::PLUGIN_ID)
                .map(|p| p.enabled)
                .unwrap_or(true);
            if !ports_enabled {
                bail!("unknown tool '{name}' (plugin 'vmm-ports' is disabled)");
            }
            let val = self.tool_port_forward(args)?;
            let text = serde_json::to_string_pretty(&val).unwrap_or_else(|_| "{}".to_string());
            return Ok(vec![json!({ "type": "text", "text": text })]);
        }
        let reserved = builtin_tool_names();
        if !reserved.contains(name) {
            if let Some(plugin_res) = self.plugins.call_tool(&self.support, &reserved, name, args) {
                if plugin_res.is_ok() && name == "virtual_machine_memory" {
                    let action = opt_str(args, "action").unwrap_or_default().to_ascii_lowercase();
                    if let Some(vm) = opt_str(args, "vm") {
                        if let Ok(entry) = snapshot::resolve_machine(&self.support, &vm) {
                            if action == "bootstrap" {
                                self.bootstrapped_vms.insert(entry.key);
                            } else if matches!(
                                action.as_str(),
                                "write" | "log" | "forget" | "enable_vm" | "disable_vm"
                            ) {
                                let _ = self.try_control(
                                    json!({
                                        "op": "memory-changed",
                                        "disk": entry.disk,
                                    }),
                                    Duration::from_secs(2),
                                );
                            }
                        }
                    }
                }
                return plugin_res;
            }
        }
        let val = self.call_tool(name, args)?;
        let text = serde_json::to_string_pretty(&val).unwrap_or_else(|_| "{}".to_string());
        Ok(vec![json!({ "type": "text", "text": text })])
    }

    pub fn call_tool(&mut self, name: &str, args: &Value) -> Result<Value> {
        match name {
            "virtual_machine_list" => self.tool_list(),
            "virtual_machine_create" => self.tool_create(args),
            "virtual_machine_control" => self.tool_control(args),
            "virtual_machine_exec" => self.tool_exec(args),
            "virtual_machine_console" => self.tool_console(args),
            "virtual_machine_process" => self.tool_process(args),
            "virtual_machine_files" => self.tool_files(args),
            "virtual_machine_port_forward" | "virtual_machine_ports" => {
                self.tool_port_forward(args)
            }
            "virtual_machine_backup" => self.tool_backup(args),
            "virtual_machine_gui" => Ok(self.tool_gui(args)?.data),
            other => bail!("unknown tool '{other}'"),
        }
    }

    fn tool_gui(&self, args: &Value) -> Result<gui::GuiOutcome> {
        let vm = req_str(args, "vm")?;
        let entry = snapshot::resolve_machine(&self.support, &vm)?;
        gui::execute(Path::new(&entry.disk), args)
    }

    fn tool_list(&mut self) -> Result<Value> {
        if let Some(reply) = self.try_control(json!({ "op": "list" }), Duration::from_secs(5)) {
            if reply.get("ok").and_then(Value::as_bool) == Some(true) {
                return Ok(json!({
                    "appRunning": true,
                    "snapshotReady": reply.get("snapshotReady").and_then(Value::as_bool).unwrap_or(false),
                    "machines": reply.get("machines").cloned().unwrap_or_else(|| json!([]))
                }));
            }
        }
        let golden = snapshot::golden_ready(&self.support);
        let machines: Vec<Value> = snapshot::list_machines(&self.support)
            .into_iter()
            .map(|m| snapshot::describe_machine(&self.support, &m, None))
            .collect();
        Ok(json!({
            "appRunning": false,
            "snapshotReady": golden,
            "machines": machines
        }))
    }

    fn tool_create(&mut self, args: &Value) -> Result<Value> {
        let name = opt_str(args, "name");
        let clone_from = opt_str(args, "cloneFrom").or_else(|| opt_str(args, "clone_from"));
        let cpu = opt_u32(args, "cpu");
        let memory_gb = opt_u32(args, "memoryGB").or_else(|| opt_u32(args, "memory_gb"));
        let disk_gb = opt_u64(args, "diskGB")
            .or_else(|| opt_u64(args, "disk_gb"))
            .or_else(|| if clone_from.is_none() { Some(20) } else { None });
        let shares = parse_shares_arg(args)?;
        let start = args.get("start").and_then(Value::as_bool).unwrap_or(true);
        let wait_ssh = args
            .get("waitForSsh")
            .or_else(|| args.get("wait_for_ssh"))
            .and_then(Value::as_bool)
            .unwrap_or(start);
        let delete_protected = args
            .get("deleteProtected")
            .or_else(|| args.get("delete_protected"))
            .and_then(Value::as_bool)
            .unwrap_or(true);

        if !start && self.active_control().is_none() {
            let saved = snapshot::clone_machine_from(
                &self.support,
                name.as_deref(),
                clone_from.as_deref(),
            )?;
            if let Err(err) = snapshot::configure_offline_machine(
                &saved.disk,
                cpu,
                memory_gb,
                disk_gb,
                shares.as_deref(),
            ) {
                let _ = snapshot::delete_machine(&self.support, &saved.disk);
                return Err(err);
            }
            if delete_protected {
                let _ = snapshot::set_delete_protected(&saved.disk, true);
            }
            let entry = snapshot::resolve_machine(
                &self.support,
                &saved.disk.display().to_string(),
            )?;
            return Ok(snapshot::describe_machine(&self.support, &entry, None));
        }

        let mut req = json!({
            "op": "create",
            "start": start,
            "deleteProtected": delete_protected,
        });
        if let Some(n) = &name {
            req["name"] = json!(n);
        }
        if let Some(f) = &clone_from {
            req["from"] = json!(f);
        }
        if let Some(c) = cpu {
            req["cpu"] = json!(c);
        }
        if let Some(m) = memory_gb {
            req["memoryGB"] = json!(m);
        }
        if let Some(d) = disk_gb {
            req["diskGB"] = json!(d);
        }
        if let Some(s) = &shares {
            req["shares"] = serde_json::to_value(s)?;
        }

        let reply = self.send_control_waking_app(req, Duration::from_secs(45))?;
        let mut machine = reply.get("machine").cloned().unwrap_or(reply);
        if let Some(disk_str) = machine.get("disk").and_then(Value::as_str).map(str::to_string) {
            if delete_protected {
                let _ = snapshot::set_delete_protected(Path::new(&disk_str), true);
                machine["deleteProtected"] = json!(true);
            }
            if start && wait_ssh {
                let ip = remote::wait_for_ssh(Path::new(&disk_str), Duration::from_secs(60))?;
                machine["ip"] = json!(ip);
                machine["sshReady"] = json!(true);
                machine["state"] = json!("running");
            }
        }
        Ok(machine)
    }

    fn tool_control(&mut self, args: &Value) -> Result<Value> {
        let vm = req_str(args, "vm")?;
        let action = req_str(args, "action")?.to_ascii_lowercase();
        let new_name = opt_str(args, "name");
        let cpu = opt_u32(args, "cpu");
        let memory_gb = opt_u32(args, "memoryGB").or_else(|| opt_u32(args, "memory_gb"));
        let disk_gb = opt_u64(args, "diskGB").or_else(|| opt_u64(args, "disk_gb"));
        let shares = parse_shares_arg(args)?;
        let wait_ssh = args
            .get("waitForSsh")
            .or_else(|| args.get("wait_for_ssh"))
            .and_then(Value::as_bool)
            .unwrap_or(matches!(action.as_str(), "start" | "resume"));

        if matches!(action.as_str(), "protect" | "unprotect") {
            let entry = snapshot::resolve_machine(&self.support, &vm)?;
            let protect = action == "protect";
            snapshot::set_delete_protected(Path::new(&entry.disk), protect)?;
            let _ = self.try_control(json!({ "op": "list" }), Duration::from_secs(2));
            return Ok(snapshot::describe_machine(&self.support, &entry, None));
        }

        if action == "delete" {
            let entry = snapshot::resolve_machine(&self.support, &vm)?;
            if snapshot::is_delete_protected(Path::new(&entry.disk)) {
                bail!(
                    "virtual machine '{}' is delete-protected to prevent accidental code/data loss (call virtual_machine_control with action='unprotect' first if you truly intend to remove it)",
                    entry.name
                );
            }
        }

        if matches!(action.as_str(), "pause" | "stop" | "delete") {
            if let Ok(entry) = snapshot::resolve_machine(&self.support, &vm) {
                self.tunnels.close(&entry.key, None, None);
            }
        }

        // Offline actions work without launching the GUI app if it is not currently open.
        if matches!(action.as_str(), "delete" | "rename" | "configure")
            && self.active_control().is_none()
        {
            let entry = snapshot::resolve_machine(&self.support, &vm)?;
            let disk_path = PathBuf::from(&entry.disk);
            let updated = match action.as_str() {
                "delete" => {
                    snapshot::delete_machine(&self.support, &disk_path)?;
                    return Ok(json!({ "deleted": entry.name, "key": entry.key }));
                }
                "rename" => {
                    let target = new_name.ok_or_else(|| anyhow!("'name' is required for rename"))?;
                    let saved = snapshot::rename_machine(&self.support, &disk_path, &target)?;
                    snapshot::resolve_machine(&self.support, &saved.disk.display().to_string())?
                }
                _ => {
                    if pause::is_paused(&disk_path) {
                        bail!("stop '{}' before changing configuration (currently paused)", entry.name);
                    }
                    snapshot::configure_offline_machine(
                        &disk_path,
                        cpu,
                        memory_gb,
                        disk_gb,
                        shares.as_deref(),
                    )?;
                    snapshot::resolve_machine(&self.support, &entry.key)?
                }
            };
            return Ok(snapshot::describe_machine(&self.support, &updated, None));
        }

        let mut req = json!({
            "op": "control",
            "vm": vm,
            "action": action,
        });
        if let Some(n) = &new_name {
            req["name"] = json!(n);
        }
        if let Some(c) = cpu {
            req["cpu"] = json!(c);
        }
        if let Some(m) = memory_gb {
            req["memoryGB"] = json!(m);
        }
        if let Some(d) = disk_gb {
            req["diskGB"] = json!(d);
        }
        if let Some(s) = &shares {
            req["shares"] = serde_json::to_value(s)?;
        }

        let reply = self.send_control_waking_app(req, Duration::from_secs(60))?;
        let mut machine = reply.get("machine").cloned().unwrap_or(reply);
        if matches!(action.as_str(), "start" | "resume") && wait_ssh {
            if let Some(disk_str) = machine.get("disk").and_then(Value::as_str) {
                let ip = remote::wait_for_ssh(Path::new(disk_str), Duration::from_secs(60))?;
                machine["ip"] = json!(ip);
                machine["sshReady"] = json!(true);
                machine["state"] = json!("running");
            }
        }
        Ok(machine)
    }

    fn tool_exec(&mut self, args: &Value) -> Result<Value> {
        let vm = req_str(args, "vm")?;
        let command = req_str(args, "command")?;
        let cwd = opt_str(args, "cwd");
        let stdin_data = opt_str(args, "stdin");
        let timeout_ms = opt_u64(args, "timeoutMs").or_else(|| opt_u64(args, "timeout_ms"));
        let background = args
            .get("background")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let env_map: Option<BTreeMap<String, String>> =
            opt_de(args, &["env"], "env must be a string map")?;

        let entry = self.ensure_running_disk(&vm)?;
        let out = remote::exec_command(
            Path::new(&entry.disk),
            &command,
            cwd.as_deref(),
            env_map.as_ref(),
            stdin_data.as_deref(),
            timeout_ms,
            background,
        )?;
        let mut val = serde_json::to_value(out)?;
        self.auto_attach_vm_memory(&entry, &mut val);
        Ok(val)
    }

    fn tool_console(&mut self, args: &Value) -> Result<Value> {
        let vm = req_str(args, "vm")?;
        let input = args.get("input").and_then(Value::as_str).map(String::from);
        let offset = opt_u64(args, "offset");
        let until = args
            .get("until")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(String::from);
        let wait_ms = opt_u64(args, "waitMs").or_else(|| opt_u64(args, "wait_ms"));
        let max_bytes = opt_u64(args, "maxBytes")
            .or_else(|| opt_u64(args, "max_bytes"))
            .map(|n| n as usize);
        let strip_ansi = args
            .get("stripAnsi")
            .or_else(|| args.get("strip_ansi"))
            .and_then(Value::as_bool)
            .unwrap_or(true);

        let has_input = input.as_deref().is_some_and(|s| !s.is_empty());
        let entry = if has_input {
            self.ensure_running_disk(&vm)?
        } else {
            snapshot::resolve_machine(&self.support, &vm)?
        };
        let out = console::io(
            Path::new(&entry.disk),
            input.as_deref(),
            offset,
            until.as_deref(),
            wait_ms,
            max_bytes,
            strip_ansi,
        )?;
        let mut val = serde_json::to_value(out)?;
        if has_input {
            self.auto_attach_vm_memory(&entry, &mut val);
        }
        Ok(val)
    }

    fn auto_attach_vm_memory(&mut self, entry: &snapshot::MachineEntry, payload: &mut Value) {
        if !self.bootstrapped_vms.insert(entry.key.clone()) {
            return;
        }
        if let Some(mem) = snapshot::read_vm_memory_bootstrap(&self.support, Path::new(&entry.disk))
        {
            payload["vmMemory"] = mem;
        }
    }

    fn tool_process(&mut self, args: &Value) -> Result<Value> {
        let vm = req_str(args, "vm")?;
        let action = req_str(args, "action")?.to_ascii_lowercase();
        let pid = opt_u32(args, "pid").ok_or_else(|| anyhow!("'pid' is required"))?;
        let log_path = opt_str(args, "logPath").or_else(|| opt_str(args, "log_path"));
        let tail_lines = opt_u64(args, "tailLines")
            .or_else(|| opt_u64(args, "tail_lines"))
            .map(|n| n as usize);

        let entry = self.ensure_running_disk(&vm)?;
        remote::manage_process(
            Path::new(&entry.disk),
            &action,
            pid,
            log_path.as_deref(),
            tail_lines,
        )
    }

    fn tool_files(&mut self, args: &Value) -> Result<Value> {
        let vm = req_str(args, "vm")?;
        let action = req_str(args, "action")?.to_ascii_lowercase();
        let entry = self.ensure_running_disk(&vm)?;
        remote::file_operation_ext(Path::new(&entry.disk), &action, args)
    }

    fn tool_port_forward(&mut self, args: &Value) -> Result<Value> {
        let action = opt_str(args, "action")
            .unwrap_or_else(|| "list".to_string())
            .to_ascii_lowercase();
        let vm = opt_str(args, "vm");
        let persist = args.get("persist").and_then(Value::as_bool).unwrap_or(true);

        match action.as_str() {
            "list" => {
                let mut out = crate::ports::dispatch_tool(&self.support, args)?;
                let filter_key = match &vm {
                    Some(q) => Some(snapshot::resolve_machine(&self.support, q)?.key),
                    None => None,
                };
                let session_items = self.tunnels.list(filter_key.as_deref());
                out["sessionForwards"] = json!(session_items);
                Ok(out)
            }
            "add" | "open" if !persist => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for port forward {action}"))?;
                let explicit_host = opt_u64(args, "hostPort")
                    .or_else(|| opt_u64(args, "host_port"))
                    .map(|p| {
                        u16::try_from(p)
                            .ok()
                            .filter(|&v| v > 0)
                            .ok_or_else(|| anyhow!("invalid hostPort"))
                    })
                    .transpose()?;
                let explicit_guest = opt_u64(args, "guestPort")
                    .or_else(|| opt_u64(args, "guest_port"))
                    .map(|p| {
                        u16::try_from(p)
                            .ok()
                            .filter(|&v| v > 0)
                            .ok_or_else(|| anyhow!("invalid guestPort"))
                    })
                    .transpose()?;
                let guest_port = explicit_guest
                    .or(explicit_host)
                    .ok_or_else(|| anyhow!("Provide 'guestPort' and/or 'hostPort' (1..65535)"))?;
                let entry = self.ensure_running_disk(&q)?;
                let opened = self.tunnels.open(
                    &entry.key,
                    Path::new(&entry.disk),
                    guest_port,
                    explicit_host,
                )?;
                let mut out = serde_json::to_value(&opened)?;
                out["vm"] = json!(entry.name);
                out["url"] = json!(format!("http://127.0.0.1:{}", opened.host_port));
                out["persisted"] = json!(false);
                Ok(out)
            }
            "add" | "open" => {
                let out = crate::ports::dispatch_tool(&self.support, args)?;
                let live_synced = out
                    .get("liveSynced")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let enabled = args.get("enabled").and_then(Value::as_bool).unwrap_or(true);
                if !live_synced && enabled {
                    if let (Some(q), Some(hp), Some(gp)) = (
                        vm.as_deref(),
                        out.get("hostPort")
                            .and_then(Value::as_u64)
                            .and_then(|n| u16::try_from(n).ok()),
                        out.get("guestPort")
                            .and_then(Value::as_u64)
                            .and_then(|n| u16::try_from(n).ok()),
                    ) {
                        if let Ok(entry) = self.ensure_running_disk(q) {
                            let disk_path = Path::new(&entry.disk);
                            if crate::ssh::probe_disk_status(disk_path)
                                .map(|p| p.verified)
                                .unwrap_or(false)
                            {
                                let _ = self.tunnels.open(&entry.key, disk_path, gp, Some(hp));
                            }
                        }
                    }
                }
                Ok(out)
            }
            "remove" | "close" => {
                let q = vm.as_deref().ok_or_else(|| {
                    anyhow!("Parameter 'vm' is required for port forward '{action}'")
                })?;
                let entry = snapshot::resolve_machine(&self.support, q)?;
                let guest_port = opt_u64(args, "guestPort")
                    .or_else(|| opt_u64(args, "guest_port"))
                    .and_then(|p| u16::try_from(p).ok())
                    .filter(|&p| p > 0);
                let host_port = opt_u64(args, "hostPort")
                    .or_else(|| opt_u64(args, "host_port"))
                    .and_then(|p| u16::try_from(p).ok())
                    .filter(|&p| p > 0);
                let closed_session = self.tunnels.close(&entry.key, guest_port, host_port);
                if args.get("persist").and_then(Value::as_bool) == Some(false) {
                    return Ok(json!({ "vm": entry.name, "closed": closed_session }));
                }
                if host_port.is_none() && guest_port.is_none() {
                    return Ok(json!({ "vm": entry.name, "closed": closed_session }));
                }
                match crate::ports::dispatch_tool(&self.support, args) {
                    Ok(mut out) => {
                        out["closedSession"] = json!(closed_session);
                        Ok(out)
                    }
                    Err(_) if closed_session > 0 => {
                        Ok(json!({ "vm": entry.name, "closed": closed_session }))
                    }
                    Err(err) => Err(err),
                }
            }
            "disable_vm" => {
                if let Some(q) = vm.as_deref() {
                    if let Ok(entry) = snapshot::resolve_machine(&self.support, q) {
                        self.tunnels.close(&entry.key, None, None);
                    }
                }
                crate::ports::dispatch_tool(&self.support, args)
            }
            "toggle" | "enable_vm" => crate::ports::dispatch_tool(&self.support, args),
            other => bail!(
                "unsupported port forward action '{other}' (use 'list', 'add'/'open', 'remove'/'close', 'toggle', 'enable_vm', or 'disable_vm')"
            ),
        }
    }

    fn tool_backup(&mut self, args: &Value) -> Result<Value> {
        let action = opt_str(args, "action")
            .unwrap_or_else(|| "list".to_string())
            .to_ascii_lowercase();
        let vm = opt_str(args, "vm");
        let keep = opt_u64(args, "keep").map(|n| usize::try_from(n).unwrap_or(usize::MAX));
        // `Some(None)` clears a custom destination; absent leaves it unchanged.
        let destination = match args.get("destination") {
            None => None,
            Some(Value::Null) => Some(None),
            Some(v) => Some(Some(
                v.as_str()
                    .ok_or_else(|| anyhow!("destination must be a guest directory string or null"))?
                    .to_string(),
            )),
        };
        let paths: Option<Vec<String>> =
            opt_de(args, &["paths"], "paths must be an array of guest path strings")?;
        let patterns = opt_de(args, &["patterns"], "patterns must be an array of strings")?;
        let exclude_patterns = opt_de(
            args,
            &["exclude_patterns", "excludePatterns"],
            "exclude_patterns must be an array of strings",
        )?;
        let exclude_caches = opt_bool(args, &["exclude_caches", "excludeCaches"]);
        let exclude_if_present = opt_de(
            args,
            &["exclude_if_present", "excludeIfPresent"],
            "exclude_if_present must be an array of strings",
        )?;
        let keep_exclude_tags = opt_bool(args, &["keep_exclude_tags", "keepExcludeTags"]);
        let sqlite_databases = opt_de(
            args,
            &["sqlite_databases", "sqliteDatabases"],
            "sqlite_databases must be an array of SQLite database objects",
        )?;
        let extra_config = opt_de(
            args,
            &["extra_config", "extraConfig"],
            "extra_config must be a JSON object of borgmatic YAML keys",
        )?;
        let rule_updates = backup::BackupRuleUpdates {
            patterns,
            exclude_patterns,
            exclude_caches,
            exclude_if_present,
            keep_exclude_tags,
            sqlite_databases,
            extra_config,
        };
        let has_rule_updates = rule_updates.patterns.is_some()
            || rule_updates.exclude_patterns.is_some()
            || rule_updates.exclude_caches.is_some()
            || rule_updates.exclude_if_present.is_some()
            || rule_updates.keep_exclude_tags.is_some()
            || rule_updates.sqlite_databases.is_some()
            || rule_updates.extra_config.is_some();

        match action.as_str() {
            "get_yaml" | "get_config" => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for backup get_yaml"))?;
                let entry = snapshot::resolve_machine(&self.support, &q)?;
                let disk_path = PathBuf::from(&entry.disk);
                let (exists, yaml, source) = backup::read_guest_borgmatic_yaml(&disk_path)?;
                let cfg = if exists {
                    backup::parse_borgmatic_yaml(&yaml)
                } else {
                    backup::BackupConfig::default()
                };
                Ok(json!({
                    "vm": entry.name,
                    "configPath": backup::GUEST_BORGMATIC_CONFIG,
                    "exists": exists,
                    "source": source,
                    "yaml": yaml,
                    "config": cfg,
                }))
            }
            "set_yaml" => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for backup set_yaml"))?;
                let yaml = req_str_any(args, &["yaml"])?;
                let entry = self.ensure_running_disk(&q)?;
                let disk_path = PathBuf::from(&entry.disk);
                let (saved_yaml, cfg) =
                    backup::save_guest_borgmatic_yaml(&entry.name, &disk_path, &yaml)?;
                Ok(json!({
                    "vm": entry.name,
                    "configPath": backup::GUEST_BORGMATIC_CONFIG,
                    "saved": true,
                    "yaml": saved_yaml,
                    "config": cfg,
                }))
            }
            "generate_config" => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for backup generate_config"))?;
                let overwrite = args
                    .get("overwrite")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let entry = self.ensure_running_disk(&q)?;
                let disk_path = PathBuf::from(&entry.disk);
                let (yaml, cfg) =
                    backup::generate_guest_borgmatic_config(&entry.name, &disk_path, overwrite)?;
                Ok(json!({
                    "vm": entry.name,
                    "configPath": backup::GUEST_BORGMATIC_CONFIG,
                    "generated": true,
                    "yaml": yaml,
                    "config": cfg,
                }))
            }
            "validate" => {
                if let Some(yaml) = opt_str(args, "yaml") {
                    let q = vm.ok_or_else(|| anyhow!("'vm' is required to validate raw borgmatic YAML"))?;
                    let entry = self.ensure_running_disk(&q)?;
                    let (valid, output) = backup::validate_guest_borgmatic_yaml(
                        &entry.name,
                        Path::new(&entry.disk),
                        &yaml,
                    )?;
                    return Ok(json!({
                        "valid": valid,
                        "output": output,
                    }));
                }
                let raw = if let Some(cfg_val) = args.get("config") {
                    cfg_val.clone()
                } else if let Some(q) = vm {
                    let entry = snapshot::resolve_machine(&self.support, &q)?;
                    let disk_path = PathBuf::from(&entry.disk);
                    if let Ok((true, yaml, _)) = backup::read_guest_borgmatic_yaml(&disk_path) {
                        if let Ok((valid, output)) =
                            backup::validate_guest_borgmatic_yaml(&entry.name, &disk_path, &yaml)
                        {
                            return Ok(json!({
                                "valid": valid,
                                "output": output,
                                "configPath": backup::GUEST_BORGMATIC_CONFIG,
                            }));
                        }
                    }
                    serde_json::to_value(backup::load_config(&disk_path))?
                } else {
                    return Ok(json!({
                        "schema": crate::backup_schema::backup_config_schema(),
                    }));
                };
                let violations = crate::backup_schema::validate_config_json(&raw);
                Ok(json!({
                    "valid": violations.is_empty(),
                    "violations": violations,
                    "schema": crate::backup_schema::backup_config_schema(),
                }))
            }
            "configure" => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for backup configure"))?;
                let entry = self.ensure_running_disk(&q)?;
                let disk_path = PathBuf::from(&entry.disk);
                let cfg = backup::update_guest_borgmatic_config(
                    &entry.name,
                    &disk_path,
                    paths.as_deref(),
                    keep,
                    destination.as_ref().map(|o| o.as_deref()),
                    rule_updates,
                )?;
                let repo_path = backup::guest_repo_path(&cfg)?;
                let count = backup::list_snapshots_for(&disk_path).len();
                Ok(json!({
                    "vm": entry.name,
                    "configPath": backup::GUEST_BORGMATIC_CONFIG,
                    "paths": cfg.paths,
                    "keep": cfg.keep,
                    "patterns": cfg.patterns,
                    "exclude_patterns": cfg.exclude_patterns,
                    "exclude_caches": cfg.exclude_caches,
                    "exclude_if_present": cfg.exclude_if_present,
                    "keep_exclude_tags": cfg.keep_exclude_tags,
                    "sqlite_databases": cfg.sqlite_databases,
                    "repoPath": repo_path,
                    "backupCount": count,
                }))
            }
            "create" => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for backup create"))?;
                let entry = self.ensure_running_disk(&q)?;
                let disk_path = PathBuf::from(&entry.disk);
                if paths.is_some()
                    || keep.is_some()
                    || destination.is_some()
                    || has_rule_updates
                {
                    backup::update_guest_borgmatic_config(
                        &entry.name,
                        &disk_path,
                        paths.as_deref(),
                        keep,
                        destination.as_ref().map(|o| o.as_deref()),
                        rule_updates,
                    )?;
                }
                let note = opt_str(args, "label")
                    .or_else(|| opt_str(args, "note"))
                    .or_else(|| opt_str(args, "name"));
                let manifest = backup::create_snapshot(&entry.name, &disk_path, note.as_deref())?;
                Ok(serde_json::to_value(manifest)?)
            }
            "restore" => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for backup restore"))?;
                let entry = self.ensure_running_disk(&q)?;
                let backup_id = opt_str(args, "backupId")
                    .or_else(|| opt_str(args, "backup_id"))
                    .or_else(|| opt_str(args, "id"));
                let pre_backup = args
                    .get("preBackup")
                    .or_else(|| args.get("pre_backup"))
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                backup::restore_snapshot(
                    &entry.name,
                    Path::new(&entry.disk),
                    backup_id.as_deref(),
                    pre_backup,
                )
            }
            "list" => {
                if let Some(q) = vm {
                    let entry = snapshot::resolve_machine(&self.support, &q)?;
                    let disk_path = Path::new(&entry.disk);
                    let cfg = backup::load_config(disk_path);
                    let repo_path = backup::guest_repo_path(&cfg)?;
                    let snapshots = backup::list_snapshots_for(disk_path);
                    return Ok(json!({
                        "vm": entry.name,
                        "configPath": backup::GUEST_BORGMATIC_CONFIG,
                        "configExists": cfg.config_exists,
                        "paths": cfg.paths,
                        "patterns": cfg.patterns,
                        "exclude_patterns": cfg.exclude_patterns,
                        "sqlite_databases": cfg.sqlite_databases,
                        "keep": cfg.keep,
                        "repoPath": repo_path,
                        "backups": snapshots,
                    }));
                }
                let machines: Vec<Value> = snapshot::list_machines(&self.support)
                    .into_iter()
                    .map(|m| {
                        let disk_path = Path::new(&m.disk);
                        let cfg = backup::load_config(disk_path);
                        let repo_path = backup::guest_repo_path(&cfg)
                            .unwrap_or_else(|_| backup::DEFAULT_GUEST_REPO.to_string());
                        let snaps = backup::list_snapshots_for(disk_path);
                        json!({
                            "vm": m.name,
                            "repoPath": repo_path,
                            "backupCount": snaps.len(),
                            "latest": snaps.first(),
                        })
                    })
                    .collect();
                Ok(json!({ "machines": machines }))
            }
            "delete" => {
                let q = vm.ok_or_else(|| anyhow!("'vm' is required for backup delete"))?;
                let backup_id = req_str_any(args, &["backupId", "backup_id", "id"])?;
                let entry = snapshot::resolve_machine(&self.support, &q)?;
                let deleted =
                    backup::delete_snapshot(&entry.name, Path::new(&entry.disk), &backup_id)?;
                Ok(json!({ "deleted": deleted, "backupId": backup_id }))
            }
            other => bail!(
                "unsupported backup action '{other}' (use 'configure', 'create', 'restore', 'list', or 'delete')"
            ),
        }
    }

    fn ensure_running_disk(&self, vm: &str) -> Result<snapshot::MachineEntry> {
        let entry = snapshot::resolve_machine(&self.support, vm)?;
        if pause::is_paused(Path::new(&entry.disk)) {
            bail!(
                "virtual machine '{}' is paused; call virtual_machine_control with action 'resume' first",
                entry.name
            );
        }
        if let Some(reply) = self.try_control(json!({ "op": "list" }), Duration::from_secs(3)) {
            if let Some(items) = reply.get("machines").and_then(Value::as_array) {
                if let Some(found) = items
                    .iter()
                    .find(|m| m.get("key").and_then(Value::as_str) == Some(entry.key.as_str()))
                {
                    let state = found.get("state").and_then(Value::as_str).unwrap_or("stopped");
                    if state != "running" && state != "starting" {
                        bail!(
                            "virtual machine '{}' is {state}; call virtual_machine_control with action 'start' first",
                            entry.name
                        );
                    }
                }
            }
        }
        Ok(entry)
    }

    fn active_control(&self) -> Option<ControlInfo> {
        let path = self.support.join("control.json");
        let text = fs::read_to_string(path).ok()?;
        let info: ControlInfo = serde_json::from_str(&text).ok()?;
        if info.port == 0 || info.token.is_empty() {
            return None;
        }
        let reply = send_control_once(&info, json!({ "op": "ping" }), Duration::from_millis(800)).ok()?;
        (reply.get("ok").and_then(Value::as_bool) == Some(true)).then_some(info)
    }

    fn try_control(&self, req: Value, timeout: Duration) -> Option<Value> {
        let info = self.active_control()?;
        send_control_once(&info, req, timeout).ok()
    }

    fn send_control_waking_app(&self, req: Value, timeout: Duration) -> Result<Value> {
        let info = match self.active_control() {
            Some(info) => info,
            None => self.wake_app()?,
        };
        let reply = send_control_once(&info, req, timeout)?;
        if reply.get("ok").and_then(Value::as_bool) == Some(true) {
            Ok(reply)
        } else {
            let msg = reply
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("Virtual Machine Manager operation failed");
            bail!("{msg}")
        }
    }

    fn wake_app(&self) -> Result<ControlInfo> {
        let app = locate_app_bundle().ok_or_else(|| {
            anyhow!(
                "Virtual Machine Manager.app is not running and could not be found. Open virtual-machine-manager.app or set VMM_APP."
            )
        })?;
        // Always pass our support dir so `mcp --dir` and the woken app agree on `control.json`.
        let mut vmm_dir = std::ffi::OsString::from("VMM_DIR=");
        vmm_dir.push(&self.support);
        let status = Command::new("open")
            .args(["-g", "-j", "--env"])
            .arg(vmm_dir)
            .arg("-a")
            .arg(&app)
            .status()
            .map_err(|err| anyhow!("failed to launch {}: {err}", app.display()))?;
        if !status.success() {
            bail!("could not launch {}", app.display());
        }
        let deadline = Instant::now() + Duration::from_secs(12);
        while Instant::now() < deadline {
            if let Some(info) = self.active_control() {
                return Ok(info);
            }
            thread::sleep(Duration::from_millis(150));
        }
        bail!(
            "launched {}, but its control socket did not become ready in {}",
            app.display(),
            self.support.display()
        )
    }
}

fn locate_app_bundle() -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("VMM_APP") {
        let p = PathBuf::from(explicit.trim());
        if p.is_dir() {
            return Some(p);
        }
    }
    // Bundle: X.app/Contents/MacOS/worker; dev checkout: repo/target/release/worker.
    let exe = std::env::current_exe().ok();
    let root = exe
        .as_deref()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .and_then(Path::parent);
    let bundle = root.filter(|r| r.extension().is_some_and(|e| e == "app")).map(Path::to_path_buf);
    bundle
        .into_iter()
        .chain(root.map(|r| r.join("virtual-machine-manager.app")))
        .chain([PathBuf::from("/Applications/virtual-machine-manager.app")])
        .chain(
            std::env::var_os("HOME")
                .map(|h| PathBuf::from(h).join("Applications/virtual-machine-manager.app")),
        )
        .find(|candidate| candidate.is_dir())
}

fn send_control_once(info: &ControlInfo, mut req: Value, timeout: Duration) -> Result<Value> {
    req["token"] = json!(info.token);
    let addr = SocketAddr::from(([127, 0, 0, 1], info.port));
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|err| anyhow!("cannot connect to Virtual Machine Manager control port: {err}"))?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let mut bytes = serde_json::to_vec(&req)?;
    bytes.push(b'\n');
    stream.write_all(&bytes)?;
    stream.flush()?;
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line)?;
    if line.trim().is_empty() {
        bail!("empty reply from Virtual Machine Manager");
    }
    Ok(serde_json::from_str(&line)?)
}

fn req_str(args: &Value, key: &str) -> Result<String> {
    opt_str(args, key).ok_or_else(|| anyhow!("'{key}' is required"))
}

fn req_str_any(args: &Value, keys: &[&str]) -> Result<String> {
    keys.iter()
        .find_map(|k| opt_str(args, k))
        .ok_or_else(|| anyhow!("'{}' is required", keys.first().copied().unwrap_or_default()))
}

fn opt_bool(args: &Value, keys: &[&str]) -> Option<bool> {
    keys.iter().find_map(|k| args.get(*k)).and_then(Value::as_bool)
}

/// Deserializes the first present, non-null key; `what` describes the expected shape on error.
fn opt_de<T: DeserializeOwned>(args: &Value, keys: &[&str], what: &str) -> Result<Option<T>> {
    match keys.iter().find_map(|k| args.get(*k)) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => T::deserialize(v)
            .map(Some)
            .map_err(|err| anyhow!("{what}: {err}")),
    }
}

fn ok_rpc(id: Value, result: Value) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "result": result
    })
}

fn err_rpc(id: Value, code: i32, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message
        }
    })
}

/// Reads one message (`Ok(None)` on EOF). Malformed JSON is returned inside the frame so the
/// caller can answer with a JSON-RPC parse error instead of shutting the server down.
fn read_rpc_frame<R: BufRead>(
    reader: &mut R,
) -> Result<Option<(Framing, serde_json::Result<Value>)>> {
    loop {
        let Some(line) = read_line_bounded(reader)? else {
            return Ok(None);
        };
        let trimmed = line.trim_ascii();
        if trimmed.is_empty() {
            continue;
        }
        let Some(len) = content_length(trimmed)? else {
            return Ok(Some((Framing::Line, serde_json::from_slice(trimmed))));
        };
        while read_line_bounded(reader)?.is_some_and(|h| !h.trim_ascii().is_empty()) {}
        let mut body = Vec::new();
        reader.take(len).read_to_end(&mut body)?;
        if u64::try_from(body.len()) != Ok(len) {
            bail!("unexpected EOF inside a {len}-byte JSON-RPC message");
        }
        return Ok(Some((Framing::ContentLength, serde_json::from_slice(&body))));
    }
}

fn read_line_bounded<R: BufRead>(reader: &mut R) -> Result<Option<Vec<u8>>> {
    let mut line = Vec::new();
    let n = reader.take(MAX_FRAME_BYTES).read_until(b'\n', &mut line)?;
    if n == 0 {
        return Ok(None);
    }
    if line.last() != Some(&b'\n') && u64::try_from(n) == Ok(MAX_FRAME_BYTES) {
        bail!("JSON-RPC message exceeds {MAX_FRAME_BYTES} bytes");
    }
    Ok(Some(line))
}

/// Parses a `Content-Length: N` header line (case-insensitive); `None` if `line` is not one.
fn content_length(line: &[u8]) -> Result<Option<u64>> {
    let Some((key, value)) = std::str::from_utf8(line).ok().and_then(|s| s.split_once(':')) else {
        return Ok(None);
    };
    if !key.trim().eq_ignore_ascii_case("content-length") {
        return Ok(None);
    }
    let len: u64 = value
        .trim()
        .parse()
        .map_err(|_| anyhow!("invalid Content-Length header"))?;
    if len > MAX_FRAME_BYTES {
        bail!("Content-Length {len} exceeds {MAX_FRAME_BYTES} bytes");
    }
    Ok(Some(len))
}

fn write_rpc_frame<W: Write>(writer: &mut W, framing: Framing, msg: &Value) -> Result<()> {
    let bytes = serde_json::to_vec(msg)?;
    match framing {
        Framing::Line => {
            writer.write_all(&bytes)?;
            writer.write_all(b"\n")?;
        }
        Framing::ContentLength => {
            write!(writer, "Content-Length: {}\r\n\r\n", bytes.len())?;
            writer.write_all(&bytes)?;
        }
    }
    writer.flush()?;
    Ok(())
}

/// Evaluates an Antigravity `hooks.json` lifecycle event (`PreToolUse`) in pure Rust.
/// - `PreToolUse`: zero-token safety gate enforcing `"decision": "force_ask"` before destructive
///   VM deletions, checkpoint rollbacks/deletions, or destructive guest shell commands (`rm -rf`,
///   `git reset --hard`, etc.). Discovery runs on-demand via `virtual_machine_list` rather than
///   injecting startup messages on `SessionStart`.
pub fn evaluate_antigravity_hook_json(_support: &Path, input: &Value) -> Value {
    let event = input
        .get("hookEventName")
        .and_then(Value::as_str)
        .unwrap_or("");

    match event {
        "PreToolUse" => {
            let Some(tc) = input.get("toolCall") else {
                return json!({});
            };
            let raw_name = tc.get("name").and_then(Value::as_str).unwrap_or("");
            let raw_args = tc.get("args").unwrap_or(&Value::Null);

            // Handle both eager tool names (`...virtual_machine_control`) and lazy `call_mcp_tool`.
            let (effective_tool, effective_args) = if raw_name == "call_mcp_tool" {
                let t = raw_args
                    .get("ToolName")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let a = raw_args.get("Arguments").unwrap_or(&Value::Null);
                (t, a)
            } else {
                (raw_name, raw_args)
            };

            if effective_tool.ends_with("virtual_machine_control") {
                let act = effective_args
                    .get("action")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if matches!(act.as_str(), "delete" | "unprotect") {
                    let vm = effective_args
                        .get("vm")
                        .and_then(Value::as_str)
                        .unwrap_or("VM");
                    return json!({
                        "decision": "force_ask",
                        "reason": format!("Confirm before running '{act}' on virtual machine '{vm}' (protects in-VM source code and checkpoints).")
                    });
                }
            } else if effective_tool.ends_with("virtual_machine_checkpoint") {
                let act = effective_args
                    .get("action")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if matches!(act.as_str(), "restore" | "delete") {
                    return json!({
                        "decision": "force_ask",
                        "reason": format!("Confirm before checkpoint '{act}' (modifies VM disk snapshot history).")
                    });
                }
            } else if effective_tool.ends_with("virtual_machine_exec") {
                let cmd = effective_args
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let lower = cmd.to_ascii_lowercase();
                let destructive = [
                    "rm -rf",
                    "rm -fr",
                    "git reset --hard",
                    "git clean -f",
                    "mkfs.",
                    "dd if=",
                ]
                .iter()
                .any(|pat| lower.contains(pat));
                if destructive {
                    return json!({
                        "decision": "force_ask",
                        "reason": "Confirm before executing potentially destructive cleanup/deletion command inside the VM."
                    });
                }
            }
            json!({})
        }
        _ => json!({}),
    }
}

/// CLI entrypoint for `virtual-machine-worker antigravity-hook` (`PreToolUse` safety gate).
pub fn run_antigravity_hook(dir: Option<PathBuf>) -> Result<()> {
    let support = dir.unwrap_or_else(support_dir);
    let mut raw = String::new();
    io::stdin().read_to_string(&mut raw)?;
    let out = match serde_json::from_str::<Value>(raw.trim()) {
        Ok(val) => evaluate_antigravity_hook_json(&support, &val),
        Err(_) => json!({}),
    };
    let mut stdout = io::stdout().lock();
    serde_json::to_writer(&mut stdout, &out)?;
    stdout.write_all(b"\n")?;
    stdout.flush()?;
    Ok(())
}

/// Run the stdio MCP loop until EOF on stdin.
pub fn run(dir: Option<PathBuf>) -> Result<()> {
    let support = dir.unwrap_or_else(support_dir);
    let mut server = McpServer::new(support);
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = BufReader::new(stdin.lock());
    let mut writer = stdout.lock();

    while let Some((framing, msg)) = read_rpc_frame(&mut reader)? {
        let reply = match msg {
            Ok(msg) => server.handle_message(&msg),
            Err(err) => Some(err_rpc(Value::Null, -32700, &format!("Parse error: {err}"))),
        };
        if let Some(reply) = reply {
            write_rpc_frame(&mut writer, framing, &reply)?;
        }
    }
    Ok(())
}

/// Shared single-tool stdio MCP server runner used when a built-in plugin CLI is invoked via `<plugin> mcp`.
pub fn run_single_tool_stdio<F>(server_name: &str, tool_def: Value, mut dispatch: F) -> Result<()>
where
    F: FnMut(&str, &Value) -> Result<Value>,
{
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = BufReader::new(stdin.lock());
    let mut writer = stdout.lock();

    while let Some((framing, msg)) = read_rpc_frame(&mut reader)? {
        let reply = match msg {
            Ok(msg) => handle_single_tool_rpc(server_name, &tool_def, &mut dispatch, &msg),
            Err(err) => Some(err_rpc(Value::Null, -32700, &format!("Parse error: {err}"))),
        };
        if let Some(reply) = reply {
            write_rpc_frame(&mut writer, framing, &reply)?;
        }
    }
    Ok(())
}

fn handle_single_tool_rpc<F>(
    server_name: &str,
    tool_def: &Value,
    dispatch: &mut F,
    msg: &Value,
) -> Option<Value>
where
    F: FnMut(&str, &Value) -> Result<Value>,
{
    let method = msg.get("method").and_then(Value::as_str)?;
    let id = msg.get("id").cloned()?;
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    match method {
        "initialize" => {
            let req_ver = params
                .get("protocolVersion")
                .and_then(Value::as_str)
                .unwrap_or(DEFAULT_PROTOCOL_VERSION);
            let ver = if SUPPORTED_VERSIONS.contains(&req_ver) {
                req_ver
            } else {
                DEFAULT_PROTOCOL_VERSION
            };
            Some(ok_rpc(
                id,
                json!({
                    "protocolVersion": ver,
                    "capabilities": { "tools": {} },
                    "serverInfo": {
                        "name": server_name,
                        "version": env!("CARGO_PKG_VERSION")
                    }
                }),
            ))
        }
        "ping" => Some(ok_rpc(id, json!({}))),
        "tools/list" => Some(ok_rpc(id, json!({ "tools": [tool_def] }))),
        "tools/call" => {
            let Some(name) = params.get("name").and_then(Value::as_str) else {
                return Some(err_rpc(id, -32602, "Missing tool name"));
            };
            let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
            let outcome = match dispatch(name, &args) {
                Ok(val) => {
                    let text = serde_json::to_string_pretty(&val).unwrap_or_else(|_| "{}".into());
                    json!({
                        "content": [{ "type": "text", "text": text }],
                        "isError": false
                    })
                }
                Err(err) => json!({
                    "content": [{ "type": "text", "text": format!("Error: {err}") }],
                    "isError": true
                }),
            };
            Some(ok_rpc(id, outcome))
        }
        _ => Some(err_rpc(id, -32601, &format!("Method not found: {method}"))),
    }
}

fn builtin_tool_names() -> BTreeSet<String> {
    tool_definitions()
        .into_iter()
        .filter_map(|t| t.get("name").and_then(Value::as_str).map(str::to_string))
        .collect()
}

fn tool_definitions() -> Vec<Value> {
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
            "description": "Create an isolated Debian 13 Linux virtual machine using instant APFS copy-on-write cloning (from the verified Debian golden snapshot or forked via cloneFrom). Omit sharedFolders by default so code, builds, and tests stay sandboxed inside guest ext4 (/home/debian/<project>) isolated from the Mac host.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "name": { "type": "string", "description": "Display name for the virtual machine (optional; auto-generated if omitted)." },
                    "cloneFrom": { "type": "string", "description": "Optional name or key of an existing stopped/paused VM to fork instead of the golden Debian snapshot." },
                    "cpu": { "type": "integer", "description": "CPU core count (default: 2)." },
                    "memoryGB": { "type": "integer", "description": "Memory in GiB (default: 2)." },
                    "diskGB": { "type": "integer", "description": "Disk size in GiB (default: 20 for fresh Debian clones; sparse APFS image uses zero extra host storage until written)." },
                    "sharedFolders": share_schema,
                    "deleteProtected": { "type": "boolean", "description": "Enable delete protection on the created VM so accidental 'delete' calls are blocked (default: true; pass false for disposable test VMs)." },
                    "start": { "type": "boolean", "description": "Boot immediately in the background without opening a window (default: true)." },
                    "waitForSsh": { "type": "boolean", "description": "When starting, wait until SSH is authenticated and return the guest IP (default: true)." }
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
            "description": "Write, batch-write, surgically edit, read, or list source files directly inside a running Debian VM's native ext4 disk (/home/debian/<project>) for isolated in-VM development, or explicitly upload/download files between macOS and Debian.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "action": {
                        "type": "string",
                        "enum": ["read", "write", "write_batch", "edit", "list", "upload", "download"],
                        "description": "File operation: 'write' (create/overwrite one guest file), 'write_batch' (atomically write multiple guest files in one SSH call), 'edit' (exact target->replacement edit in place on guest ext4), 'read' (read guest file), 'list' (list guest directory), 'upload' (Mac -> VM), or 'download' (VM -> Mac when user explicitly asks to export)."
                    },
                    "guestPath": { "type": "string", "description": "Absolute path inside Debian (required for read/write/edit/upload/download; defaults to '/home/debian' on 'list'; omitted on 'write_batch')." },
                    "content": { "type": "string", "description": "UTF-8 file content (required for 'write')." },
                    "target": { "type": "string", "description": "Exact existing string to replace inside guestPath (for 'edit' when 'edits' is not used)." },
                    "replacement": { "type": "string", "description": "Replacement string for 'target' (for 'edit')." },
                    "edits": {
                        "type": "array",
                        "description": "Multiple non-overlapping {target, replacement} edits to apply atomically to guestPath (for 'edit').",
                        "items": {
                            "type": "object",
                            "required": ["target", "replacement"],
                            "properties": {
                                "target": { "type": "string" },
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
            "description": "Browser-tool-style semantic GUI control for any website or Linux desktop app inside a running Debian VM: 'snapshot' returns a live PNG screenshot + AT-SPI2 interactive element tree + open windows; 'click_element' finds any button/link/input by label & role, auto-scrolls it into view, and clicks it; 'wait_for' waits for a window title, UI element, or completed download in ~/Downloads; plus low-level click/double_click/move/scroll/type/key/windows/focus/close/open_url.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "vm": { "type": "string", "description": "Virtual machine name, key, or disk path." },
                    "action": {
                        "type": "string",
                        "enum": ["snapshot", "screenshot", "elements", "click_element", "wait_for", "click", "double_click", "move", "scroll", "type", "key", "windows", "focus", "close", "open_url"],
                        "description": "GUI action to perform inside the VM."
                    },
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn mcp_handshake_list_and_offline_vm_lifecycle_round_trip() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-mcp-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;

        let mut server = McpServer::new(dir.clone());
        let init = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": { "protocolVersion": "2025-03-26" }
            }))
            .unwrap();
        assert_eq!(init["result"]["protocolVersion"], "2025-03-26");
        let instructions = init["result"]["instructions"]
            .as_str()
            .expect("MCP initialize instructions");
        assert!(instructions.contains("VM-First Isolated Sandbox Rule"));
        assert!(instructions.contains("write_batch"));

        // Notifications return None
        assert!(server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "method": "notifications/initialized"
            }))
            .is_none());

        let tools = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/list"
            }))
            .unwrap();
        let list = tools["result"]["tools"].as_array().unwrap();
        assert_eq!(list.len(), 13);
        for builtin_plugin_tool in [
            "virtual_machine_memory",
            "virtual_machine_share",
            "virtual_machine_port_forward",
            "virtual_machine_checkpoint",
        ] {
            assert!(list.iter().any(|t| t["name"] == builtin_plugin_tool));
        }
        assert!(!list.iter().any(|t| t["name"] == "virtual_machine_ports"));

        // Framing: Content-Length and newline JSON both parse cleanly
        let body = br#"{"jsonrpc":"2.0","id":9,"method":"ping"}"#;
        let framed = format!("Content-Length: {}\r\n\r\n", body.len());
        let mut raw = framed.into_bytes();
        raw.extend_from_slice(body);
        let mut cur = Cursor::new(raw);
        let (framing, parsed) = read_rpc_frame(&mut cur)?.unwrap();
        assert!(framing == Framing::ContentLength);
        assert_eq!(parsed?["method"], "ping");

        // Header names are case-insensitive; malformed JSON is reported, not fatal.
        let mut cur = Cursor::new(b"CONTENT-LENGTH: 2\r\n\r\n{}not json\n".to_vec());
        assert!(read_rpc_frame(&mut cur)?.unwrap().1.is_ok());
        let (framing, parsed) = read_rpc_frame(&mut cur)?.unwrap();
        assert!(framing == Framing::Line && parsed.is_err());
        assert!(read_rpc_frame(&mut cur)?.is_none());

        // Oversized or truncated bodies are rejected without allocating the claimed size.
        let mut cur = Cursor::new(b"Content-Length: 99999999999999\r\n\r\n{}".to_vec());
        assert!(read_rpc_frame(&mut cur).is_err());
        let mut cur = Cursor::new(b"Content-Length: 10\r\n\r\n{}".to_vec());
        assert!(read_rpc_frame(&mut cur).is_err());

        // End-to-end JSON-RPC `virtual_machine_console` call preserves `\n` input and trailing-space `until`.
        let vm_dir = dir.join("machines").join("My Debian y4se");
        fs::create_dir_all(&vm_dir)?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"disk")?;
        snapshot::prepare_boot(&disk);

        let (in_fd, out_fd) = console::open_attachment_fds(&disk).expect("serial fds");
        // SAFETY: `in_fd` and `out_fd` were freshly opened by `open_attachment_fds`.
        let mut guest_rx: fs::File = unsafe { std::os::fd::FromRawFd::from_raw_fd(in_fd) };
        let mut guest_tx: fs::File = unsafe { std::os::fd::FromRawFd::from_raw_fd(out_fd) };

        let bg = thread::spawn(move || {
            let mut buf = [0u8; 64];
            let n = std::io::Read::read(&mut guest_rx, &mut buf).unwrap();
            assert_eq!(&buf[..n], b"uname -s\n");
            guest_tx
                .write_all(b"uname -s\r\nLinux\r\ndebian@y4se:~$ ")
                .unwrap();
            guest_tx.flush().unwrap();
            (guest_rx, guest_tx)
        });

        let resp = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {
                    "name": "virtual_machine_console",
                    "arguments": {
                        "vm": "My Debian y4se",
                        "input": "uname -s\n",
                        "until": "$ ",
                        "waitMs": 2000
                    }
                }
            }))
            .unwrap();
        assert_eq!(resp["result"]["isError"], false);
        let payload: Value =
            serde_json::from_str(resp["result"]["content"][0]["text"].as_str().unwrap())?;
        assert_eq!(payload["matched"], true);
        assert!(payload["output"].as_str().unwrap().contains("Linux\ndebian@y4se:~$ "));
        let _keep_open = bg.join().unwrap();

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn mcp_lists_and_auto_injects_vm_maintenance_memory_once_per_session() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-mcp-mem-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let vm_dir = dir.join("machines/My Debian Anki");
        fs::create_dir_all(vm_dir.join("memory/skills"))?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"disk")?;
        fs::write(vm_dir.join("id"), "k-anki\n")?;
        fs::write(
            vm_dir.join("memory/SOUL.md"),
            "- Always run Borg backup before upgrading packages.\n",
        )?;
        fs::write(
            vm_dir.join("memory/MEMORY.md"),
            "- Official Anki arm64 installed at /usr/local/share/anki.\n",
        )?;
        fs::write(
            vm_dir.join("memory/skills/upgrade-anki.md"),
            "1. virtual_machine_backup create\n2. sudo ./install.sh\n",
        )?;
        snapshot::prepare_boot(&disk);

        let mut server = McpServer::new(dir.clone());
        let listed = server.call_tool("virtual_machine_list", &json!({}))?;
        let m = &listed["machines"][0];
        assert_eq!(m["memory"]["enabled"], true);
        assert_eq!(m["memory"]["hasMemory"], true);
        assert_eq!(m["memory"]["hasSoul"], true);
        assert_eq!(m["memory"]["skills"], json!(["upgrade-anki"]));
        assert!(m["memory"]["summary"]
            .as_str()
            .expect("memory summary")
            .contains("/usr/local/share/anki"));

        let (in_fd, out_fd) = console::open_attachment_fds(&disk).expect("serial fds");
        // SAFETY: `in_fd` and `out_fd` were freshly opened by `open_attachment_fds`.
        let mut guest_rx: fs::File = unsafe { std::os::fd::FromRawFd::from_raw_fd(in_fd) };
        let mut guest_tx: fs::File = unsafe { std::os::fd::FromRawFd::from_raw_fd(out_fd) };
        let bg = thread::spawn(move || {
            let mut buf = [0u8; 64];
            for _ in 0..2 {
                let _ = std::io::Read::read(&mut guest_rx, &mut buf).unwrap();
                guest_tx.write_all(b"ok\r\n$ ").unwrap();
                guest_tx.flush().unwrap();
            }
            (guest_rx, guest_tx)
        });

        let first = server.call_tool(
            "virtual_machine_console",
            &json!({ "vm": "My Debian Anki", "input": "echo 1\n", "until": "$ ", "waitMs": 2000 }),
        )?;
        assert!(first["vmMemory"]["soul"]
            .as_str()
            .unwrap()
            .contains("Borg backup"));
        assert!(first["vmMemory"]["memory"]
            .as_str()
            .unwrap()
            .contains("/usr/local/share/anki"));
        assert_eq!(first["vmMemory"]["skills"], json!(["upgrade-anki"]));

        // Second interaction in the same MCP session does not repeat `vmMemory`.
        let second = server.call_tool(
            "virtual_machine_console",
            &json!({ "vm": "My Debian Anki", "input": "echo 2\n", "until": "$ ", "waitMs": 2000 }),
        )?;
        assert!(second.get("vmMemory").is_none());

        let _keep_open = bg.join().unwrap();
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn delete_protection_on_create_and_antigravity_hooks_round_trip() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-protect-hook-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let tpl = dir.join("machines/Template");
        fs::create_dir_all(&tpl)?;
        fs::write(tpl.join("disk.img"), b"base-disk")?;
        fs::write(tpl.join("id"), "k-tpl\n")?;

        let mut server = McpServer::new(dir.clone());
        // 1. Offline create sets deleteProtected=true by default!
        let created = server.call_tool(
            "virtual_machine_create",
            &json!({ "name": "AI Manager", "cloneFrom": "Template", "start": false }),
        )?;
        assert_eq!(created["deleteProtected"], true);
        let vm_dir = dir.join("machines/AI Manager");
        let disk = vm_dir.join("disk.img");
        assert!(snapshot::is_delete_protected(&disk));

        // Agent writes concise curated MEMORY.md (no auto-appended noise!)
        fs::create_dir_all(vm_dir.join("memory"))?;
        fs::write(
            vm_dir.join("memory/MEMORY.md"),
            "# Project Notes\n13-crate zero-mutex Rust Coding Agent Orchestrator at `/home/debian/ai-manager` (port 8080).\n",
        )?;

        // 2. Delete is rejected while protected
        let del_err = server.call_tool(
            "virtual_machine_control",
            &json!({ "vm": "AI Manager", "action": "delete" }),
        );
        assert!(del_err.is_err());
        assert!(disk.is_file(), "protected VM disk must not be deleted");

        // 3. On-demand discovery via virtual_machine_list surfaces MEMORY.md summary,
        //    while SessionStart injects zero tokens.
        let listed = server.call_tool("virtual_machine_list", &json!({}))?;
        let vm_entry = &listed["machines"][0];
        assert_eq!(vm_entry["deleteProtected"], true);
        assert!(vm_entry["memory"]["summary"]
            .as_str()
            .expect("virtual_machine_list memory.summary")
            .contains("/home/debian/ai-manager"));

        let session_out = evaluate_antigravity_hook_json(
            &dir,
            &json!({ "hookEventName": "SessionStart", "conversationId": "conv-1" }),
        );
        assert_eq!(session_out, json!({}));

        // 4. PreToolUse hook forces user confirmation for destructive calls
        let ask_del = evaluate_antigravity_hook_json(
            &dir,
            &json!({
                "hookEventName": "PreToolUse",
                "toolCall": {
                    "name": "call_mcp_tool",
                    "args": {
                        "ServerName": "virtual-machine-manager",
                        "ToolName": "virtual_machine_control",
                        "Arguments": { "vm": "AI Manager", "action": "delete" }
                    }
                }
            }),
        );
        assert_eq!(ask_del["decision"], "force_ask");

        let ask_rm = evaluate_antigravity_hook_json(
            &dir,
            &json!({
                "hookEventName": "PreToolUse",
                "toolCall": {
                    "name": "call_mcp_tool",
                    "args": {
                        "ServerName": "virtual-machine-manager",
                        "ToolName": "virtual_machine_exec",
                        "Arguments": { "vm": "AI Manager", "command": "rm -rf /home/debian/ai-manager" }
                    }
                }
            }),
        );
        assert_eq!(ask_rm["decision"], "force_ask");

        let safe_test = evaluate_antigravity_hook_json(
            &dir,
            &json!({
                "hookEventName": "PreToolUse",
                "toolCall": {
                    "name": "call_mcp_tool",
                    "args": {
                        "ServerName": "virtual-machine-manager",
                        "ToolName": "virtual_machine_exec",
                        "Arguments": { "vm": "AI Manager", "command": "cargo test --workspace" }
                    }
                }
            }),
        );
        assert_eq!(safe_test, json!({}));

        // Explicit unprotect allows clean deletion
        server.call_tool(
            "virtual_machine_control",
            &json!({ "vm": "AI Manager", "action": "unprotect" }),
        )?;
        server.call_tool(
            "virtual_machine_control",
            &json!({ "vm": "AI Manager", "action": "delete" }),
        )?;
        assert!(!disk.exists());

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn unified_port_forward_memory_toggle_and_checkpoint_aliases_round_trip() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-mcp-unified-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let tpl = dir.join("machines/Web Lab");
        fs::create_dir_all(&tpl)?;
        fs::write(tpl.join("disk.img"), b"base-disk")?;
        fs::write(tpl.join("id"), "k-weblab\n")?;

        let mut server = McpServer::new(dir.clone());

        // 1. Unified `virtual_machine_port_forward` supports `open` with `guestPort` only,
        //    `add` via legacy `virtual_machine_ports` alias, cross-VM `list`, and `close` by `guestPort`.
        let opened = server.call_tool(
            "virtual_machine_port_forward",
            &json!({ "vm": "Web Lab", "action": "open", "guestPort": 18080, "label": "Vite" }),
        )?;
        assert_eq!(opened["guestPort"], 18080);
        assert_eq!(opened["persisted"], true);
        assert!(opened["url"].as_str().unwrap().starts_with("http://127.0.0.1:"));

        let legacy_rpc = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 10,
                "method": "tools/call",
                "params": {
                    "name": "virtual_machine_ports",
                    "arguments": { "vm": "Web Lab", "action": "add", "hostPort": 15432, "guestPort": 5432 }
                }
            }))
            .unwrap();
        assert_eq!(legacy_rpc["result"]["isError"], false);

        let all_ports = server.call_tool("virtual_machine_port_forward", &json!({}))?;
        assert_eq!(all_ports["machines"].as_array().unwrap().len(), 1);

        let single_ports = server.call_tool(
            "virtual_machine_port_forward",
            &json!({ "vm": "Web Lab", "action": "list" }),
        )?;
        assert_eq!(single_ports["portForwards"].as_array().unwrap().len(), 2);

        server.call_tool(
            "virtual_machine_port_forward",
            &json!({ "vm": "Web Lab", "action": "close", "guestPort": 18080 }),
        )?;
        let after_close = server.call_tool(
            "virtual_machine_port_forward",
            &json!({ "vm": "Web Lab", "action": "list" }),
        )?;
        assert_eq!(after_close["portForwards"].as_array().unwrap().len(), 1);

        // 2. `virtual_machine_memory` supports `disable_vm` / `enable_vm` over MCP.
        let mem_off = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 11,
                "method": "tools/call",
                "params": {
                    "name": "virtual_machine_memory",
                    "arguments": { "vm": "Web Lab", "action": "disable_vm" }
                }
            }))
            .unwrap();
        assert_eq!(mem_off["result"]["isError"], false);
        assert!(mem_off["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("\"enabled\": false"));

        let mem_on = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 12,
                "method": "tools/call",
                "params": {
                    "name": "virtual_machine_memory",
                    "arguments": { "vm": "Web Lab", "action": "enable_vm" }
                }
            }))
            .unwrap();
        assert_eq!(mem_on["result"]["isError"], false);

        // 3. `virtual_machine_checkpoint` supports `label` and `checkpointId` aliases.
        let cp_created = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 13,
                "method": "tools/call",
                "params": {
                    "name": "virtual_machine_checkpoint",
                    "arguments": { "vm": "Web Lab", "action": "create", "label": "Before upgrade" }
                }
            }))
            .unwrap();
        assert_eq!(cp_created["result"]["isError"], false);
        let cp_json: Value = serde_json::from_str(
            cp_created["result"]["content"][0]["text"].as_str().unwrap(),
        )?;
        assert_eq!(cp_json["created"]["name"], "Before upgrade");
        let cp_id = cp_json["created"]["id"].as_str().unwrap().to_string();

        let cp_deleted = server
            .handle_message(&json!({
                "jsonrpc": "2.0",
                "id": 14,
                "method": "tools/call",
                "params": {
                    "name": "virtual_machine_checkpoint",
                    "arguments": { "vm": "Web Lab", "action": "delete", "checkpointId": cp_id }
                }
            }))
            .unwrap();
        assert_eq!(cp_deleted["result"]["isError"], false);

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
