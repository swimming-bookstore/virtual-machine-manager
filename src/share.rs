//! Host directories shared with a guest disk via VirtioFS (`shares.json`).
//! A missing file means no shared folders. Paused machines cannot change device topology.

use std::collections::HashSet;
use std::fs;
use std::path::{Component, Path, PathBuf};

use anyhow::{anyhow, bail, Result};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const FILE: &str = "shares.json";
pub const MAX_SHARES: usize = 16;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct SharedFolder {
    #[serde(default)]
    pub tag: String,
    #[serde(rename = "hostPath", alias = "host_path")]
    pub host_path: String,
    #[serde(rename = "guestPath", alias = "guest_path")]
    pub guest_path: String,
    #[serde(default = "default_read_only", rename = "readOnly", alias = "read_only")]
    pub read_only: bool,
}

fn default_read_only() -> bool {
    true
}

pub fn path(disk: &Path) -> PathBuf {
    disk.parent().unwrap_or_else(|| Path::new(".")).join(FILE)
}

pub fn load(disk: &Path) -> Vec<SharedFolder> {
    let Ok(text) = fs::read_to_string(path(disk)) else {
        return Vec::new();
    };
    let Ok(raw) = serde_json::from_str::<Vec<SharedFolder>>(&text) else {
        return Vec::new();
    };
    normalize_loaded(raw)
}

/// Short hex digest when `shares.json` exists beside `disk` (even if cleared to `[]`),
/// so cloud-init updates `/etc/fstab` and mounts whenever shares are added or removed.
pub fn seed_digest(disk: &Path) -> Option<String> {
    let bytes = fs::read(path(disk)).ok()?;
    let digest = Sha256::digest(&bytes);
    Some(format!(
        "s{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3]
    ))
}

pub fn save(disk: &Path, items: &[SharedFolder]) -> Result<Vec<SharedFolder>> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    if crate::pause::is_paused(disk) {
        bail!("a paused virtual machine cannot change shared folders");
    }
    if items.len() > MAX_SHARES {
        bail!("at most {MAX_SHARES} shared folders are supported");
    }
    let mut seen_guest = HashSet::new();
    let mut validated = Vec::with_capacity(items.len());
    for (idx, item) in items.iter().enumerate() {
        let host = clean_host_dir(&item.host_path)?;
        let guest = clean_guest_path(&item.guest_path)?;
        if !seen_guest.insert(guest.clone()) {
            bail!("duplicate guest mount path: {guest}");
        }
        validated.push(SharedFolder {
            tag: format!("vmmshare{idx}"),
            host_path: host,
            guest_path: guest,
            read_only: item.read_only,
        });
    }
    let dest = path(disk);
    crate::write_atomic(&dest, &serde_json::to_vec(&validated)?)
        .map_err(|err| anyhow!("cannot write {}: {err}", dest.display()))?;
    Ok(validated)
}

fn normalize_loaded(items: Vec<SharedFolder>) -> Vec<SharedFolder> {
    let mut seen_tags = HashSet::new();
    let mut seen_guest = HashSet::new();
    items
        .into_iter()
        .take(MAX_SHARES)
        .enumerate()
        .filter_map(|(idx, item)| {
            let guest = clean_guest_path(&item.guest_path).ok()?;
            let host = item.host_path.trim().to_string();
            if !host.starts_with('/') {
                return None;
            }
            let tag = if is_valid_tag(&item.tag) {
                item.tag
            } else {
                format!("vmmshare{idx}")
            };
            // A hand-edited file with duplicate tags or mount points would fail VM start or fstab.
            if !seen_tags.insert(tag.clone()) || !seen_guest.insert(guest.clone()) {
                return None;
            }
            Some(SharedFolder {
                tag,
                host_path: host,
                guest_path: guest,
                read_only: item.read_only,
            })
        })
        .collect()
}

fn is_valid_tag(tag: &str) -> bool {
    !tag.is_empty()
        && tag.len() <= 36
        && tag
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn clean_host_dir(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("hostPath cannot be empty");
    }
    let p = Path::new(trimmed);
    if !p.is_absolute() {
        bail!("hostPath must be an absolute path: {trimmed}");
    }
    let canonical = fs::canonicalize(p)
        .map_err(|err| anyhow!("hostPath does not exist ({trimmed}): {err}"))?;
    if !canonical.is_dir() {
        bail!("hostPath must be a directory: {}", canonical.display());
    }
    if canonical == Path::new("/") {
        bail!("sharing the root directory '/' is not allowed");
    }
    if let Ok(home) = std::env::var("HOME") {
        let ssh_dir = Path::new(&home).join(".ssh");
        // Compare canonical paths so a symlinked HOME cannot sidestep the check.
        let ssh_dir = fs::canonicalize(&ssh_dir).unwrap_or(ssh_dir);
        if canonical.starts_with(&ssh_dir) {
            bail!("sharing ~/.ssh is not allowed");
        }
    }
    Ok(canonical.display().to_string())
}

fn clean_guest_path(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if !trimmed.starts_with('/') {
        bail!("guestPath must start with '/': {trimmed}");
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || c == '\'' || c == '"' || c == '\\' || c.is_whitespace())
    {
        bail!("guestPath cannot contain whitespace, quotes, or control characters: {trimmed}");
    }
    let p = Path::new(trimmed);
    let mut parts = Vec::new();
    for comp in p.components() {
        match comp {
            Component::RootDir => {}
            Component::Normal(seg) => {
                let s = seg
                    .to_str()
                    .ok_or_else(|| anyhow!("guestPath must be valid UTF-8"))?;
                parts.push(s);
            }
            Component::CurDir | Component::ParentDir | Component::Prefix(_) => {
                bail!("guestPath must be normalized without '.' or '..': {trimmed}");
            }
        }
    }
    if parts.is_empty() {
        bail!("guestPath cannot be '/'");
    }
    let clean = format!("/{}", parts.join("/"));
    for forbidden in ["/bin", "/boot", "/dev", "/etc", "/lib", "/proc", "/root", "/sbin", "/sys", "/usr", "/var"] {
        if clean == forbidden {
            bail!("guestPath cannot overwrite system directory {forbidden}");
        }
    }
    Ok(clean)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_folders_validate_and_round_trip() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-share-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let shared = dir.join("project");
        fs::create_dir_all(&shared)?;
        let disk = dir.join("disk.img");
        fs::write(&disk, b"disk")?;

        assert!(load(&disk).is_empty());
        assert!(seed_digest(&disk).is_none());

        let saved = save(
            &disk,
            &[SharedFolder {
                tag: String::new(),
                host_path: shared.display().to_string(),
                guest_path: "/mnt/project".to_string(),
                read_only: true,
            }],
        )?;
        assert_eq!(saved.len(), 1);
        assert_eq!(saved[0].tag, "vmmshare0");
        assert_eq!(saved[0].guest_path, "/mnt/project");
        assert!(saved[0].read_only);
        assert!(seed_digest(&disk).is_some());

        assert!(save(
            &disk,
            &[SharedFolder {
                tag: String::new(),
                host_path: "/".to_string(),
                guest_path: "/mnt/root".to_string(),
                read_only: true,
            }],
        )
        .is_err());

        assert!(save(
            &disk,
            &[SharedFolder {
                tag: String::new(),
                host_path: shared.display().to_string(),
                guest_path: "/etc".to_string(),
                read_only: true,
            }],
        )
        .is_err());

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
