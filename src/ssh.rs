//! Host key for the guest, isolated OpenSSH client invocation, launcher generation,
//! and multi-subnet MAC-verified IP/SSH discovery.
//! Discovers the guest IP from macOS `/var/db/dhcpd_leases`, `arp -an` on any subnet,
//! and a parallel TCP port-22 probe across active `bridge*` subnets before running `ssh`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};

use crate::preseed::{AUTHORIZED, USER};

const PRIVATE: &str = "id_ed25519";
const PUBLIC: &str = "id_ed25519.pub";
const PROOF: &str = "ssh-ok";
const LAST_IP: &str = "ip";
const READY_CACHE: &str = "ssh-ready";
const LAUNCHER: &str = "open-ssh.command";
const READY_TTL_SECS: u64 = 20;
const SSH_PORT: u16 = 22;
const DHCP_LEASES: &str = "/var/db/dhcpd_leases";

/// Resolved guest IPv4 address and whether an authenticated SSH session is ready.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuestAddress {
    pub ip: String,
    pub ready: bool,
}

/// Detailed result of one installer SSH verification poll.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProbeOutcome {
    pub verified: bool,
    pub port_open: bool,
    pub ip: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CandidateState {
    Ready,
    OpenNotReady,
    Refused,
    Unreachable,
    WrongGuest,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum GuestSshVerify {
    MatchedMac,
    AuthenticatedNoMac,
    WrongGuest,
    Failed,
}

enum PortConnection {
    Open(TcpStream),
    Refused,
    Unreachable,
}

pub fn support_dir_for_disk(disk: &Path) -> Option<PathBuf> {
    disk.parent()?.parent()?.parent().map(Path::to_path_buf)
}

/// Host private key path beside a snapshot or cloned machine disk.
/// Automatically repairs permissions to `0600` if widened by backup/restore or file copy.
pub fn private_key(disk: &Path) -> Option<PathBuf> {
    let support = support_dir_for_disk(disk)?;
    let key = support.join("ssh").join(PRIVATE);
    let meta = fs::metadata(&key).ok()?;
    if !meta.is_file() {
        return None;
    }
    if meta.permissions().mode() & 0o077 != 0 {
        let _ = fs::set_permissions(&key, fs::Permissions::from_mode(0o600));
    }
    Some(key)
}

/// Self-heal the host SSH keypair if `id_ed25519` exists without `authorized_keys`,
/// or if `ssh/` is completely missing when preparing a VM boot or clone.
pub fn ensure_for_support(support: &Path) -> Result<()> {
    let ssh_dir = support.join("ssh");
    if ssh_dir.join(PRIVATE).is_file() || !ssh_dir.join(AUTHORIZED).is_file() {
        ensure(&ssh_dir)?;
    }
    Ok(())
}

/// Shared hardened `ssh` command builder immune to `~/.ssh/config`, `SSH_AUTH_SOCK`,
/// 1Password/GPG `IdentityAgent`, ControlMaster sockets, and host-key prompts.
pub(crate) fn isolated_ssh_command(private: &Path, port: u16, connect_timeout_secs: u8) -> Command {
    let port_str = port.to_string();
    let timeout_str = format!("ConnectTimeout={}", connect_timeout_secs.max(1));
    let mut cmd = Command::new("ssh");
    cmd.args([
        "-F",
        "/dev/null",
        "-o",
        "BatchMode=yes",
        "-o",
        "IdentitiesOnly=yes",
        "-o",
        "IdentityAgent=none",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "-o",
        "GlobalKnownHostsFile=/dev/null",
        "-o",
        "UpdateHostKeys=no",
        "-o",
        "CheckHostIP=no",
        "-o",
        "ControlMaster=no",
        "-o",
        "ControlPath=none",
        "-o",
        &timeout_str,
        "-o",
        "ConnectionAttempts=1",
        "-o",
        "LogLevel=ERROR",
        "-p",
        &port_str,
        "-i",
    ])
    .arg(private)
    .env_remove("SSH_AUTH_SOCK");
    cmd
}

fn shell_quote(raw: &str) -> String {
    format!("'{}'", raw.replace('\'', "'\\''"))
}

/// Ready-to-run external terminal `ssh` command line, isolated from `~/.ssh/config` and agents.
pub fn client_command(disk: &Path, raw_ip: &str) -> Result<String> {
    let trimmed = raw_ip.trim();
    let ip: IpAddr = trimmed
        .parse()
        .map_err(|_| anyhow!("Invalid guest IP address: {trimmed}"))?;
    let support =
        support_dir_for_disk(disk).ok_or_else(|| anyhow!("guest disk has no support directory"))?;
    let key = private_key(disk).unwrap_or_else(|| support.join("ssh").join(PRIVATE));
    let quoted_key = shell_quote(&key.display().to_string());
    let port = ssh_port();
    let port_arg = if port == SSH_PORT {
        String::new()
    } else {
        format!(" -p {port}")
    };
    let target = match ip {
        IpAddr::V4(v4) => format!("{USER}@{v4}"),
        IpAddr::V6(v6) => format!("{USER}@[{v6}]"),
    };
    Ok(format!(
        "ssh -F /dev/null -i {quoted_key}{port_arg} -o IdentityAgent=none -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -- {target}"
    ))
}

/// Write an executable `.command` launcher script beside `disk` for `Terminal.app`.
pub fn write_launcher(disk: &Path, explicit_ip: Option<&str>) -> Result<(PathBuf, String)> {
    let dir = disk
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no directory"))?;
    if let Some(support) = support_dir_for_disk(disk) {
        let _ = ensure_for_support(&support);
    }
    let resolved_ip = match explicit_ip.map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => {
            let ip: IpAddr = raw
                .parse()
                .map_err(|_| anyhow!("Invalid guest IP address: {raw}"))?;
            let ip_str = ip.to_string();
            if is_conflicting_host(disk, &ip_str) {
                discover_ip(disk)
                    .map(|a| a.ip)
                    .ok_or_else(|| anyhow!("Could not resolve current guest IP address."))?
            } else {
                ip_str
            }
        }
        None => discover_ip(disk)
            .map(|a| a.ip)
            .ok_or_else(|| anyhow!("Could not resolve guest IP address."))?,
    };
    let cmd = client_command(disk, &resolved_ip)?;
    fs::create_dir_all(dir)?;
    let launcher = dir.join(LAUNCHER);
    let body = format!("#!/bin/sh\nunset SSH_AUTH_SOCK\nexec {cmd}\n");
    crate::write_atomic(&launcher, body.as_bytes())?;
    fs::set_permissions(&launcher, fs::Permissions::from_mode(0o700))?;
    Ok((launcher, cmd))
}

/// Clear cached guest IP and SSH-readiness state beside `disk` (used on pause and unpause/stop).
pub fn clear_beside(disk: &Path) {
    let Some(dir) = disk.parent() else {
        return;
    };
    let _ = fs::remove_file(dir.join(LAST_IP));
    let _ = fs::remove_file(dir.join(READY_CACHE));
}

/// True when live `arp -an` OR newest `bootpd` DHCP lease maps `host` to a different VM's MAC.
pub fn is_conflicting_host(disk: &Path, host: &str) -> bool {
    let want_mac = normalize_mac(&mac_string(disk));
    if arp_has_conflict(&read_arp_entries(), host, &want_mac) {
        return true;
    }
    let leases_path = std::env::var("VMM_DHCP_LEASES").unwrap_or_else(|_| DHCP_LEASES.to_string());
    if let Ok(text) = fs::read_to_string(leases_path) {
        if dhcp_ip_owned_by_other(&text, host, &want_mac) {
            return true;
        }
    }
    false
}

/// Instant local MAC-to-IP lookup from DHCP leases and ARP (no network probe).
pub fn leased_ip(disk: &Path) -> Option<String> {
    if crate::pause::is_paused(disk) {
        return None;
    }
    let mac = normalize_mac(&mac_string(disk));
    let arp = read_arp_entries();
    priority_exact_hosts(&mac, &arp).into_iter().next()
}

/// Resolve the guest's IPv4 address by MAC and verify real SSH readiness (`ready: true` only
/// when `ssh` can actually authenticate to this guest, never from a bare TCP SYN/ACK alone).
/// Paused disks never report an address or `ready: true`. On resume after leases age out, wakes
/// `bridge*` ARP tables and verifies guest MAC ownership over `/sys/class/net/*/address`.
pub fn discover_ip(disk: &Path) -> Option<GuestAddress> {
    if crate::pause::is_paused(disk) {
        clear_beside(disk);
        return None;
    }
    let mac = normalize_mac(&mac_string(disk));
    let port = ssh_port();
    let arp_entries = read_arp_entries();
    let mut conflict_ips = collect_arp_conflicts(&arp_entries, &mac);
    let exact_hosts: Vec<String> = priority_exact_hosts(&mac, &arp_entries)
        .into_iter()
        .filter(|ip| !conflict_ips.contains(ip))
        .collect();

    let mut tried = HashSet::new();
    // Hosts that already went through a full `probe_candidate_ssh` this call.
    let mut probed = HashSet::new();
    let mut wrong_guests = HashSet::new();
    let mut open_unready = None;
    let mut refused = None;
    let mut first_valid = None;

    let direct_limit = exact_hosts.len().min(3);
    for host in &exact_hosts[..direct_limit] {
        if !tried.insert(host.clone()) {
            continue;
        }
        probed.insert(host.clone());
        match probe_candidate_ssh(disk, host, port, &mac) {
            CandidateState::Ready => {
                save_ip_beside(disk, host);
                return Some(GuestAddress {
                    ip: host.clone(),
                    ready: true,
                });
            }
            CandidateState::OpenNotReady => {
                first_valid.get_or_insert_with(|| host.clone());
                open_unready.get_or_insert_with(|| host.clone());
            }
            CandidateState::Refused => {
                first_valid.get_or_insert_with(|| host.clone());
                refused.get_or_insert_with(|| host.clone());
            }
            CandidateState::Unreachable => {
                first_valid.get_or_insert_with(|| host.clone());
            }
            CandidateState::WrongGuest => {
                wrong_guests.insert(host.clone());
            }
        }
    }

    if exact_hosts.len() > direct_limit {
        let historic: Vec<String> = exact_hosts[direct_limit..]
            .iter()
            .filter(|h| tried.insert((*h).clone()))
            .cloned()
            .collect();
        for host in open_ssh_hosts(&historic, port, Duration::from_millis(150)) {
            probed.insert(host.clone());
            match probe_candidate_ssh(disk, &host, port, &mac) {
                CandidateState::Ready => {
                    save_ip_beside(disk, &host);
                    return Some(GuestAddress {
                        ip: host,
                        ready: true,
                    });
                }
                CandidateState::OpenNotReady => {
                    first_valid.get_or_insert_with(|| host.clone());
                    open_unready.get_or_insert_with(|| host.clone());
                }
                CandidateState::Refused => {
                    first_valid.get_or_insert_with(|| host.clone());
                    refused.get_or_insert_with(|| host.clone());
                }
                CandidateState::Unreachable => {}
                CandidateState::WrongGuest => {
                    wrong_guests.insert(host);
                }
            }
        }
    }

    let fresh_arp = read_arp_entries();
    conflict_ips.extend(collect_arp_conflicts(&fresh_arp, &mac));
    let open_unready = open_unready.filter(|ip| !arp_has_conflict(&fresh_arp, ip, &mac));
    let refused = refused.filter(|ip| !arp_has_conflict(&fresh_arp, ip, &mac));
    if let Some(ip) = open_unready.or(refused) {
        save_ip_beside(disk, &ip);
        return Some(GuestAddress { ip, ready: false });
    }

    let allow_fallback = std::env::var_os("VMM_DHCP_LEASES").is_none()
        || std::env::var_os("VMM_ARP_FILE").is_some()
        || std::env::var_os("VMM_FALLBACK_HOSTS").is_some();

    if allow_fallback {
        if let Some(saved_ip) = saved_ip_beside(disk) {
            if !conflict_ips.contains(&saved_ip) && tried.insert(saved_ip.clone()) {
                probed.insert(saved_ip.clone());
                match probe_candidate_ssh(disk, &saved_ip, port, &mac) {
                    CandidateState::Ready => {
                        save_ip_beside(disk, &saved_ip);
                        return Some(GuestAddress {
                            ip: saved_ip,
                            ready: true,
                        });
                    }
                    CandidateState::OpenNotReady | CandidateState::Refused => {
                        if !arp_has_conflict(&read_arp_entries(), &saved_ip, &mac) {
                            save_ip_beside(disk, &saved_ip);
                            return Some(GuestAddress {
                                ip: saved_ip,
                                ready: false,
                            });
                        }
                    }
                    CandidateState::Unreachable => {
                        if arp_ips_for_mac_entries(&read_arp_entries(), &mac)
                            .iter()
                            .any(|ip| ip == &saved_ip)
                        {
                            save_ip_beside(disk, &saved_ip);
                            return Some(GuestAddress {
                                ip: saved_ip,
                                ready: false,
                            });
                        }
                    }
                    CandidateState::WrongGuest => {
                        wrong_guests.insert(saved_ip);
                    }
                }
            }
        }

        let host_key = private_key(disk);

        // Resumed VMs may hold a valid IP on `bridge*` with no recent DHCP packet and an empty
        // host ARP entry. A parallel TCP sweep across `bridge*` `/24` subnets populates macOS ARP
        // and locates open SSH ports belonging to `mac`.
        let sweep_candidates: Vec<String> = read_fallback_hosts()
            .into_iter()
            .filter(|h| !conflict_ips.contains(h) && tried.insert(h.clone()))
            .collect();
        let open_hosts = open_ssh_hosts(&sweep_candidates, port, Duration::from_millis(160));

        let mut arp_checked = HashSet::new();
        for arp_ip in arp_ips_for_mac_entries(&read_arp_entries(), &mac) {
            if wrong_guests.contains(&arp_ip) {
                continue;
            }
            arp_checked.insert(arp_ip.clone());
            // Already probed this call and not ready (a ready host returned above): ARP now maps
            // it to this MAC, so report it without paying for a second `ssh` round-trip.
            if probed.contains(&arp_ip) {
                save_ip_beside(disk, &arp_ip);
                return Some(GuestAddress {
                    ip: arp_ip,
                    ready: false,
                });
            }
            match probe_candidate_ssh(disk, &arp_ip, port, &mac) {
                CandidateState::Ready => {
                    save_ip_beside(disk, &arp_ip);
                    return Some(GuestAddress {
                        ip: arp_ip,
                        ready: true,
                    });
                }
                CandidateState::WrongGuest => {}
                CandidateState::OpenNotReady
                | CandidateState::Refused
                | CandidateState::Unreachable => {
                    save_ip_beside(disk, &arp_ip);
                    return Some(GuestAddress {
                        ip: arp_ip,
                        ready: false,
                    });
                }
            }
        }

        if let Some(private) = &host_key {
            for host in open_hosts {
                if arp_checked.contains(&host) {
                    continue;
                }
                if verify_ssh_guest(
                    private,
                    &host,
                    port,
                    &mac,
                    ssh_timeout(Duration::from_secs(3)),
                ) == GuestSshVerify::MatchedMac
                {
                    save_ssh_ready_beside(disk, &host);
                    save_ip_beside(disk, &host);
                    return Some(GuestAddress {
                        ip: host,
                        ready: true,
                    });
                }
            }
        }
    }

    if let Some(ip) = first_valid.filter(|ip| !arp_has_conflict(&read_arp_entries(), ip, &mac)) {
        save_ip_beside(disk, &ip);
        return Some(GuestAddress { ip, ready: false });
    }

    None
}

fn probe_candidate_ssh(disk: &Path, host: &str, port: u16, want_mac: &str) -> CandidateState {
    let stream = match check_port_stream(host, port, Duration::from_millis(250)) {
        PortConnection::Refused => {
            clear_ssh_ready_for_host(disk, host);
            return CandidateState::Refused;
        }
        PortConnection::Unreachable => {
            clear_ssh_ready_for_host(disk, host);
            return CandidateState::Unreachable;
        }
        PortConnection::Open(stream) => stream,
    };

    if ssh_ready_cached(disk, host) {
        let banner_ok = std::env::var_os("VMM_SSH_PORT").is_some()
            || ssh_banner_ok_stream(stream, Duration::from_millis(350));
        if banner_ok {
            return CandidateState::Ready;
        }
        clear_ssh_ready_for_host(disk, host);
        return CandidateState::OpenNotReady;
    }
    drop(stream);

    let Some(private) = private_key(disk) else {
        clear_ssh_ready_for_host(disk, host);
        return CandidateState::OpenNotReady;
    };

    match verify_ssh_guest(
        &private,
        host,
        port,
        want_mac,
        ssh_timeout(Duration::from_secs(4)),
    ) {
        GuestSshVerify::MatchedMac | GuestSshVerify::AuthenticatedNoMac => {
            save_ssh_ready_beside(disk, host);
            CandidateState::Ready
        }
        GuestSshVerify::WrongGuest => {
            clear_ssh_ready_for_host(disk, host);
            CandidateState::WrongGuest
        }
        GuestSshVerify::Failed => {
            clear_ssh_ready_for_host(disk, host);
            CandidateState::OpenNotReady
        }
    }
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn save_ssh_ready_beside(disk: &Path, ip: &str) {
    if !disk.is_file() {
        return;
    }
    let Some(dir) = disk.parent() else {
        return;
    };
    let body = format!("{ip} {}\n", now_unix_secs());
    let _ = crate::write_atomic(&dir.join(READY_CACHE), body.as_bytes());
}

fn clear_ssh_ready_for_host(disk: &Path, host: &str) {
    let Some(dir) = disk.parent() else {
        return;
    };
    let path = dir.join(READY_CACHE);
    let Ok(text) = fs::read_to_string(&path) else {
        return;
    };
    if text.split_whitespace().next() == Some(host) {
        let _ = fs::remove_file(path);
    }
}

fn ssh_ready_cached(disk: &Path, ip: &str) -> bool {
    let Some(dir) = disk.parent() else {
        return false;
    };
    let Ok(text) = fs::read_to_string(dir.join(READY_CACHE)) else {
        return false;
    };
    let mut parts = text.split_whitespace();
    let Some(cached_ip) = parts.next() else {
        return false;
    };
    let Some(ts) = parts.next().and_then(|s| s.parse::<u64>().ok()) else {
        return false;
    };
    cached_ip == ip && now_unix_secs().saturating_sub(ts) <= READY_TTL_SECS
}

fn ssh_banner_ok_stream(mut stream: TcpStream, timeout: Duration) -> bool {
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    let mut buf = [0u8; 64];
    let Ok(n) = stream.read(&mut buf) else {
        return false;
    };
    if n < 4 || !buf[..n].windows(4).any(|w| w == b"SSH-") {
        return false;
    }
    let _ = stream.write_all(b"SSH-2.0-VMM_1.0\r\n");
    true
}

fn ssh_timeout(default: Duration) -> Duration {
    std::env::var("VMM_SSH_TIMEOUT_MS")
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&ms| ms > 0)
        .map(Duration::from_millis)
        .unwrap_or(default)
}

fn run_ssh_command(
    private: &Path,
    host: &str,
    port: u16,
    remote_cmd: &str,
    timeout: Duration,
) -> Option<String> {
    let mut cmd = isolated_ssh_command(private, port, 3);
    cmd.args([
        "-o",
        "ServerAliveInterval=2",
        "-o",
        "ServerAliveCountMax=2",
        "-l",
        USER,
        "--",
        host,
        remote_cmd,
    ])
    .stdin(Stdio::null())
    .stdout(Stdio::piped())
    .stderr(Stdio::null());

    let mut child = cmd.spawn().ok()?;
    let child_stdout = child.stdout.take();
    let (out_tx, out_rx) = mpsc::channel();
    if let Some(mut reader) = child_stdout {
        thread::spawn(move || {
            let mut buf = String::new();
            let _ = reader.read_to_string(&mut buf);
            let _ = out_tx.send(buf);
        });
    }

    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                thread::sleep(Duration::from_millis(20));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };

    if !status.success() {
        return None;
    }

    Some(
        out_rx
            .recv_timeout(Duration::from_millis(200))
            .unwrap_or_default(),
    )
}

fn classify_guest_macs(output: &str, want_mac: &str) -> GuestSshVerify {
    let guest_macs: Vec<String> = output
        .lines()
        .map(str::trim)
        .filter(|line| is_hex_mac(line))
        .map(normalize_mac)
        .filter(|mac| mac != "00:00:00:00:00:00")
        .collect();

    if guest_macs.is_empty() {
        GuestSshVerify::AuthenticatedNoMac
    } else if guest_macs.iter().any(|mac| mac == want_mac) {
        GuestSshVerify::MatchedMac
    } else {
        GuestSshVerify::WrongGuest
    }
}

fn verify_ssh_guest(
    private: &Path,
    host: &str,
    port: u16,
    want_mac: &str,
    timeout: Duration,
) -> GuestSshVerify {
    let Some(output) = run_ssh_command(
        private,
        host,
        port,
        "cat /sys/class/net/*/address 2>/dev/null || true",
        timeout,
    ) else {
        return GuestSshVerify::Failed;
    };
    classify_guest_macs(&output, want_mac)
}

fn verify_ssh_and_sync(
    private: &Path,
    host: &str,
    port: u16,
    want_mac: &str,
    timeout: Duration,
) -> GuestSshVerify {
    let Some(output) = run_ssh_command(
        private,
        host,
        port,
        "sync && (cat /sys/class/net/*/address 2>/dev/null || true)",
        timeout,
    ) else {
        return GuestSshVerify::Failed;
    };
    classify_guest_macs(&output, want_mac)
}

fn save_ip_beside(disk: &Path, ip: &str) {
    if !disk.is_file() {
        return;
    }
    let Some(dir) = disk.parent() else {
        return;
    };
    let dest = dir.join(LAST_IP);
    let body = format!("{ip}\n");
    if fs::read_to_string(&dest).ok().as_deref() != Some(body.as_str()) {
        let _ = crate::write_atomic(&dest, body.as_bytes());
    }
}

fn saved_ip_beside(disk: &Path) -> Option<String> {
    let dir = disk.parent()?;
    if let Ok(text) = fs::read_to_string(dir.join(LAST_IP)) {
        let candidate = text.trim();
        if let Ok(ip) = candidate.parse::<IpAddr>() {
            return Some(ip.to_string());
        }
    }
    recorded_ip(disk)
}

fn collect_arp_conflicts(arp: &[(String, String, bool)], want_mac: &str) -> HashSet<String> {
    arp.iter()
        .filter(|(_, m, _)| !m.is_empty() && m != want_mac)
        .map(|(ip, _, _)| ip.clone())
        .collect()
}

fn arp_has_conflict(arp: &[(String, String, bool)], host: &str, want_mac: &str) -> bool {
    arp.iter()
        .any(|(ip, mac, _)| ip == host && !mac.is_empty() && mac != want_mac)
}

fn arp_ips_for_mac_entries(arp: &[(String, String, bool)], want_mac: &str) -> Vec<String> {
    dedup(
        arp.iter()
            .filter_map(|(host, mac, _)| (mac == want_mac).then_some(host.clone()))
            .collect(),
    )
}

fn read_arp_entries() -> Vec<(String, String, bool)> {
    if let Ok(path) = std::env::var("VMM_ARP_FILE") {
        return fs::read_to_string(path)
            .map(|text| parse_arp(&text))
            .unwrap_or_default();
    }
    if std::env::var_os("VMM_DHCP_LEASES").is_some() {
        return Vec::new();
    }
    parse_arp(&arp_output())
}

fn read_fallback_hosts() -> Vec<String> {
    if let Ok(raw) = std::env::var("VMM_FALLBACK_HOSTS") {
        let hosts: Vec<String> = raw
            .split(',')
            .map(str::trim)
            .filter(|s| s.parse::<IpAddr>().is_ok())
            .map(str::to_string)
            .collect();
        return dedup(hosts);
    }
    if std::env::var_os("VMM_DHCP_LEASES").is_some() {
        return Vec::new();
    }
    fallback_hosts()
}

fn recorded_ip(disk: &Path) -> Option<String> {
    let proof = disk.parent()?.join(PROOF);
    let text = fs::read_to_string(proof).ok()?;
    let candidate = text.split_whitespace().nth(2)?;
    candidate.parse::<IpAddr>().ok().map(|ip| ip.to_string())
}

/// Create the host key once. The public half is what the installer and cloud-init copy.
pub fn ensure(dir: &Path) -> Result<()> {
    fs::create_dir_all(dir).map_err(|err| anyhow!("cannot create {}: {err}", dir.display()))?;
    let private = dir.join(PRIVATE);
    let public = dir.join(PUBLIC);
    if private.is_file() && !public.is_file() {
        let _ = derive_public(&private, &public);
    }
    if !private.is_file() || !public.is_file() {
        generate(&private, &public)?;
    }
    let _ = fs::set_permissions(&private, fs::Permissions::from_mode(0o600));
    let public_line = fs::read_to_string(&public)
        .map_err(|err| anyhow!("cannot read {}: {err}", public.display()))?;
    if public_line.trim().is_empty() {
        bail!("SSH public key is empty");
    }
    let authorized = dir.join(AUTHORIZED);
    if fs::read_to_string(&authorized).ok().as_deref() != Some(public_line.as_str()) {
        crate::write_atomic(&authorized, public_line.as_bytes())?;
    }
    Ok(())
}

/// Short deterministic tag for the current `authorized_keys` so rotating `ssh/id_ed25519`
/// automatically bumps `instance-id` in `cidata.img` on next VM boot.
pub fn authorized_key_tag(support: &Path) -> String {
    let Ok(text) = fs::read_to_string(support.join("ssh").join(AUTHORIZED)) else {
        return "nokey".to_string();
    };
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return "nokey".to_string();
    }
    let mut hash: u32 = 0x811c_9dc5;
    for &b in trimmed.as_bytes() {
        hash ^= u32::from(b);
        hash = hash.wrapping_mul(0x0100_0193);
    }
    format!("{hash:08x}")
}

/// Drop login state while keeping the host keypair intact for existing clones.
pub fn clear_state(dir: &Path) {
    let _ = fs::remove_file(dir.join(PROOF));
}

/// True only after a login with the host key has been recorded.
pub fn logged_in(dir: &Path) -> Result<bool> {
    proof_ok(&dir.join(PROOF))
}

pub fn logged_in_beside(disk: &Path) -> Result<bool> {
    let Some(guest) = disk.parent() else {
        return Ok(false);
    };
    if proof_ok(&guest.join(PROOF))? {
        return Ok(true);
    }
    let Some(support) = guest.parent().and_then(|dir| dir.parent()) else {
        return Ok(false);
    };
    proof_ok(&support.join("ssh").join(PROOF))
}

fn proof_ok(proof: &Path) -> Result<bool> {
    if !proof.is_file() {
        return Ok(false);
    }
    let text = fs::read_to_string(proof).map_err(|err| anyhow!("{}: {err}", proof.display()))?;
    Ok(text.starts_with(USER) && text.contains("ok"))
}

/// Store login proof beside the disk so a later open can tell this disk from a new empty one.
pub fn record_login_beside(disk: &Path) -> Result<()> {
    let Some(guest) = disk.parent() else {
        bail!("guest disk has no directory");
    };
    fs::create_dir_all(guest)?;
    crate::write_atomic(&guest.join(PROOF), format!("{USER} ok\n").as_bytes())
}

/// Own process group so closing Quick start or Shell can terminate child `ssh` cleanly.
pub fn own_group() {
    extern "C" {
        fn setpgid(pid: i32, pgid: i32) -> i32;
    }
    unsafe {
        let _ = setpgid(0, 0);
    }
}

/// Fast, MAC-verified installer SSH check:
/// 1. Exact MAC matches from `/var/db/dhcpd_leases` (newest first) and live `arp -an`,
///    probing extra historic leases in parallel and rejecting any host whose
///    `/sys/class/net/*/address` belongs to another VM.
/// 2. Saved IP and parallel TCP port-22 scan across active `bridge*` `/24` subnets
///    (waking ARP and requiring exact MAC match over SSH with `sync`).
#[cfg(test)]
pub fn probe_disk(disk: &Path) -> Result<bool> {
    Ok(probe_disk_status(disk)?.verified)
}

pub fn probe_disk_status(disk: &Path) -> Result<ProbeOutcome> {
    if logged_in_beside(disk)? {
        return Ok(ProbeOutcome {
            verified: true,
            port_open: true,
            ip: saved_ip_beside(disk),
        });
    }
    if fs::metadata(disk).is_ok_and(|m| m.len() >= crate::preseed::GUEST)
        && !crate::disk::is_installed(disk)
    {
        return Ok(ProbeOutcome::default());
    }
    let Some(guest) = disk.parent() else {
        return Ok(ProbeOutcome::default());
    };
    let Some(support) = support_dir_for_disk(disk) else {
        return Ok(ProbeOutcome::default());
    };
    let Some(private) = private_key(disk) else {
        return Ok(ProbeOutcome::default());
    };
    let dir = support.join("ssh");
    let port = ssh_port();
    let mac = normalize_mac(&mac_string(disk));
    let arp_entries = read_arp_entries();
    let mut conflict_ips = collect_arp_conflicts(&arp_entries, &mac);

    let exact_hosts: Vec<String> = priority_exact_hosts(&mac, &arp_entries)
        .into_iter()
        .filter(|ip| !conflict_ips.contains(ip))
        .collect();

    let mut tried = HashSet::new();
    let mut wrong_guests = HashSet::new();
    let mut exact_busy_hosts = Vec::new();
    let mut verified_hosts = HashSet::new();
    let mut saw_open_ip: Option<String> = None;
    let mut first_exact_ip: Option<String> = None;
    let verify_sync_timeout = ssh_timeout(Duration::from_secs(10));

    let direct_limit = exact_hosts.len().min(3);
    for host in &exact_hosts[..direct_limit] {
        if !tried.insert(host.clone()) {
            continue;
        }
        match check_port_stream(host, port, Duration::from_millis(250)) {
            PortConnection::Open(stream) => {
                // Close the bare probe socket before `ssh` runs; a `_` pattern would keep the
                // match temporary (and an idle pre-auth sshd connection) alive for the whole verify.
                drop(stream);
                verified_hosts.insert(host.clone());
                match verify_ssh_and_sync(&private, host, port, &mac, verify_sync_timeout) {
                    GuestSshVerify::MatchedMac | GuestSshVerify::AuthenticatedNoMac => {
                        save_ip_beside(disk, host);
                        save_ssh_ready_beside(disk, host);
                        record_verified(&guest.join(PROOF), &dir.join(PROOF), host)?;
                        return Ok(ProbeOutcome {
                            verified: true,
                            port_open: true,
                            ip: Some(host.clone()),
                        });
                    }
                    GuestSshVerify::WrongGuest => {
                        wrong_guests.insert(host.clone());
                    }
                    GuestSshVerify::Failed => {
                        saw_open_ip.get_or_insert_with(|| host.clone());
                        first_exact_ip.get_or_insert_with(|| host.clone());
                        exact_busy_hosts.push(host.clone());
                    }
                }
            }
            PortConnection::Refused => {
                first_exact_ip.get_or_insert_with(|| host.clone());
                exact_busy_hosts.push(host.clone());
            }
            PortConnection::Unreachable => {
                first_exact_ip.get_or_insert_with(|| host.clone());
            }
        }
    }

    if exact_hosts.len() > direct_limit {
        let historic: Vec<String> = exact_hosts[direct_limit..]
            .iter()
            .filter(|h| tried.insert((*h).clone()))
            .cloned()
            .collect();
        for host in open_ssh_hosts(&historic, port, Duration::from_millis(150)) {
            verified_hosts.insert(host.clone());
            match verify_ssh_and_sync(&private, &host, port, &mac, verify_sync_timeout) {
                GuestSshVerify::MatchedMac | GuestSshVerify::AuthenticatedNoMac => {
                    save_ip_beside(disk, &host);
                    save_ssh_ready_beside(disk, &host);
                    record_verified(&guest.join(PROOF), &dir.join(PROOF), &host)?;
                    return Ok(ProbeOutcome {
                        verified: true,
                        port_open: true,
                        ip: Some(host),
                    });
                }
                GuestSshVerify::WrongGuest => {
                    wrong_guests.insert(host);
                }
                GuestSshVerify::Failed => {
                    saw_open_ip.get_or_insert_with(|| host.clone());
                    first_exact_ip.get_or_insert_with(|| host.clone());
                    exact_busy_hosts.push(host);
                }
            }
        }
    }

    let fresh_arp = read_arp_entries();
    conflict_ips.extend(collect_arp_conflicts(&fresh_arp, &mac));
    let saw_open_ip = saw_open_ip.filter(|ip| !arp_has_conflict(&fresh_arp, ip, &mac));
    let first_exact_ip = first_exact_ip.filter(|ip| !arp_has_conflict(&fresh_arp, ip, &mac));
    if exact_busy_hosts
        .iter()
        .any(|host| !arp_has_conflict(&fresh_arp, host, &mac))
    {
        return Ok(ProbeOutcome {
            verified: false,
            port_open: saw_open_ip.is_some(),
            ip: saw_open_ip.or(first_exact_ip),
        });
    }
    let mut saw_open_ip = saw_open_ip;

    if let Some(saved_ip) = saved_ip_beside(disk) {
        if !conflict_ips.contains(&saved_ip)
            && tried.insert(saved_ip.clone())
            && port_open(&saved_ip, port, Duration::from_millis(200))
        {
            verified_hosts.insert(saved_ip.clone());
            match verify_ssh_and_sync(&private, &saved_ip, port, &mac, verify_sync_timeout) {
                GuestSshVerify::MatchedMac => {
                    save_ip_beside(disk, &saved_ip);
                    save_ssh_ready_beside(disk, &saved_ip);
                    record_verified(&guest.join(PROOF), &dir.join(PROOF), &saved_ip)?;
                    return Ok(ProbeOutcome {
                        verified: true,
                        port_open: true,
                        ip: Some(saved_ip),
                    });
                }
                GuestSshVerify::WrongGuest => {
                    wrong_guests.insert(saved_ip);
                }
                GuestSshVerify::AuthenticatedNoMac | GuestSshVerify::Failed => {}
            }
        }
    }

    let candidates: Vec<String> = read_fallback_hosts()
        .into_iter()
        .filter(|h| !conflict_ips.contains(h) && tried.insert(h.clone()))
        .collect();
    let open_hosts = open_ssh_hosts(&candidates, port, Duration::from_millis(160));

    let mut arp_checked = HashSet::new();
    for arp_ip in arp_ips_for_mac_entries(&read_arp_entries(), &mac) {
        if wrong_guests.contains(&arp_ip) || verified_hosts.contains(&arp_ip) {
            arp_checked.insert(arp_ip);
            continue;
        }
        arp_checked.insert(arp_ip.clone());
        if port_open(&arp_ip, port, Duration::from_millis(250)) {
            match verify_ssh_and_sync(&private, &arp_ip, port, &mac, verify_sync_timeout) {
                GuestSshVerify::MatchedMac | GuestSshVerify::AuthenticatedNoMac => {
                    save_ip_beside(disk, &arp_ip);
                    save_ssh_ready_beside(disk, &arp_ip);
                    record_verified(&guest.join(PROOF), &dir.join(PROOF), &arp_ip)?;
                    return Ok(ProbeOutcome {
                        verified: true,
                        port_open: true,
                        ip: Some(arp_ip),
                    });
                }
                GuestSshVerify::WrongGuest => {
                    wrong_guests.insert(arp_ip);
                }
                GuestSshVerify::Failed => {
                    saw_open_ip.get_or_insert_with(|| arp_ip.clone());
                }
            }
        }
    }

    for host in open_hosts {
        if arp_checked.contains(&host) {
            continue;
        }
        if verify_ssh_and_sync(&private, &host, port, &mac, verify_sync_timeout)
            == GuestSshVerify::MatchedMac
        {
            save_ip_beside(disk, &host);
            save_ssh_ready_beside(disk, &host);
            record_verified(&guest.join(PROOF), &dir.join(PROOF), &host)?;
            return Ok(ProbeOutcome {
                verified: true,
                port_open: true,
                ip: Some(host),
            });
        }
    }
    Ok(ProbeOutcome {
        verified: false,
        port_open: saw_open_ip.is_some(),
        ip: saw_open_ip.or(first_exact_ip),
    })
}

fn record_verified(beside: &Path, shared: &Path, host: &str) -> Result<bool> {
    let body = format!("{USER} ok {host}\n");
    crate::write_atomic(beside, body.as_bytes())?;
    crate::write_atomic(shared, body.as_bytes())?;
    Ok(true)
}

pub fn mac_from_seed(seed: &[u8]) -> String {
    let mut sum: u16 = 0x564d;
    for byte in seed {
        sum = sum.wrapping_mul(33).wrapping_add(u16::from(*byte));
    }
    format!("02:56:4d:4d:{:02x}:{:02x}", (sum >> 8) as u8, sum as u8)
}

/// Locally administered MAC, stable for this disk across renames, so pause/restore and DHCP leases stay matched.
pub fn mac_string(disk: &Path) -> String {
    if let Some(dir) = disk.parent() {
        let mac_file = dir.join("mac");
        if let Ok(text) = fs::read_to_string(&mac_file) {
            let trimmed = text.trim();
            if is_hex_mac(trimmed) {
                let normalized = normalize_mac(trimmed);
                if normalized.starts_with("02:56:4d:4d:") {
                    return normalized;
                }
            }
        }
        let computed = mac_from_seed(disk.as_os_str().as_bytes());
        if disk.file_name() == Some(std::ffi::OsStr::new("disk.img"))
            && dir.parent().and_then(|p| p.file_name()) == Some(std::ffi::OsStr::new("machines"))
            && disk.is_file()
        {
            let _ = crate::write_atomic(&mac_file, format!("{computed}\n").as_bytes());
        }
        return computed;
    }
    mac_from_seed(disk.as_os_str().as_bytes())
}

/// Exact MAC-matched candidates ordered with the newest non-conflicting DHCP lease first,
/// followed by live ARP entries for `want_mac`, followed by older historic DHCP leases.
fn priority_exact_hosts(want_mac: &str, arp: &[(String, String, bool)]) -> Vec<String> {
    let conflicts: HashSet<&str> = arp
        .iter()
        .filter(|(_, mac, _)| !mac.is_empty() && mac != want_mac)
        .map(|(host, _, _)| host.as_str())
        .collect();
    let leases_path = std::env::var("VMM_DHCP_LEASES").unwrap_or_else(|_| DHCP_LEASES.to_string());
    let dhcp_ips: Vec<String> = fs::read_to_string(leases_path)
        .map(|text| {
            parse_dhcp_leases(&text, want_mac)
                .into_iter()
                .filter(|ip| !conflicts.contains(ip.as_str()))
                .collect()
        })
        .unwrap_or_default();

    let mut exact = Vec::new();
    if let Some(newest) = dhcp_ips.first() {
        exact.push(newest.clone());
    }
    for (host, mac, _) in arp {
        if mac == want_mac {
            exact.push(host.clone());
        }
    }
    exact.extend(dhcp_ips.into_iter().skip(1));
    dedup(exact)
}

fn fallback_hosts() -> Vec<String> {
    let subnets = bridge_subnets(&ifconfig_output());
    let mut hosts = Vec::new();
    for (prefix, host_ip) in subnets {
        for n in 2..=254 {
            let ip = format!("{prefix}.{n}");
            if ip != host_ip {
                hosts.push(ip);
            }
        }
    }
    dedup(hosts)
}

fn dedup(items: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::new();
    items
        .into_iter()
        .filter(|item| seen.insert(item.clone()))
        .collect()
}

struct ParsedLeases {
    latest_owner: HashMap<String, (Option<u64>, usize, String)>,
    entries: Vec<(Option<u64>, usize, String, String)>,
}

fn scan_dhcp_leases(text: &str) -> ParsedLeases {
    let mut latest_owner: HashMap<String, (Option<u64>, usize, String)> = HashMap::new();
    let mut entries = Vec::new();
    for (idx, block) in text.split('{').skip(1).enumerate() {
        let Some(body) = block.split('}').next() else {
            continue;
        };
        let mut ip = None;
        let mut hw_mac = None;
        let mut id_mac = None;
        let mut lease_exp = None;
        for line in body.lines() {
            let Some((key, val)) = line.trim().split_once('=') else {
                continue;
            };
            match key.trim() {
                "ip_address" => {
                    let v = val.trim();
                    if v.parse::<IpAddr>().is_ok() {
                        ip = Some(v.to_string());
                    }
                }
                "hw_address" => hw_mac = lease_mac(val),
                "identifier" => id_mac = lease_mac(val),
                "lease" => lease_exp = parse_lease_hex(val),
                _ => {}
            }
        }
        let Some(owner) = hw_mac.or(id_mac) else {
            continue;
        };
        let Some(ip) = ip else {
            continue;
        };
        let rank = (lease_exp, idx);
        let replace = match latest_owner.get(&ip) {
            Some((prev_exp, prev_idx, _)) => rank >= (*prev_exp, *prev_idx),
            None => true,
        };
        if replace {
            latest_owner.insert(ip.clone(), (lease_exp, idx, owner.clone()));
        }
        entries.push((lease_exp, idx, ip, owner));
    }
    ParsedLeases {
        latest_owner,
        entries,
    }
}

fn dhcp_ip_owned_by_other(text: &str, host: &str, want_mac: &str) -> bool {
    scan_dhcp_leases(text)
        .latest_owner
        .get(host)
        .is_some_and(|(_, _, owner)| owner != want_mac)
}

/// Parse macOS `bootpd` `/var/db/dhcpd_leases` blocks matching `want_mac` (newest first),
/// excluding any IP whose newest lease stanza in `bootpd` was reassigned to a different MAC.
fn parse_dhcp_leases(text: &str, want_mac: &str) -> Vec<String> {
    let parsed = scan_dhcp_leases(text);
    let mut matches: Vec<(Option<u64>, usize, String)> = parsed
        .entries
        .into_iter()
        .filter(|(_, _, ip, owner)| {
            owner == want_mac
                && parsed
                    .latest_owner
                    .get(ip)
                    .is_some_and(|(_, _, latest)| latest == want_mac)
        })
        .map(|(exp, idx, ip, _)| (exp, idx, ip))
        .collect();
    matches.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
    dedup(matches.into_iter().map(|(_, _, ip)| ip).collect())
}

fn parse_lease_hex(val: &str) -> Option<u64> {
    let trimmed = val.trim();
    let hex = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
        .unwrap_or(trimmed);
    u64::from_str_radix(hex, 16).ok()
}

fn is_usable_arp_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let octets = v4.octets();
            !v4.is_multicast()
                && !v4.is_broadcast()
                && !v4.is_unspecified()
                && !v4.is_link_local()
                && (v4 == Ipv4Addr::LOCALHOST || octets[3] != 1)
                && octets[3] != 255
        }
        IpAddr::V6(_) => false,
    }
}

fn parse_arp(text: &str) -> Vec<(String, String, bool)> {
    let mut found = Vec::new();
    for line in text.lines() {
        let Some(open) = line.find('(') else { continue };
        let Some(close) = line[open..].find(')').map(|i| open + i) else {
            continue;
        };
        if open + 1 >= close {
            continue;
        }
        let host = &line[open + 1..close];
        let Ok(ip) = host.parse::<IpAddr>() else {
            continue;
        };
        if !is_usable_arp_ip(ip) {
            continue;
        }
        let on_bridge = line
            .split_whitespace()
            .any(|part| part.starts_with("bridge"));
        let Some(mac) = line
            .split_whitespace()
            .find(|part| is_hex_mac(part))
            .map(normalize_mac)
            .filter(|m| m != "ff:ff:ff:ff:ff:ff" && m != "00:00:00:00:00:00")
        else {
            continue;
        };
        found.push((host.to_string(), mac, on_bridge));
    }
    found
}

fn bridge_subnets(ifconfig: &str) -> Vec<(String, String)> {
    let mut subnets = Vec::new();
    let mut in_bridge = false;
    for line in ifconfig.lines() {
        if !line.starts_with([' ', '\t']) {
            in_bridge = line.starts_with("bridge");
        }
        if !in_bridge {
            continue;
        }
        let mut parts = line.split_whitespace();
        if parts.next() == Some("inet") {
            if let Some(ip) = parts.next() {
                let octets: Vec<&str> = ip.split('.').collect();
                if octets.len() == 4 && ip.parse::<IpAddr>().is_ok() {
                    let prefix = format!("{}.{}.{}", octets[0], octets[1], octets[2]);
                    if !subnets.iter().any(|(p, _)| p == &prefix) {
                        subnets.push((prefix, ip.to_string()));
                    }
                }
            }
        }
    }
    if subnets.is_empty() {
        subnets.push(("192.168.64".to_string(), "192.168.64.1".to_string()));
    }
    subnets
}

fn check_port_stream(host: &str, port: u16, timeout: Duration) -> PortConnection {
    let Ok(ip) = host.parse::<IpAddr>() else {
        return PortConnection::Unreachable;
    };
    match TcpStream::connect_timeout(&SocketAddr::new(ip, port), timeout) {
        Ok(stream) => PortConnection::Open(stream),
        Err(err) if err.kind() == std::io::ErrorKind::ConnectionRefused => PortConnection::Refused,
        Err(_) => PortConnection::Unreachable,
    }
}

fn port_open(host: &str, port: u16, timeout: Duration) -> bool {
    matches!(
        check_port_stream(host, port, timeout),
        PortConnection::Open(_)
    )
}

/// Probe TCP port in parallel batches using scoped threads and channels (no mutexes).
fn open_ssh_hosts(hosts: &[String], port: u16, timeout: Duration) -> Vec<String> {
    let mut open = Vec::new();
    for chunk in hosts.chunks(64) {
        let (tx, rx) = mpsc::channel();
        thread::scope(|scope| {
            for host in chunk {
                let tx = tx.clone();
                scope.spawn(move || {
                    if port_open(host, port, timeout) {
                        let _ = tx.send(host.clone());
                    }
                });
            }
            drop(tx);
            for hit in rx {
                open.push(hit);
            }
        });
    }
    open
}

fn lease_mac(val: &str) -> Option<String> {
    let trimmed = val.trim();
    let (tag, raw) = trimmed.split_once(',').unwrap_or(("", trimmed));
    let parts: Vec<&str> = raw.split(':').collect();
    if parts
        .iter()
        .any(|h| h.is_empty() || h.len() > 2 || !h.bytes().all(|b| b.is_ascii_hexdigit()))
    {
        return None;
    }
    // RFC 4361 DHCPv4 client-id (`ff,<4-byte IAID>:<DUID>`): Linux derives the 4-byte IAID
    // from the last 4 octets of the clone's current MAC (`4d:4d:xx:yy`), whereas the DUID-LLT
    // at the end of a cloned disk still carries the golden snapshot's MAC.
    if tag.eq_ignore_ascii_case("ff") && parts.len() >= 4 {
        let iaid = normalize_mac(&parts[..4].join(":"));
        if iaid.starts_with("4d:4d:") {
            return Some(format!("02:56:{iaid}"));
        }
    }
    if parts.len() < 6 {
        return None;
    }
    Some(normalize_mac(&parts[parts.len() - 6..].join(":")))
}

pub(crate) fn is_hex_mac(part: &str) -> bool {
    part.split(':').count() == 6
        && part.split(':').all(|hex| {
            !hex.is_empty() && hex.len() <= 2 && hex.bytes().all(|b| b.is_ascii_hexdigit())
        })
}

pub(crate) fn normalize_mac(text: &str) -> String {
    text.split(':')
        .map(|part| format!("{:02x}", u8::from_str_radix(part, 16).unwrap_or(0)))
        .collect::<Vec<_>>()
        .join(":")
}

fn arp_output() -> String {
    cmd_output(&["/usr/sbin/arp", "/usr/bin/arp", "arp"], &["-an"])
}

fn ifconfig_output() -> String {
    cmd_output(&["/sbin/ifconfig", "/usr/sbin/ifconfig", "ifconfig"], &[])
}

fn cmd_output(bins: &[&str], args: &[&str]) -> String {
    for bin in bins {
        if let Ok(out) = Command::new(bin)
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()
        {
            return String::from_utf8_lossy(&out.stdout).into_owned();
        }
    }
    String::new()
}

fn derive_public(private: &Path, public: &Path) -> Result<()> {
    let out = Command::new("ssh-keygen")
        .arg("-y")
        .arg("-f")
        .arg(private)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()?;
    if !out.status.success() || out.stdout.is_empty() {
        bail!("ssh-keygen -y failed");
    }
    crate::write_atomic(public, &out.stdout)
}

fn generate(private: &Path, public: &Path) -> Result<()> {
    let _ = fs::remove_file(private);
    let _ = fs::remove_file(public);
    let status = Command::new("ssh-keygen")
        .args(["-q", "-t", "ed25519", "-N", "", "-f"])
        .arg(private)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|err| anyhow!("ssh-keygen: {err}"))?;
    if !status.success() {
        bail!("ssh-keygen failed");
    }
    Ok(())
}

pub fn ssh_port() -> u16 {
    std::env::var("VMM_SSH_PORT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(SSH_PORT)
}

/// Test double. A real guest is not required to prove the snapshot waits for a login.
#[cfg(test)]
pub fn record_login(dir: &Path) -> Result<()> {
    fs::create_dir_all(dir)?;
    crate::write_atomic(&dir.join(PROOF), format!("{USER} ok\n").as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn mac_matches_the_guest_attachment() {
        let disk = Path::new("/tmp/vmm/snapshots/debian/disk.img");
        assert_eq!(mac_string(disk), "02:56:4d:4d:09:35");
    }

    #[test]
    fn dhcp_leases_finds_newest_ip_on_any_vmnet_subnet() {
        let text = "\
{
\tname=debian
\tip_address=192.168.64.4
\thw_address=1,2:56:4d:4d:9:35
}
{
\tname=other
\tip_address=192.168.65.9
\thw_address=1,2:56:4d:4d:aa:bb
}
{
\tname=debian
\tip_address=192.168.65.12
\thw_address=ff,4d:4d:9:35:0:1:0:1:32:a2:65:4b:2:56:4d:4d:9:35
}
";
        assert_eq!(
            parse_dhcp_leases(text, "02:56:4d:4d:09:35"),
            vec!["192.168.65.12".to_string(), "192.168.64.4".to_string()]
        );

        let cloned_duid = "\
{
\tname=clone-1
\tip_address=192.168.64.55
\thw_address=1,2:56:4d:4d:aa:bb
\tidentifier=ff,4d:4d:aa:bb:0:1:0:1:32:a2:65:4b:2:56:4d:4d:9:35
}
{
\tname=unassigned-hostname
\tip_address=192.168.64.102
\thw_address=ff,4d:4d:e5:2c:0:1:0:1:32:9d:26:45:2:56:4d:4d:7e:3c
\tidentifier=ff,4d:4d:e5:2c:0:1:0:1:32:9d:26:45:2:56:4d:4d:7e:3c
\tlease=0x6b130a32
}
";
        assert_eq!(
            parse_dhcp_leases(cloned_duid, "02:56:4d:4d:aa:bb"),
            vec!["192.168.64.55".to_string()]
        );
        assert_eq!(
            parse_dhcp_leases(cloned_duid, "02:56:4d:4d:e5:2c"),
            vec!["192.168.64.102".to_string()]
        );
        assert!(parse_dhcp_leases(cloned_duid, "02:56:4d:4d:09:35").is_empty());
        assert!(parse_dhcp_leases(cloned_duid, "02:56:4d:4d:7e:3c").is_empty());
    }

    #[test]
    fn arp_and_bridge_subnets_support_any_vmnet_range_and_skip_multicast() {
        let arp = "\
? (192.168.65.1) at aa:bb:cc:dd:ee:ff on bridge101
? (192.168.65.7) at 2:56:4d:4d:9:35 on bridge101
? (192.168.65.255) at ff:ff:ff:ff:ff:ff on bridge101
? (224.0.0.251) at 1:0:5e:0:0:fb on bridge101
? (169.254.10.20) at (incomplete) on bridge101
? (10.0.0.2) at 02:56:4d:4d:09:35 on en0
";
        assert_eq!(
            parse_arp(arp),
            vec![
                ("192.168.65.7".into(), "02:56:4d:4d:09:35".into(), true),
                ("10.0.0.2".into(), "02:56:4d:4d:09:35".into(), false),
            ]
        );
        let ifc = "\
lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
\tinet 127.0.0.1 netmask 0xff000000
bridge101: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tinet 192.168.65.1 netmask 0xffffff00 broadcast 192.168.65.255
";
        assert_eq!(
            bridge_subnets(ifc),
            vec![("192.168.65".into(), "192.168.65.1".into())]
        );
    }

    #[test]
    fn parallel_port_scan_finds_listening_port_fast() -> Result<()> {
        let Ok(listener) = TcpListener::bind("127.0.0.1:0") else {
            return Ok(());
        };
        let addr = listener.local_addr()?;
        if matches!(
            TcpStream::connect_timeout(&addr, Duration::from_millis(50)),
            Err(err) if err.kind() == std::io::ErrorKind::PermissionDenied
        ) {
            return Ok(());
        }
        let found = open_ssh_hosts(
            &["127.0.0.1".to_string()],
            addr.port(),
            Duration::from_millis(100),
        );
        assert_eq!(found, vec!["127.0.0.1".to_string()]);
        Ok(())
    }

    #[test]
    fn probe_is_true_only_after_a_recorded_login() -> Result<()> {
        let root = PathBuf::from(format!("/tmp/vmm-ssh-probe-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let disk = root.join("snapshots/debian/disk.img");
        if let Some(parent) = disk.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&disk, b"disk")?;
        assert!(!probe_disk(&disk)?);
        record_login(&root.join("ssh"))?;
        assert!(probe_disk(&disk)?);
        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    fn private_key_repairs_permissions_and_builds_isolated_client_command() -> Result<()> {
        let root = PathBuf::from(format!("/tmp/vmm-ssh-key-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let disk = root.join("machines/vm's 1/disk.img");
        if let Some(parent) = disk.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&disk, b"disk")?;
        assert!(private_key(&disk).is_none());
        fs::create_dir_all(root.join("ssh"))?;
        let key = root.join("ssh").join(PRIVATE);
        fs::write(&key, b"key")?;
        fs::set_permissions(&key, fs::Permissions::from_mode(0o644))?;

        assert_eq!(private_key(&disk), Some(key.clone()));
        assert_eq!(fs::metadata(&key)?.permissions().mode() & 0o777, 0o600);

        let cmd = client_command(&disk, "192.0.2.10")?;
        assert!(cmd.contains("-F /dev/null"));
        assert!(cmd.contains("-o IdentityAgent=none"));
        assert!(cmd.contains("-o IdentitiesOnly=yes"));
        assert!(cmd.ends_with("-- debian@192.0.2.10"));
        assert!(client_command(&disk, "-oProxyCommand=evil").is_err());

        let (launcher, _) = write_launcher(&disk, Some("192.0.2.10"))?;
        assert!(launcher.is_file());
        assert_eq!(fs::metadata(&launcher)?.permissions().mode() & 0o777, 0o700);
        let script = fs::read_to_string(&launcher)?;
        assert!(script.contains("unset SSH_AUTH_SOCK"));
        assert!(script.contains("exec ssh -F /dev/null"));

        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    fn dhcp_reassigned_ip_and_paused_disk_never_report_stale_ssh_ready() -> Result<()> {
        let reassigned = "\
{
\tname=paused-vm
\tip_address=192.168.64.2
\thw_address=1,2:56:4d:4d:11:22
\tlease=0x6b130100
}
{
\tname=running-vm
\tip_address=192.168.64.2
\thw_address=1,2:56:4d:4d:33:44
\tlease=0x6b130900
}
";
        assert!(parse_dhcp_leases(reassigned, "02:56:4d:4d:11:22").is_empty());
        assert!(dhcp_ip_owned_by_other(
            reassigned,
            "192.168.64.2",
            "02:56:4d:4d:11:22"
        ));
        assert!(!dhcp_ip_owned_by_other(
            reassigned,
            "192.168.64.2",
            "02:56:4d:4d:33:44"
        ));
        assert_eq!(
            parse_dhcp_leases(reassigned, "02:56:4d:4d:33:44"),
            vec!["192.168.64.2".to_string()]
        );

        let root = PathBuf::from(format!("/tmp/vmm-ssh-paused-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let vm_dir = root.join("machines/vm-paused");
        fs::create_dir_all(&vm_dir)?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"disk")?;
        save_ip_beside(&disk, "192.168.64.9");
        save_ssh_ready_beside(&disk, "192.168.64.9");
        assert!(ssh_ready_cached(&disk, "192.168.64.9"));

        // Probing a different unreachable IP must not evict cached readiness for 192.168.64.9.
        clear_ssh_ready_for_host(&disk, "192.168.64.8");
        assert!(ssh_ready_cached(&disk, "192.168.64.9"));

        fs::write(crate::pause::state(&disk), b"vz-state")?;
        crate::pause::mark(&disk)?;
        assert!(!vm_dir.join(LAST_IP).exists());
        assert!(!vm_dir.join(READY_CACHE).exists());
        assert_eq!(leased_ip(&disk), None);
        assert_eq!(discover_ip(&disk), None);

        save_ip_beside(&disk, "192.168.64.9");
        save_ssh_ready_beside(&disk, "192.168.64.9");
        crate::pause::clear(&disk)?;
        assert!(!vm_dir.join(LAST_IP).exists());
        assert!(!vm_dir.join(READY_CACHE).exists());

        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    fn guest_mac_classification_and_arp_conflict_detection() {
        assert_eq!(
            classify_guest_macs(
                "00:00:00:00:00:00\n02:56:4d:4d:09:35\n",
                "02:56:4d:4d:09:35"
            ),
            GuestSshVerify::MatchedMac
        );
        assert_eq!(
            classify_guest_macs("00:00:00:00:00:00\n2:56:4d:4d:9:35\n", "02:56:4d:4d:09:35"),
            GuestSshVerify::MatchedMac
        );
        assert_eq!(
            classify_guest_macs(
                "00:00:00:00:00:00\n02:56:4d:4d:de:ad\n",
                "02:56:4d:4d:09:35"
            ),
            GuestSshVerify::WrongGuest
        );
        assert_eq!(
            classify_guest_macs("00:00:00:00:00:00\n", "02:56:4d:4d:09:35"),
            GuestSshVerify::AuthenticatedNoMac
        );
        assert_eq!(
            classify_guest_macs("", "02:56:4d:4d:09:35"),
            GuestSshVerify::AuthenticatedNoMac
        );

        let arp = vec![
            (
                "192.168.64.5".to_string(),
                "02:56:4d:4d:aa:bb".to_string(),
                true,
            ),
            ("192.168.64.6".to_string(), String::new(), true),
        ];
        assert!(arp_has_conflict(&arp, "192.168.64.5", "02:56:4d:4d:09:35"));
        assert!(!arp_has_conflict(&arp, "192.168.64.5", "02:56:4d:4d:aa:bb"));
        assert!(!arp_has_conflict(&arp, "192.168.64.6", "02:56:4d:4d:09:35"));
        assert!(!arp_has_conflict(&arp, "192.168.64.7", "02:56:4d:4d:09:35"));

        // `(incomplete)` bridge ARP entries must never be parsed as priority bridge hosts,
        // and newest DHCP lease must come ahead of an older pre-reboot ARP entry.
        let mut many_incomplete = String::new();
        for n in 2..=254 {
            many_incomplete.push_str(&format!(
                "? (192.168.64.{n}) at (incomplete) on bridge100 ifscope [bridge]\n"
            ));
        }
        many_incomplete
            .push_str("? (192.168.64.23) at 2:56:4d:4d:9:35 on bridge100 ifscope [bridge]\n");
        let parsed = parse_arp(&many_incomplete);
        assert_eq!(
            parsed,
            vec![("192.168.64.23".into(), "02:56:4d:4d:09:35".into(), true)]
        );
    }
}
