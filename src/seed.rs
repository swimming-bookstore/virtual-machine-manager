//! Cloud-init NoCloud seed (`cidata.img`) beside a guest disk.
//! Preseed installs the OS and `debian` account; cloud-init sets the hostname and SSH key on boot.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use crate::preseed::{DISK, USER};
use crate::share::{self, SharedFolder};

pub const FILE: &str = "cidata.img";
pub const LABEL: &str = "CIDATA";
const IMAGE_BYTES: usize = 64 * 1024;
const NETWORK_CONFIG: &[u8] = b"config: disabled\n";
const VSOCK_SHELL_SCRIPT: &str = r#"      #!/usr/bin/env python3
      import fcntl, os, pty, pwd, select, signal, socket, struct, termios, threading
      PORT = 2222
      USER = "debian"
      def set_winsize(fd, cols, rows):
          cols = max(10, min(cols, 500))
          rows = max(2, min(rows, 200))
          fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
      def recv_exact(sock, n):
          buf = bytearray()
          while len(buf) < n:
              chunk = sock.recv(n - len(buf))
              if not chunk:
                  return None
              buf.extend(chunk)
          return bytes(buf)
      def handle_client(conn):
          pw = pwd.getpwnam(USER)
          pid, master = pty.fork()
          if pid == 0:
              conn.close()
              os.initgroups(pw.pw_name, pw.pw_gid)
              os.setgid(pw.pw_gid)
              os.setuid(pw.pw_uid)
              os.chdir(pw.pw_dir)
              env = {
                  "HOME": pw.pw_dir,
                  "USER": pw.pw_name,
                  "LOGNAME": pw.pw_name,
                  "SHELL": pw.pw_shell or "/bin/bash",
                  "TERM": "xterm-256color",
                  "COLORTERM": "truecolor",
                  "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
              }
              shell = env["SHELL"]
              name = os.path.basename(shell) or "sh"
              os.write(1, ("\033]777;vmm-shell;%s\007" % name).encode())
              os.execvpe(shell, ["-" + name], env)
              os._exit(127)
          set_winsize(master, 100, 28)
          closed = threading.Event()
          def pump():
              try:
                  while not closed.is_set():
                      r, _, _ = select.select([master], [], [], 0.25)
                      if not r:
                          continue
                      data = os.read(master, 8192)
                      if not data:
                          break
                      conn.sendall(data)
              except OSError:
                  pass
              finally:
                  closed.set()
                  try:
                      conn.shutdown(socket.SHUT_RDWR)
                  except OSError:
                      pass
          threading.Thread(target=pump, daemon=True).start()
          try:
              while not closed.is_set():
                  hdr = recv_exact(conn, 1)
                  if not hdr:
                      break
                  kind = hdr[0]
                  if kind == 0:
                      raw_len = recv_exact(conn, 4)
                      if not raw_len:
                          break
                      length = struct.unpack("!I", raw_len)[0]
                      if length > 1048576:
                          break
                      payload = recv_exact(conn, length) if length else b""
                      if payload is None:
                          break
                      if payload:
                          os.write(master, payload)
                  elif kind == 1:
                      raw_sz = recv_exact(conn, 4)
                      if not raw_sz:
                          break
                      cols, rows = struct.unpack("!HH", raw_sz)
                      set_winsize(master, cols, rows)
                  else:
                      break
          except OSError:
              pass
          finally:
              closed.set()
              for fn in (lambda: os.close(master), lambda: conn.close(), lambda: os.kill(pid, signal.SIGHUP), lambda: os.waitpid(pid, 0)):
                  try:
                      fn()
                  except OSError:
                      pass
      def main():
          srv = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
          srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
          srv.bind((socket.VMADDR_CID_ANY, PORT))
          srv.listen(16)
          while True:
              conn, addr = srv.accept()
              if not isinstance(addr, tuple) or len(addr) < 1 or addr[0] != 2:
                  conn.close()
                  continue
              threading.Thread(target=handle_client, args=(conn,), daemon=True).start()
      if __name__ == "__main__":
          main()
"#;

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
write_files:
  - path: /usr/local/bin/vmm-authorized-keys
    permissions: '0755'
    content: |
      #!/bin/sh
      [ \"$1\" = \"{USER}\" ] || exit 0
      [ -r /mnt/vmm-ssh/authorized_keys ] && cat /mnt/vmm-ssh/authorized_keys
      exit 0
  - path: /etc/ssh/sshd_config.d/99-vmm.conf
    permissions: '0644'
    content: |
      PerSourcePenalties no
      UseDNS no
      MaxStartups 64:30:128
      PasswordAuthentication no
      KbdInteractiveAuthentication no
      AuthorizedKeysCommand /usr/local/bin/vmm-authorized-keys %u
      AuthorizedKeysCommandUser root
  - path: /usr/local/bin/vmm-vsock-shell
    permissions: '0755'
    content: |
{VSOCK_SHELL_SCRIPT}  - path: /etc/systemd/system/vmm-vsock-shell.service
    permissions: '0644'
    content: |
      [Unit]
      Description=Virtual Machine Manager Vsock Shell
      After=systemd-user-sessions.service

      [Service]
      Type=simple
      ExecStart=/usr/local/bin/vmm-vsock-shell
      Restart=always
      RestartSec=1

      [Install]
      WantedBy=multi-user.target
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
        "  - [ sh, -c, \"mkdir -p /mnt/vmm-ssh && sed -i '/# vmm-ssh$/d' /etc/fstab && printf '%s\\\\n' 'vmmssh /mnt/vmm-ssh virtiofs ro,nofail 0 0 # vmm-ssh' >> /etc/fstab && (mountpoint -q /mnt/vmm-ssh || mount -t virtiofs -o ro vmmssh /mnt/vmm-ssh 2>/dev/null || true)\" ]\n",
    );
    out.push_str("  - [ systemctl, daemon-reload ]\n");
    out.push_str("  - [ systemctl, enable, --now, vmm-vsock-shell.service ]\n");
    out.push_str("  - [ systemctl, reload-or-restart, ssh ]\n");
    out.push_str(
        "  - [ sh, -c, \"XAUTHORITY=/var/run/lightdm/root/:0 DISPLAY=:0 xset s off s noblank -dpms dpms force on >/dev/null 2>&1 || true\" ]\n",
    );
    out.push_str(
        "  - [ sh, -c, \"export PATH=/usr/sbin:/sbin:/usr/bin:/bin; PV=$(pvs --noheadings -o pv_name 2>/dev/null | awk 'NR==1{print $1}'); LV=$(findmnt -no SOURCE / 2>/dev/null); if [ -n \\\"$PV\\\" ] && [ -n \\\"$LV\\\" ]; then DISK=$(lsblk -dno PKNAME \\\"$PV\\\" 2>/dev/null); PART=$(cat \\\"/sys/class/block/$(basename \\\"$PV\\\")/partition\\\" 2>/dev/null); if [ -n \\\"$DISK\\\" ] && [ -n \\\"$PART\\\" ]; then growpart \\\"/dev/$DISK\\\" \\\"$PART\\\" >/dev/null 2>&1; pvresize \\\"$PV\\\" >/dev/null 2>&1; lvextend -r -l +100%FREE \\\"$LV\\\" >/dev/null 2>&1; fi; fi; true\" ]\n",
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
        assert!(bytes
            .windows(b"addr[0] != 2".len())
            .any(|w| w == b"addr[0] != 2"));
        assert!(bytes
            .windows(b"AuthorizedKeysCommand /usr/local/bin/vmm-authorized-keys %u".len())
            .any(|w| w == b"AuthorizedKeysCommand /usr/local/bin/vmm-authorized-keys %u"));
        assert!(bytes
            .windows(b"vmmssh /mnt/vmm-ssh virtiofs".len())
            .any(|w| w == b"vmmssh /mnt/vmm-ssh virtiofs"));
        assert!(bytes
            .windows(b"vmm-vsock-shell.service".len())
            .any(|w| w == b"vmm-vsock-shell.service"));
        assert!(bytes
            .windows(b"/etc/X11/xorg.conf.d/10-vmm-no-blank.conf".len())
            .any(|w| w == b"/etc/X11/xorg.conf.d/10-vmm-no-blank.conf"));
        assert!(bytes
            .windows(b"Option \"DPMS\" \"Disable\"".len())
            .any(|w| w == b"Option \"DPMS\" \"Disable\""));
        assert!(bytes
            .windows(b"xset s off s noblank -dpms dpms force on".len())
            .any(|w| w == b"xset s off s noblank -dpms dpms force on"));
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
