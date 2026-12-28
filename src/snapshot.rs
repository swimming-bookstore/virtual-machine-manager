//! Frozen Debian disk. The install is finished when the host can SSH in.
//! The snapshot is the disk the installer wrote. Later machines clone it and skip the installer.

use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Result};
use serde::Serialize;

use crate::pause;
use crate::preseed::{DISK, GUEST, MACHINE, SNAPSHOT};
use crate::ssh;

#[cfg(test)]
use crate::preseed;

const READY: &str = "ready";
const NVRAM: &str = "nvram.bin";
const MACHINE_ID: &str = "machine-id";
const MACHINE_KEY: &str = "id";
const MAC_FILE: &str = "mac";
pub const PROTECTED_MARKER: &str = "delete-protected";
pub const BALLOON_DEVICE_MARKER: &str = "balloon";
pub const BALLOON_OFF_MARKER: &str = "memory-balloon-off";

pub fn has_balloon_device_marker(disk_path: &Path) -> bool {
    disk_path
        .parent()
        .is_some_and(|dir| dir.join(BALLOON_DEVICE_MARKER).is_file())
}

pub fn is_memory_balloon_enabled(disk_path: &Path) -> bool {
    !disk_path
        .parent()
        .is_some_and(|dir| dir.join(BALLOON_OFF_MARKER).is_file())
}

pub fn set_memory_balloon_enabled(disk_path: &Path, enabled: bool) -> Result<()> {
    let dir = disk_path
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no parent directory"))?;
    let marker = dir.join(BALLOON_OFF_MARKER);
    if enabled {
        let _ = fs::remove_file(&marker);
    } else {
        crate::write_atomic(&marker, b"off\n")?;
    }
    Ok(())
}

pub fn is_delete_protected(disk_path: &Path) -> bool {
    disk_path
        .parent()
        .is_some_and(|dir| dir.join(PROTECTED_MARKER).is_file())
}

pub fn set_delete_protected(disk_path: &Path, protected: bool) -> Result<()> {
    let dir = disk_path
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no parent directory"))?;
    let marker = dir.join(PROTECTED_MARKER);
    if protected {
        crate::write_atomic(&marker, b"protected\n")?;
    } else {
        let _ = fs::remove_file(&marker);
    }
    Ok(())
}

#[derive(Debug)]
pub struct Saved {
    pub dir: PathBuf,
    pub disk: PathBuf,
}

#[derive(Debug, Serialize)]
pub struct MachineEntry {
    pub name: String,
    pub disk: String,
    pub key: String,
    pub paused: bool,
    #[serde(rename = "deleteProtected")]
    pub delete_protected: bool,
    #[serde(rename = "memoryBalloon")]
    pub memory_balloon: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
}

#[derive(Debug, Default, Clone)]
pub struct LiveMachineState {
    pub state: String,
    pub ip: Option<String>,
    pub ssh_ready: bool,
    pub error: Option<String>,
    pub max_cpu: Option<u32>,
    pub max_memory_gb: Option<u32>,
}

/// Canonical JSON description of a virtual machine shared by MCP (`mcp.rs`) and `ControlServer`.
pub fn describe_machine(
    support: &Path,
    m: &MachineEntry,
    live: Option<&LiveMachineState>,
) -> serde_json::Value {
    let disk_path = Path::new(&m.disk);
    let mut hw = crate::hardware::load(disk_path);
    if let Some(l) = live {
        if let Some(max_c) = l.max_cpu.filter(|&c| c >= 1) {
            hw.cpu = hw.cpu.clamp(1, max_c);
        }
        if let Some(max_m) = l.max_memory_gb.filter(|&g| g >= 1) {
            hw.memory_gb = hw.memory_gb.clamp(1, max_m);
        }
    }
    let shares = crate::share::load(disk_path);
    let bcfg = crate::backup::load_config_cached(disk_path);
    let state = live
        .map(|l| l.state.as_str())
        .unwrap_or(if m.paused { "paused" } else { "stopped" });
    let ssh_ready = live
        .map(|l| state == "running" && l.ssh_ready)
        .unwrap_or(false);

    let mut obj = serde_json::json!({
        "key": m.key,
        "name": m.name,
        "disk": m.disk,
        "state": state,
        "cpu": hw.cpu,
        "memoryGB": hw.memory_gb,
        "memoryBalloon": is_memory_balloon_enabled(disk_path),
        "sshReady": ssh_ready,
        "sharedFolders": shares,
    });
    if is_delete_protected(disk_path) {
        obj["deleteProtected"] = serde_json::json!(true);
    }
    if let Ok(sz) = crate::disk::load(disk_path) {
        obj["diskGB"] = serde_json::json!(sz.gib);
    }
    let count = crate::backup::list_snapshots_for(disk_path).len();
    let configured = !bcfg.paths.is_empty();
    if configured || count > 0 {
        let repo_path = crate::backup::guest_repo_path(&bcfg)
            .unwrap_or_else(|_| crate::backup::DEFAULT_GUEST_REPO.to_string());
        let mut b = serde_json::json!({
            "paths": bcfg.paths,
            "configured": configured,
            "repoPath": repo_path,
            "count": count,
        });
        if let Some(app) = bcfg.app {
            b["app"] = serde_json::json!(app);
        }
        obj["backup"] = b;
    }
    if let Some(mem) = read_vm_memory_summary(support, disk_path) {
        obj["memory"] = mem;
    }
    if state == "running" {
        let ip = live
            .and_then(|l| l.ip.clone())
            .or_else(|| ssh::leased_ip(disk_path))
            .filter(|s| !s.trim().is_empty());
        if let Some(ip) = ip {
            obj["ip"] = serde_json::json!(ip);
        }
    }
    if let Some(err) = live
        .and_then(|l| l.error.as_deref())
        .filter(|s| !s.trim().is_empty())
    {
        obj["error"] = serde_json::json!(err);
    }
    obj
}

fn read_trimmed_capped(path: &Path, max_chars: usize) -> String {
    let Ok(raw) = fs::read_to_string(path) else {
        return String::new();
    };
    let trimmed = raw.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let mut s: String = trimmed.chars().take(max_chars).collect();
        s.push('…');
        s
    }
}

fn compact_memory_preview(path: &Path, max_chars: usize) -> String {
    let Ok(raw) = fs::read_to_string(path) else {
        return String::new();
    };
    let joined = raw
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
        .take(3)
        .collect::<Vec<_>>()
        .join("; ");
    if joined.chars().count() <= max_chars {
        joined
    } else {
        let mut s: String = joined.chars().take(max_chars).collect();
        if let Some((idx, _)) = s.rmatch_indices(char::is_whitespace).next() {
            if idx > max_chars / 2 {
                s.truncate(idx);
            }
        }
        s.push('…');
        s
    }
}

/// Summary attached to `describe_machine` when a VM has maintenance memory files or a per-VM override.
pub fn read_vm_memory_summary(support: &Path, disk_path: &Path) -> Option<serde_json::Value> {
    let vm_dir = disk_path.parent()?;
    let memory_dir = vm_dir.join("memory");
    let mem_path = memory_dir.join("MEMORY.md");
    let has_memory = !read_trimmed_capped(&mem_path, 16).is_empty();
    let has_soul = !read_trimmed_capped(&memory_dir.join("SOUL.md"), 16).is_empty();
    let skills = crate::memory::list_skill_names(&memory_dir);
    let overridden = crate::plugin::has_machine_override(disk_path, "vmm-memory");
    if !has_memory && !has_soul && skills.is_empty() && !overridden {
        return None;
    }
    let enabled = crate::plugin::is_enabled_or_default(support, disk_path, "vmm-memory");
    let mut obj = serde_json::json!({
        "enabled": enabled,
        "hasMemory": has_memory,
        "hasSoul": has_soul,
        "skills": skills,
    });
    if enabled && has_memory {
        let preview = compact_memory_preview(&mem_path, 240);
        if !preview.is_empty() {
            obj["summary"] = serde_json::json!(preview);
        }
    }
    Some(obj)
}

/// Compact maintenance memory snapshot auto-injected once per VM session by `McpServer`.
pub fn read_vm_memory_bootstrap(support: &Path, disk_path: &Path) -> Option<serde_json::Value> {
    if !crate::plugin::is_enabled_or_default(support, disk_path, "vmm-memory") {
        return None;
    }
    let memory_dir = disk_path.parent()?.join("memory");
    let soul = read_trimmed_capped(&memory_dir.join("SOUL.md"), 4_096);
    let memory = read_trimmed_capped(&memory_dir.join("MEMORY.md"), 4_096);
    let skills = crate::memory::list_skill_names(&memory_dir);
    if soul.is_empty() && memory.is_empty() && skills.is_empty() {
        return None;
    }
    let mut out = serde_json::json!({
        "note": "Per-VM maintenance memory loaded automatically for this session (use virtual_machine_memory to read skills/logs or record updates).",
    });
    if !soul.is_empty() {
        out["soul"] = serde_json::json!(soul);
    }
    if !memory.is_empty() {
        out["memory"] = serde_json::json!(memory);
    }
    if !skills.is_empty() {
        out["skills"] = serde_json::json!(skills);
    }
    Some(out)
}

/// Apply offline CPU, memory, disk size, and VirtioFS share updates and refresh `cidata.img`.
pub fn configure_offline_machine(
    disk_path: &Path,
    cpu: Option<u32>,
    memory_gb: Option<u32>,
    disk_gb: Option<u64>,
    shares: Option<&[crate::share::SharedFolder]>,
) -> Result<()> {
    if cpu.is_some() || memory_gb.is_some() {
        let current = crate::hardware::load(disk_path);
        crate::hardware::save(
            disk_path,
            cpu.unwrap_or(current.cpu),
            memory_gb.unwrap_or(current.memory_gb),
        )?;
    }
    if let Some(gb) = disk_gb {
        crate::disk::resize(disk_path, gb)?;
    }
    if let Some(items) = shares {
        crate::share::save(disk_path, items)?;
    }
    prepare_boot(disk_path);
    Ok(())
}

/// Mark the finished guest as the snapshot once. A second call keeps the first snapshot.
pub fn save(support: &Path) -> Result<Saved> {
    let guest = support.join(SNAPSHOT);
    let disk = guest.join(DISK);
    if !ssh::logged_in(&support.join("ssh"))? && !ssh::logged_in_beside(&disk)? {
        bail!("install is not finished: SSH has not logged in");
    }
    installed(&disk)?;
    // The next Quick start reads this file beside the disk, not only the app-wide proof.
    ssh::record_login_beside(&disk)?;
    if snapshot_ready(&guest)? {
        return Ok(saved(&guest));
    }
    // The installer wrote snapshots/debian/disk.img in place, so marking it ready is the snapshot.
    crate::write_atomic(&guest.join(READY), b"ssh-ok\n")?;
    let prev = support.join(format!("{SNAPSHOT}.prev"));
    if prev.exists() {
        let _ = fs::remove_dir_all(&prev);
    }
    Ok(saved(&guest))
}

/// Clone the snapshot into `machines/NAME`. The copy shares blocks when the disk allows it.
pub fn clone_machine(support: &Path, name: Option<&str>) -> Result<Saved> {
    clone_machine_from(support, name, None)
}

/// Clone either the golden Debian snapshot (`from: None`) or an existing virtual machine (`from: Some(...)`).
pub fn clone_machine_from(
    support: &Path,
    name: Option<&str>,
    from: Option<&str>,
) -> Result<Saved> {
    let mut from_meta: Option<(String, String, PathBuf)> = None;
    let src = match from.map(str::trim).filter(|s| !s.is_empty()) {
        Some(query) => {
            let entry = resolve_machine(support, query)?;
            from_meta = Some((
                entry.key.clone(),
                entry.name.clone(),
                PathBuf::from(&entry.disk),
            ));
            Path::new(&entry.disk)
                .parent()
                .ok_or_else(|| anyhow!("source virtual machine has no directory"))?
                .to_path_buf()
        }
        None => {
            let current = support.join("snapshots").join(MACHINE);
            let prev = support.join(format!("{SNAPSHOT}.prev"));
            if snapshot_ready(&current)? {
                current
            } else if snapshot_ready(&prev)? {
                prev
            } else {
                bail!("no Debian snapshot yet. Finish the installer first.");
            }
        }
    };
    let machines = support.join("machines");
    fs::create_dir_all(&machines)
        .map_err(|err| anyhow!("cannot create {}: {err}", machines.display()))?;
    let name = match name {
        Some(name) => folder_name(name)?,
        None => next_name(&machines)?,
    };
    let dest = machines.join(&name);
    if dest.exists() {
        bail!("{name} already exists");
    }
    let stage = machines.join(format!(".{name}.partial"));
    let _ = fs::remove_dir_all(&stage);
    fs::create_dir_all(&stage)
        .map_err(|err| anyhow!("cannot create {}: {err}", stage.display()))?;
    let _ = ssh::ensure_for_support(support);
    let (key, mac) = unique_key_and_mac(support);
    let staged = copy_beside(
        &src,
        &stage,
        &[
            DISK,
            NVRAM,
            crate::hardware::FILE,
            crate::share::FILE,
            crate::ports::FILE,
            crate::plugin::MACHINE_FILE,
            crate::backup::PASSPHRASE_FILE,
            crate::backup::CONFIG_CACHE_FILE,
            crate::backup::SNAPSHOTS_CACHE_FILE,
        ],
    )
    .and_then(|()| pause::clear(&stage.join(DISK)))
    .and_then(|()| crate::write_atomic(&stage.join(MACHINE_ID), &new_machine_id()))
    .and_then(|()| crate::write_atomic(&stage.join(MACHINE_KEY), format!("{key}\n").as_bytes()))
    .and_then(|()| crate::write_atomic(&stage.join(MAC_FILE), format!("{mac}\n").as_bytes()))
    .and_then(|()| {
        let instance_id = seed_instance_id(support, &stage, &key, &name);
        crate::seed::write(support, &stage, &instance_id, &name).map(|_| ())
    })
    .and_then(|()| fs::rename(&stage, &dest).map_err(Into::into));
    if let Err(err) = staged {
        let _ = fs::remove_dir_all(&stage);
        return Err(err);
    }
    let (from_key, from_name, src_disk) = match from_meta {
        Some((k, n, d)) => (Some(k), Some(n), Some(d)),
        None => (None, None, None),
    };
    crate::plugin::notify_for_machine(
        support,
        src_disk.as_deref(),
        &crate::plugin::LifecycleEvent::Clone {
            from_key,
            from_name,
            to_key: key,
            to_name: name,
        },
    );
    Ok(saved(&dest))
}

/// Resolve a virtual machine under `machines/` by exact name, machine key, disk path, or case-insensitive name.
pub fn resolve_machine(support: &Path, query: &str) -> Result<MachineEntry> {
    let q = query.trim();
    if q.is_empty() {
        bail!("virtual machine name or id is required");
    }
    let mut items = list_machines(support);
    if let Some(i) = items
        .iter()
        .position(|m| m.name == q || m.key == q || m.disk == q)
    {
        return Ok(items.swap_remove(i));
    }
    let mut ci = items.into_iter().filter(|m| m.name.eq_ignore_ascii_case(q));
    if let Some(first) = ci.next() {
        if ci.next().is_none() {
            return Ok(first);
        }
    }
    bail!("virtual machine '{q}' not found")
}

/// Rename a clone. The folder under machines/ is the name, so the directory moves with it.
pub fn rename_machine(support: &Path, disk: &Path, name: &str) -> Result<Saved> {
    let name = folder_name(name)?;
    let machines = support.join("machines");
    let src = machine_dir(support, disk)?;
    let from_name = src
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default()
        .to_string();
    let dest = machines.join(&name);
    if src == dest {
        return Ok(saved(&src));
    }
    if dest.exists() {
        bail!("{name} already exists");
    }
    fs::rename(&src, &dest).map_err(|err| {
        anyhow!(
            "cannot rename {} to {}: {err}",
            src.display(),
            dest.display()
        )
    })?;
    let key = ensure_machine_key(&dest);
    if !pause::is_paused(&dest.join(DISK)) {
        let _ = ssh::ensure_for_support(support);
        let instance_id = seed_instance_id(support, &dest, &key, &name);
        let _ = crate::seed::write(support, &dest, &instance_id, &name);
    }
    crate::plugin::notify_for_machine(
        support,
        Some(&dest.join(DISK)),
        &crate::plugin::LifecycleEvent::Rename {
            key,
            from_name,
            to_name: name,
        },
    );
    Ok(saved(&dest))
}

/// Delete a clone. Refuses if `delete-protected` is set. For real user VMs in the default
/// Application Support directory, moves the VM folder into macOS `~/.Trash` so code, checkpoints,
/// and memory remain recoverable from Finder instead of being permanently unlinked.
pub fn delete_machine(support: &Path, disk: &Path) -> Result<Saved> {
    let src = machine_dir(support, disk)?;
    let name = src
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default()
        .to_string();
    let src_disk = src.join(DISK);
    if is_delete_protected(&src_disk) {
        bail!(
            "virtual machine '{name}' is delete-protected to prevent accidental code/data loss (unlock with virtual_machine_control action='unprotect' first if you truly intend to remove it)"
        );
    }
    let key = machine_key_for_disk(&src_disk).unwrap_or_else(|| name.clone());
    let enabled_plugins = crate::plugin::enabled_ids_for_machine(support, &src_disk);
    let saved = saved(&src);
    remove_or_trash_machine_dir(support, &src, &name)?;
    crate::plugin::notify_selected(
        support,
        &enabled_plugins,
        &crate::plugin::LifecycleEvent::Delete { key, name },
    );
    Ok(saved)
}

fn remove_or_trash_machine_dir(support: &Path, src: &Path, name: &str) -> Result<()> {
    if support == crate::support_dir() {
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            let trash = home.join(".Trash");
            if trash.is_dir() {
                let ts = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_secs();
                let dest = trash.join(format!("{name} ({ts})"));
                if fs::rename(src, &dest).is_ok() {
                    return Ok(());
                }
            }
        }
    }
    fs::remove_dir_all(src).map_err(|err| anyhow!("cannot delete {}: {err}", src.display()))
}

/// The clone directory that owns this disk. Only machines/<name>/disk.img can move.
fn machine_dir(support: &Path, disk: &Path) -> Result<PathBuf> {
    let file = disk
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(|| anyhow!("that disk is not a virtual machine"))?;
    let parent = disk
        .parent()
        .ok_or_else(|| anyhow!("that disk is not a virtual machine"))?;
    let name = parent
        .file_name()
        .and_then(|name| name.to_str())
        .ok_or_else(|| anyhow!("that disk is not a virtual machine"))?;
    let machines = parent
        .parent()
        .ok_or_else(|| anyhow!("that disk is not a virtual machine"))?;
    // Compare the path the app stored. canonicalize follows the support-dir symlink and would miss it.
    if file != DISK || machines != support.join("machines") {
        bail!("that disk is not a virtual machine");
    }
    machine_name(name)?;
    if !disk.is_file() {
        bail!("that virtual machine is missing");
    }
    Ok(parent.to_path_buf())
}

pub(crate) fn place_file(from: &Path, to: &Path) -> Result<()> {
    place(from, to)
}

fn copy_beside(src: &Path, dest: &Path, names: &[&str]) -> Result<()> {
    for name in names {
        let from = src.join(name);
        let to = dest.join(name);
        if from.is_file() && from != to {
            place(&from, &to)?;
        }
    }
    Ok(())
}

fn saved(dir: &Path) -> Saved {
    Saved {
        dir: dir.to_path_buf(),
        disk: dir.join(DISK),
    }
}

/// Both files, and a real installed disk. A removed or broken copy is not ready, so save replaces it.
pub fn is_ready(dir: &Path) -> bool {
    snapshot_ready(dir).unwrap_or(false)
}

/// True when either the current snapshot or the previous one kept during rebuild is ready.
pub fn golden_ready(support: &Path) -> bool {
    is_ready(&support.join(SNAPSHOT)) || is_ready(&support.join(format!("{SNAPSHOT}.prev")))
}

pub fn has_machine_id(disk: &Path) -> bool {
    disk.parent()
        .is_some_and(|dir| dir.join(MACHINE_ID).is_file())
}

pub fn ensure_machine_id(disk: &Path) -> Result<Vec<u8>> {
    let dir = disk
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no directory"))?;
    let path = dir.join(MACHINE_ID);
    if let Ok(bytes) = fs::read(&path) {
        if !bytes.is_empty() {
            return Ok(bytes);
        }
    }
    fs::create_dir_all(dir)?;
    let bytes = new_machine_id();
    crate::write_atomic(&path, &bytes)?;
    Ok(bytes)
}

pub fn machine_key_for_disk(disk: &Path) -> Option<String> {
    let dir = disk.parent()?;
    if dir.parent().and_then(|p| p.file_name()) != Some(std::ffi::OsStr::new("machines")) {
        return None;
    }
    Some(ensure_machine_key(dir))
}

/// Self-heal `machine-id`, host SSH keys, and `cidata.img` right before booting an unpaused disk.
pub fn prepare_boot(disk: &Path) {
    if !disk.is_file() || pause::is_paused(disk) {
        return;
    }
    ssh::clear_vsock_pointer(disk);
    let _ = ensure_machine_id(disk);
    let Some(dir) = disk.parent() else {
        return;
    };
    let Some(support) = ssh::support_dir_for_disk(disk) else {
        return;
    };
    let _ = ssh::ensure_for_support(&support);
    let _ = crate::authorized_keys::sync_share_file(disk);
    let keys = crate::authorized_keys::effective_keys(&support, disk);
    let _ = crate::offline_fs::ensure_authorized_keys(disk, &keys);
    let _ = crate::write_atomic(&dir.join("vsock"), b"1\n");
    let _ = crate::write_atomic(&dir.join(crate::console::MARKER), b"1\n");
    let _ = crate::write_atomic(&dir.join(crate::share::MUX_MARKER), b"1\n");
    let _ = crate::write_atomic(&dir.join(BALLOON_DEVICE_MARKER), b"1\n");
    if dir.parent().and_then(|p| p.file_name()) == Some(std::ffi::OsStr::new("machines")) {
        if let Some(name) = dir.file_name().and_then(|n| n.to_str()) {
            let key = ensure_machine_key(dir);
            let instance_id = seed_instance_id(&support, dir, &key, name);
            if !crate::seed::ready(&support, dir, &instance_id, name) {
                let _ = crate::seed::write(&support, dir, &instance_id, name);
            }
        }
    } else {
        let instance_id = crate::preseed::snapshot_instance_id(&support);
        if !crate::seed::ready(&support, dir, &instance_id, MACHINE) {
            let _ = crate::seed::write(&support, dir, &instance_id, MACHINE);
        }
    }
}

fn seed_instance_id(support: &Path, dir: &Path, key: &str, name: &str) -> String {
    let slug = crate::seed::hostname_for(name);
    let tag = ssh::authorized_key_tag(support);
    let disk = dir.join(DISK);
    let gib = fs::metadata(&disk)
        .map(|m| m.len() / (1024 * 1024 * 1024))
        .unwrap_or(0);
    let mut id = format!("{key}-{slug}-{tag}");
    if gib > 8 {
        id.push_str(&format!("-d{gib}"));
    }
    if let Some(shares) = crate::share::seed_digest(&disk) {
        id.push('-');
        id.push_str(&shares);
    }
    if let Some(auth) = crate::authorized_keys::seed_digest(&disk) {
        id.push('-');
        id.push_str(&auth);
    }
    let ud = crate::seed::user_data_digest(support, dir, name);
    id.push('-');
    id.push_str(&ud);
    id
}

fn unique_key_and_mac(support: &Path) -> (String, String) {
    let mut used_keys = std::collections::HashSet::new();
    let mut used_macs = std::collections::HashSet::new();
    used_macs.insert(ssh::mac_string(&support.join(SNAPSHOT).join(DISK)));
    for entry in list_machines(support) {
        used_keys.insert(entry.key);
        used_macs.insert(ssh::mac_string(Path::new(&entry.disk)));
    }
    for _ in 0..256 {
        let key = random_code(16);
        let mac = ssh::mac_from_seed(key.as_bytes());
        if !used_keys.contains(&key) && !used_macs.contains(&mac) {
            return (key, mac);
        }
    }
    let key = loop {
        let candidate = random_code(16);
        if !used_keys.contains(&candidate) {
            break candidate;
        }
    };
    for counter in 0u16..=u16::MAX {
        let mac = format!("02:56:4d:4d:{:02x}:{:02x}", (counter >> 8) as u8, counter as u8);
        if !used_macs.contains(&mac) {
            return (key, mac);
        }
    }
    let mac = ssh::mac_from_seed(key.as_bytes());
    (key, mac)
}

fn ensure_machine_key(dir: &Path) -> String {
    let path = dir.join(MACHINE_KEY);
    if let Ok(text) = fs::read_to_string(&path) {
        let trimmed = text.trim();
        if !trimmed.is_empty()
            && trimmed
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        {
            return trimmed.to_string();
        }
    }
    let key = random_code(16);
    let _ = crate::write_atomic(&path, format!("{key}\n").as_bytes());
    key
}

/// Binary plist representation accepted by `VZGenericMachineIdentifier(dataRepresentation:)`.
pub fn new_machine_id() -> Vec<u8> {
    const PREFIX: [u8; 19] = [
        0x62, 0x70, 0x6c, 0x69, 0x73, 0x74, 0x30, 0x30, 0xd1, 0x01, 0x02, 0x54, 0x55, 0x55, 0x49,
        0x44, 0x4f, 0x10, 0x10,
    ];
    const SUFFIX: [u8; 35] = [
        0x08, 0x0b, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x23,
    ];
    let mut uuid = random_bytes(16);
    uuid[6] = (uuid[6] & 0x0f) | 0x40;
    uuid[8] = (uuid[8] & 0x3f) | 0x80;
    let mut out = Vec::with_capacity(PREFIX.len() + 16 + SUFFIX.len());
    out.extend_from_slice(&PREFIX);
    out.extend_from_slice(&uuid);
    out.extend_from_slice(&SUFFIX);
    out
}

pub fn list_machines(support: &Path) -> Vec<MachineEntry> {
    let root = support.join("machines");
    let Ok(entries) = fs::read_dir(&root) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    for entry in entries.flatten() {
        let Some(name) = entry.file_name().to_str().map(str::to_string) else {
            continue;
        };
        if machine_name(&name).is_err() {
            continue;
        }
        let dir = root.join(&name);
        let disk = dir.join(DISK);
        if disk.is_file() {
            let key = ensure_machine_key(&dir);
            let paused = pause::is_paused(&disk);
            let delete_protected = is_delete_protected(&disk);
            let memory_balloon = is_memory_balloon_enabled(&disk);
            let preview = pause::preview_path(&disk);
            found.push(MachineEntry {
                name,
                disk: disk.display().to_string(),
                key,
                paused,
                delete_protected,
                memory_balloon,
                preview,
            });
        }
    }
    found.sort_by(|a, b| a.name.cmp(&b.name));
    found
}

fn snapshot_ready(dir: &Path) -> Result<bool> {
    let ready = dir.join(READY);
    let disk = dir.join(DISK);
    if !ready.is_file() || !disk.is_file() {
        return Ok(false);
    }
    let Ok(text) = fs::read_to_string(&ready) else {
        return Ok(false);
    };
    if !text.starts_with("ssh-ok") {
        return Ok(false);
    }
    Ok(installed(&disk).is_ok())
}

fn installed(disk: &Path) -> Result<()> {
    if !disk.is_file() {
        bail!("install is not finished: guest disk is missing");
    }
    let mut file = File::open(disk)?;
    let mut sector = [0u8; 512];
    file.read_exact(&mut sector)
        .map_err(|_| anyhow!("install is not finished: guest disk is too small"))?;
    if sector[510] != 0x55 || sector[511] != 0xaa {
        bail!("install is not finished: the guest disk has no partition table");
    }
    let len = file.metadata()?.len();
    if len < GUEST {
        bail!("install is not finished: guest disk is {len} bytes");
    }
    Ok(())
}

fn place(src: &Path, dest: &Path) -> Result<()> {
    let tmp = crate::unique_partial_path(dest);
    let res = (|| -> Result<()> {
        copy_sparse(src, &tmp)
            .map_err(|err| anyhow!("cannot copy {} to {}: {err}", src.display(), dest.display()))?;
        fs::rename(&tmp, dest)?;
        Ok(())
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res
}

const FIRST: &str = "My Debian";

/// The popup's starting text. The typed name is still what Create uses.
pub fn suggest_name() -> String {
    format!("{FIRST} {}", random_code(4))
}

/// 32-byte random hex token for `control.json`.
pub fn random_token_hex() -> String {
    random_bytes(32)
        .into_iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

fn random_bytes(len: usize) -> Vec<u8> {
    use std::sync::atomic::{AtomicU64, Ordering};
    static COUNTER: AtomicU64 = AtomicU64::new(1);
    let mut bytes = vec![0u8; len];
    let got = File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .is_ok();
    if !got {
        let seq = COUNTER.fetch_add(1, Ordering::Relaxed) as u128;
        let tick = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
            .wrapping_add(seq.wrapping_mul(0x9e37_79b9_7f4a_7c15));
        for (i, byte) in bytes.iter_mut().enumerate() {
            *byte = (tick.rotate_right((i * 7) as u32)) as u8;
        }
    }
    bytes
}

fn random_code(len: usize) -> String {
    const ABC: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789";
    random_bytes(len)
        .into_iter()
        .map(|byte| ABC[byte as usize % ABC.len()] as char)
        .collect()
}

/// "My Debian" is the folder My Debian. The popup sends the typed text; it does not invent the folder.
fn folder_name(name: &str) -> Result<String> {
    let name = name.trim();
    if name.is_empty() {
        bail!("machine name is empty");
    }
    machine_name(name)?;
    Ok(name.to_string())
}

fn machine_name(name: &str) -> Result<()> {
    // The folder is the typed name. The only reserved folder is the snapshot name, debian.
    let ok = !name.is_empty()
        && name != "."
        && name != ".."
        && name.len() <= 64
        && !name.starts_with('.')
        && !name
            .chars()
            .any(|c| c.is_control() || matches!(c, '/' | '\\' | ':'));
    if !ok {
        bail!("that name cannot be used");
    }
    if name == MACHINE {
        bail!("{name} is the snapshot name, not a clone");
    }
    Ok(())
}

fn next_name(machines: &Path) -> Result<String> {
    for n in 2..1000 {
        let name = format!("{MACHINE}-{n}");
        if !machines.join(&name).exists() {
            return Ok(name);
        }
    }
    bail!("no free machine name")
}

fn copy_sparse(src: &Path, dest: &Path) -> Result<()> {
    let _ = fs::remove_file(dest);
    if fs::copy(src, dest).is_ok() {
        return Ok(());
    }
    let _ = fs::remove_file(dest);
    copy_holes(src, dest).inspect_err(|_| {
        let _ = fs::remove_file(dest);
    })
}

/// Copy only non-zero 4 KiB blocks so an 8 GiB guest disk stays sparse on any filesystem.
fn copy_holes(src: &Path, dest: &Path) -> Result<()> {
    let mut input = File::open(src)?;
    let len = input.metadata()?.len();
    let mut output = File::create(dest)?;
    output.set_len(len)?;
    let mut at = 0u64;
    let mut buf = vec![0u8; 1024 * 1024];
    while at < len {
        let want = (len - at).min(buf.len() as u64) as usize;
        let n = input.read(&mut buf[..want])?;
        if n == 0 {
            bail!("short read copying {}", src.display());
        }
        for (idx, chunk) in buf[..n].chunks(4096).enumerate() {
            if chunk.iter().any(|&b| b != 0) {
                output.seek(SeekFrom::Start(at + (idx * 4096) as u64))?;
                output.write_all(chunk)?;
            }
        }
        at += n as u64;
    }
    output.sync_all()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::OpenOptions;
    use std::os::unix::fs::MetadataExt;
    use std::time::{Duration, Instant};

    #[test]
    fn copy_holes_preserves_data_extents_and_holes() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-holes-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let src = dir.join("src.img");
        let dst = dir.join("dst.img");
        let mut f = File::create(&src)?;
        f.set_len(128 * 1024 * 1024)?;
        f.seek(SeekFrom::Start(510))?;
        f.write_all(&[0x55, 0xaa])?;
        f.seek(SeekFrom::Start(64 * 1024 * 1024))?;
        f.write_all(b"EXTENT-TWO")?;
        f.sync_all()?;
        drop(f);
        copy_holes(&src, &dst)?;
        assert_eq!(dst.metadata()?.len(), 128 * 1024 * 1024);
        assert!(dst.metadata()?.blocks() < 256);
        let mut check = File::open(&dst)?;
        let mut mbr = [0u8; 2];
        check.seek(SeekFrom::Start(510))?;
        check.read_exact(&mut mbr)?;
        assert_eq!(&mbr, &[0x55, 0xaa]);
        let mut two = [0u8; 10];
        check.seek(SeekFrom::Start(64 * 1024 * 1024))?;
        check.read_exact(&mut two)?;
        assert_eq!(&two, b"EXTENT-TWO");
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn a_finished_install_snapshots_once_and_clones_fast() -> Result<()> {
        let dir = std::env::temp_dir().join(format!(
            "vmm-snap-{}-{}",
            std::process::id(),
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("cache"))?;
        fs::write(
            dir.join("cache").join(preseed::EXAMPLE),
            "#_preseed_V1\nd-i debian-installer/locale string en_US.UTF-8\n",
        )?;
        fs::create_dir_all(dir.join("ssh"))?;
        fs::write(
            dir.join("ssh").join("authorized_keys"),
            b"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyForTheInstaller\n",
        )?;
        let iso = dir.join("cache").join("debian.iso");
        fs::write(&iso, b"iso")?;
        let prepared = preseed::prepare(&iso, &dir)?.0;
        let Err(err) = save(&dir) else {
            bail!("expected unfinished install error");
        };
        assert!(err.to_string().contains("install is not finished"));
        let Err(err) = clone_machine(&dir, None) else {
            bail!("expected missing snapshot error");
        };
        assert!(err.to_string().contains("no Debian snapshot"));

        mark_installed(&prepared.disk)?;
        let snap_dir = prepared
            .disk
            .parent()
            .ok_or_else(|| anyhow!("missing parent"))?;
        fs::write(snap_dir.join(NVRAM), b"efi-vars")?;
        fs::write(snap_dir.join(MACHINE_ID), b"machine")?;
        let Err(err) = save(&dir) else {
            bail!("expected ssh login error");
        };
        assert!(err.to_string().contains("SSH has not logged in"));
        ssh::record_login(&dir.join("ssh"))?;

        let saved = save(&dir)?;
        assert_eq!(saved.disk, prepared.disk);
        assert_eq!(saved.disk.metadata()?.len(), GUEST);
        assert!(saved.disk.metadata()?.blocks() < 256);
        assert_eq!(fs::read(saved.dir.join(NVRAM))?, b"efi-vars");
        assert_eq!(fs::read(saved.dir.join(MACHINE_ID))?, b"machine");
        assert!(fs::read_to_string(saved.dir.join(READY))?.starts_with("ssh-ok"));
        // A second save keeps the disk the installer wrote. It is not a second copy.
        let mut live = OpenOptions::new().write(true).open(&saved.disk)?;
        live.seek(SeekFrom::Start(600))?;
        live.write_all(b"CANARY")?;
        drop(live);
        let again = save(&dir)?;
        let mut buf = [0u8; 6];
        let mut frozen = File::open(&again.disk)?;
        frozen.seek(SeekFrom::Start(600))?;
        frozen.read_exact(&mut buf)?;
        assert_eq!(&buf, b"CANARY");
        assert_eq!(fs::read(again.dir.join(NVRAM))?, b"efi-vars");

        let started = Instant::now();
        let cloned = clone_machine(&dir, None)?;
        assert!(
            started.elapsed() < Duration::from_secs(5),
            "clone took {:?}",
            started.elapsed()
        );
        assert_eq!(cloned.disk, dir.join("machines/debian-2").join(DISK));
        assert_eq!(cloned.disk.metadata()?.len(), GUEST);
        assert!(cloned.disk.metadata()?.blocks() < 256);
        assert_eq!(fs::read(cloned.dir.join(NVRAM))?, b"efi-vars");
        let cloned_mid = fs::read(cloned.dir.join(MACHINE_ID))?;
        assert_eq!(cloned_mid.len(), 70);
        assert!(cloned_mid.starts_with(b"bplist00"));
        assert_ne!(cloned_mid, b"machine");
        let mut cloned_buf = [0u8; 6];
        let mut cloned_disk = File::open(&cloned.disk)?;
        cloned_disk.seek(SeekFrom::Start(600))?;
        cloned_disk.read_exact(&mut cloned_buf)?;
        assert_eq!(&cloned_buf, b"CANARY");

        let named = clone_machine(&dir, Some("lab"))?;
        assert_eq!(named.dir, dir.join("machines/lab"));
        assert_ne!(fs::read(named.dir.join(MACHINE_ID))?, cloned_mid);
        assert_ne!(
            machine_key_for_disk(&named.disk),
            machine_key_for_disk(&cloned.disk)
        );
        assert!(clone_machine(&dir, Some("lab")).is_err());
        assert!(clone_machine(&dir, Some("../x")).is_err());
        assert!(clone_machine(&dir, Some("")).is_err());
        assert!(clone_machine(&dir, Some("debian")).is_err());
        let pretty = clone_machine(&dir, Some("My Debian"))?;
        assert_eq!(pretty.dir, dir.join("machines/My Debian"));
        let Err(err) = clone_machine(&dir, Some("My Debian")) else {
            bail!("expected duplicate name error");
        };
        assert!(err.to_string().contains("already exists"));
        assert!(clone_machine(&dir, Some("a/b")).is_err());
        assert!(clone_machine(&dir, Some(".hidden")).is_err());

        let renamed = rename_machine(&dir, &pretty.disk, "Other Debian")?;
        assert_eq!(renamed.dir, dir.join("machines/Other Debian"));
        assert_eq!(renamed.disk, dir.join("machines/Other Debian").join(DISK));
        assert!(!pretty.dir.exists());
        assert_eq!(fs::read(renamed.dir.join(NVRAM))?, b"efi-vars");
        let same = rename_machine(&dir, &renamed.disk, "Other Debian")?;
        assert_eq!(same.dir, renamed.dir);
        assert!(rename_machine(&dir, &renamed.disk, "lab").is_err());
        assert!(rename_machine(&dir, &renamed.disk, "debian").is_err());
        assert!(rename_machine(&dir, &renamed.disk, "../x").is_err());
        assert!(rename_machine(&dir, &dir.join("snapshots/debian").join(DISK), "nope").is_err());

        let removed = delete_machine(&dir, &renamed.disk)?;
        assert_eq!(removed.dir, renamed.dir);
        assert!(!renamed.dir.exists());
        assert!(delete_machine(&dir, &renamed.disk).is_err());
        assert!(delete_machine(&dir, &dir.join("snapshots/debian").join(DISK)).is_err());
        assert!(dir.join("machines/lab").exists());

        // Deleting the snapshot removes the disk the installer wrote. There is no second copy to restore.
        fs::remove_dir_all(dir.join(SNAPSHOT))?;
        let Err(err) = save(&dir) else {
            bail!("expected missing guest disk error");
        };
        assert!(err.to_string().contains("guest disk is missing"));
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn a_display_name_keeps_its_spaces() -> Result<()> {
        assert_eq!(folder_name("  Other   Debian ")?, "Other   Debian");
        assert_eq!(folder_name("My-Debian")?, "My-Debian");
        assert_eq!(folder_name("My Debian")?, "My Debian");
        let Err(err) = folder_name("debian") else {
            bail!("expected reserved snapshot name error");
        };
        assert!(err.to_string().contains("snapshot name"));
        assert_eq!(folder_name("Debian")?, "Debian");
        assert!(folder_name("a/b").is_err());
        let Err(err) = folder_name(" ") else {
            bail!("expected empty name error");
        };
        assert!(err.to_string().contains("empty"));
        assert!(folder_name(".hidden").is_err());
        assert!(folder_name(&"n".repeat(65)).is_err());
        assert_eq!(folder_name(&"n".repeat(64))?.len(), 64);
        let suggested = suggest_name();
        let code = suggested
            .strip_prefix("My Debian ")
            .ok_or_else(|| anyhow!("unexpected prefix"))?;
        assert_eq!(code.len(), 4);
        assert!(code
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit()));
        assert!(folder_name(&suggested).is_ok());
        Ok(())
    }

    #[test]
    fn prepare_boot_heals_seed_on_ssh_key_rotation_and_avoids_mac_collision() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-prep-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("cache"))?;
        fs::write(
            dir.join("cache").join(preseed::EXAMPLE),
            "#_preseed_V1\nd-i debian-installer/locale string en_US.UTF-8\n",
        )?;
        fs::create_dir_all(dir.join("ssh"))?;
        fs::write(
            dir.join("ssh").join("authorized_keys"),
            b"ssh-ed25519 AAAAKEYONE\n",
        )?;
        let iso = dir.join("cache/debian.iso");
        fs::write(&iso, b"iso")?;
        let prepared = preseed::prepare(&iso, &dir)?.0;
        mark_installed(&prepared.disk)?;
        ssh::record_login(&dir.join("ssh"))?;
        save(&dir)?;

        let c1 = clone_machine(&dir, Some("one"))?;
        let c2 = clone_machine(&dir, Some("two"))?;
        assert_ne!(ssh::mac_string(&c1.disk), ssh::mac_string(&c2.disk));
        let seed_before = fs::read(c1.dir.join(crate::seed::FILE))?;
        let shared_before = fs::read_to_string(crate::authorized_keys::share_file(&c1.disk))?;
        assert!(shared_before.contains("AAAAKEYONE"));

        // Rotate authorized_keys: prepare_boot updates ssh-keys/authorized_keys & bumps cidata.img instance-id.
        fs::write(
            dir.join("ssh").join("authorized_keys"),
            b"ssh-ed25519 AAAAKEYTWO\n",
        )?;
        prepare_boot(&c1.disk);
        let seed_after = fs::read(c1.dir.join(crate::seed::FILE))?;
        let shared_after = fs::read_to_string(crate::authorized_keys::share_file(&c1.disk))?;
        assert_ne!(seed_before, seed_after);
        assert!(shared_after.contains("AAAAKEYTWO"));

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    fn mark_installed(disk: &Path) -> Result<()> {
        let mut file = OpenOptions::new().write(true).open(disk)?;
        file.seek(SeekFrom::Start(510))?;
        file.write_all(&[0x55, 0xaa])?;
        file.sync_all()?;
        Ok(())
    }
}
