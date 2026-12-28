//! Non-interactive SSH command execution, background process management, file transfer,
//! and localhost port forwarding built on `ssh::isolated_ssh_command`.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde::Serialize;

use crate::ssh::{self, shell_quote, target_user_host};

const MAX_OUTPUT_BYTES: usize = 64 * 1024;
const DEFAULT_TIMEOUT_MS: u64 = 120_000;
const MAX_TIMEOUT_MS: u64 = 600_000;

#[derive(Debug, Serialize)]
pub struct ExecResult {
    pub ip: String,
    #[serde(rename = "exitCode")]
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    #[serde(rename = "durationMs")]
    pub duration_ms: u64,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub truncated: bool,
    #[serde(rename = "timedOut", skip_serializing_if = "std::ops::Not::not")]
    pub timed_out: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
    #[serde(rename = "logPath", skip_serializing_if = "Option::is_none")]
    pub log_path: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct TunnelEntry {
    pub vm: String,
    pub ip: String,
    #[serde(rename = "hostPort")]
    pub host_port: u16,
    #[serde(rename = "guestPort")]
    pub guest_port: u16,
    pub url: String,
}

struct ManagedTunnel {
    entry: TunnelEntry,
    child: Child,
}

#[derive(Default)]
pub struct TunnelManager {
    active: Vec<ManagedTunnel>,
}

impl Drop for TunnelManager {
    fn drop(&mut self) {
        for item in &mut self.active {
            let _ = item.child.kill();
            let _ = item.child.wait();
        }
    }
}

impl TunnelManager {
    pub fn prune(&mut self) {
        self.active.retain_mut(|item| {
            matches!(item.child.try_wait(), Ok(None))
        });
    }

    pub fn list(&mut self, vm_filter: Option<&str>) -> Vec<TunnelEntry> {
        self.prune();
        self.active
            .iter()
            .filter(|t| vm_filter.is_none_or(|f| t.entry.vm == f))
            .map(|t| t.entry.clone())
            .collect()
    }

    pub fn close(&mut self, vm: &str, guest_port: Option<u16>, host_port: Option<u16>) -> usize {
        self.prune();
        let mut removed = 0usize;
        let mut kept = Vec::with_capacity(self.active.len());
        for mut item in self.active.drain(..) {
            let matches_vm = item.entry.vm == vm;
            let matches_guest = guest_port.is_none_or(|p| item.entry.guest_port == p);
            let matches_host = host_port.is_none_or(|p| item.entry.host_port == p);
            if matches_vm && matches_guest && matches_host {
                let _ = item.child.kill();
                let _ = item.child.wait();
                removed += 1;
            } else {
                kept.push(item);
            }
        }
        self.active = kept;
        removed
    }

    pub fn open(
        &mut self,
        vm_key: &str,
        disk: &Path,
        guest_port: u16,
        requested_host_port: Option<u16>,
    ) -> Result<TunnelEntry> {
        if guest_port == 0 {
            bail!("guestPort must be between 1 and 65535");
        }
        self.prune();
        if let Some(existing) = self.active.iter().find(|t| {
            t.entry.vm == vm_key
                && t.entry.guest_port == guest_port
                && requested_host_port.is_none_or(|hp| t.entry.host_port == hp)
        }) {
            return Ok(existing.entry.clone());
        }
        let mut ip = wait_for_ssh(disk, Duration::from_secs(30))?;
        let key = ssh::private_key(disk)
            .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
        let host_port = match requested_host_port {
            Some(0) | None => crate::ports::choose_free_host_port(&[], 0)?,
            Some(p) => {
                crate::ports::ensure_host_port_available(p)?;
                p
            }
        };

        let child = match spawn_tunnel_once(Some(disk), true, &key, &ip, host_port, guest_port) {
            Ok(child) => child,
            Err(vsock_err) if ssh::has_vsock_ssh(disk) => {
                let fallback_ip = (ip != "127.0.0.1")
                    .then(|| ip.clone())
                    .or_else(|| ssh::leased_ip(disk).filter(|lan| lan != "127.0.0.1"));
                match fallback_ip {
                    Some(lan_ip) => {
                        let c = spawn_tunnel_once(None, false, &key, &lan_ip, host_port, guest_port)?;
                        ip = lan_ip;
                        c
                    }
                    None => return Err(vsock_err),
                }
            }
            Err(err) => return Err(err),
        };

        let entry = TunnelEntry {
            vm: vm_key.to_string(),
            ip,
            host_port,
            guest_port,
            url: format!("http://127.0.0.1:{host_port}"),
        };
        self.active.push(ManagedTunnel {
            entry: entry.clone(),
            child,
        });
        Ok(entry)
    }
}

fn spawn_tunnel_once(
    disk: Option<&Path>,
    allow_vsock: bool,
    key: &Path,
    ip: &str,
    host_port: u16,
    guest_port: u16,
) -> Result<Child> {
    let mut cmd =
        ssh::isolated_ssh_command_for_disk_mode(disk, allow_vsock, key, ssh::ssh_port(), 8);
    let forward_spec = format!("127.0.0.1:{host_port}:127.0.0.1:{guest_port}");
    cmd.args([
        "-N",
        "-o",
        "ExitOnForwardFailure=yes",
        "-o",
        "ServerAliveInterval=15",
        "-o",
        "ServerAliveCountMax=3",
        "-L",
        &forward_spec,
        "--",
        &target_user_host(ip),
    ])
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .map_err(|err| anyhow!("failed to start SSH port forward: {err}"))?;
    // Drain stderr for the tunnel's whole life: an unread pipe fills with `channel N: open
    // failed` lines and then blocks `ssh`, freezing the forward.
    let stderr = child.stderr.take().map(|r| read_capped(r, 4096));

    let deadline = Instant::now() + Duration::from_secs(6);
    while Instant::now() < deadline {
        if let Some(status) = child.try_wait()? {
            let (err_buf, _) = stderr.and_then(|h| h.join().ok()).unwrap_or_default();
            let err_text = String::from_utf8_lossy(&err_buf);
            let detail = err_text.trim();
            bail!(
                "SSH port forward exited ({status}){}",
                if detail.is_empty() {
                    String::new()
                } else {
                    format!(": {detail}")
                }
            );
        }
        if TcpStream::connect_timeout(
            &std::net::SocketAddr::from(([127, 0, 0, 1], host_port)),
            Duration::from_millis(80),
        )
        .is_ok()
        {
            break;
        }
        thread::sleep(Duration::from_millis(80));
    }
    Ok(child)
}

/// Wait until the guest resolves an IPv4 address with verified SSH authentication.
pub fn wait_for_ssh(disk: &Path, timeout: Duration) -> Result<String> {
    if crate::pause::is_paused(disk) {
        bail!("virtual machine is paused; resume it first");
    }
    let deadline = Instant::now() + timeout;
    let mut last_ip: Option<String> = None;
    loop {
        if let Some(addr) = ssh::discover_ip(disk) {
            if addr.ready {
                return Ok(addr.ip);
            }
            last_ip = Some(addr.ip);
        }
        if Instant::now() >= deadline {
            if let Some(ip) = last_ip {
                bail!(
                    "virtual machine SSH at {ip} is not ready yet (sshd may still be starting or refusing connections; inspect via virtual_machine_console)"
                );
            }
            bail!("virtual machine SSH is not ready yet (make sure the machine is started)");
        }
        thread::sleep(Duration::from_millis(500));
    }
}

/// Wait until SSH authenticates AND first-boot `cloud-init` / online LVM+ext4 root expansion
/// has settled so newly cold-booted VMs never race package installs against `growpart`/`lvextend`
/// or `runcmd`'s `sshd` reload.
pub fn wait_for_boot_ready(disk: &Path, timeout: Duration) -> Result<String> {
    let deadline = Instant::now() + timeout;
    let mut ip = wait_for_ssh(disk, timeout)?;
    if std::env::var_os("VMM_SSH_PORT").is_some() {
        return Ok(ip);
    }
    let Some(key) = ssh::private_key(disk) else {
        return Ok(ip);
    };
    const SETTLE_SCRIPT: &str = "sh -c 'if command -v cloud-init >/dev/null 2>&1; then timeout 30 cloud-init status --wait >/dev/null 2>&1 || true; fi; if command -v pgrep >/dev/null 2>&1; then while pgrep -x \"growpart|pvresize|lvextend|resize2fs\" >/dev/null 2>&1; do sleep 0.2; done; fi; sync'";
    loop {
        let now = Instant::now();
        if now >= deadline {
            return Ok(ip);
        }
        let step_budget = (deadline - now)
            .min(Duration::from_secs(35))
            .max(Duration::from_secs(3));
        if let Ok(raw) = run_ssh_raw(disk, &key, &ip, SETTLE_SCRIPT, None, step_budget) {
            if raw.exit_code == 0 && !raw.timed_out {
                return Ok(ip);
            }
        }
        if Instant::now() >= deadline {
            return Ok(ip);
        }
        thread::sleep(Duration::from_millis(300));
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            return Ok(ip);
        }
        if let Ok(next_ip) = wait_for_ssh(disk, rem) {
            ip = next_ip;
        }
    }
}

fn build_remote_script(
    command: &str,
    cwd: Option<&str>,
    env: Option<&BTreeMap<String, String>>,
) -> Result<String> {
    let mut prefix = String::new();
    if let Some(vars) = env {
        for (k, v) in vars {
            if k.is_empty()
                || !k
                    .bytes()
                    .enumerate()
                    .all(|(i, b)| b == b'_' || b.is_ascii_alphabetic() || (i > 0 && b.is_ascii_digit()))
            {
                bail!("invalid environment variable name: {k}");
            }
            prefix.push_str(&format!("export {k}={}; ", shell_quote(v)));
        }
    }
    if let Some(dir) = cwd.map(str::trim).filter(|s| !s.is_empty()) {
        prefix.push_str(&format!("cd -- {} && ", shell_quote(dir)));
    }
    Ok(format!("{prefix}{command}"))
}

pub fn exec_command(
    disk: &Path,
    command: &str,
    cwd: Option<&str>,
    env: Option<&BTreeMap<String, String>>,
    stdin_data: Option<&str>,
    timeout_ms: Option<u64>,
    background: bool,
) -> Result<ExecResult> {
    if command.trim().is_empty() {
        bail!("command cannot be empty");
    }
    let ip = wait_for_ssh(disk, Duration::from_secs(45))?;
    let key = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
    let inner = build_remote_script(command, cwd, env)?;

    if background {
        let stamp = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis();
        let log_path = format!("/tmp/vmm-bg-{stamp}.log");
        let bg_script = format!(
            "nohup sh -c {} </dev/null >{} 2>&1 & echo $!",
            shell_quote(&inner),
            shell_quote(&log_path)
        );
        let started = Instant::now();
        let out = run_ssh_raw(disk, &key, &ip, &bg_script, None, Duration::from_secs(15))?;
        if out.exit_code != 0 {
            bail!(
                "failed to start background process (exit {}): {}",
                out.exit_code,
                out.stderr.trim()
            );
        }
        let pid: u32 = out
            .stdout
            .trim()
            .lines()
            .last()
            .unwrap_or("")
            .trim()
            .parse()
            .map_err(|_| anyhow!("did not receive a valid PID from guest: {:?}", out.stdout))?;
        return Ok(ExecResult {
            ip,
            exit_code: 0,
            stdout: out.stdout.trim().to_string(),
            stderr: String::new(),
            duration_ms: started.elapsed().as_millis() as u64,
            truncated: false,
            timed_out: false,
            pid: Some(pid),
            log_path: Some(log_path),
        });
    }

    let limit_ms = timeout_ms
        .unwrap_or(DEFAULT_TIMEOUT_MS)
        .clamp(500, MAX_TIMEOUT_MS);
    let remote = format!("sh -c {}", shell_quote(&inner));
    let started = Instant::now();
    let raw = run_ssh_raw(
        disk,
        &key,
        &ip,
        &remote,
        stdin_data.map(str::as_bytes),
        Duration::from_millis(limit_ms),
    )?;
    Ok(ExecResult {
        ip,
        exit_code: raw.exit_code,
        stdout: raw.stdout,
        stderr: raw.stderr,
        duration_ms: started.elapsed().as_millis() as u64,
        truncated: raw.truncated,
        timed_out: raw.timed_out,
        pid: None,
        log_path: None,
    })
}

pub fn manage_process(
    disk: &Path,
    action: &str,
    pid: u32,
    log_path: Option<&str>,
    tail_lines: Option<usize>,
) -> Result<serde_json::Value> {
    // `kill 0` signals the whole process group and pids above `i32::MAX` wrap to `kill -1`
    // (every process of the guest user) in some shells.
    if pid == 0 || i32::try_from(pid).is_err() {
        bail!("invalid pid {pid}");
    }
    let ip = wait_for_ssh(disk, Duration::from_secs(20))?;
    let key = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
    let lines = tail_lines.unwrap_or(80).clamp(1, 1000);

    match action {
        "status" => {
            let mut script = format!("if kill -0 {pid} 2>/dev/null; then echo running; else echo exited; fi");
            if let Some(lp) = log_path.filter(|s| !s.is_empty()) {
                script.push_str(&format!(
                    "; echo '---LOG---'; tail -n {lines} -- {} 2>/dev/null || true",
                    shell_quote(lp)
                ));
            }
            let out = run_ssh_raw(
                disk,
                &key,
                &ip,
                &format!("sh -c {}", shell_quote(&script)),
                None,
                Duration::from_secs(15),
            )?;
            let mut parts = out.stdout.splitn(2, "---LOG---\n");
            let state_line = parts.next().unwrap_or("").trim();
            let logs = parts.next().unwrap_or("").to_string();
            Ok(serde_json::json!({
                "pid": pid,
                "running": state_line == "running",
                "logs": logs,
            }))
        }
        "logs" => {
            let lp = log_path
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("logPath is required for action 'logs'"))?;
            let script = format!("tail -n {lines} -- {}", shell_quote(lp));
            let out = run_ssh_raw(disk, &key, &ip, &script, None, Duration::from_secs(15))?;
            if out.exit_code != 0 {
                bail!("could not read log {}: {}", lp, out.stderr.trim());
            }
            Ok(serde_json::json!({
                "pid": pid,
                "logPath": lp,
                "logs": out.stdout,
                "truncated": out.truncated,
            }))
        }
        "kill" => {
            let script = format!(
                "kill -TERM {pid} 2>/dev/null || true; sleep 0.2; kill -0 {pid} 2>/dev/null && kill -KILL {pid} 2>/dev/null || true"
            );
            let _ = run_ssh_raw(
                disk,
                &key,
                &ip,
                &format!("sh -c {}", shell_quote(&script)),
                None,
                Duration::from_secs(10),
            )?;
            Ok(serde_json::json!({
                "pid": pid,
                "killed": true,
            }))
        }
        other => bail!("unsupported process action '{other}' (use 'status', 'logs', or 'kill')"),
    }
}

pub fn file_operation(
    disk: &Path,
    action: &str,
    guest_path: &str,
    host_path: Option<&str>,
    content: Option<&str>,
) -> Result<serde_json::Value> {
    let gp = guest_path.trim();
    if gp.is_empty() {
        bail!("guestPath is required");
    }
    let ip = wait_for_ssh(disk, Duration::from_secs(30))?;
    let key = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;

    match action {
        "read" => {
            let cmd = format!("cat -- {}", shell_quote(gp));
            let out = run_ssh_raw(disk, &key, &ip, &cmd, None, Duration::from_secs(30))?;
            if out.exit_code != 0 {
                bail!("cannot read {}: {}", gp, out.stderr.trim());
            }
            Ok(serde_json::json!({
                "guestPath": gp,
                "content": out.stdout,
                "truncated": out.truncated,
            }))
        }
        "write" => {
            let body = content.ok_or_else(|| anyhow!("content is required for 'write'"))?;
            let script = format!(
                "target={q}; mkdir -p -- \"$(dirname -- \"$target\")\" && tmp=\"$target.vmm.$$\" && cat > \"$tmp\" && mv -f -- \"$tmp\" \"$target\"",
                q = shell_quote(gp)
            );
            let out = run_ssh_raw(
                disk,
                &key,
                &ip,
                &format!("sh -ceu {}", shell_quote(&script)),
                Some(body.as_bytes()),
                Duration::from_secs(30),
            )?;
            if out.exit_code != 0 {
                bail!("cannot write {}: {}", gp, out.stderr.trim());
            }
            Ok(serde_json::json!({
                "guestPath": gp,
                "bytesWritten": body.len(),
            }))
        }
        "upload" => {
            let hp_raw = host_path
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("hostPath is required for 'upload'"))?;
            let hp = Path::new(hp_raw);
            if !hp.exists() {
                bail!("hostPath does not exist: {hp_raw}");
            }
            if hp.is_dir() {
                upload_dir(disk, &key, &ip, hp, gp)?;
            } else {
                upload_file(disk, &key, &ip, hp, gp)?;
            }
            Ok(serde_json::json!({
                "uploaded": true,
                "hostPath": hp_raw,
                "guestPath": gp,
            }))
        }
        "download" => {
            let hp_raw = host_path
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("hostPath is required for 'download'"))?;
            let hp = Path::new(hp_raw);
            download_path(disk, &key, &ip, gp, hp)?;
            Ok(serde_json::json!({
                "downloaded": true,
                "guestPath": gp,
                "hostPath": hp_raw,
            }))
        }
        other => bail!(
            "unsupported file action '{other}' (use 'read', 'write', 'write_batch', 'edit', 'list', 'upload', or 'download')"
        ),
    }
}

/// Extended file operation dispatcher supporting in-VM development actions (`edit`, `write_batch`,
/// `list`) in addition to `read`, `write`, `upload`, and `download`, so AI coding agents can write
/// and refactor entire projects directly on guest `ext4` without touching the Mac host filesystem.
pub fn file_operation_ext(
    disk: &Path,
    action: &str,
    args: &serde_json::Value,
) -> Result<serde_json::Value> {
    let guest_path = args
        .get("guestPath")
        .or_else(|| args.get("guest_path"))
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    let host_path = args
        .get("hostPath")
        .or_else(|| args.get("host_path"))
        .and_then(serde_json::Value::as_str);
    let content = args.get("content").and_then(serde_json::Value::as_str);

    match action {
        "read" | "write" | "upload" | "download" => {
            file_operation(disk, action, guest_path, host_path, content)
        }
        "edit" => {
            let gp = guest_path.trim();
            if gp.is_empty() {
                bail!("guestPath is required for 'edit'");
            }
            let mut pairs: Vec<serde_json::Value> = Vec::new();
            if let Some(arr) = args.get("edits").and_then(serde_json::Value::as_array) {
                if arr.is_empty() {
                    bail!("'edits' array must not be empty");
                }
                for item in arr {
                    let t = item
                        .get("target")
                        .and_then(serde_json::Value::as_str)
                        .ok_or_else(|| anyhow!("each item in 'edits' requires a 'target' string"))?;
                    if t.is_empty() {
                        bail!("'target' in 'edits' must not be empty");
                    }
                    let r = item
                        .get("replacement")
                        .and_then(serde_json::Value::as_str)
                        .ok_or_else(|| {
                            anyhow!("each item in 'edits' requires a 'replacement' string")
                        })?;
                    pairs.push(serde_json::json!({ "target": t, "replacement": r }));
                }
            } else {
                let t = args
                    .get("target")
                    .and_then(serde_json::Value::as_str)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| {
                        anyhow!("'target' (non-empty string) or 'edits' array is required for 'edit'")
                    })?;
                let r = args
                    .get("replacement")
                    .and_then(serde_json::Value::as_str)
                    .ok_or_else(|| anyhow!("'replacement' string is required for 'edit'"))?;
                pairs.push(serde_json::json!({ "target": t, "replacement": r }));
            }

            let ip = wait_for_ssh(disk, Duration::from_secs(30))?;
            let key = ssh::private_key(disk)
                .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
            let payload = serde_json::to_vec(&serde_json::json!({
                "guestPath": gp,
                "edits": pairs,
            }))?;
            let py = r#"
import json, os, stat, sys
req = json.load(sys.stdin)
p = req["guestPath"]
if not os.path.isfile(p):
    sys.stderr.write(f"file does not exist: {p}\n")
    sys.exit(2)
with open(p, "r", encoding="utf-8") as f:
    src = f.read()
missing = [i for i, e in enumerate(req["edits"]) if e["target"] not in src]
if missing:
    sys.stderr.write(f"edit target not found at indices {missing} in {p}\n")
    sys.exit(3)
out = src
count = 0
for e in req["edits"]:
    c = out.count(e["target"])
    out = out.replace(e["target"], e["replacement"])
    count += c
st = os.stat(p)
tmp = f"{p}.vmm.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(out)
os.chmod(tmp, stat.S_IMODE(st.st_mode))
os.replace(tmp, p)
print(json.dumps({"guestPath": p, "replacementsApplied": count, "bytesWritten": len(out.encode("utf-8"))}))
"#;
            let cmd = format!("python3 -c {}", shell_quote(py));
            let out = run_ssh_raw(disk, &key, &ip, &cmd, Some(&payload), Duration::from_secs(30))?;
            if out.exit_code != 0 {
                bail!("cannot edit {}: {}", gp, out.stderr.trim());
            }
            serde_json::from_str(out.stdout.trim())
                .map_err(|e| anyhow!("invalid edit response from guest: {e}"))
        }
        "write_batch" => {
            let arr = args
                .get("files")
                .and_then(serde_json::Value::as_array)
                .filter(|a| !a.is_empty())
                .ok_or_else(|| {
                    anyhow!("non-empty 'files' array ([{{guestPath, content}}]) is required for 'write_batch'")
                })?;
            if arr.len() > 200 {
                bail!("'files' batch size cannot exceed 200 files per call");
            }
            let mut normalized = Vec::with_capacity(arr.len());
            for item in arr {
                let p = item
                    .get("guestPath")
                    .or_else(|| item.get("guest_path"))
                    .and_then(serde_json::Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| anyhow!("each item in 'files' requires a non-empty 'guestPath'"))?;
                let c = item
                    .get("content")
                    .and_then(serde_json::Value::as_str)
                    .ok_or_else(|| anyhow!("each item in 'files' requires a UTF-8 'content' string"))?;
                normalized.push(serde_json::json!({ "guestPath": p, "content": c }));
            }

            let ip = wait_for_ssh(disk, Duration::from_secs(30))?;
            let key = ssh::private_key(disk)
                .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
            let payload = serde_json::to_vec(&serde_json::json!({ "files": normalized }))?;
            let py = r#"
import json, os, sys
req = json.load(sys.stdin)
written = []
total = 0
for item in req["files"]:
    p = item["guestPath"]
    d = os.path.dirname(p)
    if d:
        os.makedirs(d, exist_ok=True)
    data = item["content"].encode("utf-8")
    tmp = f"{p}.vmm.{os.getpid()}"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, p)
    written.append(p)
    total += len(data)
print(json.dumps({"filesWritten": len(written), "totalBytesWritten": total, "paths": written}))
"#;
            let cmd = format!("python3 -c {}", shell_quote(py));
            let out = run_ssh_raw(disk, &key, &ip, &cmd, Some(&payload), Duration::from_secs(60))?;
            if out.exit_code != 0 {
                bail!("write_batch failed: {}", out.stderr.trim());
            }
            serde_json::from_str(out.stdout.trim())
                .map_err(|e| anyhow!("invalid write_batch response from guest: {e}"))
        }
        "list" => {
            let gp = if guest_path.trim().is_empty() {
                "/home/debian"
            } else {
                guest_path.trim()
            };
            let ip = wait_for_ssh(disk, Duration::from_secs(30))?;
            let key = ssh::private_key(disk)
                .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
            let py = r#"
import json, os, sys
p = sys.argv[1]
if not os.path.exists(p):
    sys.stderr.write(f"path does not exist: {p}\n")
    sys.exit(2)
if not os.path.isdir(p):
    st = os.lstat(p)
    print(json.dumps({"guestPath": p, "entries": [{"name": os.path.basename(p), "type": "file", "size": st.st_size}]}))
    sys.exit(0)
entries = []
for entry in sorted(os.scandir(p), key=lambda e: e.name):
    st = entry.stat(follow_symlinks=False)
    kind = "symlink" if entry.is_symlink() else ("dir" if entry.is_dir(follow_symlinks=False) else "file")
    entries.append({"name": entry.name, "type": kind, "size": st.st_size})
print(json.dumps({"guestPath": p, "entries": entries}))
"#;
            let cmd = format!("python3 -c {} {}", shell_quote(py), shell_quote(gp));
            let out = run_ssh_raw(disk, &key, &ip, &cmd, None, Duration::from_secs(20))?;
            if out.exit_code != 0 {
                bail!("cannot list {}: {}", gp, out.stderr.trim());
            }
            serde_json::from_str(out.stdout.trim())
                .map_err(|e| anyhow!("invalid list response from guest: {e}"))
        }
        other => bail!(
            "unsupported file action '{other}' (use 'read', 'write', 'write_batch', 'edit', 'list', 'upload', or 'download')"
        ),
    }
}

fn upload_file(disk: &Path, key: &Path, ip: &str, host_file: &Path, guest_path: &str) -> Result<()> {
    let local = File::open(host_file)
        .map_err(|err| anyhow!("cannot open {}: {err}", host_file.display()))?;
    let name = host_file
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("uploaded.bin");
    // `name` is host-controlled: single-quote it rather than splicing it into double quotes,
    // where `$(...)` and backticks would run on the guest.
    let script = format!(
        "target={q}; if [ -d \"$target\" ]; then target=\"$target/\"{name}; else mkdir -p -- \"$(dirname -- \"$target\")\"; fi; cat > \"$target\"",
        q = shell_quote(guest_path),
        name = shell_quote(name)
    );
    let mut ssh_cmd = ssh::isolated_ssh_command_for_disk(Some(disk), key, ssh::ssh_port(), 10);
    ssh_cmd
        .args(["--", &target_user_host(ip), &format!("sh -ceu {}", shell_quote(&script))])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    let mut child = ssh_cmd.spawn()?;
    let stdin = child
        .stdin
        .take()
        .ok_or_else(|| anyhow!("ssh stdin is unavailable"))?;
    transfer(local, stdin, &mut [(&mut child, "upload")])
}

fn upload_dir(disk: &Path, key: &Path, ip: &str, host_dir: &Path, guest_dir: &str) -> Result<()> {
    let mut tar = Command::new("tar")
        .arg("-C")
        .arg(host_dir)
        .args(["-cf", "-", "."])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|err| anyhow!("cannot run host tar: {err}"))?;

    let remote = format!(
        "mkdir -p -- {q} && tar -C {q} -xf -",
        q = shell_quote(guest_dir)
    );
    let mut ssh_cmd = ssh::isolated_ssh_command_for_disk(Some(disk), key, ssh::ssh_port(), 10);
    ssh_cmd
        .args(["--", &target_user_host(ip), &format!("sh -ceu {}", shell_quote(&remote))])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    let mut ssh_child = match ssh_cmd.spawn() {
        Ok(child) => child,
        Err(err) => {
            let _ = tar.kill();
            let _ = tar.wait();
            return Err(err.into());
        }
    };
    let pipes = tar.stdout.take().zip(ssh_child.stdin.take());
    let Some((tar_out, ssh_in)) = pipes else {
        bail!("child pipes are unavailable");
    };
    transfer(
        tar_out,
        ssh_in,
        &mut [
            (&mut tar, "local tar"),
            (&mut ssh_child, "guest tar extract"),
        ],
    )
}

fn download_path(disk: &Path, key: &Path, ip: &str, guest_path: &str, host_path: &Path) -> Result<()> {
    let probe = run_ssh_raw(
        disk,
        key,
        ip,
        &format!(
            "if [ -d {q} ]; then echo dir; elif [ -e {q} ]; then echo file; else echo missing; fi",
            q = shell_quote(guest_path)
        ),
        None,
        Duration::from_secs(10),
    )?;
    match probe.stdout.trim() {
        "dir" => {
            fs::create_dir_all(host_path)
                .map_err(|err| anyhow!("cannot create {}: {err}", host_path.display()))?;
            let remote = format!("tar -C {} -cf - .", shell_quote(guest_path));
            let mut ssh_cmd = ssh::isolated_ssh_command_for_disk(Some(disk), key, ssh::ssh_port(), 10);
            ssh_cmd
                .args(["--", &target_user_host(ip), &remote])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            let mut ssh_child = ssh_cmd.spawn()?;
            let mut tar = match Command::new("tar")
                .arg("-C")
                .arg(host_path)
                .args(["-xf", "-"])
                .stdin(Stdio::piped())
                .stdout(Stdio::null())
                .stderr(Stdio::piped())
                .spawn()
            {
                Ok(child) => child,
                Err(err) => {
                    let _ = ssh_child.kill();
                    let _ = ssh_child.wait();
                    return Err(err.into());
                }
            };
            let pipes = ssh_child.stdout.take().zip(tar.stdin.take());
            let Some((ssh_out, tar_in)) = pipes else {
                bail!("child pipes are unavailable");
            };
            transfer(
                ssh_out,
                tar_in,
                &mut [
                    (&mut ssh_child, "guest tar"),
                    (&mut tar, "host tar extract"),
                ],
            )
        }
        "file" => {
            if let Some(parent) = host_path.parent() {
                if !parent.as_os_str().is_empty() {
                    fs::create_dir_all(parent)?;
                }
            }
            let dest = File::create(host_path)
                .map_err(|err| anyhow!("cannot create {}: {err}", host_path.display()))?;
            let mut ssh_cmd = ssh::isolated_ssh_command_for_disk(Some(disk), key, ssh::ssh_port(), 10);
            ssh_cmd
                .args([
                    "--",
                    &target_user_host(ip),
                    &format!("cat -- {}", shell_quote(guest_path)),
                ])
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped());
            let mut child = ssh_cmd.spawn()?;
            let stdout = child
                .stdout
                .take()
                .ok_or_else(|| anyhow!("ssh stdout is unavailable"))?;
            transfer(stdout, dest, &mut [(&mut child, "download")])
        }
        _ => bail!("guestPath does not exist inside virtual machine: {guest_path}"),
    }
}

/// Stream `from` into `to`, then reap every child even if the copy fails (no zombies), and
/// report the first failing child's stderr. Stderr is drained concurrently so a chatty child
/// cannot fill its pipe and deadlock the copy.
fn transfer(
    mut from: impl Read,
    mut to: impl Write,
    children: &mut [(&mut Child, &str)],
) -> Result<()> {
    let stderr: Vec<_> = children
        .iter_mut()
        .map(|(child, _)| child.stderr.take().map(|r| read_capped(r, MAX_OUTPUT_BYTES)))
        .collect();
    let copied = std::io::copy(&mut from, &mut to).and_then(|_| to.flush());
    // Close both ends so the reader sees EOF and the writer gets EPIPE instead of hanging.
    drop(from);
    drop(to);
    let statuses: Vec<_> = children.iter_mut().map(|(child, _)| child.wait()).collect();
    for (((_, label), status), err) in children.iter().zip(statuses).zip(stderr) {
        if !status?.success() {
            let (bytes, _) = err.and_then(|h| h.join().ok()).unwrap_or_default();
            bail!("{label} failed: {}", String::from_utf8_lossy(&bytes).trim());
        }
    }
    copied?;
    Ok(())
}

struct RawOutput {
    exit_code: i32,
    stdout: String,
    stderr: String,
    truncated: bool,
    timed_out: bool,
}

fn read_capped<R: Read + Send + 'static>(mut reader: R, cap: usize) -> thread::JoinHandle<(Vec<u8>, bool)> {
    thread::spawn(move || {
        let mut kept = Vec::new();
        let mut truncated = false;
        let mut buf = [0u8; 4096];
        loop {
            match reader.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    let room = cap.saturating_sub(kept.len());
                    if room > 0 {
                        let take = room.min(n);
                        kept.extend_from_slice(&buf[..take]);
                        if take < n {
                            truncated = true;
                        }
                    } else {
                        truncated = true;
                    }
                }
                Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        (kept, truncated)
    })
}

fn run_ssh_raw(
    disk: &Path,
    key: &Path,
    ip: &str,
    remote_cmd: &str,
    stdin_bytes: Option<&[u8]>,
    timeout: Duration,
) -> Result<RawOutput> {
    let used_vsock = ssh::has_vsock_ssh(disk);
    let out = run_ssh_raw_once(Some(disk), true, key, ip, remote_cmd, stdin_bytes, timeout)?;
    if used_vsock && out.exit_code == 255 && !out.timed_out {
        let fallback_ip = (ip != "127.0.0.1")
            .then(|| ip.to_string())
            .or_else(|| ssh::leased_ip(disk).filter(|lan| lan != "127.0.0.1"));
        if let Some(lan_ip) = fallback_ip {
            return run_ssh_raw_once(None, false, key, &lan_ip, remote_cmd, stdin_bytes, timeout);
        }
    }
    Ok(out)
}

fn run_ssh_raw_once(
    disk: Option<&Path>,
    allow_vsock: bool,
    key: &Path,
    ip: &str,
    remote_cmd: &str,
    stdin_bytes: Option<&[u8]>,
    timeout: Duration,
) -> Result<RawOutput> {
    let mut cmd =
        ssh::isolated_ssh_command_for_disk_mode(disk, allow_vsock, key, ssh::ssh_port(), 8);
    cmd.args(["--", &target_user_host(ip), remote_cmd])
        .stdin(if stdin_bytes.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .map_err(|err| anyhow!("failed to spawn ssh: {err}"))?;

    if let Some(input) = stdin_bytes {
        if let Some(mut stdin) = child.stdin.take() {
            let owned = input.to_vec();
            thread::spawn(move || {
                let _ = stdin.write_all(&owned);
            });
        }
    }

    let out_handle = child.stdout.take().map(|r| read_capped(r, MAX_OUTPUT_BYTES));
    let err_handle = child.stderr.take().map(|r| read_capped(r, MAX_OUTPUT_BYTES));

    let deadline = Instant::now() + timeout;
    let mut timed_out = false;
    let exit_code = loop {
        if let Some(status) = child.try_wait()? {
            break status.code().unwrap_or(-1);
        }
        if Instant::now() >= deadline {
            timed_out = true;
            let _ = child.kill();
            let _ = child.wait();
            break -1;
        }
        thread::sleep(Duration::from_millis(25));
    };

    let (out_bytes, out_trunc) = out_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();
    let (err_bytes, err_trunc) = err_handle
        .and_then(|h| h.join().ok())
        .unwrap_or_default();

    Ok(RawOutput {
        exit_code,
        stdout: String::from_utf8_lossy(&out_bytes).into_owned(),
        stderr: String::from_utf8_lossy(&err_bytes).into_owned(),
        truncated: out_trunc || err_trunc,
        timed_out,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_script_quotes_cwd_and_validates_env_names() -> Result<()> {
        let mut env = BTreeMap::new();
        env.insert("FOO_1".to_string(), "a'b".to_string());
        let built = build_remote_script("cargo test", Some("/home/debian/my app"), Some(&env))?;
        assert_eq!(
            built,
            "export FOO_1='a'\\''b'; cd -- '/home/debian/my app' && cargo test"
        );
        let mut bad = BTreeMap::new();
        bad.insert("BAD-NAME".to_string(), "1".to_string());
        assert!(build_remote_script("true", None, Some(&bad)).is_err());
        Ok(())
    }
}
