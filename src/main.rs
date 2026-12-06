//! Quick start's disk worker. One JSON object per line. The signature is checked
//! before the ISO is downloaded, and the checksum is checked after.

mod disk;
mod hardware;
mod pause;
mod preseed;
mod seed;
mod shell;
mod snapshot;
mod ssh;
mod verify;

use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use clap::{Parser, Subcommand};
use serde::Serialize;

const STEPS: [&str; 10] = [
    "key", "sums", "sign", "check", "download", "verify", "sshkey", "preseed", "disk", "patch",
];

pub(crate) fn partial_path(dest: &Path) -> PathBuf {
    let mut os = dest.as_os_str().to_os_string();
    os.push(".partial");
    PathBuf::from(os)
}

pub(crate) fn write_atomic(dest: &Path, body: &[u8]) -> Result<()> {
    let tmp = partial_path(dest);
    let mut file = File::create(&tmp)?;
    file.write_all(body)?;
    file.sync_all()?;
    drop(file);
    fs::rename(&tmp, dest)?;
    Ok(())
}

pub(crate) fn le_u32(buf: &[u8], at: usize) -> Option<u32> {
    buf.get(at..at + 4)?.try_into().ok().map(u32::from_le_bytes)
}

pub(crate) fn le_u64(buf: &[u8], at: usize) -> Option<u64> {
    buf.get(at..at + 8)?.try_into().ok().map(u64::from_le_bytes)
}

#[derive(Default, Serialize)]
struct Event<'a> {
    event: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    step: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    state: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    detail: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    received: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    total: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    disk: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    mac: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    ip: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "sshReady")]
    ssh_ready: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "sshCommand")]
    ssh_command: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cpu: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "memoryGB")]
    memory_gb: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "diskGB")]
    disk_gb: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "minDiskGB")]
    min_disk_gb: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "maxDiskGB")]
    max_disk_gb: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "loggedIn")]
    logged_in: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    installed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    paused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    preview: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "machineID")]
    machine_id: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "snapshotReady")]
    snapshot_ready: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "goldenReady")]
    golden_ready: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    machines: Option<Vec<snapshot::MachineEntry>>,
}

fn emit(event: Event) {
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

fn ev<'a>(event: &'a str, step: Option<&'a str>, state: Option<&'a str>) -> Event<'a> {
    Event {
        event,
        step,
        state,
        ..Event::default()
    }
}

fn fail(err: anyhow::Error, step: Option<&str>) -> ! {
    let mut event = ev("error", None, Some("fail"));
    event.step = step;
    event.detail = Some(err.to_string());
    emit(event);
    std::process::exit(1);
}

/// A step may run only after every earlier step has finished, and a finished step cannot start again.
fn check_order(order: &mut [&'static str], id: &str, state: &str) -> Result<()> {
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

struct Order {
    order: [&'static str; STEPS.len()],
}

impl Order {
    fn new() -> Self {
        Self {
            order: ["wait"; STEPS.len()],
        }
    }

    fn current(&self) -> Option<&'static str> {
        self.order
            .iter()
            .position(|state| *state == "now")
            .map(|i| STEPS[i])
    }

    fn step(&mut self, id: &'static str, state: &'static str) -> Result<()> {
        check_order(&mut self.order, id, state)?;
        emit(ev("step", Some(id), Some(state)));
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
        "download" => guest_arch().is_ok_and(|arch| cached_iso(cache, arch).is_ok()),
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

/// Writes until the step's file is still there. One delete during the write is not a failed run.
fn keep(dir: &Path, cache: &Path, id: &str, mut write: impl FnMut() -> Result<()>) -> Result<()> {
    for _ in 0..4 {
        write()?;
        if wrote(dir, cache, id) {
            return Ok(());
        }
    }
    bail!("{id} file is missing")
}

fn support_dir() -> PathBuf {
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
    last: Instant,
}

impl Progress {
    fn new(step: &'static str) -> Self {
        Self {
            step,
            last: Instant::now() - Duration::from_secs(1),
        }
    }

    fn tick(&mut self, received: u64, total: u64, force: bool) {
        if !force && self.last.elapsed() < Duration::from_millis(250) {
            return;
        }
        self.last = Instant::now();
        let mut event = ev("progress", Some(self.step), Some("now"));
        event.received = Some(received);
        event.total = Some(total);
        emit(event);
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

fn download(agent: &ureq::Agent, url: &str, partial: &Path) -> Result<u64> {
    let url = verify::locate(url);
    let mut have = partial.metadata().map(|m| m.len()).unwrap_or(0);
    let mut progress = Progress::new("download");
    // DNS, TLS, and mirror redirects can take seconds. Paint the bar before that, not after the headers.
    progress.tick(have, 0, true);
    let mut request = agent.get(&url);
    if have > 0 {
        request = request.set("Range", &format!("bytes={have}-"));
    }
    let resp = match request.call() {
        Ok(resp) => resp,
        Err(ureq::Error::Status(416, resp)) if have > 0 => {
            let remote = total_size(&resp, 416, 0);
            if remote == 0 || remote == have {
                progress.tick(have, have, true);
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
    progress.tick(received, total, true);
    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|err| anyhow!("download read: {err}"))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n])
            .map_err(|err| anyhow!("download write: {err}"))?;
        received += n as u64;
        progress.tick(received, total, false);
    }
    file.sync_all()?;
    progress.tick(received, total.max(received), true);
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

fn cached_iso(cache: &Path, arch: &str) -> Result<PathBuf> {
    let suffix = format!("-{arch}-netinst.iso");
    let mut found = Vec::new();
    for entry in
        fs::read_dir(cache).map_err(|err| anyhow!("cannot read {}: {err}", cache.display()))?
    {
        let path = entry
            .map_err(|err| anyhow!("cannot read {}: {err}", cache.display()))?
            .path();
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        if name.starts_with("debian-") && name.ends_with(&suffix) && path.is_file() {
            found.push(path);
        }
    }
    match found.len() {
        1 => Ok(found.remove(0)),
        0 => bail!("installer image is missing"),
        _ => bail!("more than one installer image in {}", cache.display()),
    }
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

/// Reset keeps the download cache and host SSH keypair, and rebuilds the installer and snapshot.
/// A finished snapshot is moved aside so cloning can still use it while the new image is building.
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
    write: impl FnMut() -> Result<()>,
) -> Result<Vec<u8>> {
    order.step(id, "now")?;
    keep(dir, cache, id, write)?;
    let bytes = read_cached(&cache.join(match id {
        "key" => verify::key_file(),
        "sums" => "SHA512SUMS",
        _ => "SHA512SUMS.sign",
    }))?;
    order.step(id, "done")?;
    Ok(bytes)
}

/// Official example, cached as `preseed.cfg`. A file already there is not fetched again.
/// The include line is appended when the installer loads it, not stored in the cache.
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

fn run(dir: &Path, order: &mut Order) -> Result<()> {
    let arch = guest_arch()?;
    let cache = dir.join("cache");
    fs::create_dir_all(&cache)
        .map_err(|err| anyhow!("cannot create {}: {err}", cache.display()))?;
    let _lock = hold_lock(&cache)?;
    // A file already in the cache is not fetched again.
    let agent = verify::agent();
    let base = verify::current_dir(arch)?;

    let key = cache_step(order, dir, &cache, "key", || {
        if !wrote(dir, &cache, "key") {
            let fetched = verify::fetch_key(&agent)?;
            verify::debian_key(&fetched)?;
            fs::write(cache.join(verify::key_file()), &fetched)?;
        }
        Ok(())
    })?;
    let sums = cache_step(order, dir, &cache, "sums", || {
        if !wrote(dir, &cache, "sums") {
            fs::write(
                cache.join("SHA512SUMS"),
                verify::fetch(&agent, &format!("{base}/SHA512SUMS"))?,
            )?;
        }
        Ok(())
    })?;
    let signature = cache_step(order, dir, &cache, "sign", || {
        if !wrote(dir, &cache, "sign") {
            fs::write(
                cache.join("SHA512SUMS.sign"),
                verify::fetch(&agent, &format!("{base}/SHA512SUMS.sign"))?,
            )?;
        }
        Ok(())
    })?;

    order.step("check", "now")?;
    let published = verify::published(arch, &key, &sums, &signature)?;
    order.step("check", "done")?;

    let url = verify::image_url(&published.version, arch, &published.name);
    let dest = cache.join(&published.name);
    order.step("download", "now")?;
    if !dest.is_file() {
        keep(dir, &cache, "download", || {
            let partial = cache.join(format!("{}.partial", published.name));
            download(&agent, &url, &partial)?;
            fs::rename(&partial, &dest)?;
            Ok(())
        })?;
    }
    order.step("download", "done")?;

    // Verify checksum is an action. The ISO path is the previous row, not this one.
    order.step("verify", "now")?;
    let mut progress = Progress::new("verify");
    let got = verify::hash_file(&dest, &mut |done, total| progress.tick(done, total, false))?;
    let size = dest.metadata()?.len();
    progress.tick(size, size, true);
    if got != published.sha512 {
        let _ = fs::remove_file(&dest);
        bail!(
            "the download did not match SHA512SUMS for {}",
            published.name
        );
    }
    if !wrote(dir, &cache, "verify") {
        keep(dir, &cache, "verify", || {
            write_manifest(&url, arch, &published, &dest)
        })?;
    }
    order.step("verify", "done")?;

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
        order.step(id, "now")?;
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
        order.step(id, "done")?;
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
    emit(event);
    Ok(())
}

#[derive(Parser)]
#[command(
    name = "virtual-machine-worker",
    about = "Downloads the Debian 13 installer. SHA512SUMS.sign must verify with the downloaded OpenPGP keyring. A missing signature is a failure."
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Download the Debian 13 installer and check its signature.
    Download {
        /// Support directory. Downloads go in PATH/cache. preseed.img and boot.iso go in PATH/installer. Defaults to the app support directory.
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        /// Rebuild the image. Only the download cache is kept. Preseed, the guest disk, and the snapshot are done again.
        #[arg(long)]
        rebuild: bool,
    },
    /// Copy a finished install so later machines skip the installer.
    Snapshot {
        /// Support directory that contains snapshots/debian. Defaults to the app support directory.
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
    },
    /// Clone the snapshot into a new machine directory.
    Clone {
        /// Support directory. Defaults to the app support directory.
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        /// Directory name under machines/. Spaces are kept. Defaults to the next debian-N.
        #[arg(long, value_name = "NAME")]
        name: Option<String>,
    },
    /// A first-machine name: "My Debian" plus a short random code.
    Name,
    /// Rename a clone. The folder under machines/ moves with the name.
    Rename {
        /// Support directory. Defaults to the app support directory.
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        /// Guest disk of the machine to rename.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        /// New directory name under machines/. Spaces are kept.
        #[arg(long, value_name = "NAME")]
        name: String,
    },
    /// Delete a clone. The folder under machines/ is removed. The snapshot is not a clone.
    Delete {
        /// Support directory. Defaults to the app support directory.
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        /// Guest disk of the machine to delete.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// One SSH attempt. A closed port is not a finished install.
    Ssh {
        /// Guest disk whose host key should log in.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Discover a guest's IPv4 address from DHCP leases / ARP and check if SSH port 22 is open.
    Ip {
        /// Guest disk of the machine.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Build an isolated external SSH command or executable `.command` launcher for a guest disk.
    #[command(name = "ssh-command")]
    SshClient {
        /// Guest disk of the machine.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        /// Optional known IPv4 address. Discovered automatically when omitted.
        #[arg(long, value_name = "IP")]
        ip: Option<String>,
        /// Write an executable `open-ssh.command` script beside the guest disk for `Terminal.app`.
        #[arg(long)]
        launcher: bool,
    },
    /// Open a persistent interactive SSH shell session over JSON lines.
    Shell {
        /// Guest disk of the machine.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        /// Optional known IPv4 address to skip rediscovery.
        #[arg(long, value_name = "IP")]
        ip: Option<String>,
        /// Initial terminal width in columns.
        #[arg(long)]
        cols: Option<u16>,
        /// Initial terminal height in rows.
        #[arg(long)]
        rows: Option<u16>,
    },
    /// Record a pause save already written beside the guest disk.
    Pause {
        /// Guest disk that was paused.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Remove a pause save beside the guest disk.
    Unpause {
        /// Guest disk whose pause save should be dropped.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
    },
    /// Read CPU and memory beside the guest disk. A missing file is 2 CPUs and 2 GB.
    Hardware {
        /// Guest disk of the machine.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        /// Write this CPU count. Omit to read.
        #[arg(long)]
        cpu: Option<u32>,
        /// Write this memory size in GB. Omit to read.
        #[arg(long)]
        memory_gb: Option<u32>,
    },
    /// Read or resize the guest disk image. This does not change the filesystem inside.
    Disk {
        /// Guest disk of the machine.
        #[arg(long, value_name = "PATH")]
        disk: PathBuf,
        /// New size in GB. Omit to read. Shrink must still cover every partition.
        #[arg(long)]
        gb: Option<u64>,
    },
    /// Inspect snapshot readiness and machines, or the state of one guest disk.
    Status {
        /// Support directory. Defaults to the app support directory.
        #[arg(long, value_name = "PATH")]
        dir: Option<PathBuf>,
        /// Guest disk to inspect instead of the support directory.
        #[arg(long, value_name = "PATH")]
        disk: Option<PathBuf>,
        /// Ensure `machine-id`, host SSH keys, and `cidata.img` are up to date before booting.
        #[arg(long)]
        prepare: bool,
    },
}

fn main() {
    let cli = Cli::try_parse().unwrap_or_else(|err| err.exit());
    match cli.command {
        Command::Download { dir, rebuild } => {
            let mut order = Order::new();
            let support = dir.unwrap_or_else(support_dir);
            if rebuild {
                if let Err(err) = clear_for_rebuild(&support) {
                    fail(err, order.current());
                }
            }
            if let Err(err) = run(&support, &mut order) {
                fail(err, order.current());
            }
        }
        Command::Snapshot { dir } => {
            finish("snapshot", snapshot::save(&dir.unwrap_or_else(support_dir)))
        }
        Command::Clone { dir, name } => finish(
            "clone",
            snapshot::clone_machine(&dir.unwrap_or_else(support_dir), name.as_deref()),
        ),
        Command::Name => {
            let mut event = ev("name", None, Some("done"));
            event.detail = Some(snapshot::suggest_name());
            emit(event);
        }
        Command::Rename { dir, disk, name } => finish(
            "rename",
            snapshot::rename_machine(&dir.unwrap_or_else(support_dir), &disk, &name),
        ),
        Command::Delete { dir, disk } => finish(
            "delete",
            snapshot::delete_machine(&dir.unwrap_or_else(support_dir), &disk),
        ),
        Command::Ssh { disk } => {
            ssh::own_group();
            match ssh::probe_disk_status(&disk) {
                Ok(outcome) if outcome.verified => {
                    let mut event = ev("ssh", None, Some("done"));
                    event.ip = outcome.ip;
                    event.ssh_ready = Some(true);
                    emit(event);
                }
                Ok(outcome) => {
                    let mut event = ev("ssh", None, Some("wait"));
                    event.ip = outcome.ip;
                    event.ssh_ready = Some(false);
                    if outcome.port_open {
                        event.detail = Some("port-open".to_string());
                    }
                    emit(event);
                    std::process::exit(1);
                }
                Err(err) => die(err),
            }
        }
        Command::Ip { disk } => {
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
            emit(event);
        }
        Command::SshClient { disk, ip, launcher } => {
            if launcher {
                match ssh::write_launcher(&disk, ip.as_deref()) {
                    Ok((path, cmd)) => {
                        let mut event = ev("ssh-command", None, Some("done"));
                        event.disk = Some(disk.display().to_string());
                        event.path = Some(path.display().to_string());
                        event.ssh_command = Some(cmd);
                        emit(event);
                    }
                    Err(err) => die(err),
                }
            } else {
                let resolved = ip
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .or_else(|| ssh::discover_ip(&disk).map(|a| a.ip));
                let Some(target_ip) = resolved else {
                    die(anyhow!("Could not resolve guest IP address."));
                };
                match ssh::client_command(&disk, &target_ip) {
                    Ok(cmd) => {
                        let mut event = ev("ssh-command", None, Some("done"));
                        event.disk = Some(disk.display().to_string());
                        event.ip = Some(target_ip);
                        event.ssh_command = Some(cmd);
                        emit(event);
                    }
                    Err(err) => die(err),
                }
            }
        }
        Command::Shell {
            disk,
            ip,
            cols,
            rows,
        } => {
            if let Err(err) = shell::run(&disk, ip.as_deref(), cols, rows) {
                die(err);
            }
        }
        Command::Pause { disk } => match pause::mark(&disk) {
            Ok(()) => {
                let mut event = ev("pause", None, Some("done"));
                event.disk = Some(disk.display().to_string());
                emit(event);
            }
            Err(err) => die(err),
        },
        Command::Unpause { disk } => match pause::clear(&disk) {
            Ok(()) => {
                let mut event = ev("unpause", None, Some("done"));
                event.disk = Some(disk.display().to_string());
                emit(event);
            }
            Err(err) => die(err),
        },
        Command::Hardware {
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
                    emit(event);
                }
                Err(err) => die(err),
            }
        }
        Command::Disk { disk, gb } => {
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
                    emit(event);
                }
                Err(err) => die(err),
            }
        }
        Command::Status { dir, disk, prepare } => {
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
                event.preview = pause::preview_path(&disk);
                event.machine_id = Some(snapshot::has_machine_id(&disk));
            } else {
                let support = dir.unwrap_or_else(support_dir);
                event.path = Some(support.display().to_string());
                event.snapshot_ready = Some(snapshot::is_ready(&support.join(preseed::SNAPSHOT)));
                event.golden_ready = Some(snapshot::golden_ready(&support));
                event.machines = Some(snapshot::list_machines(&support));
            }
            emit(event);
        }
    }
}

fn finish(event: &str, result: Result<snapshot::Saved>) {
    match result {
        Ok(saved) => {
            let mut event = ev(event, None, Some("done"));
            event.path = Some(saved.dir.display().to_string());
            event.disk = Some(saved.disk.display().to_string());
            emit(event);
        }
        Err(err) => die(err),
    }
}

fn die(err: anyhow::Error) -> ! {
    let mut event = ev("error", None, None);
    event.detail = Some(err.to_string());
    emit(event);
    std::process::exit(1);
}

#[cfg(test)]
mod tests {
    use super::{check_order, STEPS};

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
