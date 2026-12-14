//! Per-VM SSH `authorized_keys` storage, validation, OpenSSH SHA256 fingerprinting,
//! host `~/.ssh/*.pub` discovery, cloud-init seed integration, and live SSH patching.
//!
//! The app's built-in host key (`<support>/ssh/authorized_keys`) is always preserved first
//! so integrated Terminal, Backups, and SSH health checks never lose access.

use std::collections::HashSet;
use std::fs;
use std::io::Write;
use std::net::IpAddr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use anyhow::{anyhow, bail, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::preseed::AUTHORIZED;
use crate::ssh;

pub const FILE: &str = "authorized_keys";
pub const SHARE_TAG: &str = "vmmssh";
pub const SHARE_DIR: &str = "ssh-keys";
pub const ATTACHED_MARKER: &str = ".attached";
pub const GUEST_READY_MARKER: &str = ".guest-ready";
pub const MAX_KEYS: usize = 64;

const ALLOWED_KEY_TYPES: &[&str] = &[
    "ssh-ed25519",
    "ssh-rsa",
    "ssh-dss",
    "ecdsa-sha2-nistp256",
    "ecdsa-sha2-nistp384",
    "ecdsa-sha2-nistp521",
    "sk-ssh-ed25519@openssh.com",
    "sk-ecdsa-sha2-nistp256@openssh.com",
    "ssh-ed25519-cert-v01@openssh.com",
    "ssh-rsa-cert-v01@openssh.com",
    "ecdsa-sha2-nistp256-cert-v01@openssh.com",
    "ecdsa-sha2-nistp384-cert-v01@openssh.com",
    "ecdsa-sha2-nistp521-cert-v01@openssh.com",
    "sk-ssh-ed25519-cert-v01@openssh.com",
    "sk-ecdsa-sha2-nistp256-cert-v01@openssh.com",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthorizedKeyEntry {
    pub key: String,
    #[serde(rename = "keyType")]
    pub key_type: String,
    pub fingerprint: String,
    pub comment: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthorizedKeysState {
    #[serde(rename = "hostKey", skip_serializing_if = "Option::is_none")]
    pub host_key: Option<AuthorizedKeyEntry>,
    pub keys: Vec<AuthorizedKeyEntry>,
    #[serde(rename = "hostLocalKeys")]
    pub host_local_keys: Vec<AuthorizedKeyEntry>,
    #[serde(rename = "livePatched")]
    pub live_patched: bool,
    #[serde(rename = "liveError", skip_serializing_if = "Option::is_none")]
    pub live_error: Option<String>,
    #[serde(rename = "seedUpdated")]
    pub seed_updated: bool,
}

pub fn path(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(FILE)
}

/// Host directory shared read-only into the guest via VirtioFS (`vmmssh`).
pub fn share_dir(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(SHARE_DIR)
}

/// Effective `authorized_keys` file inside the read-only VirtioFS share (`<vm_dir>/ssh-keys/authorized_keys`).
pub fn share_file(disk: &Path) -> PathBuf {
    share_dir(disk).join(FILE)
}

/// True when the running/last-booted VM configuration attached the `vmmssh` VirtioFS share.
pub fn is_share_attached(disk: &Path) -> bool {
    share_dir(disk).join(ATTACHED_MARKER).is_file()
}

/// True when the guest OS has been confirmed to have `vmmssh` mounted and `AuthorizedKeysCommand` configured.
pub fn is_guest_share_ready(disk: &Path) -> bool {
    share_dir(disk).join(GUEST_READY_MARKER).is_file()
}

fn mark_guest_share_ready(disk: &Path) {
    let dir = share_dir(disk);
    if dir.is_dir() {
        let _ = crate::write_atomic(&dir.join(GUEST_READY_MARKER), b"1\n");
    }
}

/// Atomically write the deduplicated effective `authorized_keys` (built-in host key + custom keys)
/// to `<vm_dir>/ssh-keys/authorized_keys` for live VirtioFS reads by guest `sshd`.
pub fn sync_share_file(disk: &Path) -> Result<PathBuf> {
    let support = ssh::support_dir_for_disk(disk)
        .ok_or_else(|| anyhow!("guest disk has no support directory"))?;
    if support.is_dir() {
        let _ = ssh::ensure_for_support(&support);
    }
    let keys = effective_keys(&support, disk);
    let body = if keys.is_empty() {
        String::new()
    } else {
        format!("{}\n", keys.join("\n"))
    };
    let dir = share_dir(disk);
    fs::create_dir_all(&dir)
        .map_err(|err| anyhow!("cannot create {}: {err}", dir.display()))?;
    let dest = share_file(disk);
    crate::write_atomic(&dest, body.as_bytes())
        .map_err(|err| anyhow!("cannot write {}: {err}", dest.display()))?;
    let _ = fs::set_permissions(&dest, fs::Permissions::from_mode(0o644));
    Ok(dest)
}

/// Load custom per-VM authorized keys stored beside `disk`.
pub fn load(disk: &Path) -> Vec<String> {
    let Ok(text) = fs::read_to_string(path(disk)) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for line in text.lines() {
        if let Ok((normalized, identity)) = normalize_single_key(line) {
            if seen.insert(identity) {
                out.push(normalized);
                if out.len() >= MAX_KEYS {
                    break;
                }
            }
        }
    }
    out
}

/// Read the app's built-in host public key line for `disk`.
pub fn host_key_line(disk: &Path) -> Option<String> {
    let support = ssh::support_dir_for_disk(disk)?;
    host_key_line_in(&support)
}

pub fn host_key_line_in(support: &Path) -> Option<String> {
    let ssh_dir = support.join("ssh");
    for candidate in [ssh_dir.join(AUTHORIZED), ssh_dir.join("id_ed25519.pub")] {
        if let Ok(text) = fs::read_to_string(&candidate) {
            for line in text.lines() {
                let trimmed = line.trim();
                if !trimmed.is_empty() && !trimmed.starts_with('#') {
                    return Some(trimmed.to_string());
                }
            }
        }
    }
    None
}

fn host_key_source(disk: &Path) -> Option<String> {
    let support = ssh::support_dir_for_disk(disk)?;
    let pub_path = support.join("ssh").join("id_ed25519.pub");
    let display_path = if pub_path.is_file() {
        pub_path
    } else {
        support.join("ssh").join(AUTHORIZED)
    };
    if let Ok(home) = std::env::var("HOME") {
        let home_prefix = format!("{}/", home.trim_end_matches('/'));
        let full = display_path.display().to_string();
        if let Some(rest) = full.strip_prefix(&home_prefix) {
            return Some(format!("~/{rest}"));
        }
    }
    Some(display_path.display().to_string())
}

/// Effective list of SSH public keys for a VM: built-in host key first, followed by custom keys.
pub fn effective_keys(support: &Path, disk: &Path) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    if let Some(host) = host_key_line_in(support) {
        if let Ok((norm, identity)) = normalize_single_key(&host) {
            if seen.insert(identity) {
                out.push(norm);
            }
        } else if !host.is_empty() {
            out.push(host);
        }
    }
    for custom in load(disk) {
        if let Ok((norm, identity)) = normalize_single_key(&custom) {
            if seen.insert(identity) {
                out.push(norm);
            }
        }
    }
    out
}

/// Short hex digest when `<vm_dir>/authorized_keys` exists (even if cleared to empty),
/// so cloud-init bumps `instance-id` and updates guest `authorized_keys` on next boot.
pub fn seed_digest(disk: &Path) -> Option<String> {
    let bytes = fs::read(path(disk)).ok()?;
    let digest = Sha256::digest(&bytes);
    Some(format!(
        "k{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3]
    ))
}

/// Parse one OpenSSH public key line into structured metadata with a SHA256 fingerprint.
pub fn parse_entry(line: &str, source: Option<String>) -> Result<AuthorizedKeyEntry> {
    let (normalized, (key_type, blob)) = normalize_single_key(line)?;
    let parts: Vec<&str> = normalized.splitn(3, ' ').collect();
    let comment = parts.get(2).copied().unwrap_or("").to_string();
    let fingerprint = openssh_sha256_fingerprint(&blob);
    Ok(AuthorizedKeyEntry {
        key: normalized,
        key_type,
        fingerprint,
        comment,
        source,
    })
}

/// Validate and normalize a list of raw key strings (each may contain multiple lines).
pub fn validate_and_normalize(raw_keys: &[String]) -> Result<Vec<String>> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for raw in raw_keys {
        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            let (normalized, identity) = normalize_single_key(trimmed)?;
            if seen.insert(identity) {
                out.push(normalized);
                if out.len() > MAX_KEYS {
                    bail!("at most {MAX_KEYS} authorized keys are supported");
                }
            }
        }
    }
    Ok(out)
}

/// Discover readable OpenSSH public keys (`*.pub`) in the host user's `~/.ssh` directory.
pub fn host_local_pubkeys() -> Vec<AuthorizedKeyEntry> {
    let Ok(home) = std::env::var("HOME") else {
        return Vec::new();
    };
    host_local_pubkeys_in(&PathBuf::from(home).join(".ssh"))
}

pub fn host_local_pubkeys_in(ssh_dir: &Path) -> Vec<AuthorizedKeyEntry> {
    let Ok(entries) = fs::read_dir(ssh_dir) else {
        return Vec::new();
    };
    let mut files: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_file()
                && p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e == "pub")
        })
        .collect();
    files.sort();

    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for file in files {
        let Some(name) = file.file_name().and_then(|n| n.to_str()).map(String::from) else {
            continue;
        };
        let Ok(text) = fs::read_to_string(&file) else {
            continue;
        };
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            if let Ok((norm, identity)) = normalize_single_key(trimmed) {
                if seen.insert(identity) {
                    if let Ok(entry) = parse_entry(&norm, Some(name.clone())) {
                        out.push(entry);
                    }
                }
            }
        }
    }
    out
}

/// Return current authorized keys state for `disk` without contacting the guest.
/// Ensures the default host keypair in `<support>/ssh/` exists when the support directory is present.
pub fn state(disk: &Path) -> AuthorizedKeysState {
    if let Some(support) = ssh::support_dir_for_disk(disk) {
        if support.is_dir() {
            let _ = ssh::ensure_for_support(&support);
        }
    }
    let host_source = host_key_source(disk);
    let host_key = host_key_line(disk).and_then(|line| parse_entry(&line, host_source).ok());
    let keys = load(disk)
        .into_iter()
        .filter_map(|line| parse_entry(&line, None).ok())
        .collect();
    let host_local_keys = host_local_pubkeys();
    AuthorizedKeysState {
        host_key,
        keys,
        host_local_keys,
        live_patched: false,
        live_error: None,
        seed_updated: false,
    }
}

/// Save custom per-VM authorized keys (if provided), refresh `cidata.img` when unpaused,
/// and optionally patch `/home/debian/.ssh/authorized_keys` live over SSH.
pub fn save_and_patch(
    disk: &Path,
    keys: Option<&[String]>,
    apply_live: bool,
    explicit_ip: Option<&str>,
) -> Result<AuthorizedKeysState> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    let mut seed_updated = false;
    if let Some(raw_keys) = keys {
        let mut validated = validate_and_normalize(raw_keys)?;
        if let Some(host_identity) = host_key_line(disk)
            .and_then(|line| normalize_single_key(&line).ok())
            .map(|(_, id)| id)
        {
            validated.retain(|k| {
                normalize_single_key(k)
                    .map(|(_, id)| id != host_identity)
                    .unwrap_or(true)
            });
        }
        let body = if validated.is_empty() {
            String::new()
        } else {
            format!("{}\n", validated.join("\n"))
        };
        let dest = path(disk);
        crate::write_atomic(&dest, body.as_bytes())
            .map_err(|err| anyhow!("cannot write {}: {err}", dest.display()))?;
        if !crate::pause::is_paused(disk) {
            crate::snapshot::prepare_boot(disk);
            seed_updated = true;
        }
    } else if !crate::pause::is_paused(disk) {
        crate::snapshot::prepare_boot(disk);
        seed_updated = true;
    }

    if !crate::pause::is_paused(disk) || share_dir(disk).is_dir() {
        let _ = sync_share_file(disk);
    }

    let mut live_patched = false;
    let mut live_error = None;
    if apply_live {
        if is_share_attached(disk) && is_guest_share_ready(disk) {
            match sync_share_file(disk) {
                Ok(_) => live_patched = true,
                Err(err) => live_error = Some(err.to_string()),
            }
        } else {
            match patch_running_guest(disk, explicit_ip) {
                Ok(()) => {
                    if is_share_attached(disk) {
                        mark_guest_share_ready(disk);
                    }
                    live_patched = true;
                }
                Err(err) => live_error = Some(err.to_string()),
            }
        }
    }

    let mut st = state(disk);
    st.live_patched = live_patched;
    st.live_error = live_error;
    st.seed_updated = seed_updated;
    Ok(st)
}

/// Atomically replace `/home/debian/.ssh/authorized_keys` (and mount `vmmssh` if attached)
/// on a running VM via isolated key-authenticated SSH, always preserving the built-in host key first.
pub fn patch_running_guest(disk: &Path, explicit_ip: Option<&str>) -> Result<()> {
    if crate::pause::is_paused(disk) {
        bail!("Virtual machine is paused. Resume it to update SSH keys.");
    }
    let support =
        ssh::support_dir_for_disk(disk).ok_or_else(|| anyhow!("guest disk has no support directory"))?;
    let _ = ssh::ensure_for_support(&support);
    let private = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("host SSH private key is missing"))?;

    let ip = match explicit_ip.map(str::trim).filter(|s| !s.is_empty()) {
        Some(raw) => raw
            .parse::<IpAddr>()
            .map(|addr| addr.to_string())
            .map_err(|_| anyhow!("Invalid guest IP address: {raw}"))?,
        None => ssh::leased_ip(disk)
            .or_else(|| ssh::discover_ip(disk).map(|addr| addr.ip))
            .ok_or_else(|| anyhow!("Could not reach guest SSH (IP not discovered yet)."))?,
    };

    let keys = effective_keys(&support, disk);
    if keys.is_empty() {
        bail!("No SSH public keys available to install.");
    }
    let payload = format!("{}\n", keys.join("\n"));
    let target = ssh::target_user_host(&ip);

    let remote_cmd = concat!(
        "sudo -n mkdir -p /mnt/vmm-ssh 2>/dev/null || true; ",
        "(mountpoint -q /mnt/vmm-ssh || sudo -n mount -t virtiofs -o ro vmmssh /mnt/vmm-ssh 2>/dev/null || true); ",
        "if [ -r /mnt/vmm-ssh/authorized_keys ] && grep -q 'AuthorizedKeysCommand' /etc/ssh/sshd_config.d/99-vmm.conf 2>/dev/null; then ",
        "cat >/dev/null; ",
        "else ",
        "umask 077 && mkdir -p ~/.ssh && chmod 700 ~/.ssh && ",
        "cat > ~/.ssh/authorized_keys.vmm.tmp && ",
        "chmod 600 ~/.ssh/authorized_keys.vmm.tmp && ",
        "mv -f ~/.ssh/authorized_keys.vmm.tmp ~/.ssh/authorized_keys; ",
        "fi"
    );

    let mut cmd = ssh::isolated_ssh_command(&private, ssh::ssh_port(), 8);
    cmd.args(["--", &target, remote_cmd])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .map_err(|err| anyhow!("failed to start ssh: {err}"))?;
    let write_err = child
        .stdin
        .take()
        .and_then(|mut stdin| stdin.write_all(payload.as_bytes()).err())
        .filter(|err| err.kind() != std::io::ErrorKind::BrokenPipe);
    if let Some(err) = write_err {
        let _ = child.kill();
        let _ = child.wait();
        bail!("failed to stream authorized_keys over ssh: {err}");
    }
    let output = child
        .wait_with_output()
        .map_err(|err| anyhow!("ssh patch failed: {err}"))?;
    if output.status.success() {
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    bail!("{}", format_ssh_patch_error(output.status.code(), &stderr))
}

fn format_ssh_patch_error(status_code: Option<i32>, stderr: &str) -> String {
    if stderr.contains("Not allowed at this time")
        || stderr.contains("kex_exchange_identification")
        || stderr.contains("Connection reset by peer")
        || stderr.contains("Connection closed by remote host")
    {
        return "Could not connect to the VM right now. Your SSH keys were saved—restart the VM once to apply them.".to_string();
    }
    if stderr.is_empty() {
        return format!("SSH patch exited with status {}", status_code.unwrap_or(-1));
    }
    format!("SSH patch failed: {stderr}")
}

fn normalize_single_key(line: &str) -> Result<(String, (String, String))> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        bail!("SSH public key cannot be empty");
    }
    if trimmed.chars().any(|c| c.is_control()) {
        bail!("SSH public key cannot contain control characters");
    }
    let mut parts = trimmed.split_whitespace();
    let key_type = parts
        .next()
        .ok_or_else(|| anyhow!("missing SSH key type"))?;
    let blob = parts
        .next()
        .ok_or_else(|| anyhow!("invalid SSH public key: missing key data"))?;

    if !ALLOWED_KEY_TYPES.contains(&key_type) {
        bail!("unsupported SSH key type: {key_type}");
    }
    if blob.len() < 16
        || !blob
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'/' || b == b'=')
    {
        bail!("invalid SSH public key data for {key_type}");
    }
    if crate::base64_decode(blob).is_none() {
        bail!("invalid base64 encoding in SSH public key for {key_type}");
    }

    let comment: Vec<&str> = parts.collect();
    let normalized = if comment.is_empty() {
        format!("{key_type} {blob}")
    } else {
        format!("{key_type} {blob} {}", comment.join(" "))
    };
    Ok((normalized, (key_type.to_string(), blob.to_string())))
}

fn openssh_sha256_fingerprint(blob: &str) -> String {
    let Some(decoded) = crate::base64_decode(blob) else {
        return String::new();
    };
    let digest = Sha256::digest(&decoded);
    format!(
        "SHA256:{}",
        crate::base64_encode(&digest).trim_end_matches('=')
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    const SAMPLE_KEY_1: &str =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl alice@mac";
    const SAMPLE_KEY_2: &str =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG4rT3vTt99Ox5kndS4HmgTrKBT8SKzhK4rhGkEVGlCI bob@work";

    fn temp_root(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("vmm-authkeys-{tag}-{nanos}"));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn validates_normalizes_and_deduplicates_keys() -> Result<()> {
        let input = vec![
            format!("# comment\n\n  {SAMPLE_KEY_1}  \n"),
            // Same key blob with different comment should deduplicate
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl duplicate"
                .to_string(),
            SAMPLE_KEY_2.to_string(),
        ];
        let out = validate_and_normalize(&input)?;
        assert_eq!(out.len(), 2);
        assert_eq!(out[0], SAMPLE_KEY_1);
        assert_eq!(out[1], SAMPLE_KEY_2);

        let parsed = parse_entry(&out[0], None)?;
        assert_eq!(parsed.key_type, "ssh-ed25519");
        assert_eq!(parsed.comment, "alice@mac");
        assert!(parsed.fingerprint.starts_with("SHA256:"));
        assert_eq!(parsed.fingerprint.len(), "SHA256:".len() + 43);
        Ok(())
    }

    #[test]
    fn rejects_invalid_key_types_and_bad_base64() {
        assert!(validate_and_normalize(&["not-a-key AAAAAAAAAAAAAAAA".to_string()]).is_err());
        assert!(validate_and_normalize(&["ssh-ed25519 short".to_string()]).is_err());
        assert!(validate_and_normalize(&["ssh-ed25519 not!valid!base64!!".to_string()]).is_err());
        assert!(validate_and_normalize(&["ssh-ed25519".to_string()]).is_err());
    }

    #[test]
    fn save_preserves_host_key_and_updates_seed_digest() -> Result<()> {
        let root = temp_root("save");
        let ssh_dir = root.join("ssh");
        let vm_dir = root.join("machines").join("My Debian 01");
        fs::create_dir_all(&ssh_dir)?;
        fs::create_dir_all(&vm_dir)?;
        fs::write(ssh_dir.join(AUTHORIZED), format!("{SAMPLE_KEY_1}\n"))?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"fake-disk")?;

        assert!(seed_digest(&disk).is_none());

        // Passing both host key and a custom key keeps host key out of custom list
        // while effective_keys returns both.
        let st = save_and_patch(
            &disk,
            Some(&[SAMPLE_KEY_1.to_string(), SAMPLE_KEY_2.to_string()]),
            false,
            None,
        )?;
        assert_eq!(st.host_key.as_ref().map(|k| k.key.as_str()), Some(SAMPLE_KEY_1));
        assert_eq!(st.keys.len(), 1);
        assert_eq!(st.keys[0].key, SAMPLE_KEY_2);
        assert!(st.seed_updated);
        let d1 = seed_digest(&disk).expect("digest after save");

        let eff = effective_keys(&root, &disk);
        assert_eq!(eff, vec![SAMPLE_KEY_1.to_string(), SAMPLE_KEY_2.to_string()]);

        // Clearing custom keys changes seed_digest so cloud-init re-runs.
        let st2 = save_and_patch(&disk, Some(&[]), false, None)?;
        assert!(st2.keys.is_empty());
        let d2 = seed_digest(&disk).expect("digest after clear");
        assert_ne!(d1, d2);

        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    fn discovers_host_local_pubkeys_only() -> Result<()> {
        let root = temp_root("local");
        fs::write(root.join("id_ed25519"), "PRIVATE KEY DO NOT READ\n")?;
        fs::write(root.join("id_ed25519.pub"), format!("{SAMPLE_KEY_1}\n"))?;
        fs::write(root.join("work.pub"), format!("{SAMPLE_KEY_2}\n"))?;
        let found = host_local_pubkeys_in(&root);
        assert_eq!(found.len(), 2);
        assert_eq!(found[0].source.as_deref(), Some("id_ed25519.pub"));
        assert_eq!(found[1].source.as_deref(), Some("work.pub"));
        let _ = fs::remove_dir_all(&root);
        Ok(())
    }

    #[test]
    fn classifies_kex_reset_and_rate_limit_errors() {
        let reset_msg = format_ssh_patch_error(
            Some(255),
            "kex_exchange_identification: read: Connection reset by peer",
        );
        assert!(reset_msg.contains("restart the VM"));

        let rate_msg = format_ssh_patch_error(Some(255), "Not allowed at this time");
        assert!(rate_msg.contains("restart the VM"));

        assert_eq!(
            format_ssh_patch_error(Some(255), ""),
            "SSH patch exited with status 255"
        );
    }

    #[test]
    fn live_patch_uses_virtiofs_share_without_ssh_when_attached() -> Result<()> {
        let root = temp_root("virtiofs");
        let ssh_dir = root.join("ssh");
        let vm_dir = root.join("machines").join("My Debian 02");
        fs::create_dir_all(&ssh_dir)?;
        fs::create_dir_all(&vm_dir)?;
        fs::write(ssh_dir.join(AUTHORIZED), format!("{SAMPLE_KEY_1}\n"))?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"fake-disk")?;

        // Simulate Guest.swift having attached the `vmmssh` VirtioFS share and guest setup confirmed.
        fs::create_dir_all(share_dir(&disk))?;
        fs::write(share_dir(&disk).join(ATTACHED_MARKER), b"1\n")?;
        fs::write(share_dir(&disk).join(GUEST_READY_MARKER), b"1\n")?;
        assert!(is_share_attached(&disk));
        assert!(is_guest_share_ready(&disk));

        // Passing apply_live=true with no running VM/SSH still succeeds via VirtioFS file write
        // and deduplicates keys while preserving the built-in host key first.
        let st = save_and_patch(
            &disk,
            Some(&[SAMPLE_KEY_1.to_string(), SAMPLE_KEY_2.to_string(), SAMPLE_KEY_2.to_string()]),
            true,
            None,
        )?;
        assert!(st.live_patched);
        assert!(st.live_error.is_none());
        let shared = fs::read_to_string(share_file(&disk))?;
        assert_eq!(shared, format!("{SAMPLE_KEY_1}\n{SAMPLE_KEY_2}\n"));

        // Removing the custom key updates the shared file to only the built-in host key.
        let st2 = save_and_patch(&disk, Some(&[]), true, None)?;
        assert!(st2.live_patched);
        assert!(st2.live_error.is_none());
        let shared2 = fs::read_to_string(share_file(&disk))?;
        assert_eq!(shared2, format!("{SAMPLE_KEY_1}\n"));

        let _ = fs::remove_dir_all(&root);
        Ok(())
    }
}
