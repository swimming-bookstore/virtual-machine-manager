//! Minimal Cloud-init NoCloud seed (`cidata.img`) beside a guest disk.
//! Offline `ext4` patching (`src/offline_fs.rs`) writes `/home/debian/.ssh/authorized_keys`
//! before boot and Debian 13's built-in `sshd-vsock.socket` handles vsock SSH; `cidata.img`
//! handles only per-VM hostname, online LVM/ext4 disk expansion, passwordless `sudo`,
//! `sshd` daemon tuning, X11 DPMS disable, and VirtioFS shared-folder mounts.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::preseed::{DISK, USER};
use crate::share::{self, SharedFolder};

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

pub fn user_data_with_shares(hostname: &str, shares: Option<&[SharedFolder]>) -> String {
    let mut out = format!(
        "\
#cloud-config
preserve_hostname: false
hostname: {hostname}
manage_etc_hosts: true
ssh_deletekeys: false
bootcmd:
  - - sh
    - -c
    - |
      mkdir -p /var/lib/systemd/linger && touch /var/lib/systemd/linger/{USER} 2>/dev/null || true
      export PATH=/usr/sbin:/sbin:/usr/bin:/bin
      for k in /etc/ssh/ssh_host_*_key; do [ -e \"$k\" ] && [ ! -s \"$k\" ] && rm -f \"$k\" \"$k.pub\"; done
      ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1 || ssh-keygen -A >/dev/null 2>&1 || true
      PV=$(pvs --noheadings -o pv_name 2>/dev/null | awk 'NR==1{{print $1}}')
      LV=$(findmnt -no SOURCE / 2>/dev/null)
      if [ -n \"$PV\" ] && [ -n \"$LV\" ]; then
        B=$(basename \"$PV\")
        DISK=$(lsblk -dno PKNAME \"$PV\" 2>/dev/null)
        PART=$(cat \"/sys/class/block/$B/partition\" 2>/dev/null)
        DSZ=$(cat \"/sys/class/block/$DISK/size\" 2>/dev/null)
        PST=$(cat \"/sys/class/block/$B/start\" 2>/dev/null)
        PSZ=$(cat \"/sys/class/block/$B/size\" 2>/dev/null)
        if [ -n \"$DISK\" ] && [ -n \"$PART\" ] && [ -n \"$DSZ\" ] && [ -n \"$PST\" ] && [ -n \"$PSZ\" ] && [ \"$DSZ\" -gt $((PST + PSZ + 16384)) ]; then
          growpart \"/dev/$DISK\" \"$PART\" >/dev/null 2>&1 || true
          udevadm settle --timeout=10 >/dev/null 2>&1 || true
          pvresize \"$PV\" >/dev/null 2>&1 || true
        fi
        VGFREE=$(vgs --noheadings -o vg_free_count 2>/dev/null | awk 'NR==1{{print $1+0}}')
        if [ \"${{VGFREE:-0}}\" -gt 0 ]; then
          lvextend -r -l +100%FREE \"$LV\" >/dev/null 2>&1 || true
          udevadm settle --timeout=10 >/dev/null 2>&1 || true
        fi
      fi
write_files:
  - path: /etc/ssh/sshd_config.d/99-vmm.conf
    permissions: '0644'
    content: |
      PerSourcePenalties no
      UseDNS no
      MaxStartups 64:30:128
      PasswordAuthentication no
      KbdInteractiveAuthentication no
  - path: /etc/X11/xorg.conf.d/10-vmm-no-blank.conf
    permissions: '0644'
    content: |
      Section \"ServerFlags\"
          Option \"BlankTime\" \"0\"
          Option \"StandbyTime\" \"0\"
          Option \"SuspendTime\" \"0\"
          Option \"OffTime\" \"0\"
      EndSection
      Section \"Extensions\"
          Option \"DPMS\" \"Disable\"
      EndSection
users:
  - name: {USER}
    lock_passwd: false
    sudo: ALL=(ALL) NOPASSWD:ALL
"
    );
    out.push_str("runcmd:\n");
    out.push_str(
        "  - [ sh, -c, \"sed -i '/# vmm-ssh$/d' /etc/fstab && (umount /mnt/vmm-ssh 2>/dev/null || true) && (systemctl disable --now vmm-vsock-shell.service >/dev/null 2>&1 || true) && rm -f /etc/systemd/system/vmm-vsock-shell.service /usr/local/bin/vmm-authorized-keys /usr/local/bin/vmm-vsock-shell /usr/libexec/vmm-authorized-keys /usr/libexec/vmm-vsock-shell\" ]\n",
    );
    out.push_str("  - [ systemctl, daemon-reload ]\n");
    out.push_str(&format!(
        "  - [ sh, -c, \"mkdir -p /var/lib/systemd/linger && touch /var/lib/systemd/linger/{USER} && (loginctl enable-linger {USER} >/dev/null 2>&1 || true)\" ]\n"
    ));
    out.push_str("  - [ systemctl, reload-or-restart, ssh ]\n");
    out.push_str(
        "  - [ sh, -c, \"XAUTHORITY=/var/run/lightdm/root/:0 DISPLAY=:0 xset s off s noblank -dpms dpms force on >/dev/null 2>&1 || true\" ]\n",
    );
    if let Some(items) = shares {
        out.push_str("  - [ sh, -ceu, \"sed -i '/# vmm-virtiofs$/d' /etc/fstab && : > /run/vmm-shares.mounted && mkdir -p /run/vmm-shares && (mountpoint -q /run/vmm-shares || mount -t virtiofs vmmshares /run/vmm-shares 2>/dev/null || true)\" ]\n");
        for item in items.iter().filter(|i| i.enabled) {
            let mode = if item.read_only { "ro" } else { "rw" };
            let tag = &item.tag;
            let gp = &item.guest_path;
            out.push_str(&format!(
                "  - [ sh, -ceu, \"mkdir -p '{gp}' && if mountpoint -q /run/vmm-shares && [ -d '/run/vmm-shares/{tag}' ]; then (mountpoint -q '{gp}' || mount --bind '/run/vmm-shares/{tag}' '{gp}') && (mount -o remount,bind,{mode} '{gp}' 2>/dev/null || true) && printf '%s\\\\n' '/run/vmm-shares/{tag} {gp} none bind,{mode},nofail 0 0 # vmm-virtiofs' >> /etc/fstab; else printf '%s\\\\n' '{tag} {gp} virtiofs {mode},nofail 0 0 # vmm-virtiofs' >> /etc/fstab && (mountpoint -q '{gp}' && mount -o remount,{mode} '{gp}' || mount -t virtiofs -o {mode} '{tag}' '{gp}' 2>/dev/null || true); fi\" ]\n"
            ));
        }
    }
    out
}

pub fn write(support: &Path, dir: &Path, instance_id: &str, name: &str) -> Result<PathBuf> {
    let img = image(support, dir, instance_id, name)?;
    let dest = dir.join(FILE);
    crate::write_atomic(&dest, &img)?;
    let _ = crate::authorized_keys::sync_share_file(&dir.join(DISK));
    Ok(dest)
}

pub fn ready(support: &Path, dir: &Path, instance_id: &str, name: &str) -> bool {
    let Ok(want) = image(support, dir, instance_id, name) else {
        return false;
    };
    fs::read(dir.join(FILE)).ok().as_ref() == Some(&want)
}

fn rendered_user_data(dir: &Path, name: &str) -> (String, String) {
    let disk = dir.join(DISK);
    let host = hostname_for(name);
    let loaded_shares = share::path(&disk)
        .is_file()
        .then(|| share::active_for_hypervisor(&disk));
    let user = user_data_with_shares(&host, loaded_shares.as_deref());
    (host, user)
}

/// Short deterministic digest of the rendered `user-data` so any template,
/// sshd config (`PerSourcePenalties no`), share, or SSH key change bumps
/// cloud-init's `instance-id` and re-applies on next boot.
pub fn user_data_digest(_support: &Path, dir: &Path, name: &str) -> String {
    let (_, user) = rendered_user_data(dir, name);
    crate::short_sha256_hex("u", user.as_bytes())
}

fn image(_support: &Path, dir: &Path, instance_id: &str, name: &str) -> Result<Vec<u8>> {
    let (host, user) = rendered_user_data(dir, name);
    let meta = meta_data(instance_id, &host);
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
    use crate::preseed::AUTHORIZED;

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
        assert!(!bytes
            .windows(b"ssh_authorized_keys:".len())
            .any(|w| w == b"ssh_authorized_keys:"));
        assert!(bytes
            .windows(b"PerSourcePenalties no".len())
            .any(|w| w == b"PerSourcePenalties no"));
        assert!(bytes
            .windows(b"UseDNS no".len())
            .any(|w| w == b"UseDNS no"));
        assert!(bytes
            .windows(b"MaxStartups 64:30:128".len())
            .any(|w| w == b"MaxStartups 64:30:128"));
        assert!(bytes
            .windows(b"PasswordAuthentication no".len())
            .any(|w| w == b"PasswordAuthentication no"));
        assert!(bytes
            .windows(b"KbdInteractiveAuthentication no".len())
            .any(|w| w == b"KbdInteractiveAuthentication no"));
        assert!(!bytes
            .windows(b"AuthorizedKeysCommand".len())
            .any(|w| w == b"AuthorizedKeysCommand"));
        assert!(!bytes
            .windows(b"vmmssh /mnt/vmm-ssh".len())
            .any(|w| w == b"vmmssh /mnt/vmm-ssh"));
        assert!(!bytes
            .windows(b"ExecStart=".len())
            .any(|w| w == b"ExecStart="));
        assert!(bytes
            .windows(b"/var/lib/systemd/linger/debian".len())
            .any(|w| w == b"/var/lib/systemd/linger/debian"));
        assert!(bytes
            .windows(b"/etc/X11/xorg.conf.d/10-vmm-no-blank.conf".len())
            .any(|w| w == b"/etc/X11/xorg.conf.d/10-vmm-no-blank.conf"));
        assert!(bytes
            .windows(b"Option \"DPMS\" \"Disable\"".len())
            .any(|w| w == b"Option \"DPMS\" \"Disable\""));
        assert!(bytes
            .windows(b"xset s off s noblank -dpms dpms force on".len())
            .any(|w| w == b"xset s off s noblank -dpms dpms force on"));
        assert!(bytes
            .windows(b"bootcmd:\n".len())
            .any(|w| w == b"bootcmd:\n"));
        assert!(bytes
            .windows(b"udevadm settle --timeout=10".len())
            .any(|w| w == b"udevadm settle --timeout=10"));
        assert!(bytes
            .windows(b"lvextend -r -l +100%FREE".len())
            .any(|w| w == b"lvextend -r -l +100%FREE"));
        assert!(bytes
            .windows(b"ssh_deletekeys: false".len())
            .any(|w| w == b"ssh_deletekeys: false"));
        assert!(bytes
            .windows(b"ssh-keygen -A".len())
            .any(|w| w == b"ssh-keygen -A"));
        let rendered = user_data_with_shares("my-debian-01", None);
        let script_block = rendered
            .split("    - |\n")
            .nth(1)
            .and_then(|s| s.split("\nwrite_files:\n").next())
            .ok_or_else(|| anyhow::anyhow!("missing bootcmd script block"))?;
        let unindented: String = script_block
            .lines()
            .map(|l| l.strip_prefix("      ").unwrap_or(l))
            .collect::<Vec<_>>()
            .join("\n");
        let status = std::process::Command::new("/bin/sh")
            .arg("-n")
            .arg("-c")
            .arg(&unindented)
            .status()?;
        assert!(status.success(), "bootcmd shell script failed sh -n syntax check");
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
