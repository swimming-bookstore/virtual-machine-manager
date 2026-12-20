//! Core library for Virtual Machine Manager: OpenPGP-verified Debian download & preseed patching,
//! APFS sparse snapshots & clones, cloud-init NoCloud seeds, MAC-verified SSH & PTY shell bridge,
//! VT100 terminal emulation, and safe C-ABI bridge for the native macOS UI.

pub mod apt;
pub mod authorized_keys;
pub mod backup;
pub mod backup_schema;
pub mod backup_yaml;
pub mod checkpoint;
pub mod console;
pub mod control;
pub mod disk;
pub mod ffi;
pub mod gui;
pub mod hardware;
pub mod mcp;
pub mod memory;
pub mod offline_fs;
pub mod pause;
pub mod plugin;
pub mod ports;
pub mod preseed;
pub mod remote;
pub mod seed;
pub mod share;
pub mod shell;
pub mod snapshot;
pub mod sqlite;
pub mod ssh;
pub mod ui;
pub mod verify;
pub mod vt;
pub mod webdav;

use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde::Serialize;

pub const STEPS: [&str; 10] = [
    "key", "sums", "sign", "check", "download", "verify", "sshkey", "preseed", "disk", "patch",
];

pub(crate) fn partial_path(dest: &Path) -> PathBuf {
    let mut os = dest.as_os_str().to_os_string();
    os.push(".partial");
    PathBuf::from(os)
}

pub(crate) fn unique_partial_path(dest: &Path) -> PathBuf {
    use std::sync::atomic::{AtomicU64, Ordering};
    static SEQ: AtomicU64 = AtomicU64::new(1);
    let n = SEQ.fetch_add(1, Ordering::Relaxed);
    let mut os = dest.as_os_str().to_os_string();
    os.push(format!(".partial.{}-{n}", std::process::id()));
    PathBuf::from(os)
}

pub(crate) fn write_atomic(dest: &Path, body: &[u8]) -> Result<()> {
    let tmp = unique_partial_path(dest);
    let res = (|| -> Result<()> {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        file.write_all(body)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp, dest)?;
        Ok(())
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res
}

pub(crate) fn le_u32(buf: &[u8], at: usize) -> Option<u32> {
    buf.get(at..at + 4)?.try_into().ok().map(u32::from_le_bytes)
}

pub(crate) fn le_u64(buf: &[u8], at: usize) -> Option<u64> {
    buf.get(at..at + 8)?.try_into().ok().map(u64::from_le_bytes)
}

pub(crate) fn short_sha256_hex(prefix: &str, data: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let d = Sha256::digest(data);
    format!("{prefix}{:02x}{:02x}{:02x}{:02x}", d[0], d[1], d[2], d[3])
}

/// Howard Hinnant's civil-from-days algorithm: zero-dependency UTC `(year, month, day)`.
pub(crate) fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    let year = if m <= 2 { y + 1 } else { y };
    (year, m, d)
}

/// Collapse `.`, `..`, and empty segments into an absolute guest path that never escapes `/`.
pub(crate) fn normalize_guest_path(raw: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            other => parts.push(other),
        }
    }
    format!("/{}", parts.join("/"))
}

pub(crate) fn join_guest_path(dir: &str, name: &str) -> String {
    if dir == "/" {
        format!("/{name}")
    } else {
        format!("{dir}/{name}")
    }
}

/// Standard RFC 4648 base64 encoder (zero extra crate dependencies).
pub fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((n >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 0x3F) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 0x3F) as usize] as char
        } else {
            '='
        });
    }
    out
}

/// Standard RFC 4648 base64 decoder.
pub fn base64_decode(input: &str) -> Option<Vec<u8>> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let (quads, rest) = input.as_bytes().as_chunks::<4>();
    if quads.is_empty() || !rest.is_empty() {
        return None;
    }
    let last = quads.len() - 1;
    let mut out = Vec::with_capacity(quads.len() * 3);
    for (i, &[a, b, c, d]) in quads.iter().enumerate() {
        let (a, b) = (val(a)?, val(b)?);
        out.push((a << 2) | (b >> 4));
        match (c, d) {
            (b'=', b'=') if i == last => {}
            (c, b'=') if i == last => out.push((b << 4) | (val(c)? >> 2)),
            (c, d) => {
                let (c, d) = (val(c)?, val(d)?);
                out.extend([(b << 4) | (c >> 2), (c << 6) | d]);
            }
        }
    }
    Some(out)
}

pub(crate) fn json_opt_str(v: &serde_json::Value, key: &str) -> Option<String> {
    v.get(key)
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

pub(crate) fn json_opt_u32(v: &serde_json::Value, key: &str) -> Option<u32> {
    v.get(key)
        .and_then(serde_json::Value::as_u64)
        .and_then(|n| u32::try_from(n).ok())
}

pub(crate) fn json_opt_u64(v: &serde_json::Value, key: &str) -> Option<u64> {
    v.get(key).and_then(serde_json::Value::as_u64)
}

pub(crate) fn json_parse_shares(v: &serde_json::Value) -> Result<Option<Vec<share::SharedFolder>>> {
    let Some(val) = v
        .get("sharedFolders")
        .or_else(|| v.get("shared_folders"))
        .or_else(|| v.get("shares"))
    else {
        return Ok(None);
    };
    if val.is_null() {
        return Ok(None);
    }
    serde_json::from_value(val.clone())
        .map(Some)
        .map_err(|err| anyhow!("invalid sharedFolders: {err}"))
}

#[derive(Default, Serialize)]
pub struct Event<'a> {
    pub event: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub step: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub state: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub received: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub disk: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mac: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ip: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "sshReady")]
    pub ssh_ready: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "sshCommand")]
    pub ssh_command: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cpu: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "memoryGB")]
    pub memory_gb: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "diskGB")]
    pub disk_gb: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "minDiskGB")]
    pub min_disk_gb: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "maxDiskGB")]
    pub max_disk_gb: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "loggedIn")]
    pub logged_in: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub installed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "deleteProtected")]
    pub delete_protected: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "machineID")]
    pub machine_id: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "snapshotReady")]
    pub snapshot_ready: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "goldenReady")]
    pub golden_ready: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub machines: Option<Vec<snapshot::MachineEntry>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shares: Option<Vec<share::SharedFolder>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ports: Option<Vec<ports::PortForwardRule>>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "tunnelArgv")]
    pub tunnel_argv: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checkpoints: Option<Vec<checkpoint::CheckpointEntry>>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "authorizedKeys")]
    pub authorized_keys: Option<authorized_keys::AuthorizedKeysState>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "backupCount")]
    pub backup_count: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "backupConfigured")]
    pub backup_configured: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "backupApp")]
    pub backup_app: Option<String>,
}

pub fn emit(event: Event) {
    let mut out = io::stdout().lock();
    if serde_json::to_writer(&mut out, &event).is_ok() {
        let _ = writeln!(out);
    }
    let _ = out.flush();
}

pub(crate) fn emit_shell(state: &str, ip: Option<String>, detail: Option<String>) {
    let mut event = ev("shell", None, Some(state));
    event.ip = ip;
    event.detail = detail;
    emit(event);
}

pub fn ev<'a>(event: &'a str, step: Option<&'a str>, state: Option<&'a str>) -> Event<'a> {
    Event {
        event,
        step,
        state,
        ..Event::default()
    }
}

/// A step may run only after every earlier step has finished, and a finished step cannot start again.
pub fn check_order(
    order: &mut [&'static str; STEPS.len()],
    id: &str,
    state: &str,
) -> Result<()> {
    let Some(index) = STEPS.iter().position(|item| *item == id) else {
        bail!("unknown step {id}");
    };
    let later = (index + 1..STEPS.len()).find(|&i| order[i] == "now" || order[i] == "done");
    match state {
        "now" if order[index] == "now" => Ok(()),
        "now" => {
            if let Some(earlier) = (0..index).find(|&i| order[i] != "done") {
                bail!("{id} started before {} finished", STEPS[earlier]);
            }
            if let Some(later) = later {
                bail!("{id} started while {} is {}", STEPS[later], order[later]);
            }
            order[index] = "now";
            Ok(())
        }
        "done" if order[index] == "now" => {
            order[index] = "done";
            Ok(())
        }
        "done" => bail!("{id} finished without running"),
        "wait" if order[index] != "now" => bail!("{id} went back to waiting without running"),
        "wait" => {
            if let Some(later) = later {
                bail!(
                    "cannot reset {id} while {} is {}",
                    STEPS[later],
                    order[later]
                );
            }
            order[index] = "wait";
            Ok(())
        }
        "fail" => {
            order[index] = "fail";
            Ok(())
        }
        other => bail!("unknown state {other}"),
    }
}

pub struct Order {
    order: [&'static str; STEPS.len()],
}

impl Default for Order {
    fn default() -> Self {
        Self::new()
    }
}

impl Order {
    pub fn new() -> Self {
        Self {
            order: ["wait"; STEPS.len()],
        }
    }

    pub fn current(&self) -> Option<&'static str> {
        self.order
            .iter()
            .position(|state| *state == "now")
            .map(|i| STEPS[i])
    }

    pub fn step(&mut self, id: &'static str, state: &'static str) -> Result<()> {
        self.step_with(id, state, &mut emit)
    }

    pub fn step_with(
        &mut self,
        id: &'static str,
        state: &'static str,
        out: &mut dyn FnMut(Event),
    ) -> Result<()> {
        check_order(&mut self.order, id, state)?;
        out(ev("step", Some(id), Some(state)));
        Ok(())
    }
}

/// True when this step's file is on disk. Signature check has no file of its own.
fn wrote(dir: &Path, cache: &Path, id: &str) -> bool {
    let has = |name: &str| cache.join(name).is_file();
    match id {
        "key" => has(verify::key_file()),
        "sums" => has("SHA512SUMS"),
        "sign" => has("SHA512SUMS.sign"),
        "check" => true,
        "verify" => has("manifest.json"),
        "sshkey" => ["id_ed25519", "id_ed25519.pub", preseed::AUTHORIZED]
            .iter()
            .all(|name| dir.join("ssh").join(name).is_file()),
        "preseed" => preseed::preseed_ready(dir),
        "disk" => {
            let guest = dir.join(preseed::SNAPSHOT);
            let instance_id = preseed::snapshot_instance_id(dir);
            guest.join(preseed::DISK).is_file()
                && seed::ready(dir, &guest, &instance_id, preseed::MACHINE)
        }
        "patch" => preseed::boot_ready(dir),
        _ => false,
    }
}

fn keep(dir: &Path, cache: &Path, id: &str, mut write: impl FnMut() -> Result<()>) -> Result<()> {
    for _ in 0..4 {
        write()?;
        if wrote(dir, cache, id) {
            return Ok(());
        }
    }
    bail!("{id} file is missing")
}

pub fn support_dir() -> PathBuf {
    env::var_os("VMM_DIR")
        .map(PathBuf::from)
        .or_else(|| {
            env::var_os("HOME").map(|home| {
                PathBuf::from(home).join("Library/Application Support/virtual-machine-manager")
            })
        })
        .unwrap_or_else(|| PathBuf::from("virtual-machine-manager"))
}

fn guest_arch() -> Result<&'static str> {
    match env::consts::ARCH {
        "aarch64" => Ok("arm64"),
        "x86_64" => Ok("amd64"),
        other => bail!("{other} has no Debian installer image. This Mac needs the arm64 or amd64 installer that matches its processor."),
    }
}

fn gib(n: u64) -> String {
    let n = n as f64;
    let gib = 1024.0 * 1024.0 * 1024.0;
    let mib = 1024.0 * 1024.0;
    if n >= gib {
        format!("{:.1} GiB", n / gib)
    } else if n >= mib {
        format!("{:.0} MiB", n / mib)
    } else {
        format!("{:.0} KiB", n / 1024.0)
    }
}

struct Progress {
    step: &'static str,
    last: Option<Instant>,
}

impl Progress {
    fn new(step: &'static str) -> Self {
        Self { step, last: None }
    }

    fn tick(&mut self, received: u64, total: u64, force: bool, out: &mut dyn FnMut(Event)) {
        if !force && self.last.is_some_and(|t| t.elapsed() < Duration::from_millis(250)) {
            return;
        }
        self.last = Some(Instant::now());
        let mut event = ev("progress", Some(self.step), Some("now"));
        event.received = Some(received);
        event.total = Some(total);
        out(event);
    }
}

fn total_size(resp: &ureq::Response, status: u16, already: u64) -> u64 {
    resp.header("content-range")
        .and_then(|range| range.rsplit('/').next())
        .and_then(|n| n.trim().parse().ok())
        .filter(|n: &u64| *n > 0)
        .unwrap_or_else(|| {
            resp.header("content-length")
                .and_then(|s| s.parse().ok())
                .map(|len: u64| {
                    if status == 206 {
                        already.saturating_add(len)
                    } else {
                        len
                    }
                })
                .unwrap_or(0)
        })
}

fn check_cancel(cancel: Option<&AtomicBool>) -> Result<()> {
    if cancel.is_some_and(|c| c.load(Ordering::Relaxed)) {
        bail!("cancelled");
    }
    Ok(())
}

fn download(
    agent: &ureq::Agent,
    url: &str,
    partial: &Path,
    cancel: Option<&AtomicBool>,
    out: &mut dyn FnMut(Event),
) -> Result<u64> {
    check_cancel(cancel)?;
    let url = verify::locate(url);
    let mut have = partial.metadata().map(|m| m.len()).unwrap_or(0);
    let mut progress = Progress::new("download");
    progress.tick(have, 0, true, out);
    let mut request = agent.get(&url);
    if have > 0 {
        request = request.set("Range", &format!("bytes={have}-"));
    }
    let resp = match request.call() {
        Ok(resp) => resp,
        Err(ureq::Error::Status(416, resp)) if have > 0 => {
            let remote = total_size(&resp, 416, 0);
            if remote == 0 || remote == have {
                progress.tick(have, have, true, out);
                return Ok(have);
            }
            let _ = fs::remove_file(partial);
            have = 0;
            agent
                .get(&url)
                .call()
                .map_err(|err| anyhow!("{url}: {err}"))?
        }
        Err(ureq::Error::Status(code, resp)) => bail!("{}", verify::status_msg(&url, code, resp)),
        Err(err) => bail!("{url}: {err}"),
    };
    let status = resp.status();
    let total = total_size(&resp, status, have);
    let (mut file, mut received) = if status == 206 && have > 0 {
        (OpenOptions::new().append(true).open(partial)?, have)
    } else if status == 200 {
        (File::create(partial)?, 0)
    } else {
        bail!("{url} returned {status}");
    };
    let mut reader = resp.into_reader();
    let mut buf = vec![0u8; 256 * 1024];
    progress.tick(received, total, true, out);
    loop {
        check_cancel(cancel)?;
        let n = reader
            .read(&mut buf)
            .map_err(|err| anyhow!("download read: {err}"))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n])
            .map_err(|err| anyhow!("download write: {err}"))?;
        received += n as u64;
        progress.tick(received, total, false, out);
    }
    file.sync_all()?;
    progress.tick(received, total.max(received), true, out);
    if total > 0 && received != total {
        bail!("download stopped at {} of {}", gib(received), gib(total));
    }
    Ok(received)
}

fn hold_lock(cache: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(false)
        .open(cache.join("download.lock"))?;
    file.try_lock().map_err(|_| {
        anyhow!("a download is already running. Close the other Quick start window and try again.")
    })?;
    Ok(file)
}

fn read_cached(path: &Path) -> Result<Vec<u8>> {
    let bytes = fs::read(path).map_err(|err| anyhow!("cannot read {}: {err}", path.display()))?;
    if bytes.is_empty() {
        bail!("{} is empty", path.display());
    }
    Ok(bytes)
}

fn write_manifest(url: &str, arch: &str, published: &verify::Published, dest: &Path) -> Result<()> {
    let cache = dest
        .parent()
        .ok_or_else(|| anyhow!("image path has no directory"))?;
    let manifest = serde_json::json!({
        "url": url,
        "sha512": published.sha512,
        "arch": arch,
        "file": published.name,
        "bytes": dest.metadata()?.len(),
        "version": published.version,
        "signature": "verified:SHA512SUMS.sign",
    });
    write_atomic(
        &cache.join("manifest.json"),
        (serde_json::to_string_pretty(&manifest)? + "\n").as_bytes(),
    )
}

fn clear_for_rebuild(dir: &Path) -> Result<()> {
    let snap = dir.join(preseed::SNAPSHOT);
    let prev = dir.join(format!("{}.prev", preseed::SNAPSHOT));
    if snapshot::is_ready(&snap) {
        if prev.exists() {
            fs::remove_dir_all(&prev)
                .map_err(|err| anyhow!("cannot remove {}: {err}", prev.display()))?;
        }
        fs::rename(&snap, &prev).map_err(|err| anyhow!("cannot move {}: {err}", snap.display()))?;
    }
    ssh::clear_state(&dir.join("ssh"));
    for path in [dir.join(preseed::DIR), snap] {
        if path.exists() {
            fs::remove_dir_all(&path)
                .map_err(|err| anyhow!("cannot remove {}: {err}", path.display()))?;
        }
    }
    Ok(())
}

fn cache_step(
    order: &mut Order,
    dir: &Path,
    cache: &Path,
    id: &'static str,
    cancel: Option<&AtomicBool>,
    out: &mut dyn FnMut(Event),
    write: impl FnMut() -> Result<()>,
) -> Result<Vec<u8>> {
    check_cancel(cancel)?;
    order.step_with(id, "now", out)?;
    keep(dir, cache, id, write)?;
    let bytes = read_cached(&cache.join(match id {
        "key" => verify::key_file(),
        "sums" => "SHA512SUMS",
        _ => "SHA512SUMS.sign",
    }))?;
    order.step_with(id, "done", out)?;
    Ok(bytes)
}

fn fetch_example(agent: &ureq::Agent, cache: &Path) -> Result<()> {
    let dest = cache.join(preseed::EXAMPLE);
    if dest.is_file() {
        if let Ok(text) = fs::read_to_string(&dest) {
            if preseed::preseed_cfg(&text).is_ok() {
                return Ok(());
            }
        }
    }
    let body = verify::fetch(agent, preseed::EXAMPLE_URL)?;
    let text =
        std::str::from_utf8(&body).map_err(|_| anyhow!("example-preseed.txt is not text"))?;
    preseed::preseed_cfg(text)?;
    write_atomic(&dest, &body)
}

pub fn run_download(dir: &Path, order: &mut Order, rebuild: bool) -> Result<()> {
    run_download_with(dir, order, rebuild, None, &mut emit)
}

pub fn run_download_with(
    dir: &Path,
    order: &mut Order,
    rebuild: bool,
    cancel: Option<&AtomicBool>,
    out: &mut dyn FnMut(Event),
) -> Result<()> {
    let arch = guest_arch()?;
    let cache = dir.join("cache");
    fs::create_dir_all(&cache)
        .map_err(|err| anyhow!("cannot create {}: {err}", cache.display()))?;
    let _lock = hold_lock(&cache)?;
    check_cancel(cancel)?;
    if rebuild {
        clear_for_rebuild(dir)?;
    }
    let agent = verify::agent();
    let base = verify::current_dir(arch)?;

    let sums_was_cached = wrote(dir, &cache, "sums");
    let sign_was_cached = wrote(dir, &cache, "sign");

    let key = cache_step(order, dir, &cache, "key", cancel, out, || {
        if !wrote(dir, &cache, "key") {
            let fetched = verify::fetch_key(&agent)?;
            verify::debian_key(&fetched)?;
            write_atomic(&cache.join(verify::key_file()), &fetched)?;
        }
        Ok(())
    })?;
    let sums = cache_step(order, dir, &cache, "sums", cancel, out, || {
        if !wrote(dir, &cache, "sums") {
            write_atomic(
                &cache.join("SHA512SUMS"),
                &verify::fetch(&agent, &format!("{base}/SHA512SUMS"))?,
            )?;
        }
        Ok(())
    })?;
    let signature = cache_step(order, dir, &cache, "sign", cancel, out, || {
        if !wrote(dir, &cache, "sign") {
            write_atomic(
                &cache.join("SHA512SUMS.sign"),
                &verify::fetch(&agent, &format!("{base}/SHA512SUMS.sign"))?,
            )?;
        }
        Ok(())
    })?;

    check_cancel(cancel)?;
    order.step_with("check", "now", out)?;
    let published = match verify::published(arch, &key, &sums, &signature) {
        Ok(p) => p,
        Err(_) if (sums_was_cached || sign_was_cached) && !wrote(dir, &cache, "verify") => {
            // Self-heal stale or straddled SHA512SUMS / SHA512SUMS.sign from an interrupted prior run.
            let _ = fs::remove_file(cache.join("SHA512SUMS"));
            let _ = fs::remove_file(cache.join("SHA512SUMS.sign"));
            let fresh_sums = verify::fetch(&agent, &format!("{base}/SHA512SUMS"))?;
            let fresh_sign = verify::fetch(&agent, &format!("{base}/SHA512SUMS.sign"))?;
            write_atomic(&cache.join("SHA512SUMS"), &fresh_sums)?;
            write_atomic(&cache.join("SHA512SUMS.sign"), &fresh_sign)?;
            verify::published(arch, &key, &fresh_sums, &fresh_sign)?
        }
        Err(err) => return Err(err),
    };
    order.step_with("check", "done", out)?;

    check_cancel(cancel)?;
    let url = verify::image_url(&published.version, arch, &published.name);
    let dest = cache.join(&published.name);
    order.step_with("download", "now", out)?;
    if !dest.is_file() {
        let partial = partial_path(&dest);
        download(&agent, &url, &partial, cancel, out)?;
        fs::rename(&partial, &dest)?;
    }
    order.step_with("download", "done", out)?;

    check_cancel(cancel)?;
    order.step_with("verify", "now", out)?;
    let mut progress = Progress::new("verify");
    let got = verify::hash_file(&dest, &mut |done, total| {
        progress.tick(done, total, false, out);
    })?;
    check_cancel(cancel)?;
    let size = dest.metadata()?.len();
    progress.tick(size, size, true, out);
    if got != published.sha512 {
        let _ = fs::remove_file(&dest);
        bail!(
            "the download did not match SHA512SUMS for {}",
            published.name
        );
    }
    write_manifest(&url, arch, &published, &dest)?;
    order.step_with("verify", "done", out)?;

    let snap = dir.join(preseed::SNAPSHOT);
    if !snapshot::is_ready(&snap) {
        let stale_attempt = snap.join("nvram.bin").exists()
            || disk::is_installed(&snap.join(preseed::DISK))
            || !wrote(dir, &cache, "preseed")
            || !wrote(dir, &cache, "patch");
        if stale_attempt {
            let _ = fs::remove_dir_all(&snap);
        }
        ssh::clear_state(&dir.join("ssh"));
    }

    for id in ["sshkey", "preseed", "disk", "patch"] {
        check_cancel(cancel)?;
        order.step_with(id, "now", out)?;
        if !wrote(dir, &cache, id) {
            if id == "preseed" || id == "patch" {
                fetch_example(&agent, &cache)?;
            }
            keep(dir, &cache, id, || match id {
                "sshkey" => ssh::ensure(&dir.join("ssh")),
                "preseed" => preseed::write_preseed(dir).map(|_| ()),
                "disk" => preseed::write_guest_disk(dir).map(|_| ()),
                _ => preseed::prepare_installer(&dest, dir).map(|_| ()),
            })?;
        }
        order.step_with(id, "done", out)?;
    }
    let prepared = preseed::Prepared {
        disk: dir.join(preseed::SNAPSHOT).join(preseed::DISK),
        key: dir.join("ssh").join(preseed::AUTHORIZED),
    };
    let bytes = dest.metadata()?.len();
    let mut event = ev("ready", Some("patch"), Some("done"));
    event.received = Some(bytes);
    event.total = Some(bytes);
    event.path = Some(dest.display().to_string());
    event.disk = Some(prepared.disk.display().to_string());
    event.key = Some(prepared.key.display().to_string());
    out(event);
    Ok(())
}

// MARK: - Unified Synchronous Action Dispatcher (shared by CLI and in-process FFI)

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
        disk: PathBuf,
        ports: Option<Vec<ports::PortForwardRule>>,
        active_only: bool,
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
    AuthorizedKeys {
        disk: PathBuf,
        keys: Option<Vec<String>>,
        apply_live: bool,
        ip: Option<String>,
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
            disk,
            ports: items,
            active_only,
            tunnel_ip,
            host_port,
            guest_port,
        } => {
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
                Some(rules) => ports::save(&disk, &rules),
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
        Action::AuthorizedKeys {
            disk,
            keys,
            apply_live,
            ip,
        } => {
            let result = if keys.is_none() && !apply_live {
                Ok(authorized_keys::state(&disk))
            } else {
                authorized_keys::save_and_patch(&disk, keys.as_deref(), apply_live, ip.as_deref())
            };
            match result {
                Ok(saved) => {
                    let mut event = ev("authorized-keys", None, Some("done"));
                    event.disk = Some(disk.display().to_string());
                    event.authorized_keys = Some(saved);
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
                let leased = if paused { None } else { ssh::leased_ip(&disk) };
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
                event.preview = pause::preview_path(&disk);
                event.machine_id = Some(snapshot::has_machine_id(&disk));
                let loaded_shares = share::load(&disk);
                if !loaded_shares.is_empty() {
                    event.shares = Some(loaded_shares);
                }
                let bcfg = backup::load_config(&disk);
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

#[cfg(test)]
mod tests {
    use super::{base64_decode, base64_encode, check_order, STEPS};

    #[test]
    fn base64_round_trips_and_rejects_bad_padding() {
        for input in [&b"f"[..], b"fo", b"foo", b"foob", b"\xff\x00\xfe"] {
            assert_eq!(base64_decode(&base64_encode(input)).as_deref(), Some(input));
        }
        for bad in ["", "Zg=", "Zg=a", "Zg==Zm9v", "Z===", "Zm9v!A=="] {
            assert_eq!(base64_decode(bad), None, "{bad}");
        }
    }

    fn run_seq(seq: &[(&str, &str)]) -> anyhow::Result<()> {
        let mut order = ["wait"; STEPS.len()];
        for (id, state) in seq {
            check_order(&mut order, id, state)?;
        }
        Ok(())
    }

    fn full() -> Vec<(&'static str, &'static str)> {
        STEPS
            .into_iter()
            .flat_map(|id| [(id, "now"), (id, "done")])
            .collect()
    }

    #[test]
    fn checks_run_only_after_the_previous_step() -> anyhow::Result<()> {
        run_seq(&full())?;
        assert!(run_seq(&[("key", "wait")]).is_err());
        assert!(run_seq(&[
            ("key", "now"),
            ("key", "done"),
            ("sums", "now"),
            ("sign", "now")
        ])
        .is_err());
        assert!(run_seq(&[("key", "done")]).is_err());
        assert!(run_seq(&[("key", "now"), ("key", "done"), ("sums", "done")]).is_err());
        Ok(())
    }

    #[test]
    fn a_cached_file_is_checked_without_downloading_again() {
        let mut again = full();
        again.push(("download", "now"));
        assert!(run_seq(&again).is_err());
        assert!(run_seq(&[
            ("key", "now"),
            ("key", "done"),
            ("sums", "now"),
            ("sums", "done"),
            ("sign", "now"),
            ("sign", "done"),
            ("check", "now"),
            ("check", "done"),
            ("verify", "now")
        ])
        .is_err());
    }
}
