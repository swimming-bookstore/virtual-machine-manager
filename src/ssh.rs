//! Host key for the guest and fast multi-subnet SSH verification.
//! Discovers the guest IP from macOS `/var/db/dhcpd_leases`, `arp -an` on any subnet,
//! and a parallel TCP port-22 probe across active `bridge*` subnets before running `ssh`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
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
const READY_TTL_SECS: u64 = 20;
const SSH_PORT: u16 = 22;
const DHCP_LEASES: &str = "/var/db/dhcpd_leases";

/// Resolved guest IPv4 address and whether an authenticated SSH session is ready.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GuestAddress {
    pub ip: String,
    pub ready: bool,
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

/// Host private key path beside a snapshot or cloned machine disk.
pub fn private_key(disk: &Path) -> Option<std::path::PathBuf> {
    let support = disk.parent()?.parent()?.parent()?;
    let key = support.join("ssh").join(PRIVATE);
    key.is_file().then_some(key)
}

/// Clear cached guest IP and SSH-readiness state beside `disk` (used on pause and unpause/stop).
pub fn clear_beside(disk: &Path) {
    let Some(dir) = disk.parent() else {
        return;
    };
    let _ = fs::remove_file(dir.join(LAST_IP));
    let _ = fs::remove_file(dir.join(READY_CACHE));
}

/// True when live `arp -an` maps `host` to a different non-empty MAC than `disk`'s MAC.
pub fn is_conflicting_arp(disk: &Path, host: &str) -> bool {
    if std::env::var_os("VMM_DHCP_LEASES").is_some() {
        return false;
    }
    let want_mac = normalize_mac(&mac_string(disk));
    parse_arp(&arp_output())
        .into_iter()
        .any(|(ip, mac, _)| ip == host && !mac.is_empty() && mac != want_mac)
}

/// Instant local MAC-to-IP lookup from DHCP leases and ARP (no network probe).
pub fn leased_ip(disk: &Path) -> Option<String> {
    if crate::pause::is_paused(disk) {
        return None;
    }
    let mac = normalize_mac(&mac_string(disk));
    let (exact_hosts, _) = priority_hosts(&mac);
    exact_hosts.into_iter().next()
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
    let custom_leases = std::env::var("VMM_DHCP_LEASES").ok();
    let arp_entries = if custom_leases.is_some() {
        Vec::new()
    } else {
        parse_arp(&arp_output())
    };
    let conflict_ips: HashSet<String> = arp_entries
        .iter()
        .filter(|(_, m, _)| !m.is_empty() && m != &mac)
        .map(|(ip, _, _)| ip.clone())
        .collect();

    let exact_hosts: Vec<String> = if let Some(path) = &custom_leases {
        fs::read_to_string(path)
            .map(|text| parse_dhcp_leases(&text, &mac))
            .unwrap_or_default()
    } else {
        priority_hosts_with_arp(&mac, &arp_entries)
            .0
            .into_iter()
            .filter(|ip| !conflict_ips.contains(ip))
            .collect()
    };

    let mut tried = HashSet::new();
    let mut open_unready = None;
    let mut refused = None;
    let mut first_valid = None;

    for host in &exact_hosts {
        if !tried.insert(host.clone()) {
            continue;
        }
        match probe_candidate_ssh(disk, host, port, &mac) {
            CandidateState::Ready => {
                save_ip_beside(disk, host);
                return Some(GuestAddress {
                    ip: host.clone(),
                    ready: true,
                });
            }
            CandidateState::OpenNotReady => {
                if first_valid.is_none() {
                    first_valid = Some(host.clone());
                }
                if open_unready.is_none() {
                    open_unready = Some(host.clone());
                }
            }
            CandidateState::Refused => {
                if first_valid.is_none() {
                    first_valid = Some(host.clone());
                }
                if refused.is_none() {
                    refused = Some(host.clone());
                }
            }
            CandidateState::Unreachable => {
                if first_valid.is_none() {
                    first_valid = Some(host.clone());
                }
            }
            CandidateState::WrongGuest => {}
        }
    }

    if let Some(ip) = open_unready.or(refused) {
        save_ip_beside(disk, &ip);
        return Some(GuestAddress { ip, ready: false });
    }

    if custom_leases.is_none() {
        if let Some(saved_ip) = saved_ip_beside(disk) {
            if !conflict_ips.contains(&saved_ip) && tried.insert(saved_ip.clone()) {
                match probe_candidate_ssh(disk, &saved_ip, port, &mac) {
                    CandidateState::Ready => {
                        save_ip_beside(disk, &saved_ip);
                        return Some(GuestAddress {
                            ip: saved_ip,
                            ready: true,
                        });
                    }
                    CandidateState::OpenNotReady | CandidateState::Refused => {
                        save_ip_beside(disk, &saved_ip);
                        return Some(GuestAddress {
                            ip: saved_ip,
                            ready: false,
                        });
                    }
                    CandidateState::Unreachable => {
                        if arp_ips_for_mac(&arp_output(), &mac)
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
                    CandidateState::WrongGuest => {}
                }
            }
        }

        // Resumed VMs may hold a valid IP on `bridge*` with no recent DHCP packet and an empty
        // host ARP entry. A parallel TCP sweep across `bridge*` `/24` subnets populates macOS ARP
        // and locates open SSH ports belonging to `mac`.
        let sweep_candidates: Vec<String> = fallback_hosts()
            .into_iter()
            .filter(|h| !conflict_ips.contains(h) && tried.insert(h.clone()))
            .collect();
        let open_hosts = open_ssh_hosts(&sweep_candidates, port, Duration::from_millis(120));

        for arp_ip in arp_ips_for_mac(&arp_output(), &mac) {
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

        if let Some(private) = private_key(disk) {
            for host in open_hosts {
                if verify_ssh_guest(&private, &host, port, &mac, Duration::from_secs(3))
                    == GuestSshVerify::MatchedMac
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

    if let Some(ip) = first_valid {
        save_ip_beside(disk, &ip);
        return Some(GuestAddress { ip, ready: false });
    }

    None
}

fn probe_candidate_ssh(disk: &Path, host: &str, port: u16, want_mac: &str) -> CandidateState {
    match check_port(host, port, Duration::from_millis(250)) {
        PortState::Refused => {
            clear_ssh_ready_beside(disk);
            return CandidateState::Refused;
        }
        PortState::Unreachable => {
            clear_ssh_ready_beside(disk);
            return CandidateState::Unreachable;
        }
        PortState::Open => {}
    }

    if ssh_ready_cached(disk, host) {
        let banner_ok = std::env::var_os("VMM_SSH_PORT").is_some()
            || ssh_banner_ok(host, port, Duration::from_millis(350));
        if banner_ok {
            return CandidateState::Ready;
        }
        clear_ssh_ready_beside(disk);
        return CandidateState::OpenNotReady;
    }

    let Some(private) = private_key(disk) else {
        clear_ssh_ready_beside(disk);
        return CandidateState::OpenNotReady;
    };

    match verify_ssh_guest(&private, host, port, want_mac, Duration::from_secs(4)) {
        GuestSshVerify::MatchedMac | GuestSshVerify::AuthenticatedNoMac => {
            save_ssh_ready_beside(disk, host);
            CandidateState::Ready
        }
        GuestSshVerify::WrongGuest => {
            clear_ssh_ready_beside(disk);
            CandidateState::WrongGuest
        }
        GuestSshVerify::Failed => {
            clear_ssh_ready_beside(disk);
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

fn clear_ssh_ready_beside(disk: &Path) {
    if let Some(dir) = disk.parent() {
        let _ = fs::remove_file(dir.join(READY_CACHE));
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

fn ssh_banner_ok(host: &str, port: u16, timeout: Duration) -> bool {
    let Ok(ip) = host.parse::<IpAddr>() else {
        return false;
    };
    let Ok(mut stream) = TcpStream::connect_timeout(&SocketAddr::new(ip, port), timeout) else {
        return false;
    };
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

fn verify_ssh_guest(
    private: &Path,
    host: &str,
    port: u16,
    want_mac: &str,
    timeout: Duration,
) -> GuestSshVerify {
    let port_str = port.to_string();
    let mut cmd = Command::new("ssh");
    cmd.args([
        "-o",
        "BatchMode=yes",
        "-o",
        "IdentitiesOnly=yes",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "-o",
        "ConnectTimeout=2",
        "-o",
        "ConnectionAttempts=1",
        "-p",
        &port_str,
        "-i",
    ])
    .arg(private)
    .args([
        "-l",
        USER,
        "--",
        host,
        "cat /sys/class/net/*/address 2>/dev/null || true",
    ])
    .env_remove("SSH_AUTH_SOCK")
    .stdin(Stdio::null())
    .stdout(Stdio::piped())
    .stderr(Stdio::null());

    let Ok(mut child) = cmd.spawn() else {
        return GuestSshVerify::Failed;
    };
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
                    return GuestSshVerify::Failed;
                }
                thread::sleep(Duration::from_millis(20));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return GuestSshVerify::Failed;
            }
        }
    };

    if !status.success() {
        return GuestSshVerify::Failed;
    }

    let output = out_rx
        .recv_timeout(Duration::from_millis(200))
        .unwrap_or_default();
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

fn arp_ips_for_mac(arp_text: &str, want_mac: &str) -> Vec<String> {
    dedup(
        parse_arp(arp_text)
            .into_iter()
            .filter_map(|(host, mac, _)| (mac == want_mac).then_some(host))
            .collect(),
    )
}

fn recorded_ip(disk: &Path) -> Option<String> {
    let proof = disk.parent()?.join(PROOF);
    let text = fs::read_to_string(proof).ok()?;
    let candidate = text.split_whitespace().nth(2)?;
    candidate.parse::<IpAddr>().ok().map(|ip| ip.to_string())
}

/// Create the host key once. The public half is what the installer copies.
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

/// Own process group so closing Quick start can terminate this probe and any child `ssh`.
pub fn own_group() {
    extern "C" {
        fn setpgid(pid: i32, pgid: i32) -> i32;
    }
    unsafe {
        let _ = setpgid(0, 0);
    }
}

/// Fast SSH verification:
/// 1. Exact MAC matches from `/var/db/dhcpd_leases` and `arp -an` (any `vmnet` subnet).
/// 2. Parallel TCP port-22 scan across active `bridge*` `/24` subnets if MAC lease is not yet visible.
pub fn probe_disk(disk: &Path) -> Result<bool> {
    if logged_in_beside(disk)? {
        return Ok(true);
    }
    if fs::metadata(disk).is_ok_and(|m| m.len() >= crate::preseed::GUEST)
        && !crate::disk::is_installed(disk)
    {
        return Ok(false);
    }
    let Some(guest) = disk.parent() else {
        return Ok(false);
    };
    let Some(support) = guest.parent().and_then(|dir| dir.parent()) else {
        return Ok(false);
    };
    let dir = support.join("ssh");
    let private = dir.join(PRIVATE);
    if !private.is_file() {
        return Ok(false);
    }
    let port = ssh_port();
    let mac = normalize_mac(&mac_string(disk));
    let mut tried = HashSet::new();
    let (exact_hosts, bridge_hosts) = priority_hosts(&mac);
    let mut exact_refused = false;

    for host in exact_hosts {
        if !tried.insert(host.clone()) {
            continue;
        }
        match check_port(&host, port, Duration::from_millis(250)) {
            PortState::Open => {
                if login(&private, &host, port)? {
                    return record_verified(&guest.join(PROOF), &dir.join(PROOF), &host);
                }
            }
            PortState::Refused => exact_refused = true,
            PortState::Unreachable => {}
        }
    }
    if exact_refused {
        return Ok(false);
    }

    for host in bridge_hosts {
        if tried.insert(host.clone())
            && port_open(&host, port, Duration::from_millis(250))
            && login(&private, &host, port)?
        {
            return record_verified(&guest.join(PROOF), &dir.join(PROOF), &host);
        }
    }

    let candidates: Vec<String> = fallback_hosts()
        .into_iter()
        .filter(|h| tried.insert(h.clone()))
        .collect();
    for host in open_ssh_hosts(&candidates, port, Duration::from_millis(150)) {
        if login(&private, &host, port)? {
            return record_verified(&guest.join(PROOF), &dir.join(PROOF), &host);
        }
    }
    Ok(false)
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
            if trimmed.starts_with("02:56:4d:4d:") && trimmed.len() == 17 {
                return trimmed.to_string();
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

fn priority_hosts(want_mac: &str) -> (Vec<String>, Vec<String>) {
    let arp = parse_arp(&arp_output());
    priority_hosts_with_arp(want_mac, &arp)
}

fn priority_hosts_with_arp(
    want_mac: &str,
    arp: &[(String, String, bool)],
) -> (Vec<String>, Vec<String>) {
    let conflicts: HashSet<&str> = arp
        .iter()
        .filter(|(_, mac, _)| !mac.is_empty() && mac != want_mac)
        .map(|(host, _, _)| host.as_str())
        .collect();
    let mut exact = Vec::new();
    let mut bridge = Vec::new();
    for (host, mac, _) in arp {
        if mac == want_mac {
            exact.push(host.clone());
        }
    }
    let leases_path = std::env::var("VMM_DHCP_LEASES").unwrap_or_else(|_| DHCP_LEASES.to_string());
    if let Ok(text) = fs::read_to_string(leases_path) {
        for ip in parse_dhcp_leases(&text, want_mac) {
            if !conflicts.contains(ip.as_str()) {
                exact.push(ip);
            }
        }
    }
    for (host, mac, on_bridge) in arp {
        if *on_bridge && (mac.is_empty() || mac == want_mac) {
            bridge.push(host.clone());
        }
    }
    (dedup(exact), dedup(bridge))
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

/// Parse macOS `bootpd` `/var/db/dhcpd_leases` blocks matching `want_mac` (newest first),
/// excluding any IP whose newest lease stanza in `bootpd` was reassigned to a different MAC.
fn parse_dhcp_leases(text: &str, want_mac: &str) -> Vec<String> {
    let mut latest_owner: HashMap<String, (Option<u64>, usize, String)> = HashMap::new();
    let mut matches: Vec<(Option<u64>, usize, String)> = Vec::new();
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
        if owner == want_mac {
            matches.push((lease_exp, idx, ip));
        }
    }
    matches.retain(|(_, _, ip)| {
        latest_owner
            .get(ip)
            .is_some_and(|(_, _, owner)| owner == want_mac)
    });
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
        if host.parse::<IpAddr>().is_err() || host.ends_with(".1") || host.ends_with(".255") {
            continue;
        }
        let on_bridge = line
            .split_whitespace()
            .any(|part| part.starts_with("bridge"));
        let mac = line
            .split_whitespace()
            .find(|part| is_hex_mac(part))
            .map(normalize_mac)
            .unwrap_or_default();
        if !mac.is_empty() || on_bridge {
            found.push((host.to_string(), mac, on_bridge));
        }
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

enum PortState {
    Open,
    Refused,
    Unreachable,
}

fn check_port(host: &str, port: u16, timeout: Duration) -> PortState {
    let Ok(ip) = host.parse::<IpAddr>() else {
        return PortState::Unreachable;
    };
    match TcpStream::connect_timeout(&SocketAddr::new(ip, port), timeout) {
        Ok(_) => PortState::Open,
        Err(err) if err.kind() == std::io::ErrorKind::ConnectionRefused => PortState::Refused,
        Err(_) => PortState::Unreachable,
    }
}

fn port_open(host: &str, port: u16, timeout: Duration) -> bool {
    matches!(check_port(host, port, timeout), PortState::Open)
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

fn is_hex_mac(part: &str) -> bool {
    part.split(':').count() == 6
        && part.split(':').all(|hex| {
            !hex.is_empty() && hex.len() <= 2 && hex.bytes().all(|b| b.is_ascii_hexdigit())
        })
}

fn normalize_mac(text: &str) -> String {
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

fn login(private: &Path, host: &str, port: u16) -> Result<bool> {
    let port = port.to_string();
    let mut cmd = Command::new("ssh");
    cmd.args([
        "-o",
        "BatchMode=yes",
        "-o",
        "IdentitiesOnly=yes",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "-o",
        "ConnectTimeout=2",
        "-p",
        &port,
        "-i",
    ])
    .arg(private)
    .args(["-l", USER, host, "sync"])
    .env_remove("SSH_AUTH_SOCK")
    .stdin(Stdio::null())
    .stdout(Stdio::null())
    .stderr(Stdio::null());
    match cmd.status() {
        Ok(status) => Ok(status.success()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(err.into()),
    }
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
    use std::path::PathBuf;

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
    fn arp_and_bridge_subnets_support_any_vmnet_range() {
        let arp = "\
? (192.168.65.1) at aa:bb:cc:dd:ee:ff on bridge101
? (192.168.65.7) at 2:56:4d:4d:9:35 on bridge101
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
    fn private_key_resolves_beside_machine_disk() -> Result<()> {
        let root = PathBuf::from(format!("/tmp/vmm-ssh-key-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let disk = root.join("machines/vm-1/disk.img");
        if let Some(parent) = disk.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&disk, b"disk")?;
        assert!(private_key(&disk).is_none());
        fs::create_dir_all(root.join("ssh"))?;
        let key = root.join("ssh").join(PRIVATE);
        fs::write(&key, b"key")?;
        assert_eq!(private_key(&disk), Some(key));
        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    fn dhcp_reassigned_ip_and_paused_disk_never_report_stale_ssh_ready() -> Result<()> {
        // 1. If a paused VM's old IP (192.168.64.2) is reassigned to another VM's MAC in a newer lease,
        //    parse_dhcp_leases excludes it so the paused/resumed VM never steals the other VM's IP.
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
        assert_eq!(
            parse_dhcp_leases(reassigned, "02:56:4d:4d:33:44"),
            vec!["192.168.64.2".to_string()]
        );

        // 2. Pausing and unpausing clear cached `ip` and `ssh-ready`, and a paused disk never resolves an IP.
        let root = PathBuf::from(format!("/tmp/vmm-ssh-paused-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let vm_dir = root.join("machines/vm-paused");
        fs::create_dir_all(&vm_dir)?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"disk")?;
        save_ip_beside(&disk, "192.168.64.9");
        save_ssh_ready_beside(&disk, "192.168.64.9");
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
}
