//! Core library for Virtual Machine Manager: OpenPGP-verified Debian download & preseed patching,
//! APFS sparse snapshots & clones, cloud-init NoCloud seeds, MAC-verified SSH & PTY shell bridge,
//! VT100 terminal emulation, and safe C-ABI bridge for the native macOS UI.

pub mod action;
pub mod apt;
pub mod authorized_keys;
pub mod backup;
pub mod backup_schema;
pub mod backup_yaml;
pub mod checkpoint;
pub mod console;
pub mod control;
pub mod disk;
pub mod download;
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
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Result};
use serde::Serialize;

pub use action::{exec_action, Action};
pub(crate) use action::{backup_state_value, disk_support_and_vm};
pub use download::{run_download, run_download_with, Order};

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
    #[serde(skip_serializing_if = "Option::is_none", rename = "memoryBalloon")]
    pub memory_balloon: Option<bool>,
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
    #[serde(skip_serializing_if = "Option::is_none", rename = "conflictOwner")]
    pub conflict_owner: Option<ports::PortForwardConflictOwner>,
    #[serde(skip_serializing_if = "Option::is_none", rename = "detectedPorts")]
    pub detected_ports: Option<Vec<u16>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub changed: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub checkpoints: Option<Vec<checkpoint::CheckpointEntry>>,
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
