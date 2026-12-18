//! End-to-end test suite for `virtual-machine-worker` and native Swift integration.
//! Exercises OpenPGP verification, resumable HTTP downloads, preseed/ISO patching,
//! multi-subnet DHCP/TCP SSH discovery, sparse snapshots/clones, hardware/disk limits,
//! and compiles + runs the real Swift app models against the compiled worker binary.

use std::fs;
use std::io::{BufRead, Read, Seek, SeekFrom, Write};
use std::net::{TcpListener, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde_json::Value;

const KEY: &[u8] = include_bytes!("fixtures/e2e/key.asc");
const SUMS: &[u8] = include_bytes!("fixtures/e2e/SHA512SUMS");
const SIGN: &[u8] = include_bytes!("fixtures/e2e/SHA512SUMS.sign");
const ISO: &[u8] = include_bytes!("fixtures/e2e/iso.bin");
const FP: &str = include_str!("fixtures/e2e/fp.txt");
const EXAMPLE: &[u8] = b"#_preseed_V1\nd-i debian-installer/locale string en_US.UTF-8\n";

fn arch() -> &'static str {
    if cfg!(target_arch = "aarch64") {
        "arm64"
    } else {
        "amd64"
    }
}

fn iso_name() -> String {
    format!("debian-13.7.0-{}-netinst.iso", arch())
}

struct World {
    log_rx: Receiver<String>,
    go_rx: Receiver<Sender<()>>,
}

fn log_of(world: &World) -> Vec<String> {
    let mut lines = Vec::new();
    while let Ok(line) = world.log_rx.try_recv() {
        lines.push(line);
    }
    lines
}

fn release(world: &World) {
    if let Ok(go) = world.go_rx.recv_timeout(Duration::from_secs(10)) {
        let _ = go.send(());
    }
}

fn serve(
    sums: &[u8],
    sign: &[u8],
    iso: &[u8],
    key: &[u8],
    cut_once: bool,
    hold: bool,
) -> Result<(String, World)> {
    let mut files: Vec<(String, Vec<u8>)> = vec![
        ("/CD/key-DA87E80D6294BE9B.txt".into(), key.to_vec()),
        (
            "/releases/trixie/example-preseed.txt".into(),
            EXAMPLE.to_vec(),
        ),
    ];
    for a in ["amd64", "arm64"] {
        files.push((
            format!("/debian-cd/current/{a}/iso-cd/SHA512SUMS"),
            sums.to_vec(),
        ));
        files.push((
            format!("/debian-cd/current/{a}/iso-cd/SHA512SUMS.sign"),
            sign.to_vec(),
        ));
        files.push((
            format!("/debian-cd/13.7.0/{a}/iso-cd/debian-13.7.0-{a}-netinst.iso"),
            iso.to_vec(),
        ));
    }
    let (log_tx, log_rx) = mpsc::channel();
    let (go_tx, go_rx) = mpsc::channel();
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let base = format!("http://{}", listener.local_addr()?);

    thread::spawn(move || {
        let mut cut_remaining = cut_once;
        while let Ok((mut conn, _)) = listener.accept() {
            let head = read_head(&mut conn);
            let path = request_path(&head);
            let range = request_range(&head);
            let _ = log_tx.send(match range {
                Some(start) => format!("{path} range={start}"),
                None => path.clone(),
            });
            let cut = path.ends_with(".iso")
                && range.is_none()
                && std::mem::replace(&mut cut_remaining, false);
            let (release_tx, release_rx) = mpsc::channel();
            if path.ends_with(".iso") {
                let _ = go_tx.send(release_tx);
            }
            let body = files
                .iter()
                .find(|(p, _)| p == &path)
                .map(|(_, b)| b.clone());
            thread::spawn(move || {
                let Some(body) = body else {
                    let _ = respond(&mut conn, "404 Not Found", "", b"missing");
                    return;
                };
                if path.ends_with(".iso") {
                    if hold {
                        let _ = release_rx.recv();
                    }
                    if cut {
                        let half = body.len() / 2;
                        let hdr = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            body.len()
                        );
                        let _ = conn.write_all(hdr.as_bytes());
                        let _ = conn.write_all(&body[..half]);
                        let _ = conn.flush();
                        return;
                    }
                }
                let _ = match range {
                    Some(start) if start >= body.len() => respond(
                        &mut conn,
                        "416 Range Not Satisfiable",
                        &format!("Content-Range: bytes */{}\r\n", body.len()),
                        b"",
                    ),
                    Some(start) => respond(
                        &mut conn,
                        "206 Partial Content",
                        &format!(
                            "Content-Range: bytes {start}-{}/{}\r\n",
                            body.len() - 1,
                            body.len()
                        ),
                        &body[start..],
                    ),
                    None => respond(&mut conn, "200 OK", "", &body),
                };
            });
        }
    });

    Ok((base, World { log_rx, go_rx }))
}

fn read_head(sock: &mut TcpStream) -> String {
    let _ = sock.set_read_timeout(Some(Duration::from_secs(5)));
    let mut buf = Vec::new();
    let mut tmp = [0u8; 1024];
    while !buf.windows(4).any(|w| w == b"\r\n\r\n") && buf.len() < 8192 {
        let Ok(n) = sock.read(&mut tmp) else { break };
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
    }
    String::from_utf8_lossy(&buf).into_owned()
}

fn request_path(head: &str) -> String {
    head.split_whitespace()
        .nth(1)
        .unwrap_or("/")
        .split('?')
        .next()
        .unwrap_or("/")
        .to_string()
}

fn request_range(head: &str) -> Option<usize> {
    head.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        name.eq_ignore_ascii_case("range").then(|| {
            value
                .trim()
                .strip_prefix("bytes=")?
                .split('-')
                .next()?
                .parse::<usize>()
                .ok()
        })?
    })
}

fn respond(sock: &mut TcpStream, status: &str, extra: &str, body: &[u8]) -> std::io::Result<()> {
    write!(
        sock,
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nAccept-Ranges: bytes\r\nConnection: close\r\n{extra}\r\n",
        body.len()
    )?;
    sock.write_all(body)?;
    sock.flush()
}

fn temp_dir() -> Result<PathBuf> {
    static N: AtomicU64 = AtomicU64::new(0);
    let dir = std::env::temp_dir().join(format!(
        "vmm-e2e-{}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir_all(&dir)?;
    Ok(dir)
}

fn worker_bin() -> &'static str {
    env!("CARGO_BIN_EXE_virtual-machine-worker")
}

fn cli(args: &[&str]) -> Result<Output> {
    Ok(Command::new(worker_bin()).args(args).output()?)
}

fn spawn_download(base: &str, dir: &Path, rebuild: bool) -> Result<Child> {
    let dir_str = dir.to_str().ok_or_else(|| anyhow!("non-utf8 path"))?;
    let mut cmd = Command::new(worker_bin());
    cmd.arg("download");
    if rebuild {
        cmd.arg("--rebuild");
    }
    cmd.args(["--dir", dir_str])
        .env("VMM_BASE", base)
        .env("VMM_KEY_FP", FP.trim())
        .env_remove("VMM_DIR")
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    Ok(cmd.spawn()?)
}

fn wait_events(mut child: Child) -> Result<(i32, Vec<Value>)> {
    let started = Instant::now();
    let code = loop {
        if let Some(status) = child.try_wait()? {
            break status.code().unwrap_or(1);
        }
        if started.elapsed() > Duration::from_secs(30) {
            let _ = child.kill();
            bail!("worker timed out");
        }
        thread::sleep(Duration::from_millis(20));
    };
    let mut out = String::new();
    if let Some(mut stdout) = child.stdout.take() {
        stdout.read_to_string(&mut out)?;
    }
    let mut events = Vec::new();
    for line in out.lines().filter(|l| !l.trim().is_empty()) {
        events.push(serde_json::from_str(line)?);
    }
    Ok((code, events))
}

fn one_event(stdout: &[u8]) -> Result<Value> {
    let text = std::str::from_utf8(stdout)?;
    let line = text
        .lines()
        .next()
        .ok_or_else(|| anyhow!("empty worker output"))?;
    Ok(serde_json::from_str(line)?)
}

fn step_trace(events: &[Value]) -> Vec<String> {
    events
        .iter()
        .filter(|e| e["event"] == "step" || e["event"] == "ready" || e["event"] == "error")
        .map(|e| {
            format!(
                "{} {} {}",
                e["event"].as_str().unwrap_or(""),
                e["step"].as_str().unwrap_or(""),
                e["state"].as_str().unwrap_or("")
            )
        })
        .collect()
}

fn write_guest_mbr(disk: &Path, end_bytes: u64) -> Result<()> {
    let mut sector = [0u8; 512];
    sector[446 + 4] = 0x83;
    let start = 2048u32;
    let sectors = ((end_bytes / 512) - u64::from(start)) as u32;
    sector[446 + 8..446 + 12].copy_from_slice(&start.to_le_bytes());
    sector[446 + 12..446 + 16].copy_from_slice(&sectors.to_le_bytes());
    sector[510] = 0x55;
    sector[511] = 0xaa;
    let mut file = fs::OpenOptions::new().write(true).open(disk)?;
    file.seek(SeekFrom::Start(0))?;
    file.write_all(&sector)?;
    Ok(())
}

#[test]
fn cli_subcommands_and_unknown_flags() -> Result<()> {
    for sub in [
        "download",
        "snapshot",
        "clone",
        "name",
        "rename",
        "delete",
        "pause",
        "unpause",
        "ssh",
        "ip",
        "ssh-command",
        "shell",
        "hardware",
        "disk",
        "status",
    ] {
        let out = cli(&[sub, "--help"])?;
        assert!(out.status.success(), "{sub} --help failed");
    }
    let unknown = cli(&["download", "--nope"])?;
    assert!(!unknown.status.success());
    assert!(unknown.stdout.is_empty());
    assert!(String::from_utf8_lossy(&unknown.stderr).contains("unexpected argument"));
    Ok(())
}

#[test]
fn download_verifies_signature_before_iso_and_reuses_cache() -> Result<()> {
    let (base, world) = serve(SUMS, SIGN, ISO, KEY, false, false)?;
    let dir = temp_dir()?;
    let (code, events) = wait_events(spawn_download(&base, &dir, false)?)?;
    assert_eq!(code, 0, "{events:?}");

    let iso_url = format!("/debian-cd/13.7.0/{}/iso-cd/{}", arch(), iso_name());
    let log = log_of(&world);
    assert_eq!(
        log,
        vec![
            "/CD/key-DA87E80D6294BE9B.txt".to_string(),
            format!("/debian-cd/current/{}/iso-cd/SHA512SUMS", arch()),
            format!("/debian-cd/current/{}/iso-cd/SHA512SUMS.sign", arch()),
            iso_url,
            "/releases/trixie/example-preseed.txt".to_string(),
        ]
    );
    assert_eq!(
        step_trace(&events),
        [
            "step key now",
            "step key done",
            "step sums now",
            "step sums done",
            "step sign now",
            "step sign done",
            "step check now",
            "step check done",
            "step download now",
            "step download done",
            "step verify now",
            "step verify done",
            "step sshkey now",
            "step sshkey done",
            "step preseed now",
            "step preseed done",
            "step disk now",
            "step disk done",
            "step patch now",
            "step patch done",
            "ready patch done",
        ]
    );

    let cache = dir.join("cache");
    assert_eq!(fs::read(cache.join(iso_name()))?, ISO);
    assert!(!cache.join(format!("{}.partial", iso_name())).exists());
    assert!(dir.join("installer/preseed.img").is_file());
    assert!(dir.join("installer/boot.iso").is_file());
    assert_eq!(
        fs::metadata(dir.join("snapshots/debian/disk.img"))?.len(),
        8 * 1024 * 1024 * 1024
    );
    assert!(fs::read_to_string(dir.join("ssh/authorized_keys"))?.contains("ssh-ed25519"));

    let manifest: Value = serde_json::from_slice(&fs::read(cache.join("manifest.json"))?)?;
    assert_eq!(manifest["file"], iso_name());
    assert_eq!(manifest["version"], "13.7.0");
    assert_eq!(manifest["signature"], "verified:SHA512SUMS.sign");
    assert_eq!(manifest["bytes"], ISO.len());

    // Second run uses cached artifacts with zero network requests and no download progress bar events.
    let (code2, events2) = wait_events(spawn_download(&base, &dir, false)?)?;
    assert_eq!(code2, 0);
    assert!(
        log_of(&world).is_empty(),
        "cached run re-fetched from mirror"
    );
    assert!(events2
        .iter()
        .all(|e| !(e["event"] == "progress" && e["step"] == "download")));
    assert!(events2.iter().any(|e| e["event"] == "ready"));
    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn bad_key_and_bad_signature_stop_before_iso() -> Result<()> {
    let (bad_key_base, bad_key_world) = serve(
        SUMS,
        SIGN,
        ISO,
        b"-----BEGIN PGP PUBLIC KEY BLOCK-----\nnope\n",
        false,
        false,
    )?;
    let dir1 = temp_dir()?;
    let (code1, events1) = wait_events(spawn_download(&bad_key_base, &dir1, false)?)?;
    assert_ne!(code1, 0);
    assert_eq!(log_of(&bad_key_world), ["/CD/key-DA87E80D6294BE9B.txt"]);
    assert!(events1
        .iter()
        .any(|e| e["event"] == "error" && e["step"] == "key"));

    let mut bad_sums = SUMS.to_vec();
    bad_sums[0] ^= 0xff;
    let (bad_sig_base, bad_sig_world) = serve(&bad_sums, SIGN, ISO, KEY, false, false)?;
    let dir2 = temp_dir()?;
    let (code2, events2) = wait_events(spawn_download(&bad_sig_base, &dir2, false)?)?;
    assert_ne!(code2, 0);
    assert!(log_of(&bad_sig_world).iter().all(|l| !l.contains(".iso")));
    assert!(events2
        .iter()
        .any(|e| e["event"] == "error" && e["step"] == "check"));
    assert!(!dir2.join("cache").join(iso_name()).exists());

    let _ = fs::remove_dir_all(&dir1);
    let _ = fs::remove_dir_all(&dir2);
    Ok(())
}

#[test]
fn checksum_mismatch_partial_resume_and_416_recovery() -> Result<()> {
    // 1. Corrupt ISO fails SHA-512 verification and removes ISO.
    let mut bad_iso = ISO.to_vec();
    bad_iso[0] ^= 0xff;
    let (bad_base, _) = serve(SUMS, SIGN, &bad_iso, KEY, false, false)?;
    let bad_dir = temp_dir()?;
    let (bad_code, bad_events) = wait_events(spawn_download(&bad_base, &bad_dir, false)?)?;
    assert_ne!(bad_code, 0);
    assert!(bad_events
        .iter()
        .any(|e| e["event"] == "error" && e["step"] == "verify"));
    assert!(!bad_dir.join("cache").join(iso_name()).exists());
    let _ = fs::remove_dir_all(&bad_dir);

    // 2. Truncated stream keeps .partial and resumes via HTTP Range on retry.
    let (base, world) = serve(SUMS, SIGN, ISO, KEY, true, false)?;
    let dir = temp_dir()?;
    let partial = dir.join("cache").join(format!("{}.partial", iso_name()));
    let (code1, _) = wait_events(spawn_download(&base, &dir, false)?)?;
    assert_ne!(code1, 0);
    assert!(partial.is_file());
    let _ = log_of(&world);

    let (code2, _) = wait_events(spawn_download(&base, &dir, false)?)?;
    assert_eq!(code2, 0);
    assert!(log_of(&world).iter().any(|l| l.contains("range=")));
    assert_eq!(fs::read(dir.join("cache").join(iso_name()))?, ISO);

    // 3. Oversized/corrupt .partial triggering HTTP 416 restarts cleanly from byte 0.
    fs::remove_file(dir.join("cache").join(iso_name()))?;
    let _ = fs::remove_file(dir.join("cache/manifest.json"));
    let mut oversized = vec![0xabu8; ISO.len() + 512];
    oversized[..8].copy_from_slice(b"CORRUPT!");
    fs::write(&partial, &oversized)?;

    let (code3, _) = wait_events(spawn_download(&base, &dir, false)?)?;
    assert_eq!(code3, 0);
    assert_eq!(fs::read(dir.join("cache").join(iso_name()))?, ISO);

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn second_download_is_refused_while_lock_is_held() -> Result<()> {
    let (base, world) = serve(SUMS, SIGN, ISO, KEY, false, true)?;
    let dir = temp_dir()?;
    let mut first = spawn_download(&base, &dir, false)?;
    let started = Instant::now();
    loop {
        if log_of(&world).iter().any(|l| l.contains("SHA512SUMS.sign")) {
            break;
        }
        if started.elapsed() > Duration::from_secs(10) {
            let _ = first.kill();
            bail!("first download never reached SHA512SUMS.sign");
        }
        thread::sleep(Duration::from_millis(20));
    }

    let dir_str = dir.to_str().ok_or_else(|| anyhow!("non-utf8 path"))?;
    let second = Command::new(worker_bin())
        .args(["download", "--dir", dir_str])
        .env("VMM_BASE", &base)
        .env("VMM_KEY_FP", FP.trim())
        .output()?;
    assert!(!second.status.success());
    assert!(String::from_utf8_lossy(&second.stdout).contains("a download is already running"));

    release(&world);
    let (code, _) = wait_events(first)?;
    assert_eq!(code, 0);
    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn rebuild_preserves_cache_and_ssh_key_and_rotates_previous_snapshot() -> Result<()> {
    let (base, world) = serve(SUMS, SIGN, ISO, KEY, false, false)?;
    let dir = temp_dir()?;
    let (code, _) = wait_events(spawn_download(&base, &dir, false)?)?;
    assert_eq!(code, 0);
    let _ = log_of(&world);

    let key_before = fs::read_to_string(dir.join("ssh/id_ed25519"))?;
    let snap_disk = dir.join("snapshots/debian/disk.img");
    write_guest_mbr(&snap_disk, 8 * 1024 * 1024 * 1024)?;
    fs::write(dir.join("ssh/ssh-ok"), b"debian ok\n")?;
    let dir_str = dir.to_str().ok_or_else(|| anyhow!("non-utf8 path"))?;
    assert!(cli(&["snapshot", "--dir", dir_str])?.status.success());
    assert!(dir.join("snapshots/debian/ready").is_file());

    let (rebuild_code, _) = wait_events(spawn_download(&base, &dir, true)?)?;
    assert_eq!(rebuild_code, 0);
    assert!(
        log_of(&world).is_empty(),
        "--rebuild must reuse cached ISO/metadata"
    );
    assert_eq!(
        fs::read_to_string(dir.join("ssh/id_ed25519"))?,
        key_before,
        "--rebuild must preserve host SSH keypair for existing clones"
    );
    assert!(
        !dir.join("ssh/ssh-ok").exists(),
        "--rebuild clears previous login proof"
    );
    assert!(
        dir.join("snapshots/debian.prev/ready").is_file(),
        "previous snapshot rotated to .prev"
    );
    assert!(
        !dir.join("snapshots/debian/ready").exists(),
        "fresh build is not marked ready yet"
    );

    // Simulate an interrupted/failed install leaving a partitioned disk + nvram.bin + stale ssh-ok
    // without `ready`. Re-running `download` WITHOUT `--rebuild` must wipe the dirty snapshot dir
    // so the next wizard run starts the installer cleanly instead of booting the broken disk via NVRAM!
    write_guest_mbr(
        &dir.join("snapshots/debian/disk.img"),
        8 * 1024 * 1024 * 1024,
    )?;
    fs::write(dir.join("snapshots/debian/nvram.bin"), b"stale-boot-order")?;
    fs::write(dir.join("ssh/ssh-ok"), b"debian ok 192.168.64.23\n")?;
    let (clean_code, _) = wait_events(spawn_download(&base, &dir, false)?)?;
    assert_eq!(clean_code, 0);
    assert!(
        !dir.join("snapshots/debian/nvram.bin").exists(),
        "download must wipe stale nvram.bin from unfinished install"
    );
    assert!(
        !dir.join("ssh/ssh-ok").exists(),
        "download must clear stale ssh-ok when snapshot is not ready"
    );
    let st_after = one_event(
        &cli(&[
            "status",
            "--disk",
            dir.join("snapshots/debian/disk.img")
                .to_str()
                .ok_or_else(|| anyhow!("non-utf8"))?,
        ])?
        .stdout,
    )?;
    assert_eq!(
        st_after["installed"], false,
        "download must replace half-installed disk.img with a fresh unpartitioned sparse disk"
    );

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn ssh_discovers_guest_via_dhcp_leases_with_identities_only() -> Result<()> {
    let dir = temp_dir()?;
    let disk = dir.join("snapshots/debian/disk.img");
    if let Some(parent) = disk.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(&disk, b"disk")?;
    fs::create_dir_all(dir.join("ssh"))?;
    fs::write(dir.join("ssh/id_ed25519"), b"fake-key")?;

    let disk_str = disk.to_str().ok_or_else(|| anyhow!("non-utf8 disk"))?;
    let status_out = cli(&["status", "--disk", disk_str])?;
    let mac = one_event(&status_out.stdout)?["mac"]
        .as_str()
        .ok_or_else(|| anyhow!("missing mac"))?
        .to_string();

    // Open a real local TCP socket to stand in for the guest's sshd port.
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();

    // Write a dhcpd_leases file containing another subnet entry and our MAC's lease.
    let leases = dir.join("dhcpd_leases");
    let short_mac = mac.replace(":0", ":");
    fs::write(
        &leases,
        format!(
            "{{\n\tname=other\n\tip_address=192.168.65.77\n\thw_address=1,2:56:4d:4d:ff:ee\n}}\n\
             {{\n\tname=debian\n\tip_address=127.0.0.1\n\thw_address=1,{short_mac}\n}}\n"
        ),
    )?;

    // Install a mock `ssh` executable in PATH to inspect flags and env vars.
    let bin_dir = dir.join("bin");
    fs::create_dir_all(&bin_dir)?;
    let log_file = dir.join("ssh-invocations.log");
    let mock_ssh = bin_dir.join("ssh");
    fs::write(
        &mock_ssh,
        format!(
            "#!/bin/sh\necho \"AUTH=${{SSH_AUTH_SOCK:-UNSET}} ARGS=$*\" >> \"{}\"\nexit 0\n",
            log_file.display()
        ),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;

    let old_path = std::env::var("PATH").unwrap_or_default();
    let probe = Command::new(worker_bin())
        .args(["ssh", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("SSH_AUTH_SOCK", "/tmp/should-be-removed.sock")
        .env("PATH", format!("{}:{old_path}", bin_dir.display()))
        .output()?;

    assert!(
        probe.status.success(),
        "ssh probe failed: {}",
        String::from_utf8_lossy(&probe.stdout)
    );
    let event = one_event(&probe.stdout)?;
    assert_eq!(event["event"], "ssh");
    assert_eq!(event["state"], "done");

    let logged = fs::read_to_string(&log_file)?;
    assert!(
        logged.contains("AUTH=UNSET"),
        "SSH_AUTH_SOCK was not stripped: {logged}"
    );
    assert!(
        logged.contains("IdentitiesOnly=yes"),
        "missing IdentitiesOnly=yes: {logged}"
    );
    assert!(
        logged.contains("127.0.0.1 sync"),
        "did not run sync on discovered IP: {logged}"
    );

    let after = one_event(&cli(&["status", "--disk", disk_str])?.stdout)?;
    assert_eq!(after["loggedIn"], true);

    // `ip` subcommand reports `sshReady: true` only when SSH login actually succeeds for this guest.
    let path_with_mock = format!("{}:{old_path}", bin_dir.display());
    let ip_open = Command::new(worker_bin())
        .args(["ip", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("PATH", &path_with_mock)
        .output()?;
    assert!(ip_open.status.success());
    let ip_open_ev = one_event(&ip_open.stdout)?;
    assert_eq!(ip_open_ev["event"], "ip");
    assert_eq!(ip_open_ev["state"], "done");
    assert_eq!(ip_open_ev["ip"], "127.0.0.1");
    assert_eq!(ip_open_ev["sshReady"], true);

    // Pause -> Unpause clears cached `ssh-ready`; if TCP port 22 is open while `ssh` fails,
    // `ip` must report `sshReady: false` (never falsely claiming "SSH ready").
    if let Some(parent) = disk.parent() {
        fs::write(parent.join("paused.vzvmsave"), b"vz")?;
    }
    assert!(cli(&["pause", "--disk", disk_str])?.status.success());
    let ip_paused = one_event(
        &Command::new(worker_bin())
            .args(["ip", "--disk", disk_str])
            .env("VMM_DHCP_LEASES", &leases)
            .env("VMM_SSH_PORT", port.to_string())
            .env("PATH", &path_with_mock)
            .output()?
            .stdout,
    )?;
    assert_eq!(ip_paused["state"], "wait");
    assert_eq!(ip_paused["sshReady"], false);
    assert!(ip_paused["ip"].is_null());

    assert!(cli(&["unpause", "--disk", disk_str])?.status.success());
    fs::write(&mock_ssh, "#!/bin/sh\nexit 255\n")?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;

    let ip_unready = one_event(
        &Command::new(worker_bin())
            .args(["ip", "--disk", disk_str])
            .env("VMM_DHCP_LEASES", &leases)
            .env("VMM_SSH_PORT", port.to_string())
            .env("PATH", &path_with_mock)
            .output()?
            .stdout,
    )?;
    assert_eq!(ip_unready["event"], "ip");
    assert_eq!(ip_unready["state"], "done");
    assert_eq!(ip_unready["ip"], "127.0.0.1");
    assert_eq!(ip_unready["sshReady"], false);

    // If SSH reaches another guest whose `/sys/class/net/*/address` has a different MAC, reject it.
    fs::write(
        &mock_ssh,
        "#!/bin/sh\nprintf '00:00:00:00:00:00\\n02:56:4d:4d:de:ad\\n'\nexit 0\n",
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let ip_wrong_mac = one_event(
        &Command::new(worker_bin())
            .args(["ip", "--disk", disk_str])
            .env("VMM_DHCP_LEASES", &leases)
            .env("VMM_SSH_PORT", port.to_string())
            .env("PATH", &path_with_mock)
            .output()?
            .stdout,
    )?;
    assert_eq!(ip_wrong_mac["state"], "wait");
    assert_eq!(ip_wrong_mac["sshReady"], false);

    drop(listener);

    let ip_closed = Command::new(worker_bin())
        .args(["ip", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("PATH", &path_with_mock)
        .output()?;
    assert!(ip_closed.status.success());
    let ip_closed_ev = one_event(&ip_closed.stdout)?;
    assert_eq!(ip_closed_ev["event"], "ip");
    assert_eq!(ip_closed_ev["state"], "done");
    assert_eq!(ip_closed_ev["ip"], "127.0.0.1");
    assert_eq!(ip_closed_ev["sshReady"], false);

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn installer_ssh_verify_rejects_wrong_guest_handles_hang_and_recovers_via_fallback() -> Result<()> {
    let dir = temp_dir()?;
    let disk = dir.join("snapshots/debian/disk.img");
    if let Some(parent) = disk.parent() {
        fs::create_dir_all(parent)?;
    }
    let gib = 1024 * 1024 * 1024u64;
    let f = fs::File::create(&disk)?;
    f.set_len(8 * gib)?;
    drop(f);
    fs::create_dir_all(dir.join("ssh"))?;
    fs::write(dir.join("ssh/id_ed25519"), b"fake-key")?;
    let disk_str = disk.to_str().ok_or_else(|| anyhow!("non-utf8 disk"))?;

    let mac = one_event(&cli(&["status", "--disk", disk_str])?.stdout)?["mac"]
        .as_str()
        .ok_or_else(|| anyhow!("missing installer mac"))?
        .to_string();

    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let leases = dir.join("dhcpd_leases");
    fs::write(
        &leases,
        format!("{{\n\tname=debian\n\tip_address=127.0.0.1\n\thw_address=1,{mac}\n}}\n"),
    )?;

    let bin_dir = dir.join("bin");
    fs::create_dir_all(&bin_dir)?;
    let log_file = dir.join("installer-ssh.log");
    let mock_ssh = bin_dir.join("ssh");
    let old_path = std::env::var("PATH").unwrap_or_default();
    let test_path = format!("{}:{old_path}", bin_dir.display());

    // 1. Unpartitioned 8 GiB disk must return wait without invoking ssh.
    fs::write(
        &mock_ssh,
        format!(
            "#!/bin/sh\necho CALLED >> \"{}\"\nexit 0\n",
            log_file.display()
        ),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let unpart = Command::new(worker_bin())
        .args(["ssh", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("PATH", &test_path)
        .output()?;
    assert!(!unpart.status.success());
    assert_eq!(one_event(&unpart.stdout)?["state"], "wait");
    assert!(
        !log_file.exists(),
        "ssh must not run before disk is partitioned"
    );

    // Partition the disk to simulate partman completing.
    write_guest_mbr(&disk, 8 * gib)?;
    fs::write(dir.join("snapshots/debian/nvram.bin"), b"efi-vars")?;

    // 2. Another running VM answering with a different MAC must be rejected (no false ssh-ok!).
    fs::write(
        &mock_ssh,
        "#!/bin/sh\nprintf '00:00:00:00:00:00\\n02:56:4d:4d:de:ad\\n'\nexit 0\n",
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let wrong = Command::new(worker_bin())
        .args(["ssh", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("PATH", &test_path)
        .output()?;
    assert!(
        !wrong.status.success(),
        "wrong guest MAC must not verify installer"
    );
    assert_eq!(one_event(&wrong.stdout)?["state"], "wait");
    assert!(!dir.join("ssh/ssh-ok").exists());
    assert!(!dir.join("snapshots/debian/ssh-ok").exists());

    // 3. Hung ssh handshake/sync must be killed cleanly by the wall-clock timeout.
    fs::write(&mock_ssh, "#!/bin/sh\nsleep 30\nexit 0\n")?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let hang_start = Instant::now();
    let hung = Command::new(worker_bin())
        .args(["ssh", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("VMM_SSH_TIMEOUT_MS", "400")
        .env("PATH", &test_path)
        .output()?;
    assert!(
        !hung.status.success(),
        "hung ssh probe must fail instead of succeeding"
    );
    assert!(
        hang_start.elapsed() < Duration::from_secs(4),
        "hung ssh probe took too long: {:?}",
        hang_start.elapsed()
    );
    assert!(!dir.join("ssh/ssh-ok").exists());

    // 4. Transient cloud-init delay (sshd up, key not written yet -> exit 255) returns wait cleanly
    //    with `detail == "port-open"` even when 60+ stale historic DHCP leases and 250+ `(incomplete)`
    //    ARP entries exist on `bridge100` (must complete in well under 3s, never 60s+!).
    let mut crowded_leases = String::new();
    for i in 10..70u32 {
        crowded_leases.push_str(&format!(
            "{{\n\tname=unassigned-hostname\n\tip_address=198.18.0.{i}\n\thw_address=ff,4d:4d:7e:3c:0:1:0:1:32:95:{i:x}:{mac}\n\tlease=0x6b00{:04x}\n}}\n",
            i
        ));
    }
    crowded_leases.push_str(&format!(
        "{{\n\tname=debian\n\tip_address=127.0.0.1\n\thw_address=1,{mac}\n\tlease=0x6b150000\n}}\n"
    ));
    let crowded_leases_file = dir.join("crowded_leases");
    fs::write(&crowded_leases_file, &crowded_leases)?;
    let mut crowded_arp = String::new();
    for n in 2..=254 {
        crowded_arp.push_str(&format!(
            "? (198.18.1.{n}) at (incomplete) on bridge100 ifscope [bridge]\n"
        ));
    }
    let crowded_arp_file = dir.join("crowded_arp.txt");
    fs::write(&crowded_arp_file, &crowded_arp)?;

    fs::write(&mock_ssh, "#!/bin/sh\nexit 255\n")?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let crowded_start = Instant::now();
    let transient = Command::new(worker_bin())
        .args(["ssh", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &crowded_leases_file)
        .env("VMM_ARP_FILE", &crowded_arp_file)
        .env("VMM_SSH_PORT", port.to_string())
        .env("PATH", &test_path)
        .output()?;
    assert!(!transient.status.success());
    assert!(
        crowded_start.elapsed() < Duration::from_secs(3),
        "probe stalled on historic leases / incomplete ARP: {:?}",
        crowded_start.elapsed()
    );
    let transient_ev = one_event(&transient.stdout)?;
    assert_eq!(transient_ev["state"], "wait");
    assert_eq!(transient_ev["detail"], "port-open");
    assert_eq!(transient_ev["ip"], "127.0.0.1");

    // 5. Stale installer DHCP lease conflicting in ARP + fallback subnet sweep discovers
    //    the rebooted Debian guest by MAC, rejects unverified/wrong hosts, runs sync,
    //    records ssh-ok, and enables snapshot!
    let arp_file = dir.join("arp.txt");
    // Stale lease 127.0.0.2 belongs to another VM in ARP; live guest is on 127.0.0.1 via fallback.
    fs::write(
        &leases,
        format!("{{\n\tname=debian\n\tip_address=127.0.0.2\n\thw_address=1,{mac}\n}}\n"),
    )?;
    fs::write(
        &arp_file,
        "? (127.0.0.2) at 02:56:4d:4d:be:ef on bridge100\n",
    )?;
    fs::write(
        &mock_ssh,
        format!(
            "#!/bin/sh\n\
             echo \"AUTH=${{SSH_AUTH_SOCK:-UNSET}} ARGS=$*\" >> \"{}\"\n\
             case \"$*\" in\n\
               *'cat /sys/class/net/'*) printf '00:00:00:00:00:00\\n%s\\n' '{mac}'; exit 0 ;;\n\
               *'sync'*) exit 0 ;;\n\
             esac\n\
             exit 1\n",
            log_file.display()
        ),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;

    let recovered = Command::new(worker_bin())
        .args(["ssh", "--disk", disk_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_ARP_FILE", &arp_file)
        .env("VMM_FALLBACK_HOSTS", "127.0.0.2,127.0.0.1")
        .env("VMM_SSH_PORT", port.to_string())
        .env("SSH_AUTH_SOCK", "/tmp/must-be-stripped.sock")
        .env("PATH", &test_path)
        .output()?;
    assert!(
        recovered.status.success(),
        "fallback MAC-verified installer ssh failed: {}",
        String::from_utf8_lossy(&recovered.stdout)
    );
    assert_eq!(one_event(&recovered.stdout)?["state"], "done");

    let logged = fs::read_to_string(&log_file)?;
    assert!(
        logged.contains("AUTH=UNSET"),
        "SSH_AUTH_SOCK not stripped: {logged}"
    );
    assert!(
        logged.contains("-F /dev/null"),
        "missing -F /dev/null isolation: {logged}"
    );
    assert!(
        logged.contains("ControlMaster=no"),
        "missing ControlMaster=no: {logged}"
    );
    assert!(
        logged.contains("IdentityAgent=none"),
        "missing IdentityAgent=none: {logged}"
    );
    assert!(
        logged.contains("IdentitiesOnly=yes"),
        "missing IdentitiesOnly=yes: {logged}"
    );
    assert!(
        logged.contains("ConnectionAttempts=1"),
        "missing ConnectionAttempts=1: {logged}"
    );
    assert!(
        logged.contains("127.0.0.1 sync"),
        "missing sync on verified host: {logged}"
    );
    assert!(
        !logged.contains("127.0.0.2"),
        "conflicting ARP host must be skipped: {logged}"
    );

    assert!(dir.join("ssh/ssh-ok").is_file());
    assert!(dir.join("snapshots/debian/ssh-ok").is_file());
    assert_eq!(
        fs::read_to_string(dir.join("snapshots/debian/ip"))?.trim(),
        "127.0.0.1"
    );

    // Snapshot now succeeds immediately after verified installer SSH login.
    let dir_str = dir.to_str().ok_or_else(|| anyhow!("non-utf8 dir"))?;
    let snap = cli(&["snapshot", "--dir", dir_str])?;
    assert!(
        snap.status.success(),
        "snapshot after installer ssh verify failed: {}",
        String::from_utf8_lossy(&snap.stdout)
    );
    assert!(dir.join("snapshots/debian/ready").is_file());

    // 6. Verify VM turn-on SSH check (`ip` subcommand) on a cloned VM from this snapshot
    //    keeps working across boot -> unready -> hung -> ready -> cached -> ARP-conflict fallback!
    let clone_out = cli(&["clone", "--dir", dir_str, "--name", "TurnOnVM"])?;
    assert!(clone_out.status.success());
    let vm_disk = dir.join("machines/TurnOnVM/disk.img");
    let vm_disk_str = vm_disk
        .to_str()
        .ok_or_else(|| anyhow!("non-utf8 vm disk"))?;
    let vm_mac = one_event(&cli(&["status", "--disk", vm_disk_str])?.stdout)?["mac"]
        .as_str()
        .ok_or_else(|| anyhow!("missing clone mac"))?
        .to_string();

    // Clone lease on 127.0.0.1 with hung ssh -> bounded timeout, reports IP with sshReady: false.
    let vm_leases = dir.join("vm_leases");
    fs::write(
        &vm_leases,
        format!("{{\n\tname=turnonvm\n\tip_address=127.0.0.1\n\thw_address=1,{vm_mac}\n}}\n"),
    )?;
    fs::write(&mock_ssh, "#!/bin/sh\nsleep 30\nexit 0\n")?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let vm_hang = Command::new(worker_bin())
        .args(["ip", "--disk", vm_disk_str])
        .env("VMM_DHCP_LEASES", &vm_leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("VMM_SSH_TIMEOUT_MS", "400")
        .env("PATH", &test_path)
        .output()?;
    assert!(vm_hang.status.success());
    let vm_hang_ev = one_event(&vm_hang.stdout)?;
    assert_eq!(vm_hang_ev["ip"], "127.0.0.1");
    assert_eq!(vm_hang_ev["sshReady"], false);

    // Clone becomes ready -> matching MAC verifies sshReady: true and caches it.
    fs::write(
        &mock_ssh,
        format!("#!/bin/sh\nprintf '00:00:00:00:00:00\\n%s\\n' '{vm_mac}'\nexit 0\n"),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let vm_ready = one_event(
        &Command::new(worker_bin())
            .args(["ip", "--disk", vm_disk_str])
            .env("VMM_DHCP_LEASES", &vm_leases)
            .env("VMM_SSH_PORT", port.to_string())
            .env("PATH", &test_path)
            .output()?
            .stdout,
    )?;
    assert_eq!(vm_ready["state"], "done");
    assert_eq!(vm_ready["ip"], "127.0.0.1");
    assert_eq!(vm_ready["sshReady"], true);

    // Cached fast-path keeps reporting sshReady: true even without re-running ssh.
    fs::write(&mock_ssh, "#!/bin/sh\nexit 255\n")?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let vm_cached = one_event(
        &Command::new(worker_bin())
            .args(["ip", "--disk", vm_disk_str])
            .env("VMM_DHCP_LEASES", &vm_leases)
            .env("VMM_SSH_PORT", port.to_string())
            .env("PATH", &test_path)
            .output()?
            .stdout,
    )?;
    assert_eq!(vm_cached["ip"], "127.0.0.1");
    assert_eq!(vm_cached["sshReady"], true);

    // Stale lease reassigned in ARP -> `ip` skips conflicting lease and discovers clone on fallback host.
    let _ = fs::remove_file(dir.join("machines/TurnOnVM/ssh-ready"));
    let _ = fs::remove_file(dir.join("machines/TurnOnVM/ip"));
    fs::write(
        &vm_leases,
        format!("{{\n\tname=turnonvm\n\tip_address=127.0.0.2\n\thw_address=1,{vm_mac}\n}}\n"),
    )?;
    fs::write(
        &mock_ssh,
        format!("#!/bin/sh\nprintf '00:00:00:00:00:00\\n%s\\n' '{vm_mac}'\nexit 0\n"),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let vm_fallback = one_event(
        &Command::new(worker_bin())
            .args(["ip", "--disk", vm_disk_str])
            .env("VMM_DHCP_LEASES", &vm_leases)
            .env("VMM_ARP_FILE", &arp_file)
            .env("VMM_FALLBACK_HOSTS", "127.0.0.2,127.0.0.1")
            .env("VMM_SSH_PORT", port.to_string())
            .env("PATH", &test_path)
            .output()?
            .stdout,
    )?;
    assert_eq!(vm_fallback["state"], "done");
    assert_eq!(vm_fallback["ip"], "127.0.0.1");
    assert_eq!(vm_fallback["sshReady"], true);

    drop(listener);
    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn shell_pty_session_streams_ready_data_resize_and_rejects_bad_ip() -> Result<()> {
    let dir = temp_dir()?;
    let disk = dir.join("machines/vm-1/disk.img");
    if let Some(parent) = disk.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(&disk, b"disk")?;
    fs::create_dir_all(dir.join("ssh"))?;
    fs::write(dir.join("ssh/id_ed25519"), b"fake-key")?;
    let disk_str = disk.to_str().ok_or_else(|| anyhow!("non-utf8 disk"))?;

    // 1. Reject invalid or flag-like --ip before touching ssh.
    let bad = cli(&["shell", "--disk", disk_str, "--ip=-oProxyCommand=evil"])?;
    assert!(!bad.status.success());
    assert!(String::from_utf8_lossy(&bad.stdout).contains("Invalid guest IP address"));

    // 2. Mock `ssh` running inside the worker's real `openpty` slave FD:
    //    emits the readiness OSC marker, echoes initial PTY size (`stty size`),
    //    waits for an input line after a `resize` op, and prints the updated PTY size!
    let bin_dir = dir.join("bin");
    fs::create_dir_all(&bin_dir)?;
    let mock_ssh = bin_dir.join("ssh");
    fs::write(
        &mock_ssh,
        "#!/bin/sh\n\
         printf '\\033]777;vmm-ready\\007'\n\
         printf 'INIT=%s\\n' \"$(stty size)\"\n\
         IFS= read -r cmd\n\
         printf 'AFTER=%s CMD=%s\\n' \"$(stty size)\" \"$cmd\"\n\
         exit 0\n",
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;

    let old_path = std::env::var("PATH").unwrap_or_default();
    let mut child = Command::new(worker_bin())
        .args([
            "shell",
            "--disk",
            disk_str,
            "--ip",
            "127.0.0.1",
            "--cols",
            "112",
            "--rows",
            "34",
        ])
        .env("PATH", format!("{}:{old_path}", bin_dir.display()))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;

    let mut child_stdin = child.stdin.take().ok_or_else(|| anyhow!("missing stdin"))?;
    let child_stdout = child
        .stdout
        .take()
        .ok_or_else(|| anyhow!("missing stdout"))?;

    let mut events: Vec<Value> = Vec::new();
    let mut sent_resize = false;
    for line in std::io::BufReader::new(child_stdout).lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let ev: Value = serde_json::from_str(&line)?;
        let saw_init = ev["event"] == "shell"
            && ev["state"] == "data"
            && ev["detail"].as_str().is_some_and(|d| d.contains("INIT="));
        events.push(ev);
        if saw_init && !sent_resize {
            sent_resize = true;
            writeln!(child_stdin, r#"{{"op":"resize","cols":136,"rows":44}}"#)?;
            child_stdin.flush()?;
            thread::sleep(Duration::from_millis(40));
            writeln!(child_stdin, r#"{{"op":"input","data":"hello\n"}}"#)?;
            child_stdin.flush()?;
        }
    }
    let code = child.wait()?.code().unwrap_or(1);
    assert_eq!(code, 0, "{events:?}");
    assert!(
        events
            .iter()
            .any(|e| e["event"] == "shell" && e["state"] == "ready" && e["ip"] == "127.0.0.1"),
        "expected shell ready event: {events:?}"
    );
    let combined: String = events
        .iter()
        .filter(|e| e["event"] == "shell" && e["state"] == "data")
        .filter_map(|e| e["detail"].as_str())
        .collect();
    assert!(
        !combined.contains("vmm-ready"),
        "internal ready marker leaked into terminal stream: {combined:?}"
    );
    assert!(
        combined.contains("INIT=34 112"),
        "initial openpty winsize not applied: {combined:?}"
    );
    assert!(
        combined.contains("AFTER=44 136") && combined.contains("CMD=hello"),
        "dynamic TIOCSWINSZ resize or raw input failed: {combined:?}"
    );
    assert!(
        events
            .iter()
            .any(|e| e["event"] == "shell" && e["state"] == "done"),
        "expected shell done event: {events:?}"
    );

    // 3. When passed a stale pre-pause `--ip` (e.g. 192.0.2.99 fails), `shell` automatically
    //    rediscovers the resumed VM's live DHCP IP (127.0.0.1) and connects cleanly!
    let vm_mac = one_event(&cli(&["status", "--disk", disk_str])?.stdout)?["mac"]
        .as_str()
        .ok_or_else(|| anyhow!("missing vm mac"))?
        .to_string();
    let resume_listener = TcpListener::bind("127.0.0.1:0")?;
    let resume_port = resume_listener.local_addr()?.port();
    let resume_leases = dir.join("resume_leases");
    fs::write(
        &resume_leases,
        format!("{{\n\tname=vm-1\n\tip_address=127.0.0.1\n\thw_address=1,{vm_mac}\n}}\n"),
    )?;
    fs::write(
        &mock_ssh,
        format!(
            "#!/bin/sh\n\
             case \"$*\" in\n\
               *192.0.2.99*) echo 'Connection refused' >&2; exit 255 ;;\n\
               *'cat /sys/class/net/'*) printf '00:00:00:00:00:00\\n%s\\n' '{vm_mac}'; exit 0 ;;\n\
             esac\n\
             printf '\\033]777;vmm-ready\\007RESUMED_OK\\n'\n\
             exit 0\n"
        ),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;

    let mut resumed_child = Command::new(worker_bin())
        .args(["shell", "--disk", disk_str, "--ip", "192.0.2.99"])
        .env("VMM_DHCP_LEASES", &resume_leases)
        .env("VMM_SSH_PORT", resume_port.to_string())
        .env("PATH", format!("{}:{old_path}", bin_dir.display()))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let _hold_stdin = resumed_child.stdin.take();
    let mut resumed_out = String::new();
    if let Some(mut out) = resumed_child.stdout.take() {
        out.read_to_string(&mut resumed_out)?;
    }
    assert!(
        resumed_child.wait()?.success(),
        "shell rediscovery after stale pre-pause IP failed: {resumed_out}"
    );
    let resumed_events: Vec<Value> = resumed_out
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(serde_json::from_str)
        .collect::<std::result::Result<_, _>>()?;
    assert!(
        resumed_events
            .iter()
            .any(|e| e["event"] == "shell" && e["state"] == "ready" && e["ip"] == "127.0.0.1"),
        "expected shell ready on rediscovered 127.0.0.1: {resumed_events:?}"
    );
    assert!(
        resumed_events.iter().any(|e| e["detail"]
            .as_str()
            .is_some_and(|d| d.contains("RESUMED_OK"))),
        "expected RESUMED_OK output: {resumed_events:?}"
    );

    // 4. In-band MAC check inside `shell`: if `--ip` points to another running VM (emitting pre-auth
    //    banner text without `vmm-ready` and exiting 42), `shell` must NOT emit a false `ready` on the
    //    wrong IP and must automatically rediscover and connect to this VM's real IP (127.0.0.1)!
    fs::write(
        &mock_ssh,
        format!(
            "#!/bin/sh\n\
             case \"$*\" in\n\
               *192.0.2.88*) printf 'Banner before auth\\n'; echo 'SSH address belongs to another virtual machine.' >&2; exit 42 ;;\n\
               *'cat /sys/class/net/'*) printf '00:00:00:00:00:00\\n%s\\n' '{vm_mac}'; exit 0 ;;\n\
             esac\n\
             printf '\\033]777;vmm-ready\\007RIGHT_VM_OK\\n'\n\
             exit 0\n"
        ),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;

    let mut wrong_ip_child = Command::new(worker_bin())
        .args(["shell", "--disk", disk_str, "--ip", "192.0.2.88"])
        .env("VMM_DHCP_LEASES", &resume_leases)
        .env("VMM_SSH_PORT", resume_port.to_string())
        .env("PATH", format!("{}:{old_path}", bin_dir.display()))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let _hold_wrong_stdin = wrong_ip_child.stdin.take();
    let mut wrong_ip_out = String::new();
    if let Some(mut out) = wrong_ip_child.stdout.take() {
        out.read_to_string(&mut wrong_ip_out)?;
    }
    assert!(
        wrong_ip_child.wait()?.success(),
        "shell recovery after wrong-MAC guest failed: {wrong_ip_out}"
    );
    let wrong_ip_events: Vec<Value> = wrong_ip_out
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(serde_json::from_str)
        .collect::<std::result::Result<_, _>>()?;
    assert!(
        !wrong_ip_events
            .iter()
            .any(|e| e["event"] == "shell" && e["state"] == "ready" && e["ip"] == "192.0.2.88"),
        "wrong-MAC guest without vmm-ready must NEVER emit shell ready: {wrong_ip_events:?}"
    );
    assert!(
        !wrong_ip_events.iter().any(|e| e["detail"]
            .as_str()
            .is_some_and(|d| d.contains("Banner before auth"))),
        "pre-auth banner from wrong guest must not leak into shell stream: {wrong_ip_events:?}"
    );
    assert!(
        wrong_ip_events
            .iter()
            .any(|e| e["event"] == "shell" && e["state"] == "ready" && e["ip"] == "127.0.0.1"),
        "expected shell ready on verified 127.0.0.1: {wrong_ip_events:?}"
    );

    // 5. Reassigned DHCP lease conflict: if `--ip 192.0.2.50` is owned by another MAC in newest
    //    `bootpd` lease, `shell` skips `192.0.2.50` without even invoking `ssh` on it!
    let shell_log = dir.join("shell-conflict.log");
    fs::write(
        &resume_leases,
        format!(
            "{{\n\tname=old\n\tip_address=192.0.2.50\n\thw_address=1,{vm_mac}\n\tlease=0x6b130100\n}}\n\
             {{\n\tname=other\n\tip_address=192.0.2.50\n\thw_address=1,02:56:4d:4d:de:ad\n\tlease=0x6b130900\n}}\n\
             {{\n\tname=vm-1\n\tip_address=127.0.0.1\n\thw_address=1,{vm_mac}\n\tlease=0x6b130950\n}}\n"
        ),
    )?;
    fs::write(
        &mock_ssh,
        format!(
            "#!/bin/sh\n\
             echo \"ARGS=$*\" >> \"{}\"\n\
             case \"$*\" in\n\
               *'cat /sys/class/net/'*) printf '00:00:00:00:00:00\\n%s\\n' '{vm_mac}'; exit 0 ;;\n\
             esac\n\
             printf '\\033]777;vmm-ready\\007LEASE_CONFLICT_OK\\n'\n\
             exit 0\n",
            shell_log.display()
        ),
    )?;
    fs::set_permissions(&mock_ssh, fs::Permissions::from_mode(0o755))?;
    let mut lease_child = Command::new(worker_bin())
        .args(["shell", "--disk", disk_str, "--ip", "192.0.2.50"])
        .env("VMM_DHCP_LEASES", &resume_leases)
        .env("VMM_SSH_PORT", resume_port.to_string())
        .env("PATH", format!("{}:{old_path}", bin_dir.display()))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let _hold_lease_stdin = lease_child.stdin.take();
    let mut lease_out = String::new();
    if let Some(mut out) = lease_child.stdout.take() {
        out.read_to_string(&mut lease_out)?;
    }
    assert!(lease_child.wait()?.success(), "{lease_out}");
    let conflict_logged = fs::read_to_string(&shell_log)?;
    assert!(
        !conflict_logged.contains("192.0.2.50"),
        "reassigned DHCP IP must be skipped before invoking ssh: {conflict_logged}"
    );
    drop(resume_listener);

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn snapshot_clone_rename_delete_pause_hardware_disk_and_status() -> Result<()> {
    let dir = temp_dir()?;
    let dir_str = dir.to_str().ok_or_else(|| anyhow!("non-utf8 dir"))?;
    let gib = 1024 * 1024 * 1024u64;

    // Empty status
    let empty = one_event(&cli(&["status", "--dir", dir_str])?.stdout)?;
    assert_eq!(empty["snapshotReady"], false);
    assert_eq!(empty["goldenReady"], false);

    // Snapshot requires partitioned disk AND ssh-ok proof.
    let snap_disk = dir.join("snapshots/debian/disk.img");
    if let Some(parent) = snap_disk.parent() {
        fs::create_dir_all(parent)?;
    }
    let f = fs::File::create(&snap_disk)?;
    f.set_len(8 * gib)?;
    drop(f);
    assert!(!cli(&["snapshot", "--dir", dir_str])?.status.success());

    write_guest_mbr(&snap_disk, 8 * gib)?;
    fs::write(dir.join("snapshots/debian/nvram.bin"), b"efi-vars")?;
    assert!(
        String::from_utf8_lossy(&cli(&["snapshot", "--dir", dir_str])?.stdout)
            .contains("SSH has not logged in")
    );

    fs::create_dir_all(dir.join("ssh"))?;
    fs::write(dir.join("ssh/ssh-ok"), b"debian ok\n")?;
    let saved = cli(&["snapshot", "--dir", dir_str])?;
    assert!(saved.status.success());
    assert!(dir.join("snapshots/debian/ready").is_file());

    // Suggest name, clone named & default, reject traversal/duplicates/reserved name.
    let suggested = one_event(&cli(&["name"])?.stdout)?;
    assert!(suggested["detail"]
        .as_str()
        .unwrap_or("")
        .starts_with("My Debian "));

    assert!(!cli(&["clone", "--dir", dir_str, "--name", "../bad"])?
        .status
        .success());
    assert!(!cli(&["clone", "--dir", dir_str, "--name", "debian"])?
        .status
        .success());

    let lab_out = cli(&["clone", "--dir", dir_str, "--name", "lab"])?;
    assert!(lab_out.status.success());
    assert!(!cli(&["clone", "--dir", dir_str, "--name", "lab"])?
        .status
        .success());

    let auto_out = cli(&["clone", "--dir", dir_str])?;
    assert!(auto_out.status.success());
    let auto_disk = dir.join("machines/debian-2/disk.img");
    assert!(auto_disk.is_file());
    assert_eq!(
        fs::read(dir.join("machines/debian-2/nvram.bin"))?,
        b"efi-vars"
    );

    // Rename & delete preserve Rust-owned key and MAC, and never collide with a new clone of the old name
    let lab_disk = dir.join("machines/lab/disk.img");
    let lab_str = lab_disk.to_str().ok_or_else(|| anyhow!("non-utf8"))?;
    let lab_before = one_event(&cli(&["status", "--disk", lab_str])?.stdout)?;
    let lab_key = lab_before["key"]
        .as_str()
        .ok_or_else(|| anyhow!("missing key"))?
        .to_string();
    let lab_mac = lab_before["mac"]
        .as_str()
        .ok_or_else(|| anyhow!("missing mac"))?
        .to_string();
    let lab_mid = fs::read(dir.join("machines/lab/machine-id"))?;
    assert_eq!(lab_mid.len(), 70);
    assert!(lab_mid.starts_with(b"bplist00"));

    let renamed = cli(&[
        "rename", "--dir", dir_str, "--disk", lab_str, "--name", "Prod VM",
    ])?;
    assert!(renamed.status.success());
    let prod_disk = dir.join("machines/Prod VM/disk.img");
    let prod_str = prod_disk.to_str().ok_or_else(|| anyhow!("non-utf8"))?;
    assert!(prod_disk.is_file());
    let prod_after = one_event(&cli(&["status", "--disk", prod_str])?.stdout)?;
    assert_eq!(prod_after["key"].as_str(), Some(lab_key.as_str()));
    assert_eq!(prod_after["mac"].as_str(), Some(lab_mac.as_str()));

    let relab_out = cli(&["clone", "--dir", dir_str, "--name", "lab"])?;
    assert!(relab_out.status.success());
    let relab_after = one_event(&cli(&["status", "--disk", lab_str])?.stdout)?;
    assert_ne!(relab_after["key"].as_str(), Some(lab_key.as_str()));
    assert_ne!(fs::read(dir.join("machines/lab/machine-id"))?, lab_mid);
    // Stale paused.png beside an unpaused VM must never be reported as a pause preview.
    fs::write(dir.join("machines/lab/paused.png"), b"stale")?;
    let relab_status = one_event(&cli(&["status", "--disk", lab_str])?.stdout)?;
    assert_eq!(relab_status["paused"], false);
    assert!(relab_status["preview"].is_null());
    assert!(cli(&["delete", "--dir", dir_str, "--disk", lab_str])?
        .status
        .success());

    let auto_str = auto_disk.to_str().ok_or_else(|| anyhow!("non-utf8"))?;
    assert!(cli(&["delete", "--dir", dir_str, "--disk", auto_str])?
        .status
        .success());
    assert!(!auto_disk.exists());

    // Hardware & Disk resize + live guest partition growth + pause lock
    let hw_set = cli(&[
        "hardware",
        "--disk",
        prod_str,
        "--cpu",
        "4",
        "--memory-gb",
        "8",
    ])?;
    assert!(hw_set.status.success());
    assert_eq!(one_event(&hw_set.stdout)?["memoryGB"], 8);

    let grown = cli(&["disk", "--disk", prod_str, "--gb", "24"])?;
    assert!(grown.status.success());
    assert_eq!(one_event(&grown.stdout)?["diskGB"], 24);

    write_guest_mbr(&prod_disk, 18 * gib)?;
    let min_check = one_event(&cli(&["disk", "--disk", prod_str])?.stdout)?;
    assert_eq!(min_check["diskGB"], 24);
    assert_eq!(min_check["minDiskGB"], 18);
    assert!(!cli(&["disk", "--disk", prod_str, "--gb", "12"])?
        .status
        .success());

    // Pause requires paused.vzvmsave, locks hardware/disk edits, and unpause cleans all three files.
    assert!(!cli(&["pause", "--disk", prod_str])?.status.success());
    let prod_dir = dir.join("machines/Prod VM");
    fs::write(prod_dir.join("paused.vzvmsave"), b"vz")?;
    fs::write(prod_dir.join("paused.png"), b"png")?;
    assert!(cli(&["pause", "--disk", prod_str])?.status.success());

    assert!(!cli(&[
        "hardware",
        "--disk",
        prod_str,
        "--cpu",
        "2",
        "--memory-gb",
        "4"
    ])?
    .status
    .success());
    assert!(!cli(&["disk", "--disk", prod_str, "--gb", "30"])?
        .status
        .success());

    let st_dir = one_event(&cli(&["status", "--dir", dir_str])?.stdout)?;
    assert_eq!(st_dir["snapshotReady"], true);
    assert_eq!(st_dir["goldenReady"], true);
    assert_eq!(st_dir["machines"][0]["name"], "Prod VM");
    assert_eq!(
        st_dir["machines"][0]["key"].as_str(),
        Some(lab_key.as_str())
    );
    assert_eq!(st_dir["machines"][0]["paused"], true);
    assert!(st_dir["machines"][0]["preview"]
        .as_str()
        .unwrap_or("")
        .ends_with("Prod VM/paused.png"));

    let st_disk = one_event(&cli(&["status", "--disk", prod_str])?.stdout)?;
    assert_eq!(st_disk["paused"], true);
    assert!(st_disk["preview"]
        .as_str()
        .unwrap_or("")
        .ends_with("Prod VM/paused.png"));
    assert_eq!(st_disk["mac"].as_str(), Some(lab_mac.as_str()));

    assert!(cli(&["unpause", "--disk", prod_str])?.status.success());
    assert!(!prod_dir.join("paused").exists());
    assert!(!prod_dir.join("paused.vzvmsave").exists());
    assert!(!prod_dir.join("paused.png").exists());

    // Consolidated `status --disk` returns CPU, memory, disk bounds, and self-heals SSH keys on `--prepare`.
    let st_consolidated = one_event(&cli(&["status", "--disk", prod_str])?.stdout)?;
    assert_eq!(st_consolidated["cpu"], 4);
    assert_eq!(st_consolidated["memoryGB"], 8);
    assert_eq!(st_consolidated["diskGB"], 24);
    assert_eq!(st_consolidated["minDiskGB"], 18);
    assert_eq!(st_consolidated["maxDiskGB"], 510);

    // Delete `ssh/` folder and run `status --disk <prod> --prepare`: Rust regenerates `id_ed25519` (0600),
    // writes `authorized_keys`, and refreshes `cidata.img` with the new public key!
    let seed_before = fs::read(prod_dir.join("cidata.img"))?;
    fs::remove_dir_all(dir.join("ssh"))?;
    let prep = cli(&["status", "--disk", prod_str, "--prepare"])?;
    assert!(prep.status.success());
    let regen_key = dir.join("ssh/id_ed25519");
    assert!(
        regen_key.is_file(),
        "--prepare must self-heal missing host SSH key"
    );
    assert_eq!(
        fs::metadata(&regen_key)?.permissions().mode() & 0o777,
        0o600
    );
    let new_pub = fs::read_to_string(dir.join("ssh/authorized_keys"))?;
    assert!(new_pub.trim().starts_with("ssh-ed25519 "));
    let seed_after = fs::read(prod_dir.join("cidata.img"))?;
    assert_ne!(
        seed_before, seed_after,
        "--prepare must refresh cidata.img for rotated SSH key"
    );
    let shared_after = fs::read_to_string(prod_dir.join("ssh-keys/authorized_keys"))?;
    assert!(
        shared_after.contains(new_pub.trim()),
        "refreshed ssh-keys/authorized_keys must contain newly generated public key"
    );

    // `ssh-command` repairs widened key permissions, honors VMM_SSH_PORT, rejects bad IPs, and writes 0700 launcher.
    fs::set_permissions(&regen_key, fs::Permissions::from_mode(0o644))?;
    assert!(!cli(&[
        "ssh-command",
        "--disk",
        prod_str,
        "--ip=-oProxyCommand=evil"
    ])?
    .status
    .success());
    let ssh_cmd_out = Command::new(worker_bin())
        .args([
            "ssh-command",
            "--disk",
            prod_str,
            "--ip",
            "198.51.100.42",
            "--launcher",
        ])
        .env("VMM_SSH_PORT", "2222")
        .output()?;
    assert!(ssh_cmd_out.status.success());
    assert_eq!(
        fs::metadata(&regen_key)?.permissions().mode() & 0o777,
        0o600,
        "ssh-command must repair 0644 private key back to 0600"
    );
    let ssh_cmd_ev = one_event(&ssh_cmd_out.stdout)?;
    let cmd_line = ssh_cmd_ev["sshCommand"].as_str().unwrap_or("");
    assert!(cmd_line.contains("-F /dev/null"));
    assert!(cmd_line.contains("-o IdentityAgent=none"));
    assert!(cmd_line.contains("-p 2222"));
    assert!(cmd_line.ends_with("-- debian@198.51.100.42"));
    let launcher_path = PathBuf::from(ssh_cmd_ev["path"].as_str().unwrap_or(""));
    assert!(launcher_path.is_file());
    assert_eq!(
        fs::metadata(&launcher_path)?.permissions().mode() & 0o777,
        0o700
    );

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn mcp_stdio_tools_create_fork_configure_shares_and_delete() -> Result<()> {
    let dir = temp_dir()?;
    let snap_disk = dir.join("snapshots/debian/disk.img");
    fs::create_dir_all(snap_disk.parent().unwrap())?;
    fs::File::create(&snap_disk)?.set_len(8 * 1024 * 1024 * 1024)?;
    write_guest_mbr(&snap_disk, 8 * 1024 * 1024 * 1024)?;
    fs::write(dir.join("snapshots/debian/nvram.bin"), b"nvram")?;
    fs::create_dir_all(dir.join("ssh"))?;
    fs::write(dir.join("ssh/ssh-ok"), b"debian ok\n")?;
    let dir_str = dir.to_str().ok_or_else(|| anyhow!("non-utf8 path"))?;
    assert!(cli(&["snapshot", "--dir", dir_str])?.status.success());

    let shared_host = dir.join("host-project");
    fs::create_dir_all(&shared_host)?;

    let mut child = Command::new(worker_bin())
        .args(["mcp", "--dir", dir_str])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut stdin = child.stdin.take().ok_or_else(|| anyhow!("no mcp stdin"))?;
    let mut stdout = std::io::BufReader::new(
        child.stdout.take().ok_or_else(|| anyhow!("no mcp stdout"))?,
    );

    fn rpc(
        stdin: &mut std::process::ChildStdin,
        stdout: &mut std::io::BufReader<std::process::ChildStdout>,
        req: Value,
    ) -> Result<Value> {
        let mut line = serde_json::to_vec(&req)?;
        line.push(b'\n');
        stdin.write_all(&line)?;
        stdin.flush()?;
        let mut out = String::new();
        stdout.read_line(&mut out)?;
        Ok(serde_json::from_str(&out)?)
    }

    let init = rpc(
        &mut stdin,
        &mut stdout,
        serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": { "protocolVersion": "2025-03-26" }
        }),
    )?;
    assert_eq!(init["result"]["serverInfo"]["name"], "virtual-machine-manager");

    // Notification expects no reply.
    stdin.write_all(b"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n")?;
    stdin.flush()?;

    let listed = rpc(
        &mut stdin,
        &mut stdout,
        serde_json::json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": { "name": "virtual_machine_list", "arguments": {} }
        }),
    )?;
    assert_eq!(listed["result"]["isError"], false);
    let list_body: Value = serde_json::from_str(
        listed["result"]["content"][0]["text"].as_str().unwrap(),
    )?;
    assert_eq!(list_body["snapshotReady"], true);
    assert_eq!(list_body["machines"].as_array().unwrap().len(), 0);

    // Create VM with VirtioFS shared folder (start: false).
    let created = rpc(
        &mut stdin,
        &mut stdout,
        serde_json::json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "virtual_machine_create",
                "arguments": {
                    "name": "Linux Build",
                    "cpu": 4,
                    "memoryGB": 4,
                    "diskGB": 12,
                    "start": false,
                    "sharedFolders": [
                        {
                            "hostPath": shared_host.display().to_string(),
                            "guestPath": "/mnt/project",
                            "readOnly": true
                        }
                    ]
                }
            }
        }),
    )?;
    assert_eq!(created["result"]["isError"], false, "create failed: {created}");
    let vm1: Value = serde_json::from_str(
        created["result"]["content"][0]["text"].as_str().unwrap(),
    )?;
    assert_eq!(vm1["name"], "Linux Build");
    assert_eq!(vm1["cpu"], 4);
    assert_eq!(vm1["memoryGB"], 4);
    assert_eq!(vm1["diskGB"], 12);
    assert_eq!(vm1["sharedFolders"][0]["guestPath"], "/mnt/project");

    // Verify cidata.img includes the VirtioFS mount command.
    let cidata = fs::read(dir.join("machines/Linux Build/cidata.img"))?;
    assert!(
        cidata.windows(b"vmmshare0 /mnt/project virtiofs ro,nofail".len()).any(|w| w == b"vmmshare0 /mnt/project virtiofs ro,nofail"),
        "cidata.img must configure virtiofs mount for shared folder"
    );

    // Fork a second VM from "Linux Build" via `cloneFrom`.
    let forked = rpc(
        &mut stdin,
        &mut stdout,
        serde_json::json!({
            "jsonrpc": "2.0",
            "id": 4,
            "method": "tools/call",
            "params": {
                "name": "virtual_machine_create",
                "arguments": {
                    "name": "Linux Experiment",
                    "cloneFrom": "Linux Build",
                    "start": false
                }
            }
        }),
    )?;
    assert_eq!(forked["result"]["isError"], false, "fork failed: {forked}");
    let vm2: Value = serde_json::from_str(
        forked["result"]["content"][0]["text"].as_str().unwrap(),
    )?;
    assert_eq!(vm2["name"], "Linux Experiment");
    assert_ne!(vm1["key"], vm2["key"]);
    assert_eq!(vm2["cpu"], 4, "fork preserves source VM hardware config");
    assert_eq!(vm2["sharedFolders"][0]["guestPath"], "/mnt/project", "fork preserves shared folders");

    // Delete forked VM via virtual_machine_control.
    let deleted = rpc(
        &mut stdin,
        &mut stdout,
        serde_json::json!({
            "jsonrpc": "2.0",
            "id": 5,
            "method": "tools/call",
            "params": {
                "name": "virtual_machine_control",
                "arguments": {
                    "vm": "Linux Experiment",
                    "action": "delete"
                }
            }
        }),
    )?;
    assert_eq!(deleted["result"]["isError"], false);

    drop(stdin);
    let status = child.wait()?;
    assert!(status.success());
    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn mcp_anki_sqlite_wal_backup_survives_vm_delete_and_restores_into_new_vm() -> Result<()> {
    let dir = temp_dir()?;
    let snap_disk = dir.join("snapshots/debian/disk.img");
    fs::create_dir_all(snap_disk.parent().unwrap())?;
    fs::File::create(&snap_disk)?.set_len(8 * 1024 * 1024 * 1024)?;
    write_guest_mbr(&snap_disk, 8 * 1024 * 1024 * 1024)?;
    fs::write(dir.join("snapshots/debian/nvram.bin"), b"nvram")?;
    fs::create_dir_all(dir.join("ssh"))?;
    fs::write(dir.join("ssh/ssh-ok"), b"debian ok\n")?;
    let dir_str = dir.to_str().ok_or_else(|| anyhow!("non-utf8 path"))?;
    assert!(cli(&["snapshot", "--dir", dir_str])?.status.success());

    // Simulated guest Anki data folder containing an active WAL-mode SQLite database (`collection.anki2`)
    // and media files while a writer connection holds uncheckpointed WAL frames.
    let anki_dir = dir.join("guest-fs/Anki2");
    let profile_dir = anki_dir.join("User 1");
    let media_dir = profile_dir.join("collection.media");
    fs::create_dir_all(&media_dir)?;
    fs::write(media_dir.join("card1.txt"), b"audio-placeholder")?;
    let db_path = profile_dir.join("collection.anki2");

    // Start a Python helper holding an open SQLite WAL transaction already committed to `-wal`
    // without checkpointing into `collection.anki2` (`wal_autocheckpoint = 0`).
    let mut wal_holder = Command::new("python3")
        .args([
            "-c",
            "import sqlite3, sys\n\
             conn = sqlite3.connect(sys.argv[1])\n\
             conn.execute('PRAGMA journal_mode=WAL')\n\
             conn.execute('PRAGMA wal_autocheckpoint=0')\n\
             conn.execute('CREATE TABLE notes (id INTEGER PRIMARY KEY, front TEXT, back TEXT)')\n\
             conn.execute(\"INSERT INTO notes (front, back) VALUES (' spaced ', ' repetition ')\")\n\
             conn.commit()\n\
             sys.stdout.write('READY\\n')\n\
             sys.stdout.flush()\n\
             sys.stdin.readline()\n",
        ])
        .arg(&db_path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut holder_out = std::io::BufReader::new(wal_holder.stdout.take().unwrap());
    let mut ready_line = String::new();
    holder_out.read_line(&mut ready_line)?;
    assert_eq!(ready_line.trim(), "READY");

    // Local TCP listener + mock `ssh` + mock guest `borg`/`borgmatic` shims executing locally so
    // `GUEST_BORGMATIC_DRIVER`'s real SQLite WAL checkpoint and in-VM restore run end-to-end.
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let port = listener.local_addr()?.port();
    let bin_dir = dir.join("bin");
    fs::create_dir_all(&bin_dir)?;
    let write_bin = |name: &str, body: &str| -> Result<()> {
        let p = bin_dir.join(name);
        fs::write(&p, body)?;
        fs::set_permissions(&p, fs::Permissions::from_mode(0o755))?;
        Ok(())
    };
    write_bin(
        "ssh",
        "#!/bin/sh\nfor last; do :; done\nexec sh -c \"$last\"\n",
    )?;
    write_bin(
        "sudo",
        "#!/bin/sh\nwhile [ $# -gt 0 ]; do\n  case \"$1\" in\n    -n|--preserve-env=*) shift ;;\n    *) break ;;\n  esac\ndone\nexec \"$@\"\n",
    )?;
    let guest_borg_repo = dir.join("guest-var-backups/vmm/borg");
    write_bin(
        "borgmatic",
        r#"#!/usr/bin/env python3
import json, os, sys, tarfile
args = sys.argv[1:]
yaml_path = args[args.index("-c") + 1]
repo = os.environ["VMM_TEST_GUEST_BORG_REPO"]
os.makedirs(repo, exist_ok=True)
if "repo-create" in args or "init" in args:
    open(os.path.join(repo, "config"), "w").write("[repository]\n")
    sys.exit(0)
if "prune" in args or "compact" in args:
    sys.exit(0)
if "create" in args:
    srcs = []
    in_src = False
    for line in open(yaml_path, encoding="utf-8"):
        s = line.strip()
        if s == "source_directories:":
            in_src = True
            continue
        if in_src:
            if s.startswith("- "):
                srcs.append(json.loads(s[2:]))
            elif s and not s.startswith('#'):
                in_src = False
    tar_path = os.path.join(repo, "vmm-test.tar")
    nfiles = orig = 0
    with tarfile.open(tar_path, "w") as tf:
        for src in srcs:
            tf.add(src, arcname=src.lstrip("/"))
            for dp, _, fns in os.walk(src):
                for fn in fns:
                    nfiles += 1
                    orig += os.path.getsize(os.path.join(dp, fn))
    open(os.path.join(repo, "config"), "w").write("[repository]\n")
    print(json.dumps({
        "archive": {
            "name": "vmm-test",
            "id": "a" * 64,
            "duration": 0.05,
            "stats": {"nfiles": nfiles, "original_size": orig, "deduplicated_size": orig}
        }
    }))
    sys.exit(0)
sys.exit(1)
"#,
    )?;
    write_bin(
        "borg",
        r#"#!/usr/bin/env python3
import json, os, sys, tarfile
args = sys.argv[1:]
if args and args[0] == "list":
    print(json.dumps({"archives": [{"name": "vmm-test", "id": "a" * 64, "start": "2026-12-09T12:00:00+00:00"}]}))
    sys.exit(0)
if args and args[0] == "extract":
    repo, _ = args[1].split("::", 1)
    with tarfile.open(os.path.join(repo, "vmm-test.tar"), "r") as tf:
        tf.extractall("/")
    sys.exit(0)
sys.exit(0)
"#,
    )?;
    let leases = dir.join("dhcpd_leases");
    fs::write(&leases, "")?;

    let old_path = std::env::var("PATH").unwrap_or_default();
    let mut child = Command::new(worker_bin())
        .args(["mcp", "--dir", dir_str])
        .env("VMM_DHCP_LEASES", &leases)
        .env("VMM_SSH_PORT", port.to_string())
        .env("VMM_TEST_GUEST_BORG_REPO", &guest_borg_repo)
        .env("PATH", format!("{}:{old_path}", bin_dir.display()))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = std::io::BufReader::new(child.stdout.take().unwrap());

    fn rpc_call(
        stdin: &mut std::process::ChildStdin,
        stdout: &mut std::io::BufReader<std::process::ChildStdout>,
        id: u64,
        tool: &str,
        arguments: Value,
    ) -> Result<Value> {
        let req = serde_json::json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": "tools/call",
            "params": { "name": tool, "arguments": arguments }
        });
        let mut line = serde_json::to_vec(&req)?;
        line.push(b'\n');
        stdin.write_all(&line)?;
        stdin.flush()?;
        let mut out = String::new();
        stdout.read_line(&mut out)?;
        let env: Value = serde_json::from_str(&out)?;
        assert_eq!(env["result"]["isError"], false, "tool {tool} failed: {env}");
        Ok(serde_json::from_str(
            env["result"]["content"][0]["text"].as_str().unwrap(),
        )?)
    }

    // 1. Create "My Debian Anki" and map its MAC in dhcpd_leases to 127.0.0.1.
    let anki_vm = rpc_call(
        &mut stdin,
        &mut stdout,
        1,
        "virtual_machine_create",
        serde_json::json!({ "name": "My Debian Anki", "start": false }),
    )?;
    let anki_disk = anki_vm["disk"].as_str().unwrap().to_string();
    let mac1 = one_event(&cli(&["status", "--disk", &anki_disk])?.stdout)?["mac"]
        .as_str()
        .unwrap()
        .replace(":0", ":");
    fs::write(
        &leases,
        format!("{{\n\tname=anki\n\tip_address=127.0.0.1\n\thw_address=1,{mac1}\n}}\n"),
    )?;

    // 2. Back up Anki into the in-VM Borg repo while `wal_holder` still holds the open WAL connection.
    let snap = rpc_call(
        &mut stdin,
        &mut stdout,
        2,
        "virtual_machine_backup",
        serde_json::json!({
            "action": "create",
            "vm": "My Debian Anki",
            "app": "Anki",
            "paths": [anki_dir.display().to_string()],
            "destination": guest_borg_repo.display().to_string(),
            "note": "after-study"
        }),
    )?;
    assert_eq!(snap["app"], "Anki");
    let repo_part = snap["archive"].as_str().unwrap().split("::").next().unwrap();
    assert_eq!(repo_part, guest_borg_repo.display().to_string());
    assert!(Path::new(repo_part).is_dir());
    assert!(!dir.join("backups").exists(), "no host backups/ directory should be created");

    // 3. Verify `list` reports the VM's in-guest backup.
    let listed = rpc_call(
        &mut stdin,
        &mut stdout,
        3,
        "virtual_machine_backup",
        serde_json::json!({ "action": "list", "vm": "My Debian Anki" }),
    )?;
    assert_eq!(listed["repoPath"], guest_borg_repo.display().to_string());
    assert_eq!(listed["backups"].as_array().unwrap().len(), 1);

    // 4. Close WAL holder and delete the simulated guest Anki2 directory, then restore in-place!
    drop(wal_holder.stdin.take());
    let _ = wal_holder.wait();
    fs::remove_dir_all(&anki_dir)?;

    let restored = rpc_call(
        &mut stdin,
        &mut stdout,
        4,
        "virtual_machine_backup",
        serde_json::json!({
            "action": "restore",
            "vm": "My Debian Anki",
            "preBackup": false
        }),
    )?;
    assert_eq!(restored["restored"], true);
    assert_eq!(fs::read(media_dir.join("card1.txt"))?, b"audio-placeholder");

    // 5. Query the restored `collection.anki2` directly to prove WAL cards were checkpointed intact.
    let verify_py = Command::new("python3")
        .args([
            "-c",
            "import sqlite3, sys\n\
             conn = sqlite3.connect(sys.argv[1])\n\
             rows = conn.execute('SELECT front, back FROM notes').fetchall()\n\
             assert rows == [(' spaced ', ' repetition ')], f'unexpected rows: {rows}'\n",
        ])
        .arg(&db_path)
        .output()?;
    assert!(
        verify_py.status.success(),
        "restored SQLite verification failed: {}",
        String::from_utf8_lossy(&verify_py.stderr)
    );

    drop(stdin);
    assert!(child.wait()?.success());
    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn swift_app_and_wizard_integration() -> Result<()> {
    let dir = temp_dir()?;
    let bin = dir.join("vmm-swift-e2e");
    let cache = dir.join("module-cache");
    let vmm_dir = dir.join("support");
    fs::create_dir_all(&cache)?;
    fs::create_dir_all(&vmm_dir)?;

    let target = format!("{}-apple-macosx14.0", std::env::consts::ARCH);
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let profile_dir = Path::new(worker_bin())
        .parent()
        .ok_or_else(|| anyhow!("worker binary has no parent dir"))?;
    let staticlib = profile_dir.join("libvirtual_machine_worker.a");
    let needs_staticlib = match (fs::metadata(&staticlib), fs::metadata(worker_bin())) {
        (Ok(lib_meta), Ok(bin_meta)) => lib_meta.modified()? < bin_meta.modified()?,
        _ => true,
    };
    if needs_staticlib {
        let mut build_lib = Command::new(env!("CARGO"));
        build_lib.current_dir(root).args(["build", "--lib", "--quiet"]);
        if profile_dir.ends_with("release") {
            build_lib.arg("--release");
        }
        let status = build_lib.status()?;
        assert!(status.success(), "cargo build --lib failed");
    }

    // 1. Typecheck the full app entry point including Sources/App.swift with warnings-as-errors.
    let typecheck = Command::new("swiftc")
        .current_dir(root)
        .args([
            "-typecheck",
            "-warnings-as-errors",
            "-disable-sandbox",
            "-module-cache-path",
        ])
        .arg(&cache)
        .arg("-pch-output-dir")
        .arg(&cache)
        .args([
            "-parse-as-library",
            "-target",
            &target,
            "-import-objc-header",
            "Sources/Bridge.h",
            "-framework",
            "SwiftUI",
            "-framework",
            "Combine",
            "-framework",
            "AppKit",
            "-framework",
            "Virtualization",
            "Sources/App.swift",
            "Sources/LibraryModel.swift",
            "Sources/Welcome.swift",
            "Sources/QuickStart.swift",
            "Sources/Guest.swift",
            "Sources/GuestSession.swift",
            "Sources/Install.swift",
            "Sources/Shell.swift",
            "Sources/Backups.swift",
            "Sources/Updates.swift",
            "Sources/GlassComponents.swift",
            "Sources/SidePanel.swift",
            "Sources/InspectorPanes.swift",
            "Sources/ControlServer.swift",
        ])
        .output()?;
    assert!(
        typecheck.status.success(),
        "App Swift typecheck failed:\n{}",
        String::from_utf8_lossy(&typecheck.stderr)
    );

    // 2. Compile and execute tests/app_test.swift against the real Swift sources and Rust worker.
    let compile = Command::new("swiftc")
        .current_dir(root)
        .args([
            "-warnings-as-errors",
            "-disable-sandbox",
            "-module-cache-path",
        ])
        .arg(&cache)
        .arg("-pch-output-dir")
        .arg(&cache)
        .args([
            "-parse-as-library",
            "-target",
            &target,
            "-import-objc-header",
            "Sources/Bridge.h",
            "-framework",
            "SwiftUI",
            "-framework",
            "Combine",
            "-framework",
            "AppKit",
            "-framework",
            "Virtualization",
            "-lsqlite3",
            "Sources/LibraryModel.swift",
            "Sources/Welcome.swift",
            "Sources/QuickStart.swift",
            "Sources/Guest.swift",
            "Sources/GuestSession.swift",
            "Sources/Install.swift",
            "Sources/Shell.swift",
            "Sources/Backups.swift",
            "Sources/Updates.swift",
            "Sources/GlassComponents.swift",
            "Sources/SidePanel.swift",
            "Sources/InspectorPanes.swift",
            "Sources/ControlServer.swift",
            "tests/app_test.swift",
        ])
        .arg(&staticlib)
        .arg("-o")
        .arg(&bin)
        .output()?;
    assert!(
        compile.status.success(),
        "Swift integration test compile failed:\n{}",
        String::from_utf8_lossy(&compile.stderr)
    );

    let signed = dir.join("vmm-swift-e2e-signed");
    let use_signed = fs::copy(&bin, &signed).is_ok()
        && Command::new("codesign")
            .current_dir(root)
            .args([
                "--force",
                "--sign",
                "-",
                "--entitlements",
                "virtual-machine-manager.entitlements",
            ])
            .arg(&signed)
            .output()
            .is_ok_and(|o| o.status.success())
        && Command::new(&signed)
            .env("VMM_CHECK_VZ", "1")
            .stderr(Stdio::null())
            .output()
            .is_ok_and(|o| o.status.success());

    let run = Command::new(if use_signed { &signed } else { &bin })
        .env("VMM_DIR", &vmm_dir)
        .env("VMM_WORKER", worker_bin())
        .env("VMM_VZ_TESTS", if use_signed { "1" } else { "0" })
        .output()?;
    assert!(
        run.status.success(),
        "Swift integration test failed:\nstdout: {}\nstderr: {}",
        String::from_utf8_lossy(&run.stdout),
        String::from_utf8_lossy(&run.stderr)
    );
    assert!(String::from_utf8_lossy(&run.stdout).contains("SWIFT_APP_TESTS_OK"));

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

extern "C" fn e2e_control_wake(ctx: u64) {
    if ctx != 0 {
        let tx = unsafe { &*(ctx as *const Sender<()>) };
        let _ = tx.send(());
    }
}

#[test]
fn rust_ffi_control_server_and_mcp_live_bridge_round_trip() -> Result<()> {
    use virtual_machine_worker::ffi::{
        vmm_buf_free, vmm_control_free, vmm_control_next_request, vmm_control_reply,
        vmm_control_start, VmmControl,
    };
    use virtual_machine_worker::mcp::McpServer;

    let dir = temp_dir()?;
    let snap = dir.join("snapshots/debian");
    fs::create_dir_all(&snap)?;
    let snap_disk = snap.join("disk.img");
    {
        let mut f = fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(&snap_disk)?;
        f.set_len(8 * 1024 * 1024 * 1024)?;
        f.seek(SeekFrom::Start(510))?;
        f.write_all(&[0x55, 0xaa])?;
        f.sync_all()?;
    }
    fs::write(snap.join("nvram.bin"), b"nvram")?;
    fs::create_dir_all(dir.join("ssh"))?;
    fs::write(dir.join("ssh/ssh-ok"), b"debian ok\n")?;
    fs::write(dir.join("ssh/authorized_keys"), b"ssh-ed25519 AAAATEST\n")?;
    virtual_machine_worker::snapshot::save(&dir)?;

    let shared_dir = dir.join("host-share");
    fs::create_dir_all(&shared_dir)?;

    let (wake_tx, wake_rx) = mpsc::channel::<()>();
    let wake_ptr = Box::into_raw(Box::new(wake_tx));
    let dir_str = dir.display().to_string();
    let mut port = 0u16;
    let server_ptr = unsafe {
        vmm_control_start(
            dir_str.as_ptr(),
            dir_str.len(),
            e2e_control_wake,
            wake_ptr as u64,
            &mut port,
        )
    };
    assert!(!server_ptr.is_null() && port > 0);

    let server_addr = server_ptr as usize;
    let host_support = dir.clone();
    let responder = thread::spawn(move || {
        while wake_rx.recv().is_ok() {
            let srv = server_addr as *const VmmControl;
            loop {
                let mut req_id = 0u64;
                let raw = unsafe { vmm_control_next_request(srv, &mut req_id) };
                if raw.present == 0 {
                    unsafe { vmm_buf_free(raw) };
                    break;
                }
                let text = if raw.ptr.is_null() || raw.len == 0 {
                    String::new()
                } else {
                    let slice = unsafe { std::slice::from_raw_parts(raw.ptr, raw.len) };
                    String::from_utf8_lossy(slice).into_owned()
                };
                unsafe { vmm_buf_free(raw) };

                let req: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
                let op = req.get("op").and_then(Value::as_str).unwrap_or("");
                let reply = match op {
                    "list" => serde_json::json!({
                        "ok": true,
                        "snapshotReady": true,
                        "minCPU": 1,
                        "maxCPU": 6,
                        "minMemoryGB": 1,
                        "maxMemoryGB": 16,
                        "live": {}
                    }),
                    "pre-create" | "pre-configure" => serde_json::json!({
                        "ok": true,
                        "minCPU": 1,
                        "maxCPU": 6,
                        "minMemoryGB": 1,
                        "maxMemoryGB": 16,
                    }),
                    "post-create" | "refresh" => serde_json::json!({
                        "ok": true,
                        "disk": req.get("disk").cloned().unwrap_or(Value::Null),
                        "minCPU": 1,
                        "maxCPU": 6,
                        "minMemoryGB": 1,
                        "maxMemoryGB": 16,
                        "live": { "state": "stopped", "sshReady": false }
                    }),
                    "vm-action" => {
                        let action = req.get("action").and_then(Value::as_str).unwrap_or("");
                        let disk =
                            PathBuf::from(req.get("disk").and_then(Value::as_str).unwrap_or(""));
                        match action {
                            "rename" => {
                                let name = req.get("name").and_then(Value::as_str).unwrap_or("");
                                match virtual_machine_worker::snapshot::rename_machine(
                                    &host_support,
                                    &disk,
                                    name,
                                ) {
                                    Ok(saved) => serde_json::json!({
                                        "ok": true,
                                        "disk": saved.disk.display().to_string(),
                                        "maxCPU": 6,
                                        "maxMemoryGB": 16,
                                        "live": { "state": "stopped", "sshReady": false }
                                    }),
                                    Err(e) => {
                                        serde_json::json!({"ok": false, "error": e.to_string()})
                                    }
                                }
                            }
                            "delete" => {
                                let key = req.get("key").and_then(Value::as_str).unwrap_or("");
                                let name = req.get("name").and_then(Value::as_str).unwrap_or("");
                                match virtual_machine_worker::snapshot::delete_machine(
                                    &host_support,
                                    &disk,
                                ) {
                                    Ok(_) => {
                                        serde_json::json!({"ok": true, "deleted": name, "key": key})
                                    }
                                    Err(e) => {
                                        serde_json::json!({"ok": false, "error": e.to_string()})
                                    }
                                }
                            }
                            _ => serde_json::json!({
                                "ok": true,
                                "disk": disk.display().to_string(),
                                "maxCPU": 6,
                                "maxMemoryGB": 16,
                                "live": { "state": "stopped", "sshReady": false }
                            }),
                        }
                    }
                    _ => serde_json::json!({"ok": false, "error": "unknown op"}),
                };
                let reply_str = reply.to_string();
                unsafe {
                    vmm_control_reply(srv, req_id, reply_str.as_ptr(), reply_str.len());
                }
            }
        }
    });

    let info_path = dir.join("control.json");
    assert!(info_path.is_file());
    assert_eq!(fs::metadata(&info_path)?.permissions().mode() & 0o777, 0o600);

    let mut mcp = McpServer::new(dir.clone());
    let listed = mcp.call_tool("virtual_machine_list", &serde_json::json!({}))?;
    assert_eq!(listed["appRunning"], true);
    assert_eq!(listed["snapshotReady"], true);

    let created = mcp.call_tool(
        "virtual_machine_create",
        &serde_json::json!({
            "name": "MCP Live Base",
            "start": false,
            "cpu": 32,
            "memoryGB": 4,
            "sharedFolders": [
                {"hostPath": shared_dir.display().to_string(), "guestPath": "/mnt/share", "readOnly": false}
            ]
        }),
    )?;
    assert_eq!(created["name"], "MCP Live Base");
    assert_eq!(created["cpu"], 6, "CPU clamped to host maxCPU=6");
    assert_eq!(created["sharedFolders"].as_array().unwrap().len(), 1);

    let configured = mcp.call_tool(
        "virtual_machine_control",
        &serde_json::json!({
            "vm": "MCP Live Base",
            "action": "configure",
            "cpu": 2,
            "diskGB": 12,
        }),
    )?;
    assert_eq!(configured["cpu"], 2);
    assert_eq!(configured["diskGB"], 12);

    let renamed = mcp.call_tool(
        "virtual_machine_control",
        &serde_json::json!({
            "vm": "MCP Live Base",
            "action": "rename",
            "name": "MCP Live Renamed",
        }),
    )?;
    assert_eq!(renamed["name"], "MCP Live Renamed");

    let deleted = mcp.call_tool(
        "virtual_machine_control",
        &serde_json::json!({
            "vm": "MCP Live Renamed",
            "action": "delete",
        }),
    )?;
    assert_eq!(deleted["ok"], true);

    unsafe {
        vmm_control_free(server_ptr);
        drop(Box::from_raw(wake_ptr));
    }
    let _ = responder.join();
    assert!(!info_path.exists(), "control.json removed on vmm_control_free");

    let offline_list = mcp.call_tool("virtual_machine_list", &serde_json::json!({}))?;
    assert_eq!(offline_list["appRunning"], false);

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}
