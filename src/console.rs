//! Out-of-band VirtIO serial console (`/dev/hvc0`) backed by two POSIX files beside `disk.img`:
//! - `console.in`: named pipe (`mkfifo`, `0600`) opened `O_RDWR` by the hypervisor so `poll`/`kqueue`
//!   sleeps at 0% CPU when idle and never sees `EOF` when short-lived writers disconnect.
//! - `console.out`: regular append/boot log (`0600`) written directly by the hypervisor.
//!
//! Requires zero guest daemons (uses Debian's built-in `virtio_console` + `serial-getty@hvc0`),
//! zero host threads, and zero mutexes.

use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::fd::IntoRawFd;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{FileTypeExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde::Serialize;

pub const MARKER: &str = "serial";
pub const IN_FIFO: &str = "console.in";
pub const OUT_LOG: &str = "console.out";

const DEFAULT_MAX_BYTES: usize = 16 * 1024;
const HARD_MAX_BYTES: usize = 256 * 1024;
const DEFAULT_INPUT_WAIT_MS: u64 = 1_500;
const DEFAULT_UNTIL_WAIT_MS: u64 = 10_000;
const MAX_WAIT_MS: u64 = 120_000;
const QUIET_SETTLE_MS: u64 = 150;
const POLL_STEP_MS: u64 = 25;

#[cfg(target_os = "macos")]
const O_NONBLOCK: i32 = 0x0004;
#[cfg(target_os = "macos")]
const O_NOFOLLOW: i32 = 0x0100;
#[cfg(target_os = "macos")]
const ENXIO: i32 = 6;

#[cfg(not(target_os = "macos"))]
const O_NONBLOCK: i32 = 0x0800;
#[cfg(not(target_os = "macos"))]
const O_NOFOLLOW: i32 = 0x20000;
#[cfg(not(target_os = "macos"))]
const ENXIO: i32 = 6;

#[cfg(target_os = "macos")]
type ModeT = u16;
#[cfg(not(target_os = "macos"))]
type ModeT = u32;

extern "C" {
    fn mkfifo(path: *const std::ffi::c_char, mode: ModeT) -> i32;
}

#[derive(Debug, Clone, Serialize)]
pub struct ConsoleOutput {
    pub output: String,
    pub offset: u64,
    #[serde(rename = "nextOffset")]
    pub next_offset: u64,
    #[serde(rename = "bytesRead")]
    pub bytes_read: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub matched: Option<bool>,
}

/// Open `(in_fd, out_fd)` for `VZFileHandleSerialPortAttachment` when `<vm_dir>/serial` exists.
/// Preserves legacy paused `.vzvmsave` topologies that predated the `serial` marker.
pub fn open_attachment_fds(disk: &Path) -> Option<(i32, i32)> {
    let dir = disk.parent()?;
    if !dir.join(MARKER).is_file() {
        return None;
    }
    let fifo_path = dir.join(IN_FIFO);
    ensure_fifo(&fifo_path).ok()?;

    // Open `O_RDWR` (without `O_NONBLOCK`) so `open` never blocks on POSIX FIFOs,
    // `Virtualization.framework` never receives `EAGAIN` on blocking reads, and external
    // writers closing `console.in` never trigger `POLLHUP`/`EOF`.
    let in_file = OpenOptions::new()
        .read(true)
        .write(true)
        .custom_flags(O_NOFOLLOW)
        .open(&fifo_path)
        .ok()?;

    let paused = crate::pause::is_paused(disk);
    let log_path = dir.join(OUT_LOG);
    let out_file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(!paused)
        .append(paused)
        .mode(0o600)
        .custom_flags(O_NOFOLLOW)
        .open(&log_path)
        .ok()?;
    let _ = fs::set_permissions(&log_path, fs::Permissions::from_mode(0o600));

    Some((in_file.into_raw_fd(), out_file.into_raw_fd()))
}

fn ensure_fifo(path: &Path) -> Result<()> {
    if let Ok(meta) = fs::symlink_metadata(path) {
        if meta.file_type().is_fifo() {
            let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
            return Ok(());
        }
        let _ = fs::remove_file(path);
    }
    let c_path = CString::new(path.as_os_str().as_bytes())
        .map_err(|_| anyhow!("console FIFO path contains interior NUL"))?;
    // SAFETY: `c_path` is a valid NUL-terminated path string.
    let rc = unsafe { mkfifo(c_path.as_ptr(), 0o600) };
    if rc != 0 {
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::AlreadyExists {
            bail!("mkfifo {}: {err}", path.display());
        }
    }
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    Ok(())
}

/// Optionally write `input` to `<vm_dir>/console.in` and read `<vm_dir>/console.out`.
pub fn io(
    disk: &Path,
    input: Option<&str>,
    offset: Option<u64>,
    until: Option<&str>,
    wait_ms: Option<u64>,
    max_bytes: Option<usize>,
    strip_ansi_codes: bool,
) -> Result<ConsoleOutput> {
    let dir = disk
        .parent()
        .ok_or_else(|| anyhow!("guest disk has no parent directory"))?;
    let log_path = dir.join(OUT_LOG);
    let cap = max_bytes
        .unwrap_or(DEFAULT_MAX_BYTES)
        .clamp(256, HARD_MAX_BYTES);
    let current_len = log_len(&log_path);

    let start_offset = match offset {
        Some(off) => off.min(current_len),
        None if input.is_some() => current_len,
        None => current_len.saturating_sub(cap as u64),
    };

    let budget_ms = wait_ms
        .unwrap_or_else(|| {
            if until.is_some() {
                DEFAULT_UNTIL_WAIT_MS
            } else if input.is_some() {
                DEFAULT_INPUT_WAIT_MS
            } else {
                0
            }
        })
        .min(MAX_WAIT_MS);
    let deadline = Instant::now() + Duration::from_millis(budget_ms);

    if let Some(data) = input {
        if !data.is_empty() {
            write_fifo(&dir.join(IN_FIFO), data.as_bytes(), deadline)?;
        }
    }

    let mut raw = Vec::new();
    let mut seen_len = None;
    let mut last_change = Instant::now();
    let needle = until.filter(|s| !s.is_empty());

    loop {
        let len = log_len(&log_path);
        if seen_len != Some(len) {
            seen_len = Some(len);
            last_change = Instant::now();
        }
        raw.clear();
        let (begin, next_offset) = read_slice(&log_path, start_offset, cap, &mut raw)?;
        let lossy = String::from_utf8_lossy(&raw);
        let text = if strip_ansi_codes {
            strip_ansi(&lossy)
        } else {
            lossy.into_owned()
        };
        let matched = needle.map(|pat| text.contains(pat));

        let now = Instant::now();
        // Without a needle, settle early once output stops growing for `QUIET_SETTLE_MS`.
        let settled = needle.is_none()
            && !raw.is_empty()
            && now.duration_since(last_change) >= Duration::from_millis(QUIET_SETTLE_MS);
        if matched == Some(true) || settled || now >= deadline {
            return Ok(ConsoleOutput {
                output: text,
                offset: begin,
                next_offset,
                bytes_read: raw.len(),
                matched,
            });
        }
        let remaining = deadline.saturating_duration_since(now);
        thread::sleep(remaining.min(Duration::from_millis(POLL_STEP_MS)));
    }
}

fn log_len(path: &Path) -> u64 {
    fs::metadata(path).map(|m| m.len()).unwrap_or(0)
}

fn write_fifo(fifo_path: &Path, mut buf: &[u8], deadline: Instant) -> Result<()> {
    let mut file = OpenOptions::new()
        .write(true)
        .custom_flags(O_NONBLOCK | O_NOFOLLOW)
        .open(fifo_path)
        .map_err(|err| {
            if err.kind() == io::ErrorKind::NotFound || err.raw_os_error() == Some(ENXIO) {
                anyhow!(
                    "VirtIO serial console (/dev/hvc0) is not attached to this VM session yet — stop and start the VM once to attach it"
                )
            } else {
                anyhow!("cannot open {}: {err}", fifo_path.display())
            }
        })?;

    while !buf.is_empty() {
        match file.write(buf) {
            Ok(0) => bail!("serial console FIFO closed unexpectedly"),
            Ok(n) => buf = &buf[n..],
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => {
                if Instant::now() >= deadline {
                    bail!("timed out writing to serial console FIFO (guest not draining /dev/hvc0)");
                }
                thread::sleep(Duration::from_millis(10));
            }
            Err(err) => bail!("failed writing to serial console: {err}"),
        }
    }
    Ok(())
}

/// Read the last `cap` bytes of the log at or after `start` into `out`, returning the
/// `(begin, end)` file offsets of `out`. Both land on UTF-8 boundaries so a character split by
/// the cap or by a concurrent guest write is never emitted as U+FFFD or lost between polls.
fn read_slice(log_path: &Path, start: u64, cap: usize, out: &mut Vec<u8>) -> Result<(u64, u64)> {
    let mut file = match File::open(log_path) {
        Ok(f) => f,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok((0, 0)),
        Err(err) => bail!("cannot read {}: {err}", log_path.display()),
    };
    let len = file.metadata()?.len();
    let mut begin = start.min(len).max(len.saturating_sub(cap as u64));
    file.seek(SeekFrom::Start(begin))?;
    Read::by_ref(&mut file).take(cap as u64).read_to_end(out)?;
    let skip = out
        .iter()
        .take(3)
        .take_while(|&&b| is_continuation(b))
        .count();
    out.drain(..skip);
    begin += skip as u64;
    out.truncate(complete_utf8_len(out));
    Ok((begin, begin + out.len() as u64))
}

fn is_continuation(byte: u8) -> bool {
    byte & 0xC0 == 0x80
}

/// Length of `bytes` without a trailing incomplete UTF-8 sequence.
fn complete_utf8_len(bytes: &[u8]) -> usize {
    let len = bytes.len();
    for (back, &byte) in (1..).zip(bytes.iter().rev().take(4)) {
        if is_continuation(byte) {
            continue;
        }
        let need = match byte {
            0xC0..=0xDF => 2,
            0xE0..=0xEF => 3,
            0xF0..=0xF7 => 4,
            _ => 1,
        };
        return if need > back { len - back } else { len };
    }
    len
}

/// Strip ANSI CSI/OSC escape sequences and normalize `\r\n` to `\n` without column wrapping.
pub fn strip_ansi(raw: &str) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            0x1b => {
                i += 1;
                if i >= bytes.len() {
                    break;
                }
                match bytes[i] {
                    b'[' => {
                        i += 1;
                        while i < bytes.len() {
                            let c = bytes[i];
                            i += 1;
                            if (0x40..=0x7e).contains(&c) {
                                break;
                            }
                        }
                    }
                    b']' => {
                        i += 1;
                        while i < bytes.len() {
                            if bytes[i] == 0x07 {
                                i += 1;
                                break;
                            }
                            if bytes[i] == 0x1b && bytes.get(i + 1) == Some(&b'\\') {
                                i += 2;
                                break;
                            }
                            i += 1;
                        }
                    }
                    b'(' | b')' | b'*' | b'+' => {
                        i = (i + 2).min(bytes.len());
                    }
                    _ => {
                        i += 1;
                    }
                }
            }
            b'\r' => {
                if bytes.get(i + 1) != Some(&b'\n') {
                    out.push(b'\n');
                }
                i += 1;
            }
            0x00..=0x08 | 0x0b..=0x0c | 0x0e..=0x1a | 0x1c..=0x1f | 0x7f => {
                i += 1;
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::FromRawFd;

    #[test]
    fn read_slice_keeps_utf8_boundaries() -> Result<()> {
        assert_eq!(complete_utf8_len("a─".as_bytes()), 4);
        assert_eq!(complete_utf8_len(&[b'a', 0xE2, 0x94]), 1);
        assert_eq!(complete_utf8_len(&[0xF0, 0x9F, 0xA6]), 0);
        assert_eq!(complete_utf8_len(&[0xF0, 0x9F, 0xA6, 0x80]), 4);

        let path = std::env::temp_dir().join(format!("vmm-console-utf8-{}", std::process::id()));
        fs::write(&path, [b"x".as_slice(), "─🦀".as_bytes(), &[0xE2]].concat())?;
        let mut out = Vec::new();
        // Tail cap of 6 starts inside `─`: skip its continuation bytes and hold the partial tail.
        let (begin, end) = read_slice(&path, 0, 6, &mut out)?;
        assert_eq!(String::from_utf8(out.clone())?, "🦀");
        assert_eq!((begin, end), (4, 8));
        out.clear();
        assert_eq!(read_slice(&path, end, 256, &mut out)?, (8, 8));
        let _ = fs::remove_file(&path);
        Ok(())
    }

    #[test]
    fn open_attachment_fifo_and_log_round_trip_without_locks() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-console-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let disk = dir.join("disk.img");
        fs::write(&disk, b"disk")?;

        // Legacy VM without `serial` marker omits attachment so old `.vzvmsave` resumes safely.
        assert!(open_attachment_fds(&disk).is_none());

        // Cold-boot marker enables attachment.
        fs::write(dir.join(MARKER), b"1\n")?;
        let (in_fd, out_fd) = open_attachment_fds(&disk).expect("fds opened");
        // SAFETY: `in_fd` and `out_fd` were freshly opened by `open_attachment_fds`.
        let mut guest_rx = unsafe { File::from_raw_fd(in_fd) };
        let mut guest_tx = unsafe { File::from_raw_fd(out_fd) };

        guest_tx.write_all(b"\x1b[32mDebian GNU/Linux 13\x1b[0m\r\ndebian login: ")?;
        guest_tx.flush()?;

        // Pure read tails existing boot output and strips ANSI.
        let boot = io(&disk, None, None, None, None, None, true)?;
        assert_eq!(boot.output, "Debian GNU/Linux 13\ndebian login: ");
        assert_eq!(boot.offset, 0);

        // Input writes into `console.in` FIFO; simulated guest echoes password prompt into `console.out`.
        let disk_bg = disk.clone();
        let handle = thread::spawn(move || {
            let mut buf = [0u8; 32];
            let n = guest_rx.read(&mut buf).expect("read fifo");
            assert_eq!(&buf[..n], b"debian\n");
            guest_tx.write_all(b"debian\r\nPassword: ").expect("write log");
            guest_tx.flush().unwrap();
            (guest_rx, guest_tx)
        });

        let login = io(
            &disk_bg,
            Some("debian\n"),
            None,
            Some("Password:"),
            Some(2_000),
            None,
            true,
        )?;
        assert_eq!(login.matched, Some(true));
        assert_eq!(login.output, "debian\nPassword: ");

        // Dropping hypervisor handles closes the FIFO reader; subsequent input fails cleanly with ENXIO message.
        let (rx, tx) = handle.join().unwrap();
        drop(rx);
        drop(tx);
        let err = io(&disk, Some("id\n"), None, None, Some(100), None, true).unwrap_err();
        assert!(err.to_string().contains("not attached"));

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
