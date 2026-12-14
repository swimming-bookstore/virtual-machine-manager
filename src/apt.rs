//! Streaming `apt` update & upgrade runner over isolated OpenSSH.
//! Runs non-interactive `apt-get update`, inspects upgradable packages, runs `apt-get upgrade --with-new-pkgs -y`,
//! and reports the exact list of updated packages over an `mpsc` channel with cooperative cancellation.

use std::collections::HashSet;
use std::io::Read;
use std::net::{IpAddr, SocketAddr, TcpStream};
use std::path::Path;
use std::process::Stdio;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};
use serde::Serialize;

use crate::ssh;

const SSH_CONNECT_TIMEOUT_SECS: u8 = 10;
const SSH_WAIT_BUDGET: Duration = Duration::from_secs(45);
const SSH_OVERRIDE_PROBE_TIMEOUT: Duration = Duration::from_millis(500);

const CMD_APT_UPDATE: &str =
    "sudo DEBIAN_FRONTEND=noninteractive apt-get update -o APT::Update::Error-Mode=any 2>&1";
const CMD_APT_UPGRADE: &str = "sudo DEBIAN_FRONTEND=noninteractive apt-get upgrade --with-new-pkgs -y \
    -o Dpkg::Options::=\"--force-confdef\" \
    -o Dpkg::Options::=\"--force-confold\" 2>&1";
const CMD_LIST_UPGRADABLE: &str = "apt list --upgradable 2>/dev/null || true";

/// Channel message multiplexing live SSH stdout/stderr lines and instant cancellation (zero atomics/polling).
pub enum AptInput {
    Line(u32, String),
    Eof(u32),
    Cancel,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct UpgradablePackage {
    pub name: String,
    pub new_version: String,
    pub arch: String,
    pub current_version: String,
}

/// Parse `apt list --upgradable` output lines into structured package descriptors.
///
/// Expected line format:
/// `curl/stable-security 8.14.1-2+deb13u1 arm64 [upgradable from: 8.14.1-2]`
pub fn parse_upgradable_output(output: &str) -> Vec<UpgradablePackage> {
    let mut packages = Vec::new();
    for raw_line in output.lines() {
        let line = raw_line.trim();
        if line.is_empty()
            || line.starts_with("Listing")
            || line.starts_with("WARNING:")
            || !line.contains('/')
        {
            continue;
        }
        let mut parts = line.split_whitespace();
        let Some(name_suite) = parts.next() else {
            continue;
        };
        let Some((name, _suite)) = name_suite.split_once('/') else {
            continue;
        };
        if name.is_empty() {
            continue;
        }
        let Some(new_version) = parts.next() else {
            continue;
        };
        let Some(arch) = parts.next() else {
            continue;
        };
        let current_version = line
            .find("[upgradable from:")
            .and_then(|idx| {
                let rest = &line[idx + "[upgradable from:".len()..];
                rest.strip_suffix(']').or_else(|| rest.split(']').next())
            })
            .map(str::trim)
            .unwrap_or("")
            .to_string();

        packages.push(UpgradablePackage {
            name: name.to_string(),
            new_version: new_version.to_string(),
            arch: arch.to_string(),
            current_version,
        });
    }
    packages
}

/// Compute which packages from `before` were upgraded by excluding those still pending in `after`.
pub fn diff_updated_packages(
    before: &[UpgradablePackage],
    after: &[UpgradablePackage],
) -> Vec<UpgradablePackage> {
    let still_pending: HashSet<(&str, &str)> = after
        .iter()
        .map(|p| (p.name.as_str(), p.arch.as_str()))
        .collect();
    before
        .iter()
        .filter(|p| !still_pending.contains(&(p.name.as_str(), p.arch.as_str())))
        .cloned()
        .collect()
}

fn is_ssh_override_reachable(disk: &Path, ip: &str) -> bool {
    let Ok(addr) = ip.parse::<IpAddr>() else {
        return false;
    };
    if ssh::is_conflicting_host(disk, ip) {
        return false;
    }
    TcpStream::connect_timeout(
        &SocketAddr::new(addr, ssh::ssh_port()),
        SSH_OVERRIDE_PROBE_TIMEOUT,
    )
    .is_ok()
}

/// Drain queued input and report whether a cancel is among it. Stale lines between steps are dropped.
fn cancel_requested(in_rx: &Receiver<AptInput>) -> bool {
    in_rx.try_iter().any(|msg| matches!(msg, AptInput::Cancel))
}

fn wait_for_ssh_cancellable(
    disk: &Path,
    timeout: Duration,
    in_rx: &Receiver<AptInput>,
) -> Result<Option<String>> {
    if crate::pause::is_paused(disk) {
        bail!("virtual machine is paused; resume it first");
    }
    let deadline = Instant::now() + timeout;
    loop {
        if cancel_requested(in_rx) {
            return Ok(None);
        }
        if let Some(addr) = ssh::discover_ip(disk) {
            if addr.ready {
                return Ok(Some(addr.ip));
            }
        }
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
            bail!("virtual machine SSH is not ready yet (make sure the machine is started)");
        };
        match in_rx.recv_timeout(remaining.min(Duration::from_millis(400))) {
            Ok(AptInput::Cancel) => return Ok(None),
            Ok(_) | Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return Ok(None),
        }
    }
}

fn resolve_target_ip(
    disk: &Path,
    ip_override: Option<&str>,
    in_rx: &Receiver<AptInput>,
) -> Result<Option<String>> {
    if let Some(ip) = ip_override.map(str::trim).filter(|s| !s.is_empty()) {
        if is_ssh_override_reachable(disk, ip) {
            return Ok(Some(ip.to_string()));
        }
    }
    wait_for_ssh_cancellable(disk, SSH_WAIT_BUDGET, in_rx)
}

fn spawn_stream_reader<R: Read + Send + 'static>(
    mut reader: R,
    step: u32,
    tx: Sender<AptInput>,
) -> thread::JoinHandle<()> {
    thread::spawn(move || {
        let mut buf = [0u8; 4096];
        let mut pending = Vec::<u8>::new();
        loop {
            match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    for &b in &buf[..n] {
                        if b == b'\n' || b == b'\r' {
                            if !pending.is_empty() {
                                let line = String::from_utf8_lossy(&pending).into_owned();
                                pending.clear();
                                if tx.send(AptInput::Line(step, line)).is_err() {
                                    return;
                                }
                            }
                        } else {
                            pending.push(b);
                            if pending.len() >= 8192 {
                                let line = String::from_utf8_lossy(&pending).into_owned();
                                pending.clear();
                                if tx.send(AptInput::Line(step, line)).is_err() {
                                    return;
                                }
                            }
                        }
                    }
                }
                Err(_) => break,
            }
        }
        if !pending.is_empty() {
            let line = String::from_utf8_lossy(&pending).into_owned();
            let _ = tx.send(AptInput::Line(step, line));
        }
        let _ = tx.send(AptInput::Eof(step));
    })
}

struct CommandOutcome {
    exit_code: i32,
    cancelled: bool,
    last_error_line: Option<String>,
}

fn run_cancellable_ssh<F>(
    key: &Path,
    ip: &str,
    remote_cmd: &str,
    step: u32,
    in_tx: &Sender<AptInput>,
    in_rx: &Receiver<AptInput>,
    mut on_line: F,
) -> Result<CommandOutcome>
where
    F: FnMut(&str),
{
    if cancel_requested(in_rx) {
        return Ok(CommandOutcome {
            exit_code: -1,
            cancelled: true,
            last_error_line: None,
        });
    }

    let mut cmd = ssh::isolated_ssh_command(key, ssh::ssh_port(), SSH_CONNECT_TIMEOUT_SECS);
    cmd.arg(ssh::target_user_host(ip))
        .arg(remote_cmd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .map_err(|err| anyhow!("failed to launch ssh: {err}"))?;

    let mut expected_eofs = 0usize;
    let out_handle = child.stdout.take().map(|out| {
        expected_eofs += 1;
        spawn_stream_reader(out, step, in_tx.clone())
    });
    let err_handle = child.stderr.take().map(|err| {
        expected_eofs += 1;
        spawn_stream_reader(err, step, in_tx.clone())
    });

    let mut was_cancelled = false;
    let mut last_error_line: Option<String> = None;
    let mut eofs = 0usize;

    while eofs < expected_eofs {
        match in_rx.recv() {
            Ok(AptInput::Cancel) => {
                was_cancelled = true;
                let _ = child.kill();
                break;
            }
            Ok(AptInput::Line(s, line)) if s == step => {
                on_line(&line);
                let trimmed = line.trim();
                if trimmed.starts_with("E:")
                    || trimmed.starts_with("Err:")
                    || trimmed.starts_with("ssh:")
                {
                    last_error_line = Some(trimmed.to_string());
                }
            }
            Ok(AptInput::Eof(s)) if s == step => {
                eofs += 1;
            }
            Ok(_) => {}
            Err(_) => break,
        }
    }

    let exit_code = match child.wait() {
        Ok(status) => status.code().unwrap_or(-1),
        Err(_) => -1,
    };

    if let Some(h) = out_handle {
        let _ = h.join();
    }
    if let Some(h) = err_handle {
        let _ = h.join();
    }

    Ok(CommandOutcome {
        exit_code,
        cancelled: was_cancelled,
        last_error_line,
    })
}

/// Shell command that aligns the guest UTC clock with the host Unix timestamp.
/// Prevents `sqv` ("created after the --not-after date") signature failures after VM pause/resume or Mac sleep.
pub fn clock_sync_command(unix_secs: u64) -> String {
    format!("sudo date -u -s '@{unix_secs}' >/dev/null 2>&1 || true")
}

/// Best-effort guest clock sync over SSH before running `apt-get update`.
fn sync_guest_clock(key: &Path, ip: &str) {
    let Ok(now) = SystemTime::now().duration_since(UNIX_EPOCH) else {
        return;
    };
    let mut cmd = ssh::isolated_ssh_command(key, ssh::ssh_port(), 5);
    cmd.arg(ssh::target_user_host(ip))
        .arg(clock_sync_command(now.as_secs()))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let _ = cmd.status();
}

fn query_upgradable_packages(key: &Path, ip: &str) -> Option<Vec<UpgradablePackage>> {
    let mut cmd = ssh::isolated_ssh_command(key, ssh::ssh_port(), SSH_CONNECT_TIMEOUT_SECS);
    cmd.arg(ssh::target_user_host(ip))
        .arg(CMD_LIST_UPGRADABLE)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let out = cmd.output().ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    Some(parse_upgradable_output(&text))
}

/// Run `apt-get update` followed by `apt-get upgrade --with-new-pkgs -y` on the Debian guest identified by `disk`,
/// emitting phase updates, the list of updated packages, and completion status.
pub fn run_apt_stream<F>(
    disk: &Path,
    ip_override: Option<&str>,
    in_tx: Sender<AptInput>,
    in_rx: Receiver<AptInput>,
    emit: F,
) where
    F: Fn(serde_json::Value),
{
    let started = Instant::now();
    let is_cancelled = || cancel_requested(&in_rx);
    let emit_done = |ok: bool, cancelled: bool, exit_code: i32, error: Option<String>| {
        emit(serde_json::json!({
            "type": "done",
            "action": "update_upgrade",
            "ok": ok,
            "cancelled": cancelled,
            "exitCode": exit_code,
            "durationMs": started.elapsed().as_millis() as u64,
            "error": error,
        }));
    };

    let emit_log = |line: &str| {
        emit(serde_json::json!({
            "type": "log",
            "line": line,
        }));
    };

    emit(serde_json::json!({
        "type": "phase",
        "phase": "connecting",
        "detail": "Connecting to VM…",
    }));

    if is_cancelled() {
        emit_done(false, true, -1, None);
        return;
    }

    let ip = match resolve_target_ip(disk, ip_override, &in_rx) {
        Ok(Some(ip)) => ip,
        Ok(None) => {
            emit_done(false, true, -1, None);
            return;
        }
        Err(err) => {
            emit_done(false, false, -1, Some(err.to_string()));
            return;
        }
    };

    let key = match ssh::private_key(disk)
        .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))
    {
        Ok(k) => k,
        Err(err) => {
            emit_done(false, false, -1, Some(err.to_string()));
            return;
        }
    };

    // 0. Sync guest UTC clock to host time so `sqv` signature checks don't fail after pause/resume or sleep.
    sync_guest_clock(&key, &ip);

    // 1. Run `apt-get update`
    emit(serde_json::json!({
        "type": "phase",
        "phase": "updating",
        "detail": "Checking for updates…",
    }));
    emit_log("$ sudo apt-get update");

    match run_cancellable_ssh(&key, &ip, CMD_APT_UPDATE, 1, &in_tx, &in_rx, emit_log) {
        Ok(out) if out.cancelled => {
            emit_done(false, true, out.exit_code, None);
            return;
        }
        Ok(out) if out.exit_code != 0 || out.last_error_line.is_some() => {
            let exit_code = if out.exit_code != 0 { out.exit_code } else { 1 };
            let msg = out
                .last_error_line
                .unwrap_or_else(|| format!("Checking for updates failed (exit code {}).", exit_code));
            emit_done(false, false, exit_code, Some(msg));
            return;
        }
        Err(err) => {
            emit_done(false, false, -1, Some(err.to_string()));
            return;
        }
        Ok(_) => {}
    }

    if is_cancelled() {
        emit_done(false, true, -1, None);
        return;
    }

    // 2. Inspect upgradable packages before upgrading
    let before_packages = query_upgradable_packages(&key, &ip).unwrap_or_default();
    if before_packages.is_empty() {
        emit_log("All packages are up to date.");
        emit(serde_json::json!({
            "type": "updated",
            "packages": [],
        }));
        emit_done(true, false, 0, None);
        return;
    }

    // 3. Run `apt-get upgrade --with-new-pkgs -y`
    let count = before_packages.len();
    emit(serde_json::json!({
        "type": "phase",
        "phase": "upgrading",
        "detail": format!(
            "Upgrading {} {}…",
            count,
            if count == 1 { "package" } else { "packages" }
        ),
    }));
    emit_log("$ sudo apt-get upgrade --with-new-pkgs -y");

    match run_cancellable_ssh(&key, &ip, CMD_APT_UPGRADE, 2, &in_tx, &in_rx, emit_log) {
        Ok(out) if out.cancelled => {
            emit_done(false, true, out.exit_code, None);
            return;
        }
        Ok(out) if out.exit_code != 0 => {
            let msg = out
                .last_error_line
                .unwrap_or_else(|| format!("Installing updates failed (exit code {}).", out.exit_code));
            emit_done(false, false, out.exit_code, Some(msg));
            return;
        }
        Err(err) => {
            emit_done(false, false, -1, Some(err.to_string()));
            return;
        }
        Ok(_) => {}
    }

    // 4. Compute the exact set of packages that were upgraded
    let after_packages = query_upgradable_packages(&key, &ip).unwrap_or_default();
    let updated_packages = diff_updated_packages(&before_packages, &after_packages);

    emit(serde_json::json!({
        "type": "updated",
        "packages": updated_packages,
    }));
    emit_done(true, false, 0, None);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn commands_are_noninteractive() {
        assert!(CMD_APT_UPDATE.contains("DEBIAN_FRONTEND=noninteractive apt-get update"));
        assert!(CMD_APT_UPDATE.contains("APT::Update::Error-Mode=any"));
        assert!(CMD_APT_UPGRADE.contains("apt-get upgrade --with-new-pkgs -y"));
        assert!(CMD_APT_UPGRADE.contains("--force-confold"));
    }

    #[test]
    fn clock_sync_command_uses_utc_epoch() {
        assert_eq!(
            clock_sync_command(1_797_000_000),
            "sudo date -u -s '@1797000000' >/dev/null 2>&1 || true"
        );
    }

    #[test]
    fn parse_upgradable_packages_sample() {
        let sample = "\
WARNING: apt does not have a stable CLI interface. Use with caution in scripts.

Listing...
curl/stable-security 8.14.1-2+deb13u1 arm64 [upgradable from: 8.14.1-2]
libssl3t64/stable-security 3.5.1-1+deb13u1 arm64 [upgradable from: 3.5.0-2]
tzdata/stable-updates 2025b-0+deb13u1 all [upgradable from: 2025a-1]
";
        let parsed = parse_upgradable_output(sample);
        assert_eq!(parsed.len(), 3);
        assert_eq!(
            parsed[0],
            UpgradablePackage {
                name: "curl".into(),
                new_version: "8.14.1-2+deb13u1".into(),
                arch: "arm64".into(),
                current_version: "8.14.1-2".into(),
            }
        );
        assert_eq!(parsed[2].name, "tzdata");
        assert_eq!(parsed[2].arch, "all");
        assert_eq!(parsed[2].current_version, "2025a-1");
    }

    #[test]
    fn diff_updated_packages_excludes_still_pending() {
        let before = vec![
            UpgradablePackage {
                name: "curl".into(),
                new_version: "8.14.1-2+deb13u1".into(),
                arch: "arm64".into(),
                current_version: "8.14.1-2".into(),
            },
            UpgradablePackage {
                name: "linux-image-arm64".into(),
                new_version: "6.12.10-1".into(),
                arch: "arm64".into(),
                current_version: "6.12.9-1".into(),
            },
        ];
        let after = vec![before[1].clone()];
        let updated = diff_updated_packages(&before, &after);
        assert_eq!(updated.len(), 1);
        assert_eq!(updated[0].name, "curl");
    }

    #[test]
    fn parse_upgradable_empty() {
        let sample = "Listing...\n";
        assert!(parse_upgradable_output(sample).is_empty());
    }

    #[test]
    fn wait_for_ssh_honors_cancel_immediately() {
        let (tx, rx) = std::sync::mpsc::channel();
        tx.send(AptInput::Cancel).unwrap();
        let tmp = std::env::temp_dir().join("vmm-apt-cancel-test.raw");
        let res = wait_for_ssh_cancellable(&tmp, Duration::from_secs(30), &rx).unwrap();
        assert_eq!(res, None);
    }
}
