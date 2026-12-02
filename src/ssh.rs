//! Host key for the guest and fast multi-subnet SSH verification.
//! Discovers the guest IP from macOS `/var/db/dhcpd_leases`, `arp -an` on any subnet,
//! and a parallel TCP port-22 probe across active `bridge*` subnets before running `ssh`.

use std::collections::HashSet;
use std::fs;
use std::net::{IpAddr, SocketAddr, TcpStream};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::Duration;

use anyhow::{anyhow, bail, Result};

use crate::preseed::{AUTHORIZED, USER};

const PRIVATE: &str = "id_ed25519";
const PUBLIC: &str = "id_ed25519.pub";
const PROOF: &str = "ssh-ok";
const SSH_PORT: u16 = 22;
const DHCP_LEASES: &str = "/var/db/dhcpd_leases";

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
    let mut exact = Vec::new();
    let mut bridge = Vec::new();
    let leases_path = std::env::var("VMM_DHCP_LEASES").unwrap_or_else(|_| DHCP_LEASES.to_string());
    if let Ok(text) = fs::read_to_string(leases_path) {
        exact.extend(parse_dhcp_leases(&text, want_mac));
    }
    let arp = parse_arp(&arp_output());
    for (host, mac, _) in &arp {
        if mac == want_mac {
            exact.push(host.clone());
        }
    }
    for (host, _, on_bridge) in arp {
        if on_bridge {
            bridge.push(host);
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

/// Parse macOS `bootpd` `/var/db/dhcpd_leases` blocks matching `want_mac` (newest first).
fn parse_dhcp_leases(text: &str, want_mac: &str) -> Vec<String> {
    let mut matches = Vec::new();
    for block in text.split('{').skip(1) {
        let Some(body) = block.split('}').next() else {
            continue;
        };
        let mut ip = None;
        let mut mac_ok = false;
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
                "hw_address" | "identifier" => {
                    if lease_mac(val).as_deref() == Some(want_mac) {
                        mac_ok = true;
                    }
                }
                _ => {}
            }
        }
        if mac_ok {
            if let Some(ip) = ip {
                matches.push(ip);
            }
        }
    }
    matches.reverse();
    dedup(matches)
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
    let raw = val.trim().split_once(',').map_or(val.trim(), |(_, m)| m);
    let parts: Vec<&str> = raw.split(':').collect();
    if parts.len() < 6
        || !parts
            .iter()
            .all(|h| !h.is_empty() && h.len() <= 2 && h.bytes().all(|b| b.is_ascii_hexdigit()))
    {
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

fn ssh_port() -> u16 {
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
}
