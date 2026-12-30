//! Unified synchronous action dispatcher shared by the CLI (`src/main.rs`) and C-ABI FFI (`src/ffi.rs`).

use std::path::{Path, PathBuf};

use anyhow::{anyhow, Result};

use crate::{
    backup, checkpoint, control, disk, ev, hardware, pause, plugin, ports, preseed, share,
    snapshot, ssh, support_dir, Event,
};

pub enum Action {
    Snapshot {
        dir: Option<PathBuf>,
    },
    Clone {
        dir: Option<PathBuf>,
        name: Option<String>,
        from: Option<String>,
    },
    Name,
    Rename {
        dir: Option<PathBuf>,
        disk: PathBuf,
        name: String,
    },
    Delete {
        dir: Option<PathBuf>,
        disk: PathBuf,
    },
    Ip {
        disk: PathBuf,
    },
    ProbeSsh {
        disk: PathBuf,
    },
    SshClient {
        disk: PathBuf,
        ip: Option<String>,
        launcher: bool,
    },
    Pause {
        disk: PathBuf,
    },
    Unpause {
        disk: PathBuf,
    },
    DeleteProtection {
        disk: PathBuf,
        protected: Option<bool>,
    },
    MemoryBalloon {
        disk: PathBuf,
        enabled: Option<bool>,
    },
    Hardware {
        disk: PathBuf,
        cpu: Option<u32>,
        memory_gb: Option<u32>,
    },
    Disk {
        disk: PathBuf,
        gb: Option<u64>,
    },
    Shares {
        disk: PathBuf,
        shares: Option<Vec<share::SharedFolder>>,
        apply_live: bool,
        ip: Option<String>,
    },
    Ports {
        dir: Option<PathBuf>,
        disk: PathBuf,
        ports: Option<Vec<ports::PortForwardRule>>,
        active_only: bool,
        check_host: bool,
        check_host_port: Option<u16>,
        conflict_host_port: Option<u16>,
        pause_conflicts: bool,
        probe_guest_ip: Option<String>,
        tunnel_ip: Option<String>,
        host_port: Option<u16>,
        guest_port: Option<u16>,
    },
    Checkpoints {
        disk: PathBuf,
        op: String,
        id: Option<String>,
        name: Option<String>,
        via_control: bool,
    },
    Status {
        dir: Option<PathBuf>,
        disk: Option<PathBuf>,
        prepare: bool,
    },
    Plugins {
        dir: Option<PathBuf>,
        op: String,
        disk: Option<PathBuf>,
        id: Option<String>,
        enabled: Option<bool>,
        path: Option<PathBuf>,
        args: Vec<String>,
        stdin: Option<String>,
    },
}

fn ok_json(event: Event) -> (i32, String) {
    (
        0,
        serde_json::to_string(&event).unwrap_or_else(|_| "{}".to_string()),
    )
}

fn err_json(err: anyhow::Error) -> (i32, String) {
    let mut event = ev("error", None, None);
    event.detail = Some(err.to_string());
    (
        1,
        serde_json::to_string(&event).unwrap_or_else(|_| "{}".to_string()),
    )
}

fn saved_json(tag: &str, result: Result<snapshot::Saved>) -> (i32, String) {
    match result {
        Ok(saved) => {
            let mut event = ev(tag, None, Some("done"));
            event.path = Some(saved.dir.display().to_string());
            event.disk = Some(saved.disk.display().to_string());
            ok_json(event)
        }
        Err(err) => err_json(err),
    }
}

pub(crate) fn disk_support_and_vm(disk: &Path) -> Result<(PathBuf, String)> {
    let support = ssh::support_dir_for_disk(disk)
        .ok_or_else(|| anyhow!("guest disk has no support directory"))?;
    let vm_name = disk
        .parent()
        .and_then(Path::file_name)
        .and_then(|n| n.to_str())
        .map(str::to_string)
        .ok_or_else(|| anyhow!("guest disk has no virtual machine name"))?;
    Ok((support, vm_name))
}

pub(crate) fn backup_state_value(disk: &Path) -> Result<serde_json::Value> {
    let (_, vm_name) = disk_support_and_vm(disk)?;
    let cfg = backup::load_config(disk);
    let repo_path = backup::guest_repo_path(&cfg)?;
    let snapshots = backup::list_snapshots_for(disk);
    let repo_bytes = backup::repo_disk_bytes_for(disk);
    let tool_versions = backup::tool_versions_for(disk);
    let path_kinds = backup::probe_path_kinds(disk, &cfg);
    Ok(serde_json::json!({
        "vm": vm_name,
        "configPath": backup::GUEST_BORGMATIC_CONFIG,
        "repoPath": repo_path,
        "repoBytes": repo_bytes,
        "toolVersions": tool_versions,
        "config": cfg,
        "snapshots": snapshots,
        "pathKinds": path_kinds,
    }))
}

pub fn exec_action(action: Action) -> (i32, String) {
    match action {
        Action::Snapshot { dir } => {
            saved_json("snapshot", snapshot::save(&dir.unwrap_or_else(support_dir)))
        }
        Action::Clone { dir, name, from } => saved_json(
            "clone",
            snapshot::clone_machine_from(
                &dir.unwrap_or_else(support_dir),
                name.as_deref(),
                from.as_deref(),
            ),
        ),
        Action::Name => {
            let mut event = ev("name", None, Some("done"));
            event.detail = Some(snapshot::suggest_name());
            ok_json(event)
        }
        Action::Rename { dir, disk, name } => saved_json(
            "rename",
            snapshot::rename_machine(&dir.unwrap_or_else(support_dir), &disk, &name),
        ),
        Action::Delete { dir, disk } => saved_json(
            "delete",
            snapshot::delete_machine(&dir.unwrap_or_else(support_dir), &disk),
        ),
        Action::ProbeSsh { disk } => match ssh::probe_disk_status(&disk) {
            Ok(outcome) if outcome.verified => {
                let mut event = ev("ssh", None, Some("done"));
                event.ip = outcome.ip;
                event.ssh_ready = Some(true);
                ok_json(event)
            }
            Ok(outcome) => {
                let mut event = ev("ssh", None, Some("wait"));
                event.ip = outcome.ip;
                event.ssh_ready = Some(false);
                if outcome.port_open {
                    event.detail = Some("port-open".to_string());
                }
                (
                    1,
                    serde_json::to_string(&event).unwrap_or_else(|_| "{}".to_string()),
                )
            }
            Err(err) => err_json(err),
        },
        Action::Ip { disk } => {
            let mut event = ev("ip", None, Some("wait"));
            event.disk = Some(disk.display().to_string());
            event.mac = Some(ssh::mac_string(&disk));
            if let Some(addr) = ssh::discover_ip(&disk) {
                event.state = Some("done");
                event.ssh_command = ssh::client_command(&disk, &addr.ip).ok();
                event.ip = Some(addr.ip);
                event.ssh_ready = Some(addr.ready);
            } else {
                event.ssh_ready = Some(false);
            }
            ok_json(event)
        }
        Action::SshClient { disk, ip, launcher } => {
            if launcher {
                match ssh::write_launcher(&disk, ip.as_deref()) {
                    Ok((path, cmd)) => {
                        let mut event = ev("ssh-command", None, Some("done"));
                        event.disk = Some(disk.display().to_string());
                        event.path = Some(path.display().to_string());
                        event.ssh_command = Some(cmd);
                        ok_json(event)
                    }
                    Err(err) => err_json(err),
                }
            } else {
                let resolved = ip
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .or_else(|| ssh::discover_ip(&disk).map(|a| a.ip));
                let Some(target_ip) = resolved else {
                    return err_json(anyhow!("Could not resolve guest IP address."));
                };
                match ssh::client_command(&disk, &target_ip) {
                    Ok(cmd) => {
                        let mut event = ev("ssh-command", None, Some("done"));
                        event.disk = Some(disk.display().to_string());
                        event.ip = Some(target_ip);
                        event.ssh_command = Some(cmd);
                        ok_json(event)
                    }
                    Err(err) => err_json(err),
                }
            }
        }
        Action::Pause { disk } => match pause::mark(&disk) {
            Ok(()) => {
                let mut event = ev("pause", None, Some("done"));
                event.disk = Some(disk.display().to_string());
                ok_json(event)
            }
            Err(err) => err_json(err),
        },
        Action::Unpause { disk } => match pause::clear(&disk) {
            Ok(()) => {
                let mut event = ev("unpause", None, Some("done"));
                event.disk = Some(disk.display().to_string());
                ok_json(event)
            }
            Err(err) => err_json(err),
        },
        Action::DeleteProtection { disk, protected } => {
            if let Some(p) = protected {
                if let Err(err) = snapshot::set_delete_protected(&disk, p) {
                    return err_json(err);
                }
            }
            let mut event = ev("delete-protection", None, Some("done"));
            event.disk = Some(disk.display().to_string());
            event.delete_protected = Some(snapshot::is_delete_protected(&disk));
            ok_json(event)
        }
        Action::MemoryBalloon { disk, enabled } => {
            if let Some(on) = enabled {
                if let Err(err) = snapshot::set_memory_balloon_enabled(&disk, on) {
                    return err_json(err);
                }
            }
            let mut event = ev("memory-balloon", None, Some("done"));
            event.disk = Some(disk.display().to_string());
            event.memory_balloon = Some(snapshot::is_memory_balloon_enabled(&disk));
            ok_json(event)
        }
        Action::Hardware {
            disk,
            cpu,
            memory_gb,
        } => {
            let result = match (cpu, memory_gb) {
                (None, None) => Ok(hardware::load(&disk)),
                (Some(cpu), Some(memory_gb)) => hardware::save(&disk, cpu, memory_gb),
                _ => Err(anyhow!("cpu and memory are set together")),
            };
            match result {
                Ok(saved) => {
                    let mut event = ev("hardware", None, Some("done"));
                    event.disk = Some(disk.display().to_string());
                    event.cpu = Some(saved.cpu);
                    event.memory_gb = Some(saved.memory_gb);
                    ok_json(event)
                }
                Err(err) => err_json(err),
            }
        }
        Action::Disk { disk, gb } => {
            let result = match gb {
                None => disk::load(&disk),
                Some(gb) => disk::resize(&disk, gb),
            };
            match result {
                Ok(saved) => {
                    let mut event = ev("disk", None, Some("done"));
                    event.disk = Some(disk.display().to_string());
                    event.disk_gb = Some(saved.gib);
                    event.min_disk_gb = Some(saved.min_gib);
                    event.max_disk_gb = Some(saved.max_gib);
                    ok_json(event)
                }
                Err(err) => err_json(err),
            }
        }
        Action::Shares {
            disk,
            shares,
            apply_live,
            ip,
        } => {
            let result = match shares {
                None => Ok(share::load(&disk)),
                Some(items) => share::save(&disk, &items),
            };
            match result {
                Ok(saved) => {
                    if apply_live {
                        if let Err(err) = share::sync_live_guest_mounts(&disk, ip.as_deref()) {
                            return err_json(err);
                        }
                    }
                    let mut event = ev("shares", None, Some("done"));
                    event.disk = Some(disk.display().to_string());
                    event.shares = Some(saved);
                    ok_json(event)
                }
                Err(err) => err_json(err),
            }
        }
        Action::Ports {
            dir,
            disk,
            ports: items,
            active_only,
            check_host,
            check_host_port,
            conflict_host_port,
            pause_conflicts,
            probe_guest_ip,
            tunnel_ip,
            host_port,
            guest_port,
        } => {
            let resolve_support = || {
                dir.clone()
                    .or_else(|| {
                        if disk.as_os_str().is_empty() {
                            None
                        } else {
                            ssh::support_dir_for_disk(&disk)
                        }
                    })
                    .unwrap_or_else(support_dir)
            };
            if let Some(hp) = check_host_port {
                return match ports::ensure_host_port_available(hp) {
                    Ok(()) => ok_json(ev("ports", None, Some("done"))),
                    Err(err) => err_json(err),
                };
            }
            if let Some(hp) = conflict_host_port {
                let support = resolve_support();
                let mut event = ev("ports", None, Some("done"));
                event.disk = Some(disk.display().to_string());
                event.conflict_owner = ports::active_owner(&support, hp, &disk);
                return ok_json(event);
            }
            if pause_conflicts {
                let support = resolve_support();
                return match ports::pause_conflicting_rules_before_plugin_enable(&support, &disk) {
                    Ok((saved, changed)) => {
                        let mut event = ev("ports", None, Some("done"));
                        event.disk = Some(disk.display().to_string());
                        event.ports = Some(saved);
                        event.changed = Some(changed);
                        ok_json(event)
                    }
                    Err(err) => err_json(err),
                };
            }
            if let Some(ip) = probe_guest_ip.as_deref() {
                let mut event = ev("ports", None, Some("done"));
                event.disk = Some(disk.display().to_string());
                event.detected_ports = Some(ports::probe_listening_guest_ports(&disk, ip));
                return ok_json(event);
            }
            if let (Some(ip), Some(hp), Some(gp)) = (tunnel_ip.as_deref(), host_port, guest_port) {
                match ports::ssh_tunnel_argv(&disk, ip, hp, gp) {
                    Ok(argv) => {
                        let mut event = ev("ports", None, Some("done"));
                        event.disk = Some(disk.display().to_string());
                        event.tunnel_argv = Some(argv);
                        return ok_json(event);
                    }
                    Err(err) => return err_json(err),
                }
            }
            let result = match items {
                None => Ok(if active_only {
                    ports::active_for_session(&disk)
                } else {
                    ports::load(&disk)
                }),
                Some(rules) => ports::save_with_options(&disk, &rules, check_host),
            };
            match result {
                Ok(saved) => {
                    let mut event = ev("ports", None, Some("done"));
                    event.disk = Some(disk.display().to_string());
                    event.ports = Some(saved);
                    ok_json(event)
                }
                Err(err) => err_json(err),
            }
        }
        Action::Checkpoints {
            disk,
            op,
            id,
            name,
            via_control,
        } => {
            if via_control && matches!(op.as_str(), "create" | "restore") {
                if let Some(support) = ssh::support_dir_for_disk(&disk) {
                    let vm_ref = snapshot::machine_key_for_disk(&disk)
                        .unwrap_or_else(|| disk.display().to_string());
                    if let Some(res) = control::try_send_control(
                        &support,
                        serde_json::json!({
                            "op": "checkpoint",
                            "vm": vm_ref,
                            "action": op,
                            "id": id,
                            "name": name,
                        }),
                        std::time::Duration::from_secs(60),
                    ) {
                        match res {
                            Ok(reply) => {
                                if reply.get("ok").and_then(serde_json::Value::as_bool)
                                    != Some(true)
                                {
                                    let msg = reply
                                        .get("error")
                                        .and_then(serde_json::Value::as_str)
                                        .unwrap_or("Checkpoint operation failed.");
                                    return err_json(anyhow!("{msg}"));
                                }
                                let mut event = ev("checkpoints", None, Some("done"));
                                event.disk = Some(disk.display().to_string());
                                event.checkpoints = Some(checkpoint::list(&disk));
                                return ok_json(event);
                            }
                            Err(err) => return err_json(err),
                        }
                    }
                }
            }
            let outcome = match op.as_str() {
                "list" | "" => Ok(checkpoint::list(&disk)),
                "create" => checkpoint::create(&disk, name.as_deref()).map(|_| checkpoint::list(&disk)),
                "restore" => {
                    let Some(cp_id) = id.as_deref() else {
                        return err_json(anyhow!("checkpoint id is required for restore"));
                    };
                    checkpoint::restore(&disk, cp_id).map(|_| checkpoint::list(&disk))
                }
                "delete" => {
                    let Some(cp_id) = id.as_deref() else {
                        return err_json(anyhow!("checkpoint id is required for delete"));
                    };
                    checkpoint::delete(&disk, cp_id).map(|()| checkpoint::list(&disk))
                }
                other => Err(anyhow!("unknown checkpoints op '{other}'")),
            };
            match outcome {
                Ok(items) => {
                    let mut event = ev("checkpoints", None, Some("done"));
                    event.disk = Some(disk.display().to_string());
                    event.checkpoints = Some(items);
                    ok_json(event)
                }
                Err(err) => err_json(err),
            }
        }
        Action::Status { dir, disk, prepare } => {
            let mut event = ev("status", None, Some("done"));
            if let Some(disk) = disk {
                let paused = pause::is_paused(&disk);
                if !paused && disk.is_file() {
                    if prepare {
                        snapshot::prepare_boot(&disk);
                    } else {
                        let _ = snapshot::ensure_machine_id(&disk);
                    }
                }
                let hw = hardware::load(&disk);
                let leased = if paused || prepare {
                    None
                } else {
                    ssh::leased_ip(&disk)
                };
                event.disk = Some(disk.display().to_string());
                event.key = snapshot::machine_key_for_disk(&disk);
                event.mac = Some(ssh::mac_string(&disk));
                event.ssh_command = leased
                    .as_deref()
                    .and_then(|ip| ssh::client_command(&disk, ip).ok());
                event.ip = leased;
                event.cpu = Some(hw.cpu);
                event.memory_gb = Some(hw.memory_gb);
                if let Ok(size) = disk::load(&disk) {
                    event.disk_gb = Some(size.gib);
                    event.min_disk_gb = Some(size.min_gib);
                    event.max_disk_gb = Some(size.max_gib);
                }
                event.logged_in = Some(ssh::logged_in_beside(&disk).unwrap_or(false));
                event.installed = Some(disk::is_installed(&disk));
                event.paused = Some(paused);
                event.delete_protected = Some(snapshot::is_delete_protected(&disk));
                event.memory_balloon = Some(snapshot::is_memory_balloon_enabled(&disk));
                event.preview = pause::preview_path(&disk);
                event.machine_id = Some(snapshot::has_machine_id(&disk));
                let loaded_shares = share::load(&disk);
                if !loaded_shares.is_empty() {
                    event.shares = Some(loaded_shares);
                }
                let bcfg = backup::load_config_cached(&disk);
                event.backup_configured = Some(!bcfg.paths.is_empty());
                event.backup_app = bcfg.app.clone();
                event.backup_count = Some(backup::list_snapshots_for(&disk).len());
            } else {
                let support = dir.unwrap_or_else(support_dir);
                event.path = Some(support.display().to_string());
                event.snapshot_ready = Some(snapshot::is_ready(&support.join(preseed::SNAPSHOT)));
                event.golden_ready = Some(snapshot::golden_ready(&support));
                event.machines = Some(snapshot::list_machines(&support));
            }
            ok_json(event)
        }
        Action::Plugins {
            dir,
            op,
            disk,
            id,
            enabled,
            path,
            args,
            stdin,
        } => {
            let support = dir
                .or_else(|| {
                    disk.as_deref()
                        .filter(|d| !d.as_os_str().is_empty())
                        .and_then(ssh::support_dir_for_disk)
                })
                .unwrap_or_else(support_dir);
            match plugin::handle_ui_op(
                &support,
                &op,
                disk.as_deref(),
                id.as_deref(),
                enabled,
                path.as_deref(),
                &args,
                stdin.as_deref(),
            ) {
                Ok(val) => (
                    0,
                    serde_json::to_string(&val).unwrap_or_else(|_| "{}".to_string()),
                ),
                Err(err) => err_json(err),
            }
        }
    }
}

