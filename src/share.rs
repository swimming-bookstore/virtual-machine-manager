//! Host directories shared with a guest disk via VirtioFS (`shares.json`).
//!
//! Modern boots attach a single multiplexed `VZVirtioFileSystemDeviceConfiguration` (`tag = "vmmshares"`)
//! backed by `VZMultipleDirectoryShare`, allowing folders to be added, removed, or toggled on the fly
//! while the VM is running without changing PCI device topology.

use std::collections::HashSet;
use std::fs;
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

use anyhow::{anyhow, bail, Result};
use clap::{Parser, Subcommand};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

pub const FILE: &str = "shares.json";
pub const MAX_SHARES: usize = 16;
pub const MUX_TAG: &str = "vmmshares";
pub const MUX_MARKER: &str = "vmmshares";
pub const GUEST_MUX_ROOT: &str = "/run/vmm-shares";
pub const PLUGIN_ID: &str = "vmm-share";
pub const TOOL_NAME: &str = "virtual_machine_share";

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct SharedFolder {
    #[serde(default)]
    pub tag: String,
    #[serde(rename = "hostPath", alias = "host_path")]
    pub host_path: String,
    #[serde(rename = "guestPath", alias = "guest_path")]
    pub guest_path: String,
    #[serde(default = "default_read_only", rename = "readOnly", alias = "read_only")]
    pub read_only: bool,
    #[serde(default = "default_enabled")]
    pub enabled: bool,
}

fn default_read_only() -> bool {
    true
}

fn default_enabled() -> bool {
    true
}

pub fn path(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(FILE)
}

pub fn mux_marker_path(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(MUX_MARKER)
}

pub fn has_mux_marker(disk: &Path) -> bool {
    mux_marker_path(disk).is_file()
}

/// True when the `vmm-share` plugin is enabled globally and for `disk` (defaults to `true`
/// when `disk` is outside a managed support directory, such as isolated unit tests).
pub fn is_plugin_enabled_for_disk(disk: &Path) -> bool {
    let Some(support) = crate::ssh::support_dir_for_disk(disk) else {
        return true;
    };
    crate::plugin::is_enabled_or_default(&support, disk, PLUGIN_ID)
}

pub fn load(disk: &Path) -> Vec<SharedFolder> {
    let Ok(text) = fs::read_to_string(path(disk)) else {
        return Vec::new();
    };
    let Ok(raw) = serde_json::from_str::<Vec<SharedFolder>>(&text) else {
        return Vec::new();
    };
    normalize_loaded(raw)
}

/// Shares actively exposed to `VZMultipleDirectoryShare` right now (respects global/per-VM
/// `vmm-share` toggle and each folder's `enabled` switch).
pub fn active_for_hypervisor(disk: &Path) -> Vec<SharedFolder> {
    if !is_plugin_enabled_for_disk(disk) {
        return Vec::new();
    }
    load(disk).into_iter().filter(|s| s.enabled).collect()
}

/// Short hex digest when `shares.json` exists beside `disk` (even if cleared to `[]`),
/// so cloud-init updates `/etc/fstab` and mounts whenever shares are added or removed.
pub fn seed_digest(disk: &Path) -> Option<String> {
    let bytes = fs::read(path(disk)).ok()?;
    let mut hasher = Sha256::new();
    hasher.update(&bytes);
    hasher.update(if is_plugin_enabled_for_disk(disk) { b"1" } else { b"0" });
    let digest = hasher.finalize();
    Some(format!(
        "s{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3]
    ))
}

pub fn save(disk: &Path, items: &[SharedFolder]) -> Result<Vec<SharedFolder>> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    // Legacy paused VMs saved before the fixed `vmmshares` multiplexer cannot change PCI topology.
    if crate::pause::is_paused(disk) && !has_mux_marker(disk) {
        bail!("a paused virtual machine cannot change shared folders");
    }
    if items.len() > MAX_SHARES {
        bail!("at most {MAX_SHARES} shared folders are supported");
    }
    let mut seen_guest = HashSet::new();
    let mut validated = Vec::with_capacity(items.len());
    for (idx, item) in items.iter().enumerate() {
        let host = clean_host_dir(&item.host_path)?;
        let guest = clean_guest_path(&item.guest_path)?;
        if !seen_guest.insert(guest.clone()) {
            bail!("duplicate guest mount path: {guest}");
        }
        validated.push(SharedFolder {
            tag: format!("vmmshare{idx}"),
            host_path: host,
            guest_path: guest,
            read_only: item.read_only,
            enabled: item.enabled,
        });
    }
    let dest = path(disk);
    crate::write_atomic(&dest, &serde_json::to_vec(&validated)?)
        .map_err(|err| anyhow!("cannot write {}: {err}", dest.display()))?;
    if !crate::pause::is_paused(disk) {
        crate::snapshot::prepare_boot(disk);
    }
    Ok(validated)
}

/// Synchronize `/run/vmm-shares` bind mounts and `/etc/fstab` inside a running Debian VM over SSH
/// immediately after `VZMultipleDirectoryShare` has been updated on the Mac host.
pub fn sync_live_guest_mounts(disk: &Path, _explicit_ip: Option<&str>) -> Result<()> {
    if crate::pause::is_paused(disk) {
        return Ok(());
    }
    let active = active_for_hypervisor(disk);
    let mut script = String::from(
        "sudo sh -ceu '\n\
         mkdir -p /run/vmm-shares\n\
         if ! mountpoint -q /run/vmm-shares; then\n\
           mount -t virtiofs vmmshares /run/vmm-shares 2>/dev/null || true\n\
         fi\n\
         echo 2 > /proc/sys/vm/drop_caches 2>/dev/null || true\n\
         if [ -f /run/vmm-shares.mounted ]; then\n\
           while IFS=\"\t\" read -r old_gp old_fp; do\n\
             [ -n \"$old_gp\" ] || continue\n\
             keep=0\n",
    );

    for item in &active {
        let fp = mount_fingerprint(item);
        script.push_str(&format!(
            "             if [ \"$old_gp\" = '{}' ] && [ \"$old_fp\" = '{}' ]; then keep=1; fi\n",
            item.guest_path, fp
        ));
    }

    script.push_str(
        "             if [ \"$keep\" -eq 0 ]; then\n\
               umount -l \"$old_gp\" 2>/dev/null || true\n\
             fi\n\
           done < /run/vmm-shares.mounted\n\
         fi\n\
         sed -i \"/# vmm-virtiofs$/d\" /etc/fstab\n\
         : > /run/vmm-shares.mounted\n",
    );

    if !active.is_empty() {
        script.push_str(
            "         printf \"%s\\n\" \"vmmshares /run/vmm-shares virtiofs rw,nofail 0 0 # vmm-virtiofs\" >> /etc/fstab\n",
        );
    }

    for item in &active {
        let mode = if item.read_only { "ro" } else { "rw" };
        let tag = &item.tag;
        let gp = &item.guest_path;
        let fp = mount_fingerprint(item);
        script.push_str(&format!(
            "         if mountpoint -q /run/vmm-shares; then\n\
               for _ in 1 2 3 4 5 6; do [ -d '/run/vmm-shares/{tag}' ] && break; sleep 0.05; done\n\
               if [ -d '/run/vmm-shares/{tag}' ]; then\n\
                 mkdir -p '{gp}'\n\
                 if ! mountpoint -q '{gp}'; then\n\
                   mount --bind '/run/vmm-shares/{tag}' '{gp}'\n\
                 fi\n\
                 mount -o remount,bind,{mode} '{gp}' 2>/dev/null || true\n\
                 printf '%s\\t%s\\n' '{gp}' '{fp}' >> /run/vmm-shares.mounted\n\
                 printf '%s\\n' '/run/vmm-shares/{tag} {gp} none bind,{mode},nofail 0 0 # vmm-virtiofs' >> /etc/fstab\n\
               fi\n\
             fi\n"
        ));
    }

    script.push('\'');
    let out = crate::remote::exec_command(disk, &script, None, None, None, Some(20_000), false)?;
    if out.exit_code != 0 {
        bail!(
            "failed to update guest mounts (exit {}): {}",
            out.exit_code,
            out.stderr.trim()
        );
    }
    Ok(())
}

fn mount_fingerprint(item: &SharedFolder) -> String {
    let mut hasher = Sha256::new();
    hasher.update(item.tag.as_bytes());
    hasher.update(b"|");
    hasher.update(item.host_path.as_bytes());
    hasher.update(if item.read_only { b"|ro" } else { b"|rw" });
    let d = hasher.finalize();
    format!("{:02x}{:02x}{:02x}{:02x}", d[0], d[1], d[2], d[3])
}

fn normalize_loaded(items: Vec<SharedFolder>) -> Vec<SharedFolder> {
    let mut seen_tags = HashSet::new();
    let mut seen_guest = HashSet::new();
    items
        .into_iter()
        .take(MAX_SHARES)
        .enumerate()
        .filter_map(|(idx, item)| {
            let guest = clean_guest_path(&item.guest_path).ok()?;
            let host = item.host_path.trim().to_string();
            if !host.starts_with('/') {
                return None;
            }
            let tag = if is_valid_tag(&item.tag) {
                item.tag
            } else {
                format!("vmmshare{idx}")
            };
            if !seen_tags.insert(tag.clone()) || !seen_guest.insert(guest.clone()) {
                return None;
            }
            Some(SharedFolder {
                tag,
                host_path: host,
                guest_path: guest,
                read_only: item.read_only,
                enabled: item.enabled,
            })
        })
        .collect()
}

fn is_valid_tag(tag: &str) -> bool {
    !tag.is_empty()
        && tag.len() <= 36
        && tag
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub fn clean_host_dir(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("hostPath cannot be empty");
    }
    let expanded = if let Some(rest) = trimmed.strip_prefix("~/") {
        if let Ok(home) = std::env::var("HOME") {
            format!("{}/{rest}", home.trim_end_matches('/'))
        } else {
            trimmed.to_string()
        }
    } else {
        trimmed.to_string()
    };
    let p = Path::new(&expanded);
    if !p.is_absolute() {
        bail!("hostPath must be an absolute path: {trimmed}");
    }
    let canonical = fs::canonicalize(p)
        .map_err(|err| anyhow!("hostPath does not exist ({trimmed}): {err}"))?;
    if !canonical.is_dir() {
        bail!("hostPath must be a directory: {}", canonical.display());
    }
    if canonical == Path::new("/") {
        bail!("sharing the root directory '/' is not allowed");
    }
    if let Ok(home) = std::env::var("HOME") {
        let ssh_dir = Path::new(&home).join(".ssh");
        let ssh_dir = fs::canonicalize(&ssh_dir).unwrap_or(ssh_dir);
        if canonical.starts_with(&ssh_dir) {
            bail!("sharing ~/.ssh is not allowed");
        }
    }
    Ok(canonical.display().to_string())
}

pub fn clean_guest_path(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if !trimmed.starts_with('/') {
        bail!("guestPath must start with '/': {trimmed}");
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || c == '\'' || c == '"' || c == '\\' || c.is_whitespace())
    {
        bail!("guestPath cannot contain whitespace, quotes, or control characters: {trimmed}");
    }
    let p = Path::new(trimmed);
    let mut parts = Vec::new();
    for comp in p.components() {
        match comp {
            Component::RootDir => {}
            Component::Normal(seg) => {
                let s = seg
                    .to_str()
                    .ok_or_else(|| anyhow!("guestPath must be valid UTF-8"))?;
                parts.push(s);
            }
            Component::CurDir | Component::ParentDir | Component::Prefix(_) => {
                bail!("guestPath must be normalized without '.' or '..': {trimmed}");
            }
        }
    }
    if parts.is_empty() {
        bail!("guestPath cannot be '/'");
    }
    let clean = format!("/{}", parts.join("/"));
    for forbidden in [
        "/bin", "/boot", "/dev", "/etc", "/lib", "/proc", "/root", "/run", "/sbin", "/sys", "/usr",
        "/var",
    ] {
        if clean == forbidden {
            bail!("guestPath cannot overwrite system directory {forbidden}");
        }
    }
    Ok(clean)
}

pub fn clone_vm_shares(vmm_dir: &Path, from_vm: &str, to_vm: &str) {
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
        "description": "Manage live VirtioFS shared folders between macOS and a Debian virtual machine on the fly without restarting (backed by VZMultipleDirectoryShare). Keep live SQLite databases on native guest ext4 rather than VirtioFS mounts.",
        "inputSchema": {
            "type": "object",
            "required": ["vm", "action"],
            "properties": {
                "vm": {
                    "type": "string",
                    "description": "Virtual machine name, key, or disk path."
                },
                "action": {
                    "type": "string",
                    "enum": ["list", "add", "remove", "toggle", "enable_vm", "disable_vm"],
                    "description": "Share operation: 'list' (inspect shares & per-VM toggle), 'add' (mount or update a Mac folder live), 'remove' (unmount and remove by guestPath), 'toggle' (turn one share on/off by guestPath), 'enable_vm' / 'disable_vm' (turn Shared Folders on/off for this VM)."
                },
                "hostPath": {
                    "type": "string",
                    "description": "Mac directory path to share (required for 'add')."
                },
                "guestPath": {
                    "type": "string",
                    "description": "Absolute mount path inside Debian (e.g. '/mnt/project'; optional for 'add' where it defaults to '/mnt/<folder-name>', required for 'remove' and 'toggle')."
                },
                "readOnly": {
                    "type": "boolean",
                    "description": "Mount read-only (default: true)."
                },
                "enabled": {
                    "type": "boolean",
                    "description": "Explicit enabled state for 'add' or 'toggle' (if omitted on 'toggle', flips current state)."
                }
            }
        }
    })
}

pub fn dispatch_tool(vmm_dir: &Path, args: &Value) -> Result<Value> {
    let vm = args
        .get("vm")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("Parameter 'vm' is required"))?;
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("Parameter 'action' is required"))?;

    let entry = crate::snapshot::resolve_machine(vmm_dir, vm)?;
    let disk = Path::new(&entry.disk);

    match action {
        "list" => Ok(build_status(vmm_dir, &entry.name, disk, false)),
        "enable_vm" | "disable_vm" => {
            let turn_on = action == "enable_vm";
            crate::plugin::set_machine_enabled(vmm_dir, disk, PLUGIN_ID, turn_on)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            Ok(build_status(vmm_dir, &entry.name, disk, live_synced))
        }
        "add" => {
            if !crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID) {
                bail!(
                    "Shared Folders is turned off for '{}'. Enable it first in Inspector ▸ Shared Folders or call action='enable_vm'.",
                    entry.name
                );
            }
            let raw_host = args
                .get("hostPath")
                .or_else(|| args.get("host_path"))
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("Parameter 'hostPath' is required for 'add'"))?;
            let host = clean_host_dir(raw_host)?;
            let guest = match args
                .get("guestPath")
                .or_else(|| args.get("guest_path"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(gp) => clean_guest_path(gp)?,
                None => default_guest_path_for(&host)?,
            };
            let read_only = args
                .get("readOnly")
                .or_else(|| args.get("read_only"))
                .and_then(Value::as_bool)
                .unwrap_or(true);
            let enabled = args.get("enabled").and_then(Value::as_bool).unwrap_or(true);

            let mut items = load(disk);
            if let Some(existing) = items.iter_mut().find(|i| i.guest_path == guest) {
                existing.host_path = host;
                existing.read_only = read_only;
                existing.enabled = enabled;
            } else {
                items.push(SharedFolder {
                    tag: String::new(),
                    host_path: host,
                    guest_path: guest,
                    read_only,
                    enabled,
                });
            }
            save(disk, &items)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            Ok(build_status(vmm_dir, &entry.name, disk, live_synced))
        }
        "remove" => {
            let raw_guest = args
                .get("guestPath")
                .or_else(|| args.get("guest_path"))
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("Parameter 'guestPath' is required for 'remove'"))?;
            let guest = clean_guest_path(raw_guest)?;
            let mut items = load(disk);
            let before = items.len();
            items.retain(|i| i.guest_path != guest);
            if items.len() == before {
                bail!("No shared folder mounted at '{guest}' on '{}'.", entry.name);
            }
            save(disk, &items)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            Ok(build_status(vmm_dir, &entry.name, disk, live_synced))
        }
        "toggle" => {
            let raw_guest = args
                .get("guestPath")
                .or_else(|| args.get("guest_path"))
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("Parameter 'guestPath' is required for 'toggle'"))?;
            let guest = clean_guest_path(raw_guest)?;
            let explicit = args.get("enabled").and_then(Value::as_bool);
            let mut items = load(disk);
            let Some(target) = items.iter_mut().find(|i| i.guest_path == guest) else {
                bail!("No shared folder mounted at '{guest}' on '{}'.", entry.name);
            };
            target.enabled = explicit.unwrap_or(!target.enabled);
            save(disk, &items)?;
            let live_synced = sync_live_if_running(vmm_dir, &entry.key)?;
            Ok(build_status(vmm_dir, &entry.name, disk, live_synced))
        }
        other => bail!("Unsupported action '{other}'"),
    }
}

fn default_guest_path_for(host: &str) -> Result<String> {
    let base = Path::new(host)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("share");
    let slug: String = base
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
                c
            } else {
                '-'
            }
        })
        .collect();
    let trimmed = slug.trim_matches('-');
    let final_seg = if trimmed.is_empty() { "share" } else { trimmed };
    clean_guest_path(&format!("/mnt/{final_seg}"))
}

fn sync_live_if_running(vmm_dir: &Path, key: &str) -> Result<bool> {
    let Some(res) = crate::control::try_send_control(
        vmm_dir,
        json!({"op": "sync-shares", "vm": key}),
        Duration::from_secs(30),
    ) else {
        return Ok(false);
    };
    let reply = res?;
    if reply.get("ok").and_then(Value::as_bool) != Some(true) {
        let msg = reply
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("failed to synchronize live VirtioFS shares");
        bail!("{msg}");
    }
    Ok(true)
}

fn build_status(vmm_dir: &Path, vm_name: &str, disk: &Path, live_synced: bool) -> Value {
    let vm_enabled = crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID);
    let folders = load(disk);
    json!({
        "vm": vm_name,
        "enabled": vm_enabled,
        "liveSynced": live_synced,
        "sharedFolders": folders,
    })
}

#[derive(Parser)]
#[command(name = "vmm-share", about = "Live VirtioFS folder sharing plugin.")]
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
    let argv = std::iter::once("vmm-share".to_string()).chain(args.iter().cloned());
    let cli = Cli::try_parse_from(argv).map_err(|e| anyhow!("{e}"))?;
    let vmm_dir = cli.vmm_dir.as_deref().unwrap_or(default_vmm_dir);
    match cli.command {
        Cmd::Mcp => {
            crate::mcp::run_single_tool_stdio(PLUGIN_ID, tool_definition(), |tool, a| {
                if tool != TOOL_NAME {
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
                        clone_vm_shares(vmm_dir, src, dst);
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
    fn shared_folders_validate_and_round_trip() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-share-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let shared = dir.join("project");
        fs::create_dir_all(&shared)?;
        let disk = dir.join("disk.img");
        fs::write(&disk, b"disk")?;

        assert!(load(&disk).is_empty());
        assert!(seed_digest(&disk).is_none());

        let saved = save(
            &disk,
            &[SharedFolder {
                tag: String::new(),
                host_path: shared.display().to_string(),
                guest_path: "/mnt/project".to_string(),
                read_only: true,
                enabled: true,
            }],
        )?;
        assert_eq!(saved.len(), 1);
        assert_eq!(saved[0].tag, "vmmshare0");
        assert_eq!(saved[0].guest_path, "/mnt/project");
        assert!(saved[0].read_only);
        assert!(saved[0].enabled);
        assert!(seed_digest(&disk).is_some());

        // Disabled share stays saved in shares.json but is omitted from active_for_hypervisor.
        let toggled = save(
            &disk,
            &[SharedFolder {
                tag: String::new(),
                host_path: shared.display().to_string(),
                guest_path: "/mnt/project".to_string(),
                read_only: true,
                enabled: false,
            }],
        )?;
        assert!(!toggled[0].enabled);
        assert!(active_for_hypervisor(&disk).is_empty());

        assert!(save(
            &disk,
            &[SharedFolder {
                tag: String::new(),
                host_path: "/".to_string(),
                guest_path: "/mnt/root".to_string(),
                read_only: true,
                enabled: true,
            }],
        )
        .is_err());

        assert!(save(
            &disk,
            &[SharedFolder {
                tag: String::new(),
                host_path: shared.display().to_string(),
                guest_path: "/etc".to_string(),
                read_only: true,
                enabled: true,
            }],
        )
        .is_err());

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
