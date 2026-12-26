//! Verified Debian installer download pipeline, resumeable cache, and ordered step tracking.

use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};

use crate::{
    check_order, disk, emit, ev, partial_path, preseed, seed, snapshot, ssh, verify, write_atomic,
    Event, STEPS,
};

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

