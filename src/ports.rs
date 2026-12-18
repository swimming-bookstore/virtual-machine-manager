//! Persisted localhost SSH port-forwarding rules (`ports.json`) beside a guest disk.
//!
//! Supervised live by `GuestSession` on macOS whenever the VM is running and SSH-ready,
//! and exposed over MCP by the bundled `vmm-ports` plugin (`virtual_machine_port_forward`).

use std::collections::HashSet;
use std::fs;
use std::io::{self, Read};
use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use clap::{Parser, Subcommand};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub const FILE: &str = "ports.json";
pub const MAX_FORWARDS: usize = 32;
pub const PLUGIN_ID: &str = "vmm-ports";
pub const TOOL_NAME: &str = "virtual_machine_port_forward";
pub const LEGACY_TOOL_NAME: &str = "virtual_machine_ports";

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct PortForwardRule {
    #[serde(rename = "hostPort", alias = "host_port")]
    pub host_port: u16,
    #[serde(rename = "guestPort", alias = "guest_port")]
    pub guest_port: u16,
    #[serde(default)]
    pub label: String,
    #[serde(default = "default_enabled")]
    pub enabled: bool,
}

fn default_enabled() -> bool {
    true
}

pub fn path(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(FILE)
}

pub fn is_plugin_enabled_for_disk(disk: &Path) -> bool {
    let Some(support) = crate::ssh::support_dir_for_disk(disk) else {
        return true;
    };
    crate::plugin::is_enabled_or_default(&support, disk, PLUGIN_ID)
}

pub fn load(disk: &Path) -> Vec<PortForwardRule> {
    let Ok(text) = fs::read_to_string(path(disk)) else {
        return Vec::new();
    };
    let Ok(raw) = serde_json::from_str::<Vec<PortForwardRule>>(&text) else {
        return Vec::new();
    };
    normalize_loaded(raw)
}

pub fn active_for_session(disk: &Path) -> Vec<PortForwardRule> {
    if !is_plugin_enabled_for_disk(disk) {
        return Vec::new();
    }
    load(disk).into_iter().filter(|r| r.enabled).collect()
}

pub fn save(disk: &Path, items: &[PortForwardRule]) -> Result<Vec<PortForwardRule>> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    if items.len() > MAX_FORWARDS {
        bail!("at most {MAX_FORWARDS} port forwards are supported per virtual machine");
    }
    let mut seen_host = HashSet::new();
    let mut validated = Vec::with_capacity(items.len());
    for item in items {
        if item.host_port == 0 {
            bail!("Mac port must be between 1 and 65535");
        }
        if item.guest_port == 0 {
            bail!("VM port must be between 1 and 65535");
        }
        if !seen_host.insert(item.host_port) {
            bail!("Mac port {} is already listed for this VM", item.host_port);
        }
        let clean_label: String = item
            .label
            .trim()
            .chars()
            .filter(|c| !c.is_control())
            .take(64)
            .collect();
        validated.push(PortForwardRule {
            host_port: item.host_port,
            guest_port: item.guest_port,
            label: clean_label,
            enabled: item.enabled,
        });
    }
    let dest = path(disk);
    crate::write_atomic(&dest, &serde_json::to_vec(&validated)?)
        .map_err(|err| anyhow!("cannot write {}: {err}", dest.display()))?;
    Ok(validated)
}

/// Build isolated `/usr/bin/ssh` arguments for a background `127.0.0.1:<hostPort> -> 127.0.0.1:<guestPort>` tunnel.
pub fn ssh_tunnel_argv(disk: &Path, ip: &str, host_port: u16, guest_port: u16) -> Result<Vec<String>> {
    let trimmed_ip = ip.trim();
    if trimmed_ip.is_empty() {
        bail!("guest IP address is empty");
    }
    if host_port == 0 || guest_port == 0 {
        bail!("ports must be between 1 and 65535");
    }
    let key = crate::ssh::private_key(disk)
        .ok_or_else(|| anyhow!("host SSH private key is missing"))?;
    let mut cmd = crate::ssh::isolated_ssh_command(&key, crate::ssh::ssh_port(), 8);
    let spec = format!("127.0.0.1:{host_port}:127.0.0.1:{guest_port}");
    cmd.args([
        "-N",
        "-o",
        "ExitOnForwardFailure=yes",
        "-o",
        "ServerAliveInterval=15",
        "-o",
        "ServerAliveCountMax=3",
        "-L",
        &spec,
        "--",
        &crate::ssh::target_user_host(trimmed_ip),
    ]);
    Ok(cmd
        .get_args()
        .map(|a| a.to_string_lossy().into_owned())
        .collect())
}

fn normalize_loaded(items: Vec<PortForwardRule>) -> Vec<PortForwardRule> {
    let mut seen_host = HashSet::new();
    items
        .into_iter()
        .filter(|r| r.host_port > 0 && r.guest_port > 0 && seen_host.insert(r.host_port))
        .take(MAX_FORWARDS)
        .map(|mut r| {
            r.label = r.label.trim().chars().filter(|c| !c.is_control()).take(64).collect();
            r
        })
        .collect()
}

pub fn clone_vm_ports(vmm_dir: &Path, from_vm: &str, to_vm: &str) {
    if let (Ok(src_m), Ok(dst_m)) = (
        crate::snapshot::resolve_machine(vmm_dir, from_vm),
        crate::snapshot::resolve_machine(vmm_dir, to_vm),
    ) {
        let src_file = path(Path::new(&src_m.disk));
        let dst_file = path(Path::new(&dst_m.disk));
        if src_file.is_file() && !dst_file.exists() {
            let _ = fs::copy(src_file, dst_file);
        }
    }
}

pub fn tool_definition() -> Value {
    json!({
        "name": TOOL_NAME,
        "description": "Manage localhost SSH port forwards (127.0.0.1:<hostPort> -> <guestPort>) for a Debian virtual machine. By default (persist: true), rules are saved in ports.json, shown in Inspector ▸ Port Forwards, and reconnect automatically whenever the VM boots or resumes; set persist: false for an ephemeral session-only tunnel.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "vm": {
                    "type": "string",
                    "description": "Virtual machine name, key, or disk path (optional on 'list' to inspect port forwards across all VMs)."
                },
                "action": {
                    "type": "string",
                    "enum": ["list", "add", "remove", "toggle", "open", "close", "enable_vm", "disable_vm"],
                    "description": "Port forward operation (default: 'list'): 'list' (inspect rules & active tunnels), 'add' / 'open' (forward 127.0.0.1:<hostPort> -> <guestPort>), 'remove' / 'close' (delete by hostPort or guestPort), 'toggle' (turn a persisted rule on/off by hostPort), 'enable_vm' / 'disable_vm' (turn Port Forwards on/off for this VM)."
                },
                "guestPort": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 65535,
                    "description": "Port inside Debian (1..65535; defaults to hostPort when omitted on 'add'/'open')."
                },
                "hostPort": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 65535,
                    "description": "Mac 127.0.0.1 port (1..65535; auto-assigned when omitted on 'add'/'open', preferring guestPort if free)."
                },
                "label": {
                    "type": "string",
                    "description": "Optional short label (e.g. 'Web preview', 'Postgres')."
                },
                "persist": {
                    "type": "boolean",
                    "description": "Save rule in ports.json so it auto-reconnects on VM boot/resume and appears in Inspector ▸ Port Forwards (default: true; pass false for an ephemeral session-only tunnel)."
                },
                "enabled": {
                    "type": "boolean",
                    "description": "Explicit enabled state for 'add' or 'toggle' (default: true on 'add'; flips current state if omitted on 'toggle')."
                }
            }
        }
    })
}

fn choose_free_host_port(existing: &[PortForwardRule], preferred: u16) -> Result<u16> {
    let taken: HashSet<u16> = existing.iter().map(|r| r.host_port).collect();
    if !taken.contains(&preferred) {
        match TcpListener::bind(("127.0.0.1", preferred)) {
            Ok(_) => return Ok(preferred),
            Err(e) if e.kind() == io::ErrorKind::PermissionDenied => return Ok(preferred),
            Err(_) => {}
        }
    }
    for _ in 0..16 {
        match TcpListener::bind(("127.0.0.1", 0)) {
            Ok(listener) => {
                let candidate = listener.local_addr()?.port();
                drop(listener);
                if !taken.contains(&candidate) {
                    return Ok(candidate);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
                for p in preferred.saturating_add(1)..=65535 {
                    if !taken.contains(&p) {
                        return Ok(p);
                    }
                }
                break;
            }
            Err(e) => bail!("cannot allocate free localhost port: {e}"),
        }
    }
    bail!("could not allocate an unused localhost port")
}

fn parse_port_arg(args: &Value, camel: &str, snake: &str) -> Result<Option<u16>> {
    let Some(val) = args.get(camel).or_else(|| args.get(snake)) else {
        return Ok(None);
    };
    if val.is_null() {
        return Ok(None);
    }
    let Some(num) = val.as_u64() else {
        bail!("Parameter '{camel}' must be an integer between 1 and 65535");
    };
    let port = u16::try_from(num)
        .ok()
        .filter(|&p| p > 0)
        .ok_or_else(|| anyhow!("Parameter '{camel}' must be between 1 and 65535"))?;
    Ok(Some(port))
}

pub fn dispatch_tool(vmm_dir: &Path, args: &Value) -> Result<Value> {
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("list")
        .to_ascii_lowercase();
    let vm_opt = args
        .get("vm")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if action == "list" && vm_opt.is_none() {
        let machines: Vec<Value> = crate::snapshot::list_machines(vmm_dir)
            .into_iter()
            .map(|m| {
                let disk = Path::new(&m.disk);
                build_status(vmm_dir, &m.name, disk, false)
            })
            .collect();
        return Ok(json!({ "machines": machines }));
    }

    let vm = vm_opt.ok_or_else(|| anyhow!("Parameter 'vm' is required"))?;
    let entry = crate::snapshot::resolve_machine(vmm_dir, vm)?;
    let disk = Path::new(&entry.disk);

    match action.as_str() {
        "list" => Ok(build_status(vmm_dir, &entry.name, disk, false)),
        "enable_vm" | "disable_vm" => {
            let turn_on = action == "enable_vm";
            crate::plugin::set_machine_enabled(vmm_dir, disk, PLUGIN_ID, turn_on)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            Ok(build_status(vmm_dir, &entry.name, disk, live_synced))
        }
        "add" | "open" => {
            if !crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID) {
                bail!(
                    "Port Forwards is turned off for '{}'. Enable it first in Inspector ▸ Port Forwards or call action='enable_vm'.",
                    entry.name
                );
            }
            let explicit_host = parse_port_arg(args, "hostPort", "host_port")?;
            let explicit_guest = parse_port_arg(args, "guestPort", "guest_port")?;
            let mut items = load(disk);
            let (host_port, guest_port) = match (explicit_host, explicit_guest) {
                (Some(h), Some(g)) => (h, g),
                (Some(h), None) => (h, h),
                (None, Some(g)) => {
                    if let Some(existing) = items.iter().find(|r| r.guest_port == g) {
                        (existing.host_port, g)
                    } else {
                        (choose_free_host_port(&items, g)?, g)
                    }
                }
                (None, None) => {
                    bail!("Provide 'guestPort' and/or 'hostPort' (1..65535) for '{action}'")
                }
            };
            let label = args
                .get("label")
                .or_else(|| args.get("note"))
                .or_else(|| args.get("name"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();
            let enabled = args.get("enabled").and_then(Value::as_bool).unwrap_or(true);

            if let Some(existing) = items.iter_mut().find(|r| r.host_port == host_port) {
                existing.guest_port = guest_port;
                if !label.is_empty() || args.get("label").is_some() {
                    existing.label = label;
                }
                existing.enabled = enabled;
            } else {
                items.push(PortForwardRule {
                    host_port,
                    guest_port,
                    label,
                    enabled,
                });
            }
            save(disk, &items)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            let mut out = build_status(vmm_dir, &entry.name, disk, live_synced);
            out["hostPort"] = json!(host_port);
            out["guestPort"] = json!(guest_port);
            out["url"] = json!(format!("http://127.0.0.1:{host_port}"));
            out["persisted"] = json!(true);
            Ok(out)
        }
        "remove" | "close" => {
            let host_port = parse_port_arg(args, "hostPort", "host_port")?;
            let guest_port = parse_port_arg(args, "guestPort", "guest_port")?;
            if host_port.is_none() && guest_port.is_none() {
                bail!("Provide 'hostPort' or 'guestPort' for '{action}'");
            }
            let mut items = load(disk);
            let before = items.len();
            items.retain(|r| {
                let host_match = host_port.is_none_or(|h| r.host_port == h);
                let guest_match = guest_port.is_none_or(|g| r.guest_port == g);
                !(host_match && guest_match)
            });
            let removed = before.saturating_sub(items.len());
            if removed == 0 {
                if let Some(hp) = host_port {
                    bail!("No port forward on Mac port {hp} for '{}'.", entry.name);
                }
                if let Some(gp) = guest_port {
                    bail!("No port forward to guest port {gp} for '{}'.", entry.name);
                }
            }
            save(disk, &items)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            let mut out = build_status(vmm_dir, &entry.name, disk, live_synced);
            out["removed"] = json!(removed);
            Ok(out)
        }
        "toggle" => {
            let host_port = parse_port_arg(args, "hostPort", "host_port")?
                .ok_or_else(|| anyhow!("Parameter 'hostPort' is required for 'toggle'"))?;
            let explicit = args.get("enabled").and_then(Value::as_bool);
            let mut items = load(disk);
            let Some(target) = items.iter_mut().find(|r| r.host_port == host_port) else {
                bail!("No port forward on Mac port {host_port} for '{}'.", entry.name);
            };
            target.enabled = explicit.unwrap_or(!target.enabled);
            save(disk, &items)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            Ok(build_status(vmm_dir, &entry.name, disk, live_synced))
        }
        other => bail!("Unsupported action '{other}'"),
    }
}

fn sync_live_if_running(vmm_dir: &Path, key: &str) -> Result<bool> {
    let Some(res) = crate::control::try_send_control(
        vmm_dir,
        json!({"op": "sync-ports", "vm": key}),
        Duration::from_secs(30),
    ) else {
        return Ok(false);
    };
    let reply = res?;
    if reply.get("ok").and_then(Value::as_bool) != Some(true) {
        let msg = reply
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("failed to synchronize live port forwards");
        bail!("{msg}");
    }
    Ok(true)
}

fn build_status(vmm_dir: &Path, vm_name: &str, disk: &Path, live_synced: bool) -> Value {
    let vm_enabled = crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID);
    let rules = load(disk);
    json!({
        "vm": vm_name,
        "enabled": vm_enabled,
        "liveSynced": live_synced,
        "portForwards": rules,
    })
}

#[derive(Parser)]
#[command(name = "vmm-ports", about = "Persisted localhost SSH port forwards plugin.")]
struct Cli {
    #[arg(long, global = true, value_name = "PATH")]
    vmm_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    Mcp,
    VmmEvent,
    List {
        #[arg(long)]
        vm: String,
    },
}

pub fn invoke_cli(
    default_vmm_dir: &Path,
    args: &[String],
    stdin_body: Option<&str>,
) -> Result<Option<Value>> {
    let argv = std::iter::once("vmm-ports".to_string()).chain(args.iter().cloned());
    let cli = Cli::try_parse_from(argv).map_err(|e| anyhow!("{e}"))?;
    let vmm_dir = cli.vmm_dir.as_deref().unwrap_or(default_vmm_dir);
    match cli.command {
        Cmd::Mcp => {
            crate::mcp::run_single_tool_stdio(PLUGIN_ID, tool_definition(), |tool, a| {
                if tool != TOOL_NAME && tool != LEGACY_TOOL_NAME {
                    bail!("Unknown tool: {tool}");
                }
                dispatch_tool(vmm_dir, a)
            })?;
            Ok(None)
        }
        Cmd::VmmEvent => {
            let raw = match stdin_body {
                Some(s) => s.to_string(),
                None => {
                    let mut buf = String::new();
                    io::stdin().read_to_string(&mut buf)?;
                    buf
                }
            };
            if let Ok(val) = serde_json::from_str::<Value>(raw.trim()) {
                if val.get("event").and_then(Value::as_str) == Some("clone") {
                    let from = val
                        .get("fromKey")
                        .and_then(Value::as_str)
                        .or_else(|| val.get("fromName").and_then(Value::as_str));
                    let to = val
                        .get("toKey")
                        .and_then(Value::as_str)
                        .or_else(|| val.get("toName").and_then(Value::as_str));
                    if let (Some(src), Some(dst)) = (from, to) {
                        clone_vm_ports(vmm_dir, src, dst);
                    }
                }
            }
            Ok(None)
        }
        Cmd::List { vm } => Ok(Some(dispatch_tool(
            vmm_dir,
            &json!({"action": "list", "vm": vm}),
        )?)),
    }
}

pub fn run_cli(args: &[String]) -> Result<()> {
    let default_dir = crate::support_dir();
    if let Some(val) = invoke_cli(&default_dir, args, None)? {
        println!("{}", serde_json::to_string_pretty(&val)?);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn port_forwards_validate_and_round_trip() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-ports-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let disk = dir.join("disk.img");
        fs::write(&disk, b"disk")?;

        assert!(load(&disk).is_empty());

        let saved = save(
            &disk,
            &[
                PortForwardRule {
                    host_port: 8080,
                    guest_port: 3000,
                    label: "Web preview".to_string(),
                    enabled: true,
                },
                PortForwardRule {
                    host_port: 5432,
                    guest_port: 5432,
                    label: "Postgres".to_string(),
                    enabled: false,
                },
            ],
        )?;
        assert_eq!(saved.len(), 2);
        let active = active_for_session(&disk);
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].host_port, 8080);

        // Duplicate hostPort is rejected.
        assert!(save(
            &disk,
            &[
                PortForwardRule {
                    host_port: 8080,
                    guest_port: 3000,
                    label: String::new(),
                    enabled: true,
                },
                PortForwardRule {
                    host_port: 8080,
                    guest_port: 4000,
                    label: String::new(),
                    enabled: true,
                },
            ],
        )
        .is_err());

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
