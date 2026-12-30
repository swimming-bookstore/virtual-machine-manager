//! Persisted localhost SSH port-forwarding rules (`ports.json`) beside a guest disk.
//!
//! Supervised live by `GuestSession` on macOS whenever the VM is running and SSH-ready,
//! and exposed over MCP by the bundled `vmm-ports` plugin (`virtual_machine_port_forward`).

use std::collections::{BTreeSet, HashSet};
use std::fs;
use std::io;
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr, TcpListener};
use std::path::{Path, PathBuf};
use std::process::Stdio;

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

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct PortForwardConflictOwner {
    pub disk: String,
    #[serde(rename = "machineName")]
    pub machine_name: String,
    #[serde(rename = "hostPort")]
    pub host_port: u16,
    #[serde(rename = "guestPort")]
    pub guest_port: u16,
}

/// Returns all Mac ports currently enabled on other VMs in `vmm_dir`
/// (whose global and per-VM `vmm-ports` plugin is enabled).
pub fn active_host_ports_on_other_vms(vmm_dir: &Path, excluding_disk: &Path) -> HashSet<u16> {
    let mut active = HashSet::new();
    for machine in crate::snapshot::list_machines(vmm_dir) {
        let machine_disk = Path::new(&machine.disk);
        if machine_disk == excluding_disk {
            continue;
        }
        if !crate::plugin::is_enabled_or_default(vmm_dir, machine_disk, PLUGIN_ID) {
            continue;
        }
        for rule in load(machine_disk) {
            if rule.enabled && rule.host_port > 0 {
                active.insert(rule.host_port);
            }
        }
    }
    active
}

/// Returns another VM in `vmm_dir` that currently has `host_port` enabled
/// (with both global and per-VM `vmm-ports` plugin enabled), if any.
pub fn active_owner(
    vmm_dir: &Path,
    host_port: u16,
    excluding_disk: &Path,
) -> Option<PortForwardConflictOwner> {
    if host_port == 0 {
        return None;
    }
    let machines = crate::snapshot::list_machines(vmm_dir);
    for machine in machines {
        let machine_disk = Path::new(&machine.disk);
        if machine_disk == excluding_disk {
            continue;
        }
        if !crate::plugin::is_enabled_or_default(vmm_dir, machine_disk, PLUGIN_ID) {
            continue;
        }
        if let Some(rule) = load(machine_disk)
            .into_iter()
            .find(|r| r.host_port == host_port && r.enabled)
        {
            return Some(PortForwardConflictOwner {
                disk: machine.disk,
                machine_name: machine.name,
                host_port: rule.host_port,
                guest_port: rule.guest_port,
            });
        }
    }
    None
}

/// Pauses any enabled rules on `disk` whose Mac port is already enabled on another VM
/// in `vmm_dir` before re-enabling the per-VM `vmm-ports` plugin on `disk`.
/// Returns `(saved_rules, changed)`.
pub fn pause_conflicting_rules_before_plugin_enable(
    vmm_dir: &Path,
    disk: &Path,
) -> Result<(Vec<PortForwardRule>, bool)> {
    if disk.as_os_str().is_empty() || !disk.is_file() {
        return Ok((Vec::new(), false));
    }
    let mut rules = load(disk);
    let mut changed = false;
    for rule in &mut rules {
        if rule.enabled && active_owner(vmm_dir, rule.host_port, disk).is_some() {
            rule.enabled = false;
            changed = true;
        }
    }
    if changed {
        let saved = save_with_options(disk, &rules, false)?;
        return Ok((saved, true));
    }
    Ok((rules, false))
}

/// Parse listening TCP ports (state `0A`) from Linux `/proc/net/tcp` and `/proc/net/tcp6` text,
/// excluding SSH port 22, sorted ascending with duplicates removed.
pub fn parse_proc_net_listening_ports(content: &str) -> Vec<u16> {
    let mut found = BTreeSet::new();
    for line in content.lines() {
        let mut cols = line.split_whitespace();
        let _sl = cols.next();
        let Some(local_addr) = cols.next() else {
            continue;
        };
        let _rem_addr = cols.next();
        let Some(state) = cols.next() else {
            continue;
        };
        if !state.eq_ignore_ascii_case("0A") {
            continue;
        }
        let Some((_, hex_port)) = local_addr.rsplit_once(':') else {
            continue;
        };
        if let Ok(port) = u16::from_str_radix(hex_port, 16) {
            if port > 0 && port != 22 {
                found.insert(port);
            }
        }
    }
    found.into_iter().collect()
}

/// Read listening guest TCP ports from `/proc/net/tcp` and `/proc/net/tcp6` over the VM's
/// isolated SSH key.
pub fn probe_listening_guest_ports(disk: &Path, ip: &str) -> Vec<u16> {
    let trimmed_ip = ip.trim();
    if disk.as_os_str().is_empty() || trimmed_ip.is_empty() {
        return Vec::new();
    }
    let Some(key) = crate::ssh::private_key(disk) else {
        return Vec::new();
    };
    let mut cmd =
        crate::ssh::isolated_ssh_command_for_disk(Some(disk), &key, crate::ssh::ssh_port(), 8);
    cmd.args([
        "--",
        &crate::ssh::target_user_host(trimmed_ip),
        "cat /proc/net/tcp /proc/net/tcp6 2>/dev/null",
    ])
    .stdin(Stdio::null())
    .stderr(Stdio::null());
    let Ok(output) = cmd.output() else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    let text = String::from_utf8_lossy(&output.stdout);
    parse_proc_net_listening_ports(&text)
}

fn default_enabled() -> bool {
    true
}

pub fn path(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(FILE)
}

pub fn is_plugin_enabled_for_disk(disk: &Path) -> bool {
    crate::plugin::is_enabled_for_disk(disk, PLUGIN_ID)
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
    save_with_options(disk, items, false)
}

pub fn save_with_options(
    disk: &Path,
    items: &[PortForwardRule],
    check_host: bool,
) -> Result<Vec<PortForwardRule>> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    if items.len() > MAX_FORWARDS {
        bail!("at most {MAX_FORWARDS} port forwards are supported per virtual machine");
    }
    let previously_enabled: HashSet<u16> = if check_host {
        load(disk)
            .into_iter()
            .filter(|r| r.enabled)
            .map(|r| r.host_port)
            .collect()
    } else {
        HashSet::new()
    };
    let paused = check_host && crate::pause::is_paused(disk);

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
        if check_host && item.enabled {
            if !previously_enabled.contains(&item.host_port) || paused {
                ensure_host_port_available(item.host_port)?;
            } else {
                // Even if this VM already owns `127.0.0.1:<port>`, VMM tunnels never bind
                // `0.0.0.0`, `::1`, or `::`, so catch wildcard/IPv6 host conflicts too.
                ensure_wildcard_and_ipv6_available(item.host_port)?;
            }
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

fn network_bind_sandboxed() -> bool {
    match TcpListener::bind((Ipv4Addr::LOCALHOST, 0)) {
        Ok(listener) => {
            drop(listener);
            false
        }
        Err(e) => e.kind() == io::ErrorKind::PermissionDenied,
    }
}

fn probe_bind_addr(addr: SocketAddr, port: u16, is_ipv6: bool) -> Result<()> {
    match TcpListener::bind(addr) {
        Ok(listener) => {
            drop(listener);
            Ok(())
        }
        Err(e) if e.kind() == io::ErrorKind::AddrInUse => {
            bail!("Mac port {port} is already in use.")
        }
        Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
            if network_bind_sandboxed() {
                Ok(())
            } else {
                bail!("Mac port {port} cannot be bound (permission denied).")
            }
        }
        Err(e) if is_ipv6 && e.kind() == io::ErrorKind::AddrNotAvailable => Ok(()),
        // Ignore absent/disabled IPv6 protocol family on stripped hosts (`EAFNOSUPPORT` / `EPROTONOSUPPORT`).
        Err(_) if is_ipv6 => Ok(()),
        Err(e) => bail!("Mac port {port} is not available: {e}"),
    }
}

/// Verify that `port` is not bound by any host listener across IPv4/IPv6 loopback or wildcard
/// (`127.0.0.1`, `0.0.0.0`, `[::1]`, `[::]`). On macOS, checking all four addresses is essential
/// because `SO_REUSEADDR` otherwise allows `127.0.0.1:<port>` to bind underneath an active
/// `0.0.0.0:<port>`, `[::]:<port>`, or `[::1]:<port>` listener.
pub fn ensure_host_port_available(port: u16) -> Result<()> {
    if port == 0 {
        bail!("Mac port must be between 1 and 65535");
    }
    probe_bind_addr(SocketAddr::from((Ipv4Addr::LOCALHOST, port)), port, false)?;
    ensure_wildcard_and_ipv6_available(port)
}

pub fn ensure_wildcard_and_ipv6_available(port: u16) -> Result<()> {
    if port == 0 {
        bail!("Mac port must be between 1 and 65535");
    }
    probe_bind_addr(SocketAddr::from((Ipv4Addr::UNSPECIFIED, port)), port, false)?;
    probe_bind_addr(SocketAddr::from((Ipv6Addr::LOCALHOST, port)), port, true)?;
    probe_bind_addr(SocketAddr::from((Ipv6Addr::UNSPECIFIED, port)), port, true)?;
    Ok(())
}

pub fn is_host_port_available(port: u16) -> bool {
    ensure_host_port_available(port).is_ok()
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
    let mut cmd = crate::ssh::isolated_ssh_command_for_disk(
        Some(disk),
        &key,
        crate::ssh::ssh_port(),
        8,
    );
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
    crate::plugin::clone_sidecar_file(vmm_dir, FILE, from_vm, to_vm);
    if let Ok(dst_m) = crate::snapshot::resolve_machine(vmm_dir, to_vm) {
        let _ = pause_conflicting_rules_before_plugin_enable(vmm_dir, Path::new(&dst_m.disk));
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

#[cfg(test)]
pub(crate) fn choose_free_host_port(existing: &[PortForwardRule], preferred: u16) -> Result<u16> {
    choose_free_host_port_in(None, None, existing, preferred)
}

pub(crate) fn choose_free_host_port_in(
    vmm_dir: Option<&Path>,
    excluding_disk: Option<&Path>,
    existing: &[PortForwardRule],
    preferred: u16,
) -> Result<u16> {
    let mut taken: HashSet<u16> = existing.iter().map(|r| r.host_port).collect();
    if let (Some(dir), Some(excl)) = (vmm_dir, excluding_disk) {
        taken.extend(active_host_ports_on_other_vms(dir, excl));
    }
    if preferred > 0 && !taken.contains(&preferred) && is_host_port_available(preferred) {
        return Ok(preferred);
    }
    for _ in 0..32 {
        match TcpListener::bind((Ipv4Addr::LOCALHOST, 0)) {
            Ok(listener) => {
                let candidate = listener.local_addr()?.port();
                drop(listener);
                if !taken.contains(&candidate) && is_host_port_available(candidate) {
                    return Ok(candidate);
                }
            }
            Err(e) if e.kind() == io::ErrorKind::PermissionDenied => {
                let start = if preferred > 0 {
                    preferred.saturating_add(1)
                } else {
                    49152
                };
                for p in start..=65535 {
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
            if turn_on {
                let _ = pause_conflicting_rules_before_plugin_enable(vmm_dir, disk);
            }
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
            let enabled = args.get("enabled").and_then(Value::as_bool).unwrap_or(true);
            let mut items = load(disk);
            let (host_port, guest_port) = match (explicit_host, explicit_guest) {
                (Some(h), Some(g)) => (h, g),
                (Some(h), None) => (h, h),
                (None, Some(g)) => {
                    if let Some(existing) = items.iter().find(|r| {
                        r.guest_port == g
                            && (!enabled
                                || r.enabled
                                || active_owner(vmm_dir, r.host_port, disk).is_none())
                    }) {
                        (existing.host_port, g)
                    } else {
                        (
                            choose_free_host_port_in(Some(vmm_dir), Some(disk), &items, g)?,
                            g,
                        )
                    }
                }
                (None, None) => {
                    bail!("Provide 'guestPort' and/or 'hostPort' (1..65535) for '{action}'")
                }
            };
            if enabled {
                if let Some(owner) = active_owner(vmm_dir, host_port, disk) {
                    bail!(
                        "Mac port {host_port} is already enabled on '{}'. Omit 'hostPort' to auto-assign a free Mac port, pass 'enabled': false to save it paused, or turn off port {host_port} on '{}' first.",
                        owner.machine_name,
                        owner.machine_name
                    );
                }
            }
            let label = args
                .get("label")
                .or_else(|| args.get("note"))
                .or_else(|| args.get("name"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .trim()
                .to_string();

            let was_already_enabled = items
                .iter()
                .any(|r| r.host_port == host_port && r.enabled);
            if enabled && was_already_enabled {
                ensure_wildcard_and_ipv6_available(host_port)?;
                let ssh_open = crate::ssh::probe_disk_status(disk)
                    .map(|p| p.port_open)
                    .unwrap_or(false);
                if !ssh_open {
                    ensure_host_port_available(host_port)?;
                }
            }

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
            save_with_options(disk, &items, true)?;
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
            let next_enabled = explicit.unwrap_or(!target.enabled);
            if next_enabled {
                if let Some(owner) = active_owner(vmm_dir, host_port, disk) {
                    bail!(
                        "Mac port {host_port} is already enabled on '{}'. Turn off port {host_port} on '{}' first.",
                        owner.machine_name,
                        owner.machine_name
                    );
                }
            }
            target.enabled = next_enabled;
            save_with_options(disk, &items, true)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            Ok(build_status(vmm_dir, &entry.name, disk, live_synced))
        }
        other => bail!("Unsupported action '{other}'"),
    }
}

fn sync_live_if_running(vmm_dir: &Path, key: &str) -> Result<bool> {
    crate::plugin::sync_live_control(
        vmm_dir,
        "sync-ports",
        key,
        "failed to synchronize live port forwards",
    )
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
            if let Some((src, dst)) = crate::plugin::parse_clone_event_stdin(stdin_body)? {
                clone_vm_ports(vmm_dir, &src, &dst);
            }
            Ok(None)
        }
        Cmd::List { vm } => Ok(Some(dispatch_tool(
            vmm_dir,
            &json!({"action": "list", "vm": vm}),
        )?)),
    }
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

    #[test]
    fn host_port_conflict_rejected_across_loopback_and_wildcard() -> Result<()> {
        if network_bind_sandboxed() {
            return Ok(());
        }
        let dir = std::env::temp_dir().join(format!("vmm-ports-conflict-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let disk = dir.join("disk.img");
        fs::write(&disk, b"disk")?;

        // 1. Exact IPv4 loopback listener (127.0.0.1) blocks checked save & auto-port selection.
        let v4_loop = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        let p1 = v4_loop.local_addr()?.port();
        assert!(!is_host_port_available(p1));
        assert!(save_with_options(
            &disk,
            &[PortForwardRule {
                host_port: p1,
                guest_port: 8080,
                label: String::new(),
                enabled: true,
            }],
            true,
        )
        .is_err());
        let picked = choose_free_host_port(&[], p1)?;
        assert_ne!(picked, p1);
        drop(v4_loop);

        // 2. IPv4 wildcard listener (0.0.0.0) ALSO blocks checked save (no SO_REUSEADDR hijack).
        let v4_any = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0))?;
        let p2 = v4_any.local_addr()?.port();
        assert!(!is_host_port_available(p2));
        assert!(save_with_options(
            &disk,
            &[PortForwardRule {
                host_port: p2,
                guest_port: 8080,
                label: String::new(),
                enabled: true,
            }],
            true,
        )
        .is_err());
        drop(v4_any);

        // 3. IPv6 wildcard / loopback listeners ([::] and [::1]) ALSO block checked save.
        if let Ok(v6_any) = TcpListener::bind((Ipv6Addr::UNSPECIFIED, 0)) {
            let p3 = v6_any.local_addr()?.port();
            assert!(!is_host_port_available(p3));
            drop(v6_any);
        }
        if let Ok(v6_loop) = TcpListener::bind((Ipv6Addr::LOCALHOST, 0)) {
            let p4 = v6_loop.local_addr()?.port();
            assert!(!is_host_port_available(p4));
            drop(v6_loop);
        }

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn parse_proc_net_listening_ports_filters_listen_and_excludes_ssh() {
        let sample = "\
  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 100
   1: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000  1000        0 101
   2: 00000000:1F90 00000000:0000 01 00000000:00000000 00:00000000  1000        0 102
   3: 00000000000000000000000000000000:1538 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 103
   4: 0100007F:0BB8 00000000:0000 0A 00000000:00000000 00:00000000  1000        0 104
";
        assert_eq!(parse_proc_net_listening_ports(sample), vec![3000, 5432]);
    }

    #[test]
    fn cross_vm_active_owner_and_pause_conflicts() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-ports-xvm-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let vm_a_dir = dir.join("machines").join("alpha");
        let vm_b_dir = dir.join("machines").join("beta");
        fs::create_dir_all(&vm_a_dir)?;
        fs::create_dir_all(&vm_b_dir)?;
        let disk_a = vm_a_dir.join("disk.img");
        let disk_b = vm_b_dir.join("disk.img");
        fs::write(&disk_a, b"disk-a")?;
        fs::write(&disk_b, b"disk-b")?;

        save(
            &disk_a,
            &[
                PortForwardRule {
                    host_port: 8080,
                    guest_port: 3000,
                    label: String::new(),
                    enabled: true,
                },
                PortForwardRule {
                    host_port: 5432,
                    guest_port: 5432,
                    label: String::new(),
                    enabled: true,
                },
            ],
        )?;
        save(
            &disk_b,
            &[
                PortForwardRule {
                    host_port: 8080,
                    guest_port: 8000,
                    label: String::new(),
                    enabled: true,
                },
                PortForwardRule {
                    host_port: 9000,
                    guest_port: 9000,
                    label: String::new(),
                    enabled: true,
                },
            ],
        )?;

        let owner = active_owner(&dir, 8080, &disk_b).expect("alpha owns 8080");
        assert_eq!(owner.disk, disk_a.display().to_string());
        assert_eq!(owner.host_port, 8080);
        assert_eq!(owner.guest_port, 3000);
        assert!(active_owner(&dir, 9000, &disk_b).is_none());

        let (saved_b, changed) = pause_conflicting_rules_before_plugin_enable(&dir, &disk_b)?;
        assert!(changed);
        assert_eq!(saved_b.len(), 2);
        assert!(!saved_b.iter().find(|r| r.host_port == 8080).unwrap().enabled);
        assert!(saved_b.iter().find(|r| r.host_port == 9000).unwrap().enabled);

        // Second call is a no-op.
        let (_, changed_again) = pause_conflicting_rules_before_plugin_enable(&dir, &disk_b)?;
        assert!(!changed_again);

        // MCP `add`/`open` and `toggle` respect cross-VM active_owner even when the owner VM is offline:
        // 1. Explicit conflicting `hostPort: 8080` with `enabled: true` is rejected.
        assert!(dispatch_tool(
            &dir,
            &json!({ "action": "add", "vm": "beta", "hostPort": 8080, "guestPort": 8000 }),
        )
        .is_err());
        assert!(dispatch_tool(
            &dir,
            &json!({ "action": "toggle", "vm": "beta", "hostPort": 8080, "enabled": true }),
        )
        .is_err());
        // 2. Explicit conflicting `hostPort: 8080` with `enabled: false` saves paused cleanly.
        let paused_add = dispatch_tool(
            &dir,
            &json!({ "action": "add", "vm": "beta", "hostPort": 8080, "guestPort": 8081, "enabled": false }),
        )?;
        assert_eq!(paused_add["hostPort"], 8080);
        // 3. Auto-assigned `hostPort` (`hostPort` omitted) skips port 5432 owned by stopped `alpha`.
        let auto_assigned = dispatch_tool(
            &dir,
            &json!({ "action": "open", "vm": "beta", "guestPort": 5432 }),
        )?;
        assert_ne!(auto_assigned["hostPort"], 5432);
        assert_eq!(auto_assigned["guestPort"], 5432);

        // 4. Forking `alpha` -> `gamma` copies `ports.json` with conflicting rules paused on `gamma`.
        let vm_c_dir = dir.join("machines").join("gamma");
        fs::create_dir_all(&vm_c_dir)?;
        let disk_c = vm_c_dir.join("disk.img");
        fs::write(&disk_c, b"disk-c")?;
        clone_vm_ports(&dir, "alpha", "gamma");
        let cloned_c = load(&disk_c);
        assert_eq!(cloned_c.len(), 2);
        assert!(cloned_c.iter().all(|r| !r.enabled));
        // `alpha` retains ownership of both 8080 and 5432.
        assert!(load(&disk_a).iter().all(|r| r.enabled));

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
