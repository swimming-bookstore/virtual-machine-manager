//! Instant ~10ms APFS copy-on-write full-VM checkpoints (`machines/<VM>/checkpoints/<id>/`).
//!
//! Complements Borg app-data backups (`backup.rs`) by snapshotting and rolling back the entire
//! guest `disk.img`, `nvram.bin`, hardware/share/port configs, and paused RAM state (`.vzvmsave`)
//! in milliseconds using APFS `clonefile(2)`.

use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};
use clap::{Parser, Subcommand};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub const DIR: &str = "checkpoints";
pub const META_FILE: &str = "checkpoint.json";
pub const MAX_CHECKPOINTS: usize = 12;
pub const AUTO_PRE_RESTORE_NAME: &str = "auto-pre-restore";
pub const MIN_HOST_FREE_BYTES: u64 = 4 * 1024 * 1024 * 1024; // 4 GiB hard floor
pub const MIN_AUTO_HEADROOM_BYTES: u64 = 8 * 1024 * 1024 * 1024; // 8 GiB + VM RAM for auto-pre-restore
pub const PLUGIN_ID: &str = "vmm-checkpoints";
pub const TOOL_NAME: &str = "virtual_machine_checkpoint";
pub const LIVE_STAGE_STATE: &str = ".checkpoint-live.vzvmsave";
pub const LIVE_STAGE_PREVIEW: &str = ".checkpoint-live.png";

const SIDECAR_FILES: &[&str] = &[
    crate::preseed::DISK,
    "nvram.bin",
    "machine-id",
    "cidata.img",
    "mac",
    crate::hardware::FILE,
    crate::share::FILE,
    crate::ports::FILE,
    crate::pause::MARKER,
    crate::pause::STATE,
    crate::pause::PREVIEW,
    crate::share::MUX_MARKER,
    crate::console::MARKER,
    "vsock",
];

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct CheckpointEntry {
    pub id: String,
    pub name: String,
    #[serde(rename = "createdAt")]
    pub created_at: u64,
    pub paused: bool,
}

pub fn root_dir(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(DIR)
}

pub fn is_plugin_enabled_for_disk(disk: &Path) -> bool {
    crate::plugin::is_enabled_for_disk(disk, PLUGIN_ID)
}

pub fn list(disk: &Path) -> Vec<CheckpointEntry> {
    let root = root_dir(disk);
    let Ok(entries) = fs::read_dir(&root) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in entries.flatten() {
        let dir = item.path();
        if !dir.is_dir() {
            continue;
        }
        if !dir.join(crate::preseed::DISK).is_file() {
            continue;
        }
        let Ok(text) = fs::read_to_string(dir.join(META_FILE)) else {
            continue;
        };
        if let Ok(meta) = serde_json::from_str::<CheckpointEntry>(&text) {
            out.push(meta);
        }
    }
    // Newest first.
    out.sort_by(|a, b| b.created_at.cmp(&a.created_at).then_with(|| b.id.cmp(&a.id)));
    out
}

/// Flush dirty Linux page-cache buffers inside a running guest over SSH before freezing vCPUs.
/// Best-effort with a bounded 4-second timeout so early-boot VMs without SSH still checkpoint cleanly.
pub fn quiesce_live_guest(disk: &Path, ip: Option<&str>) {
    let Some(clean_ip) = ip.map(str::trim).filter(|s| !s.is_empty()) else {
        return;
    };
    let Some(key) = crate::ssh::private_key(disk) else {
        return;
    };
    let mut cmd = crate::ssh::isolated_ssh_command(&key, crate::ssh::ssh_port(), 3);
    cmd.args(["--", &crate::ssh::target_user_host(clean_ip), "sync"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let Ok(mut child) = cmd.spawn() else {
        return;
    };
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        if let Ok(Some(_)) = child.try_wait() {
            return;
        }
        thread::sleep(Duration::from_millis(25));
    }
    let _ = child.kill();
    let _ = child.wait();
}

pub fn prepare_live_stage_paths(disk: &Path) -> Result<(PathBuf, PathBuf)> {
    let vm_dir = disk
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no parent directory"))?;
    let state_path = vm_dir.join(LIVE_STAGE_STATE);
    let preview_path = vm_dir.join(LIVE_STAGE_PREVIEW);
    let _ = fs::remove_file(&state_path);
    let _ = fs::remove_file(&preview_path);
    Ok((state_path, preview_path))
}

pub fn cleanup_live_stage_paths(disk: &Path) {
    if let Some(vm_dir) = disk.parent() {
        let _ = fs::remove_file(vm_dir.join(LIVE_STAGE_STATE));
        let _ = fs::remove_file(vm_dir.join(LIVE_STAGE_PREVIEW));
    }
}

/// Create a zero-copy APFS checkpoint of a stopped or paused virtual machine.
pub fn create(disk: &Path, label: Option<&str>) -> Result<CheckpointEntry> {
    create_internal(disk, label, None, None, false)
}

/// Create a zero-copy APFS checkpoint from a momentarily frozen running virtual machine,
/// adopting its staged `.vzvmsave` RAM state and live preview PNG in 0ms via `rename(2)`.
pub fn create_from_live_stage(
    disk: &Path,
    label: Option<&str>,
    live_state: Option<&Path>,
    live_preview: Option<&Path>,
) -> Result<CheckpointEntry> {
    let res = create_internal(disk, label, live_state, live_preview, true);
    cleanup_live_stage_paths(disk);
    res
}

/// Returns available free bytes on the macOS filesystem hosting `path` without `unsafe` FFI.
pub fn host_available_bytes(path: &Path) -> Option<u64> {
    let target = if path.exists() {
        path
    } else {
        path.parent()?
    };
    let out = std::process::Command::new("/bin/df")
        .arg("-Pk")
        .arg(target)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let data_line = text.lines().nth(1)?;
    let avail_kib: u64 = data_line.split_whitespace().nth(3)?.parse().ok()?;
    Some(avail_kib.saturating_mul(1024))
}

/// Returns true only when the Mac host volume has ample free space (`8 GiB + VM RAM`) for an
/// automatic `auto-pre-restore` checkpoint so automatic snapshots never exhaust host storage.
pub fn has_auto_checkpoint_headroom(disk: &Path) -> bool {
    let ram_bytes = u64::from(crate::hardware::load(disk).memory_gb) * 1024 * 1024 * 1024;
    let required = MIN_AUTO_HEADROOM_BYTES.saturating_add(ram_bytes);
    host_available_bytes(disk).is_none_or(|avail| avail >= required)
}

/// Removes any older `auto-pre-restore` checkpoints on `disk` (optionally keeping `keep_id`)
/// so repeated restores retain at most one rolling `auto-pre-restore` slot.
pub fn prune_auto_pre_restore(disk: &Path, keep_id: Option<&str>) {
    for cp in list(disk) {
        if cp.name == AUTO_PRE_RESTORE_NAME && keep_id != Some(cp.id.as_str()) {
            let _ = delete(disk, &cp.id);
        }
    }
}

fn create_internal(
    disk: &Path,
    label: Option<&str>,
    live_state: Option<&Path>,
    live_preview: Option<&Path>,
    from_live_running: bool,
) -> Result<CheckpointEntry> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    let vm_dir = disk
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no parent directory"))?;
    if let Some(avail) = host_available_bytes(vm_dir) {
        if avail < MIN_HOST_FREE_BYTES {
            bail!(
                "insufficient free disk space on Mac host ({:.1} GiB available; at least 4.0 GiB required to create a checkpoint safely)",
                avail as f64 / (1024.0 * 1024.0 * 1024.0)
            );
        }
    }
    let is_auto_pre_restore =
        label.map(str::trim) == Some(AUTO_PRE_RESTORE_NAME);
    let existing = list(disk);
    let retained_count = if is_auto_pre_restore {
        existing
            .iter()
            .filter(|cp| cp.name != AUTO_PRE_RESTORE_NAME)
            .count()
    } else {
        existing.len()
    };
    if retained_count >= MAX_CHECKPOINTS {
        bail!("at most {MAX_CHECKPOINTS} checkpoints are retained per virtual machine; delete an older checkpoint first");
    }

    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let token_hex = crate::snapshot::random_token_hex();
    let short_rand = token_hex.get(..8).unwrap_or("00000000");
    let id = format!("cp-{now_secs}-{short_rand}");
    let clean_name = match label.map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => raw.chars().filter(|c| !c.is_control()).take(80).collect(),
        None => format!("Checkpoint {}", existing.len() + 1),
    };
    let has_live_save = live_state.is_some_and(Path::is_file);
    let paused = if from_live_running {
        has_live_save
    } else {
        crate::pause::is_paused(disk)
    };

    let root = root_dir(disk);
    fs::create_dir_all(&root)
        .map_err(|err| anyhow!("cannot create {}: {err}", root.display()))?;
    let stage = root.join(format!(".{id}.partial"));
    let dest = root.join(&id);
    let _ = fs::remove_dir_all(&stage);
    fs::create_dir_all(&stage)?;

    let staged = (|| -> Result<CheckpointEntry> {
        for name in SIDECAR_FILES {
            if from_live_running
                && matches!(
                    *name,
                    crate::pause::MARKER | crate::pause::STATE | crate::pause::PREVIEW
                )
            {
                continue;
            }
            let src = vm_dir.join(name);
            if src.is_file() {
                crate::snapshot::place_file(&src, &stage.join(name))?;
            }
        }
        if from_live_running && has_live_save {
            if let Some(save_src) = live_state {
                if fs::rename(save_src, stage.join(crate::pause::STATE)).is_err() {
                    crate::snapshot::place_file(save_src, &stage.join(crate::pause::STATE))?;
                }
                crate::write_atomic(&stage.join(crate::pause::MARKER), b"paused\n")?;
            }
            if let Some(prev_src) = live_preview.filter(|p| p.is_file()) {
                if fs::rename(prev_src, stage.join(crate::pause::PREVIEW)).is_err() {
                    let _ = crate::snapshot::place_file(prev_src, &stage.join(crate::pause::PREVIEW));
                }
            }
        }
        let entry = CheckpointEntry {
            id: id.clone(),
            name: clean_name,
            created_at: now_secs,
            paused,
        };
        crate::write_atomic(&stage.join(META_FILE), &serde_json::to_vec_pretty(&entry)?)?;
        fs::rename(&stage, &dest)?;
        Ok(entry)
    })();

    if staged.is_err() {
        let _ = fs::remove_dir_all(&stage);
    }
    staged
}

/// Roll back a stopped or paused virtual machine to checkpoint `id` via APFS copy-on-write.
pub fn restore(disk: &Path, id: &str) -> Result<CheckpointEntry> {
    let clean_id = valid_id(id)?;
    let vm_dir = disk
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no parent directory"))?;
    let cp_dir = root_dir(disk).join(&clean_id);
    let cp_disk = cp_dir.join(crate::preseed::DISK);
    if !cp_disk.is_file() {
        bail!("checkpoint '{clean_id}' not found");
    }
    let meta_text = fs::read_to_string(cp_dir.join(META_FILE))
        .map_err(|_| anyhow!("checkpoint metadata missing for '{clean_id}'"))?;
    let meta: CheckpointEntry = serde_json::from_str(&meta_text)?;

    // Stage restored disk beside disk.img first so a failed copy never leaves the VM disk missing.
    let staged_disk = vm_dir.join(".disk.img.checkpoint-restore");
    let _ = fs::remove_file(&staged_disk);
    crate::snapshot::place_file(&cp_disk, &staged_disk)?;
    fs::rename(&staged_disk, disk)
        .map_err(|err| anyhow!("cannot replace {}: {err}", disk.display()))?;

    // Restore optional sidecars (removing stale ones that did not exist when the checkpoint was taken).
    for name in SIDECAR_FILES {
        if *name == crate::preseed::DISK {
            continue;
        }
        let from = cp_dir.join(name);
        let to = vm_dir.join(name);
        if from.is_file() {
            let tmp = vm_dir.join(format!(".{name}.checkpoint-restore"));
            let _ = fs::remove_file(&tmp);
            crate::snapshot::place_file(&from, &tmp)?;
            fs::rename(&tmp, &to)?;
        } else if to.is_file() {
            let _ = fs::remove_file(&to);
        }
    }

    if !crate::pause::is_paused(disk) {
        crate::snapshot::prepare_boot(disk);
    }
    Ok(meta)
}

pub fn delete(disk: &Path, id: &str) -> Result<()> {
    let clean_id = valid_id(id)?;
    let cp_dir = root_dir(disk).join(&clean_id);
    if !cp_dir.is_dir() {
        bail!("checkpoint '{clean_id}' not found");
    }
    fs::remove_dir_all(&cp_dir)
        .map_err(|err| anyhow!("cannot remove {}: {err}", cp_dir.display()))?;
    Ok(())
}

fn valid_id(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('.')
        || trimmed.len() > 64
        || !trimmed
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        bail!("invalid checkpoint ID: {raw}");
    }
    Ok(trimmed.to_string())
}

pub fn tool_definition() -> Value {
    json!({
        "name": TOOL_NAME,
        "description": "Manage instant ~10ms APFS copy-on-write full-VM checkpoints and rollback (disk.img, nvram.bin, hardware/share/port configs, and live/paused RAM state). Works while the VM is running, paused, or stopped—running VMs automatically micro-pause, save RAM + APFS-clone disk, and resume. Use virtual_machine_checkpoint for full-VM disk + RAM rollback, and virtual_machine_backup for encrypted in-guest Borg app-data archives.",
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
                    "enum": ["list", "create", "restore", "delete", "enable_vm", "disable_vm"],
                    "description": "Checkpoint operation: 'list' (inspect checkpoints & per-VM toggle), 'create' (take an APFS + RAM checkpoint while running, paused, or stopped), 'restore' (roll back the VM to checkpoint 'id' and auto-resume if currently running), 'delete' (remove checkpoint 'id'), 'enable_vm' / 'disable_vm' (turn Checkpoints on/off for this VM)."
                },
                "id": {
                    "type": "string",
                    "description": "Checkpoint ID (required for 'restore' and 'delete'; alias: 'checkpointId')."
                },
                "label": {
                    "type": "string",
                    "description": "Optional checkpoint label for 'create' (e.g. 'Before apt dist-upgrade'; alias: 'name' / 'note')."
                },
                "preCheckpoint": {
                    "type": "boolean",
                    "description": "Take a safety 'auto-pre-restore' APFS checkpoint before rolling back on 'restore' (default: true)."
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
        "list" => Ok(build_status(vmm_dir, &entry.name, disk, None, None)),
        "enable_vm" | "disable_vm" => {
            let turn_on = action == "enable_vm";
            crate::plugin::set_machine_enabled(vmm_dir, disk, PLUGIN_ID, turn_on)?;
            Ok(build_status(vmm_dir, &entry.name, disk, None, None))
        }
        "create" => {
            if !crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID) {
                bail!(
                    "Checkpoints is turned off for '{}'. Enable it first in Inspector ▸ Checkpoints or call action='enable_vm'.",
                    entry.name
                );
            }
            let label = args
                .get("label")
                .or_else(|| args.get("name"))
                .or_else(|| args.get("note"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());

            if let Some(res) = crate::control::try_send_control(
                vmm_dir,
                json!({
                    "op": "checkpoint",
                    "vm": entry.key,
                    "action": "create",
                    "name": label,
                }),
                Duration::from_secs(60),
            ) {
                let reply = res?;
                if reply.get("ok").and_then(Value::as_bool) != Some(true) {
                    let msg = reply
                        .get("error")
                        .and_then(Value::as_str)
                        .unwrap_or("failed to create checkpoint");
                    bail!("{msg}");
                }
                let created = reply.get("checkpoint").cloned();
                return Ok(build_status(vmm_dir, &entry.name, disk, created, None));
            }

            let created = create(disk, label)?;
            Ok(build_status(
                vmm_dir,
                &entry.name,
                disk,
                Some(serde_json::to_value(created)?),
                None,
            ))
        }
        "restore" => {
            if !crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID) {
                bail!(
                    "Checkpoints is turned off for '{}'. Enable it first in Inspector ▸ Checkpoints or call action='enable_vm'.",
                    entry.name
                );
            }
            let id = args
                .get("id")
                .or_else(|| args.get("checkpointId"))
                .or_else(|| args.get("checkpoint_id"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("Parameter 'id' is required for 'restore'"))?;
            let pre_cp = args
                .get("preCheckpoint")
                .or_else(|| args.get("pre_checkpoint"))
                .and_then(Value::as_bool)
                .unwrap_or(true);

            let restoring_auto_slot = list(disk)
                .iter()
                .any(|c| c.id == id && c.name == AUTO_PRE_RESTORE_NAME);

            if pre_cp && !restoring_auto_slot && has_auto_checkpoint_headroom(disk) {
                let non_auto_count = list(disk)
                    .iter()
                    .filter(|c| c.name != AUTO_PRE_RESTORE_NAME)
                    .count();
                if non_auto_count < MAX_CHECKPOINTS {
                    match crate::control::try_send_control(
                        vmm_dir,
                        json!({
                            "op": "checkpoint",
                            "vm": entry.key,
                            "action": "create",
                            "name": AUTO_PRE_RESTORE_NAME,
                        }),
                        Duration::from_secs(30),
                    ) {
                        Some(Ok(reply)) => {
                            if reply.get("ok").and_then(Value::as_bool) != Some(true) {
                                let msg = reply
                                    .get("error")
                                    .and_then(Value::as_str)
                                    .unwrap_or("failed to create pre-restore safety checkpoint");
                                bail!("pre-restore safety checkpoint failed, restore aborted: {msg}");
                            }
                            let new_id = reply
                                .get("checkpoint")
                                .and_then(|c| c.get("id"))
                                .and_then(Value::as_str)
                                .ok_or_else(|| {
                                    anyhow!("pre-restore safety checkpoint failed, restore aborted: missing checkpoint ID")
                                })?;
                            prune_auto_pre_restore(disk, Some(new_id));
                        }
                        Some(Err(err)) => {
                            bail!("pre-restore safety checkpoint failed, restore aborted: {err}");
                        }
                        None => {
                            let created = create(disk, Some(AUTO_PRE_RESTORE_NAME)).map_err(|err| {
                                anyhow!("pre-restore safety checkpoint failed, restore aborted: {err}")
                            })?;
                            prune_auto_pre_restore(disk, Some(&created.id));
                        }
                    }
                }
            }

            if let Some(res) = crate::control::try_send_control(
                vmm_dir,
                json!({
                    "op": "checkpoint",
                    "vm": entry.key,
                    "action": "restore",
                    "id": id,
                }),
                Duration::from_secs(60),
            ) {
                let reply = res?;
                if reply.get("ok").and_then(Value::as_bool) != Some(true) {
                    let msg = reply
                        .get("error")
                        .and_then(Value::as_str)
                        .unwrap_or("failed to restore checkpoint");
                    bail!("{msg}");
                }
                let restored = reply.get("restored").cloned();
                return Ok(build_status(vmm_dir, &entry.name, disk, None, restored));
            }

            let restored = restore(disk, id)?;
            Ok(build_status(
                vmm_dir,
                &entry.name,
                disk,
                None,
                Some(serde_json::to_value(restored)?),
            ))
        }
        "delete" => {
            if !crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID) {
                bail!(
                    "Checkpoints is turned off for '{}'. Enable it first in Inspector ▸ Checkpoints or call action='enable_vm'.",
                    entry.name
                );
            }
            let id = args
                .get("id")
                .or_else(|| args.get("checkpointId"))
                .or_else(|| args.get("checkpoint_id"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("Parameter 'id' is required for 'delete'"))?;
            delete(disk, id)?;
            Ok(build_status(vmm_dir, &entry.name, disk, None, None))
        }
        other => bail!("Unsupported action '{other}'"),
    }
}

fn build_status(
    vmm_dir: &Path,
    vm_name: &str,
    disk: &Path,
    created: Option<Value>,
    restored: Option<Value>,
) -> Value {
    let vm_enabled = crate::plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID);
    let cp_list = list(disk);
    let mut obj = serde_json::Map::new();
    obj.insert("vm".into(), json!(vm_name));
    obj.insert("enabled".into(), json!(vm_enabled));
    if let Some(c) = created {
        obj.insert("created".into(), c);
    }
    if let Some(r) = restored {
        obj.insert("restored".into(), r);
    }
    obj.insert("checkpoints".into(), json!(cp_list));
    Value::Object(obj)
}

#[derive(Parser)]
#[command(name = "vmm-checkpoints", about = "Instant APFS disk checkpoints plugin.")]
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
    let argv = std::iter::once("vmm-checkpoints".to_string()).chain(args.iter().cloned());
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
            if stdin_body.is_none() {
                let mut raw = String::new();
                let _ = io::stdin().read_to_string(&mut raw);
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
    crate::plugin::run_cli_json(args, invoke_cli)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checkpoints_create_restore_and_delete_via_cow() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-cp-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let disk = dir.join("disk.img");
        fs::write(&disk, b"version-1")?;
        fs::write(dir.join("hardware.json"), br#"{"cpu":2,"memoryGB":2}"#)?;

        let cp1 = create(&disk, Some("Clean install"))?;
        assert_eq!(cp1.name, "Clean install");
        assert!(!cp1.paused);
        assert_eq!(list(&disk).len(), 1);

        // Mutate disk and hardware, then roll back in-place.
        fs::write(&disk, b"corrupted-by-agent")?;
        fs::write(dir.join("hardware.json"), br#"{"cpu":8,"memoryGB":16}"#)?;

        let restored = restore(&disk, &cp1.id)?;
        assert_eq!(restored.id, cp1.id);
        assert_eq!(fs::read(&disk)?, b"version-1");
        assert_eq!(
            fs::read_to_string(dir.join("hardware.json"))?,
            r#"{"cpu":2,"memoryGB":2}"#
        );

        delete(&disk, &cp1.id)?;
        assert!(list(&disk).is_empty());

        // Live-running staged checkpoint captures RAM state + machine-id and restores into paused state.
        fs::write(&disk, b"running-v2")?;
        fs::write(dir.join("machine-id"), b"vz-machine-id-bytes")?;
        let (stage_state, stage_preview) = prepare_live_stage_paths(&disk)?;
        fs::write(&stage_state, b"vz-ram-save-bytes")?;
        fs::write(&stage_preview, b"png-frame")?;
        let live_cp = create_from_live_stage(
            &disk,
            Some("Live running state"),
            Some(&stage_state),
            Some(&stage_preview),
        )?;
        assert!(live_cp.paused);
        assert!(!stage_state.exists(), "staged save moved into checkpoint");
        assert!(
            !crate::pause::is_paused(&disk),
            "live VM directory itself remains unpaused while continuing to run"
        );

        fs::write(&disk, b"mutated-after-live-cp")?;
        let restored_live = restore(&disk, &live_cp.id)?;
        assert!(restored_live.paused);
        assert_eq!(fs::read(&disk)?, b"running-v2");
        assert!(crate::pause::is_paused(&disk));
        assert_eq!(fs::read(crate::pause::state(&disk))?, b"vz-ram-save-bytes");
        assert_eq!(fs::read(dir.join("machine-id"))?, b"vz-machine-id-bytes");

        // Rolling `auto-pre-restore` can replace an existing `auto-pre-restore` slot even at MAX_CHECKPOINTS.
        let old_auto = create(&disk, Some(AUTO_PRE_RESTORE_NAME))?;
        while list(&disk).len() < MAX_CHECKPOINTS {
            create(&disk, None)?;
        }
        assert_eq!(list(&disk).len(), MAX_CHECKPOINTS);
        assert!(create(&disk, Some("user-extra")).is_err());
        let new_auto = create(&disk, Some(AUTO_PRE_RESTORE_NAME))?;
        prune_auto_pre_restore(&disk, Some(&new_auto.id));
        let after = list(&disk);
        assert_eq!(after.len(), MAX_CHECKPOINTS);
        assert!(!after.iter().any(|c| c.id == old_auto.id));
        assert!(after.iter().any(|c| c.id == new_auto.id));

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
