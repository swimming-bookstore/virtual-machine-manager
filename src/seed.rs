//! Cloud-init NoCloud seed (`cidata.img`) beside a guest disk.
//! Preseed installs the OS and `debian` account; cloud-init sets the hostname and SSH key on boot.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::preseed::{AUTHORIZED, USER};

pub const FILE: &str = "cidata.img";
pub const LABEL: &str = "CIDATA";
const IMAGE_BYTES: usize = 64 * 1024;
const NETWORK_CONFIG: &[u8] = b"config: disabled\n";

pub fn hostname_for(name: &str) -> String {
    let mut out = String::new();
    let mut prev_dash = false;
    for ch in name.chars() {
        let lower = ch.to_ascii_lowercase();
        if lower.is_ascii_alphanumeric() {
            out.push(lower);
            prev_dash = false;
        } else if !out.is_empty() && !prev_dash {
            out.push('-');
            prev_dash = true;
        }
        if out.len() >= 63 {
            break;
        }
    }
    let trimmed = out.trim_matches('-');
    if trimmed.is_empty() {
        "debian".to_string()
    } else {
        trimmed.to_string()
    }
}

pub fn meta_data(instance_id: &str, hostname: &str) -> String {
    format!("instance-id: {instance_id}\nlocal-hostname: {hostname}\n")
}

pub fn user_data(hostname: &str, public_key: &str) -> String {
    let key = public_key.trim();
    let mut out = format!(
        "\
#cloud-config
preserve_hostname: false
hostname: {hostname}
manage_etc_hosts: true
write_files:
  - path: /etc/ssh/sshd_config.d/99-vmm.conf
    permissions: '0644'
    content: |
      PerSourcePenalties no
      UseDNS no
users:
  - name: {USER}
    lock_passwd: false
    sudo: ALL=(ALL) NOPASSWD:ALL
"
    );
    if !key.is_empty() {
        out.push_str(&format!("    ssh_authorized_keys:\n      - {key}\n"));
    }
    out.push_str("runcmd:\n  - [ systemctl, reload-or-restart, ssh ]\n");
    out
}

pub fn write(support: &Path, dir: &Path, instance_id: &str, name: &str) -> Result<PathBuf> {
    let img = image(support, instance_id, name)?;
    let dest = dir.join(FILE);
    crate::write_atomic(&dest, &img)?;
    Ok(dest)
}

pub fn ready(support: &Path, dir: &Path, instance_id: &str, name: &str) -> bool {
    let Ok(want) = image(support, instance_id, name) else {
        return false;
    };
    fs::read(dir.join(FILE)).ok().as_ref() == Some(&want)
}

fn image(support: &Path, instance_id: &str, name: &str) -> Result<Vec<u8>> {
    let public_key = fs::read_to_string(support.join("ssh").join(AUTHORIZED)).unwrap_or_default();
    let host = hostname_for(name);
    let meta = meta_data(instance_id, &host);
    let user = user_data(&host, &public_key);
    crate::preseed::vfat_image(
        IMAGE_BYTES,
        LABEL,
        &[
            ("meta-data", meta.as_bytes()),
            ("network-config", NETWORK_CONFIG),
            ("user-data", user.as_bytes()),
        ],
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seed_image_writes_cidata_meta_network_and_user_data() -> Result<()> {
        assert_eq!(hostname_for("My Debian hqmy"), "my-debian-hqmy");
        let dir = std::env::temp_dir().join(format!("vmm-seed-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("ssh"))?;
        fs::write(
            dir.join("ssh").join(AUTHORIZED),
            "ssh-ed25519 AAAATEST host\n",
        )?;
        let guest = dir.join("vm");
        fs::create_dir_all(&guest)?;
        let path = write(&dir, &guest, "inst-1", "My Debian 01")?;
        let bytes = fs::read(&path)?;
        assert_eq!(bytes.len(), IMAGE_BYTES);
        assert_eq!(&bytes[43..54], b"CIDATA     ");
        let want_meta = "instance-id: inst-1\nlocal-hostname: my-debian-01\n";
        assert!(bytes
            .windows(want_meta.len())
            .any(|w| w == want_meta.as_bytes()));
        assert!(bytes
            .windows(NETWORK_CONFIG.len())
            .any(|w| w == NETWORK_CONFIG));
        assert!(bytes
            .windows(b"name: debian".len())
            .any(|w| w == b"name: debian"));
        assert!(bytes
            .windows(b"ssh-ed25519 AAAATEST host".len())
            .any(|w| w == b"ssh-ed25519 AAAATEST host"));
        assert!(bytes
            .windows(b"PerSourcePenalties no".len())
            .any(|w| w == b"PerSourcePenalties no"));
        assert!(bytes
            .windows(b"UseDNS no".len())
            .any(|w| w == b"UseDNS no"));
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
