//! Persistent interactive SSH PTY bridge over JSON lines.
//! Allocates a local PTY (`openpty` + `TIOCSWINSZ`) attached to `ssh -tt`, allowing OpenSSH
//! to propagate cooked PTY modes (`ONLCR`, `ECHO`, `ISIG`) to the remote guest before entering
//! local raw mode, verifies guest MAC ownership in-band before emitting readiness, and forwards
//! keystrokes, resizes (`SIGWINCH`), and UTF-8 / ANSI output over `mpsc` channels (zero mutexes).

use std::fs::File;
use std::io::{self, BufRead, Read, Write};
use std::net::IpAddr;
use std::os::fd::{AsFd, BorrowedFd, OwnedFd};
use std::path::Path;
use std::process::{Child, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, TryRecvError};
use std::thread;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde::Deserialize;

use crate::preseed::USER;
use crate::ssh;

const READY_MARKER: &[u8] = b"\x1b]777;vmm-ready\x07";
const DEFAULT_COLS: u16 = 100;
const DEFAULT_ROWS: u16 = 28;
const CONNECT_BUDGET: Duration = Duration::from_secs(20);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(6);
const FAST_RETRY_INTERVAL: Duration = Duration::from_millis(350);
const IP_WAIT_INTERVAL: Duration = Duration::from_millis(900);
// Spaced above OpenSSH 9.8+ `PerSourcePenalties` decay so pre-cloud-init retries never trip `min:15`.
const AUTH_RETRY_INTERVAL: Duration = Duration::from_millis(2200);

/// Minimal safe boundary over Darwin PTY and process-group syscalls not exposed in Rust `std`.
mod pty_sys {
    use std::ffi::c_void;
    use std::fs::File;
    use std::io;
    use std::os::fd::{AsRawFd, BorrowedFd, FromRawFd, OwnedFd};
    use std::ptr;

    use anyhow::{bail, Result};

    const TIOCSWINSZ: usize = 0x8008_7467;
    #[cfg(test)]
    const TIOCGWINSZ: usize = 0x4008_7468;
    pub const SIGTERM: i32 = 15;
    pub const SIGWINCH: i32 = 28;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct WinSize {
        ws_row: u16,
        ws_col: u16,
        ws_xpixel: u16,
        ws_ypixel: u16,
    }

    extern "C" {
        fn openpty(
            amaster: *mut i32,
            aslave: *mut i32,
            name: *mut i8,
            termp: *const c_void,
            winp: *const WinSize,
        ) -> i32;
        fn ioctl(fd: i32, request: usize, ...) -> i32;
        fn setpgid(pid: i32, pgid: i32) -> i32;
        fn kill(pid: i32, sig: i32) -> i32;
    }

    pub fn own_group() {
        let _ = unsafe { setpgid(0, 0) };
    }

    pub fn signal(pid: u32, sig: i32) {
        if let Ok(raw) = i32::try_from(pid) {
            if raw > 0 {
                let _ = unsafe { kill(raw, sig) };
            }
        }
    }

    pub fn open(cols: u16, rows: u16) -> Result<(File, OwnedFd)> {
        let ws = WinSize {
            ws_row: rows.max(2),
            ws_col: cols.max(10),
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let mut master_fd: i32 = -1;
        let mut slave_fd: i32 = -1;
        // SAFETY: `master_fd`, `slave_fd`, and `ws` are valid stack pointers; on success `openpty`
        // returns two newly allocated file descriptors whose ownership transfers to `File`/`OwnedFd`.
        unsafe {
            let rc = openpty(
                &mut master_fd,
                &mut slave_fd,
                ptr::null_mut(),
                ptr::null(),
                &ws,
            );
            if rc != 0 || master_fd < 0 || slave_fd < 0 {
                bail!("openpty failed: {}", io::Error::last_os_error());
            }
            Ok((File::from_raw_fd(master_fd), OwnedFd::from_raw_fd(slave_fd)))
        }
    }

    pub fn set_size(master: BorrowedFd<'_>, cols: u16, rows: u16) {
        let ws = WinSize {
            ws_row: rows.max(2),
            ws_col: cols.max(10),
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let _ = unsafe {
            ioctl(
                master.as_raw_fd(),
                TIOCSWINSZ,
                &ws as *const WinSize as *const c_void,
            )
        };
    }

    #[cfg(test)]
    pub fn get_size(master: BorrowedFd<'_>) -> Result<(u16, u16)> {
        let mut ws = WinSize {
            ws_row: 0,
            ws_col: 0,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        let rc = unsafe {
            ioctl(
                master.as_raw_fd(),
                TIOCGWINSZ,
                &mut ws as *mut WinSize as *mut c_void,
            )
        };
        if rc != 0 {
            bail!("TIOCGWINSZ failed: {}", io::Error::last_os_error());
        }
        Ok((ws.ws_col, ws.ws_row))
    }
}

#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum InputOp {
    Input { data: String },
    Resize { cols: u16, rows: u16 },
    CtrlC,
    Close,
}

pub enum StdinMsg {
    Op(InputOp),
    Eof,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShellEvent {
    Ip(String),
    Ready(String),
    Data(String),
    Done(i32),
}

enum StreamEvent {
    Pty(Vec<u8>),
    PtyClosed,
    CallerClosed,
    /// The writer thread resized the PTY; the session thread (which owns the unreaped child,
    /// so its pid cannot be recycled) forwards `SIGWINCH` to `ssh`.
    Resized,
    Stderr(String),
}

struct SessionState {
    op_rx: Receiver<StdinMsg>,
    cols: u16,
    rows: u16,
    pending_writes: Vec<Vec<u8>>,
}

enum AttemptOutcome {
    Finished,
    ClosedByCaller,
    FailedBeforeReady(SessionState, String),
}

/// Lossless streaming UTF-8 decoder that preserves multi-byte characters split across `read()`
/// boundaries and strips the internal SSH readiness handshake marker (`\x1b]777;vmm-ready\x07`).
#[derive(Default)]
pub struct StreamDecoder {
    pending: Vec<u8>,
}

impl StreamDecoder {
    pub fn push(&mut self, bytes: &[u8]) -> (bool, String) {
        self.pending.extend_from_slice(bytes);
        let mut saw_ready = false;
        while let Some(pos) = find_subslice(&self.pending, READY_MARKER) {
            saw_ready = true;
            self.pending.drain(pos..pos + READY_MARKER.len());
        }

        let hold = marker_prefix_suffix(&self.pending);
        let emit_end = self.pending.len().saturating_sub(hold);
        let mut out = String::new();
        let mut cursor = 0;

        while cursor < emit_end {
            match std::str::from_utf8(&self.pending[cursor..emit_end]) {
                Ok(valid) => {
                    out.push_str(valid);
                    cursor = emit_end;
                }
                Err(err) => {
                    let valid_len = err.valid_up_to();
                    if valid_len > 0 {
                        if let Ok(valid) =
                            std::str::from_utf8(&self.pending[cursor..cursor + valid_len])
                        {
                            out.push_str(valid);
                        }
                        cursor += valid_len;
                    }
                    match err.error_len() {
                        Some(bad_len) => {
                            out.push('\u{FFFD}');
                            cursor += bad_len;
                        }
                        None => {
                            if hold == 0 {
                                break;
                            }
                            out.push('\u{FFFD}');
                            cursor = emit_end;
                        }
                    }
                }
            }
        }

        if cursor > 0 {
            self.pending.drain(..cursor);
        }
        (saw_ready, out)
    }

    pub fn flush(&mut self) -> String {
        if self.pending.is_empty() {
            return String::new();
        }
        let tail = std::mem::take(&mut self.pending);
        String::from_utf8_lossy(&tail).into_owned()
    }
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn marker_prefix_suffix(buf: &[u8]) -> usize {
    let max_k = buf.len().min(READY_MARKER.len().saturating_sub(1));
    for k in (1..=max_k).rev() {
        if buf[buf.len() - k..] == READY_MARKER[..k] {
            return k;
        }
    }
    0
}

pub fn parse_input(line: &str) -> InputOp {
    if let Ok(op) = serde_json::from_str::<InputOp>(line) {
        return op;
    }
    InputOp::Input {
        data: format!("{line}\r"),
    }
}

pub fn validate_host(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    let addr: IpAddr = trimmed
        .parse()
        .map_err(|_| anyhow!("Invalid guest IP address: {trimmed}"))?;
    Ok(addr.to_string())
}

struct PtyPair {
    master: File,
    slave_in: OwnedFd,
    slave_out: OwnedFd,
}

/// Put the worker process in its own process group so cancelling Quick start or Shell reaps child `ssh`.
pub fn own_group() {
    pty_sys::own_group();
}

fn open_raw_pty(cols: u16, rows: u16) -> Result<PtyPair> {
    let (master, slave_in) = pty_sys::open(cols, rows)?;
    // Keep standard cooked termios on `slave_in` so `ssh -tt` reads `ONLCR | ECHO | ISIG | ICRNL`
    // for the remote `pty-req` before OpenSSH puts the local tty into raw mode itself.
    let slave_out = slave_in.try_clone()?;
    Ok(PtyPair {
        master,
        slave_in,
        slave_out,
    })
}

fn resize_pty(master: BorrowedFd<'_>, ssh_pid: Option<u32>, cols: u16, rows: u16) {
    pty_sys::set_size(master, cols, rows);
    if let Some(pid) = ssh_pid {
        pty_sys::signal(pid, pty_sys::SIGWINCH);
    }
}

fn terminate_and_reap(child: &mut Child, grace: Duration) -> Option<i32> {
    pty_sys::signal(child.id(), pty_sys::SIGTERM);
    reap(child, grace)
}

/// Wait up to `grace` for `child` to exit on its own, then `SIGKILL` it so it never leaks.
fn reap(child: &mut Child, grace: Duration) -> Option<i32> {
    let deadline = Instant::now() + grace;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.code(),
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(15)),
            _ => {
                let _ = child.kill();
                return child.wait().ok().and_then(|s| s.code());
            }
        }
    }
}

/// Queue an op received before the session is ready. Returns `true` when the caller closed.
fn queue_op(state: &mut SessionState, msg: StdinMsg) -> bool {
    match msg {
        StdinMsg::Op(InputOp::Input { data }) => state.pending_writes.push(data.into_bytes()),
        StdinMsg::Op(InputOp::Resize { cols, rows }) => {
            state.cols = cols.max(10);
            state.rows = rows.max(2);
        }
        StdinMsg::Op(InputOp::CtrlC) => state.pending_writes.push(vec![0x03]),
        StdinMsg::Op(InputOp::Close) | StdinMsg::Eof => return true,
    }
    false
}

fn drain_nonblocking(state: &mut SessionState) -> bool {
    loop {
        match state.op_rx.try_recv() {
            Ok(msg) => {
                if queue_op(state, msg) {
                    return true;
                }
            }
            Err(TryRecvError::Empty) => return false,
            Err(TryRecvError::Disconnected) => return true,
        }
    }
}

fn wait_before_retry(state: &mut SessionState, wait: Duration) -> bool {
    let deadline = Instant::now() + wait;
    loop {
        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        match state.op_rx.recv_timeout(deadline - now) {
            Ok(msg) => {
                if queue_op(state, msg) {
                    return true;
                }
            }
            Err(RecvTimeoutError::Disconnected) => return true,
            Err(RecvTimeoutError::Timeout) => return false,
        }
    }
}

fn remote_session_command(want_mac: &str) -> String {
    debug_assert!(ssh::is_hex_mac(want_mac));
    format!(
        "m=$(grep -h ':' /sys/class/net/*/address 2>/dev/null | tr 'A-F' 'a-f' | grep -vx '00:00:00:00:00:00' || true); \
if [ -n \"$m\" ] && ! printf '%s\\n' \"$m\" | grep -qx '{want_mac}'; then \
echo 'SSH address belongs to another virtual machine.' >&2; exit 42; fi; \
stty sane 2>/dev/null; printf '\\033]777;vmm-ready\\007'; \
export TERM=xterm-256color COLORTERM=truecolor; \
s=\"${{SHELL:-/bin/bash}}\"; \
if [ -x \"$s\" ]; then printf '\\033]777;vmm-shell;%s\\007' \"${{s##*/}}\"; exec \"$s\" -l; \
else printf '\\033]777;vmm-shell;sh\\007'; exec /bin/sh -i; fi"
    )
}

struct SessionTarget<'a> {
    disk: &'a Path,
    allow_vsock: bool,
    private: &'a Path,
    host: &'a str,
    display_ip: &'a str,
    want_mac: &'a str,
}

fn attempt_ssh_session(
    target: &SessionTarget<'_>,
    mut state: SessionState,
    emit_fn: &mut dyn FnMut(ShellEvent),
) -> Result<AttemptOutcome> {
    let pty = open_raw_pty(state.cols, state.rows)?;
    let mut master_writer = pty
        .master
        .try_clone()
        .map_err(|err| anyhow!("dup pty master: {err}"))?;
    let master_reader = pty.master;

    let remote_cmd = remote_session_command(target.want_mac);
    let mut cmd = ssh::isolated_ssh_command_for_disk_mode(
        Some(target.disk),
        target.allow_vsock,
        target.private,
        ssh::ssh_port(),
        4,
    );
    let mut child = cmd
        .args([
            "-tt",
            "-o",
            "ServerAliveInterval=10",
            "-o",
            "ServerAliveCountMax=3",
            "-l",
            USER,
            "--",
            target.host,
            &remote_cmd,
        ])
        .stdin(Stdio::from(pty.slave_in))
        .stdout(Stdio::from(pty.slave_out))
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|err| anyhow!("Could not start ssh: {err}"))?;
    // Drop `cmd` immediately so the parent closes its copies of `slave_in` / `slave_out`;
    // otherwise `master_reader` never observes EOF when `ssh` exits.
    drop(cmd);

    let ssh_pid = child.id();
    let child_stderr = child
        .stderr
        .take()
        .ok_or_else(|| anyhow!("ssh stderr is unavailable"))?;

    let (tx, rx) = mpsc::channel::<StreamEvent>();
    let pty_tx = tx.clone();
    thread::spawn(move || {
        let mut reader = master_reader;
        let mut buf = [0u8; 4096];
        loop {
            match reader.read(&mut buf) {
                Ok(n) if n > 0 => {
                    let Some(chunk) = buf.get(..n) else { break };
                    if pty_tx.send(StreamEvent::Pty(chunk.to_vec())).is_err() {
                        break;
                    }
                }
                Err(err) if err.kind() == io::ErrorKind::Interrupted => {}
                _ => {
                    let _ = pty_tx.send(StreamEvent::PtyClosed);
                    break;
                }
            }
        }
    });
    let err_tx = tx.clone();
    thread::spawn(move || {
        let mut reader = child_stderr;
        let mut err_text = String::new();
        if reader.read_to_string(&mut err_text).is_ok() && !err_text.trim().is_empty() {
            let _ = err_tx.send(StreamEvent::Stderr(err_text));
        }
    });

    let mut decoder = StreamDecoder::default();
    let mut pre_ready_text = String::new();
    let mut ready_emitted = false;
    let mut pty_closed = false;
    let mut ssh_errors = String::new();
    let mut applied_size = (state.cols, state.rows);
    let handshake_deadline = Instant::now() + HANDSHAKE_TIMEOUT;

    while !ready_emitted && !pty_closed {
        if drain_nonblocking(&mut state) {
            let _ = terminate_and_reap(&mut child, Duration::from_millis(250));
            return Ok(AttemptOutcome::ClosedByCaller);
        }
        let next_size = (state.cols, state.rows);
        if next_size != applied_size {
            resize_pty(master_writer.as_fd(), Some(ssh_pid), next_size.0, next_size.1);
            applied_size = next_size;
        }

        let now = Instant::now();
        if now >= handshake_deadline {
            let _ = terminate_and_reap(&mut child, Duration::from_millis(250));
            return Ok(AttemptOutcome::FailedBeforeReady(
                state,
                format!("Timed out establishing SSH session to {}.", target.host),
            ));
        }
        let step_wait = (handshake_deadline - now).min(Duration::from_millis(50));
        match rx.recv_timeout(step_wait) {
            Ok(StreamEvent::Pty(buf)) => {
                let (saw_ready, text) = decoder.push(&buf);
                pre_ready_text.push_str(&text);
                if saw_ready {
                    ready_emitted = true;
                    emit_fn(ShellEvent::Ready(target.display_ip.to_string()));
                    if !pre_ready_text.is_empty() {
                        emit_fn(ShellEvent::Data(std::mem::take(&mut pre_ready_text)));
                    }
                }
            }
            Ok(StreamEvent::PtyClosed | StreamEvent::CallerClosed) => {
                pty_closed = true;
            }
            Ok(StreamEvent::Stderr(err)) => {
                ssh_errors.push_str(&err);
            }
            Ok(StreamEvent::Resized) | Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                pty_closed = true;
            }
        }
    }

    if !ready_emitted {
        pre_ready_text.push_str(&decoder.flush());
        // Bounded: a PTY read error can end the loop while `ssh` is still running.
        let code = reap(&mut child, Duration::from_secs(2)).unwrap_or(-1);
        while let Ok(ev) = rx.recv_timeout(Duration::from_millis(50)) {
            if let StreamEvent::Stderr(err) = ev {
                ssh_errors.push_str(&err);
            }
        }
        if code == 0 {
            if !pre_ready_text.is_empty() {
                emit_fn(ShellEvent::Ready(target.display_ip.to_string()));
                emit_fn(ShellEvent::Data(pre_ready_text));
            }
            emit_fn(ShellEvent::Done(code));
            return Ok(AttemptOutcome::Finished);
        }
        let cleaned = ssh_errors.trim();
        let detail = if code == 42 {
            "SSH address belongs to another virtual machine.".to_string()
        } else if !cleaned.is_empty() {
            cleaned.to_string()
        } else {
            format!("SSH connection to {} failed (exit {code}).", target.host)
        };
        return Ok(AttemptOutcome::FailedBeforeReady(state, detail));
    }

    // Flush any keystrokes queued during handshake, then hand `master_writer` + `op_rx`
    // exclusively to the stdin writer thread (zero mutexes).
    for chunk in state.pending_writes.drain(..) {
        let _ = master_writer.write_all(&chunk);
    }

    // The writer never signals `ssh` itself: once this function reaps the child its pid may be
    // recycled. It exits on Close/EOF, on a write error, or within 100 ms of `done_tx` dropping.
    let (done_tx, done_rx) = mpsc::channel::<()>();
    let op_rx = state.op_rx;
    let writer_tx = tx;
    thread::spawn(move || {
        let mut writer = master_writer;
        while matches!(done_rx.try_recv(), Err(TryRecvError::Empty)) {
            let written = match op_rx.recv_timeout(Duration::from_millis(100)) {
                Err(RecvTimeoutError::Timeout) => continue,
                Ok(StdinMsg::Op(InputOp::Input { data })) => writer.write_all(data.as_bytes()),
                Ok(StdinMsg::Op(InputOp::CtrlC)) => writer.write_all(b"\x03"),
                Ok(StdinMsg::Op(InputOp::Resize { cols, rows })) => {
                    pty_sys::set_size(writer.as_fd(), cols, rows);
                    let _ = writer_tx.send(StreamEvent::Resized);
                    continue;
                }
                Ok(StdinMsg::Op(InputOp::Close) | StdinMsg::Eof)
                | Err(RecvTimeoutError::Disconnected) => break,
            };
            if written.is_err() {
                break;
            }
        }
        drop(writer);
        let _ = writer_tx.send(StreamEvent::CallerClosed);
    });

    let mut caller_closed = false;
    if !pty_closed {
        for msg in rx {
            match msg {
                StreamEvent::Pty(buf) => {
                    let (_, text) = decoder.push(&buf);
                    if !text.is_empty() {
                        emit_fn(ShellEvent::Data(text));
                    }
                }
                StreamEvent::PtyClosed => break,
                StreamEvent::CallerClosed => {
                    caller_closed = true;
                    break;
                }
                StreamEvent::Resized => pty_sys::signal(ssh_pid, pty_sys::SIGWINCH),
                StreamEvent::Stderr(_) => {}
            }
        }
    }

    let trailing = decoder.flush();
    if !trailing.is_empty() {
        emit_fn(ShellEvent::Data(trailing));
    }

    let code = if caller_closed {
        terminate_and_reap(&mut child, Duration::from_millis(250))
    } else {
        reap(&mut child, Duration::from_secs(2))
    };
    drop(done_tx);
    emit_fn(ShellEvent::Done(code.unwrap_or(-1)));
    Ok(AttemptOutcome::Finished)
}

pub fn run_session(
    disk: &Path,
    explicit_ip: Option<&str>,
    cols: Option<u16>,
    rows: Option<u16>,
    op_rx: Receiver<StdinMsg>,
    emit_fn: &mut dyn FnMut(ShellEvent),
) -> Result<()> {
    if let Some(support) = ssh::support_dir_for_disk(disk) {
        let _ = ssh::ensure_for_support(&support);
    }
    let private = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("Host SSH key is missing. Run Quick start first."))?;
    let want_mac = ssh::normalize_mac(&ssh::mac_string(disk));
    // Interpolated into the remote shell command, so it must be strictly hex.
    if !ssh::is_hex_mac(&want_mac) {
        bail!("Invalid guest MAC address: {want_mac}");
    }
    let mut initial_explicit = match explicit_ip.map(str::trim).filter(|ip| !ip.is_empty()) {
        Some(ip) => Some(validate_host(ip)?),
        None => None,
    };

    let mut state = SessionState {
        op_rx,
        cols: cols.unwrap_or(DEFAULT_COLS).max(10),
        rows: rows.unwrap_or(DEFAULT_ROWS).max(2),
        pending_writes: Vec::new(),
    };

    let fast_test = std::env::var_os("VMM_SSH_PORT").is_some();
    let deadline = Instant::now() + CONNECT_BUDGET;
    let mut last_emitted_ip: Option<String> = None;
    let mut last_error: Option<String> = None;
    let mut skip_vsock_once = false;

    loop {
        if drain_nonblocking(&mut state) {
            return Ok(());
        }

        let mut retry_delay = if fast_test {
            FAST_RETRY_INTERVAL
        } else {
            IP_WAIT_INTERVAL
        };

        let vsock_state = if !fast_test && !skip_vsock_once && ssh::has_vsock_ssh(disk) {
            ssh::vsock_banner_ready(disk, Duration::from_millis(450))
        } else {
            None
        };
        if skip_vsock_once {
            skip_vsock_once = false;
        }

        let candidate_host: Option<(String, String, bool)> = match vsock_state {
            Some(true) => {
                let lan_ip = initial_explicit
                    .take()
                    .filter(|ip| ip != "127.0.0.1" && !ssh::is_conflicting_host(disk, ip))
                    .or_else(|| ssh::leased_ip(disk))
                    .unwrap_or_default();
                if !lan_ip.is_empty() && last_emitted_ip.as_deref() != Some(lan_ip.as_str()) {
                    last_emitted_ip = Some(lan_ip.clone());
                    emit_fn(ShellEvent::Ip(lan_ip.clone()));
                }
                Some(("127.0.0.1".to_string(), lan_ip, true))
            }
            Some(false) if initial_explicit.is_none() && ssh::leased_ip(disk).is_none() => {
                // Guest hypervisor is running, `sshd-vsock.socket` hasn't started its banner yet,
                // and DHCP hasn't leased a LAN IP yet—avoid churning `ssh`/PTY spawns while booting.
                last_error = Some("Virtual machine is starting SSH.".to_string());
                None
            }
            Some(false) | None => {
                if let Some(ip) = initial_explicit.take() {
                    if ssh::is_conflicting_host(disk, &ip) {
                        ssh::clear_beside(disk);
                        None
                    } else {
                        let disp = ip.clone();
                        Some((ip, disp, false))
                    }
                } else {
                    match ssh::discover_ip(disk) {
                        Some(addr) => {
                            let use_vsock = addr.ip == "127.0.0.1" && ssh::has_vsock_ssh(disk);
                            let disp = if use_vsock {
                                String::new()
                            } else {
                                addr.ip.clone()
                            };
                            if !disp.is_empty()
                                && last_emitted_ip.as_deref() != Some(disp.as_str())
                            {
                                last_emitted_ip = Some(disp.clone());
                                emit_fn(ShellEvent::Ip(disp.clone()));
                            }
                            if addr.ready {
                                Some((addr.ip, disp, use_vsock))
                            } else {
                                if !fast_test {
                                    retry_delay = AUTH_RETRY_INTERVAL;
                                }
                                last_error = Some(format!(
                                    "{} is not accepting SSH connections yet.",
                                    addr.ip
                                ));
                                None
                            }
                        }
                        None => {
                            if crate::pause::is_paused(disk) {
                                last_error = Some("Virtual machine is paused.".to_string());
                            } else {
                                last_error = Some(
                                    "Could not find an IP address for this virtual machine yet."
                                        .to_string(),
                                );
                            }
                            None
                        }
                    }
                }
            }
        };

        if let Some((host, disp_ip, use_vsock)) = candidate_host {
            let target = SessionTarget {
                disk,
                allow_vsock: use_vsock,
                private: &private,
                host: &host,
                display_ip: &disp_ip,
                want_mac: &want_mac,
            };
            match attempt_ssh_session(&target, state, emit_fn)? {
                AttemptOutcome::Finished | AttemptOutcome::ClosedByCaller => return Ok(()),
                AttemptOutcome::FailedBeforeReady(returned_state, err_detail) => {
                    ssh::clear_beside(disk);
                    if use_vsock {
                        skip_vsock_once = true;
                    }
                    state = returned_state;
                    last_error = Some(err_detail);
                    if !fast_test {
                        retry_delay = AUTH_RETRY_INTERVAL;
                    }
                }
            }
        }

        if Instant::now() >= deadline {
            bail!(
                "{}",
                last_error.unwrap_or_else(|| "SSH connection failed.".to_string())
            );
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if wait_before_retry(&mut state, remaining.min(retry_delay)) {
            return Ok(());
        }
    }
}

pub fn run(
    disk: &Path,
    explicit_ip: Option<&str>,
    cols: Option<u16>,
    rows: Option<u16>,
) -> Result<()> {
    own_group();
    let (op_tx, op_rx) = mpsc::channel::<StdinMsg>();
    thread::spawn(move || {
        let stdin = io::stdin();
        for line in stdin.lock().lines() {
            let Ok(line) = line else {
                break;
            };
            if op_tx.send(StdinMsg::Op(parse_input(&line))).is_err() {
                return;
            }
        }
        let _ = op_tx.send(StdinMsg::Eof);
    });
    run_session(disk, explicit_ip, cols, rows, op_rx, &mut |ev| match ev {
        ShellEvent::Ip(ip) => crate::emit_shell("ip", Some(ip), None),
        ShellEvent::Ready(ip) => crate::emit_shell("ready", Some(ip), None),
        ShellEvent::Data(text) => crate::emit_shell("data", None, Some(text)),
        ShellEvent::Done(code) => crate::emit_shell("done", None, Some(format!("exit {code}"))),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_decoder_preserves_ansi_and_split_utf8_and_strips_ready_marker() {
        let mut d = StreamDecoder::default();
        let mut saw = false;
        let mut collected = String::new();
        for b in READY_MARKER.chunks(3) {
            let (r, s) = d.push(b);
            saw |= r;
            collected.push_str(&s);
        }
        assert!(saw, "ready marker must be detected across chunks");
        assert_eq!(collected, "");

        let (r2, s2) = d.push(b"\x1b]0;debian@vm: ~\x07\x1b[01;32mdebian@vm\x1b[00m:~$ ");
        assert!(!r2);
        assert_eq!(
            s2,
            "\x1b]0;debian@vm: ~\x07\x1b[01;32mdebian@vm\x1b[00m:~$ "
        );

        let (_, a1) = d.push(&[0xE2, 0x94]);
        let (_, a2) = d.push(&[0x80, 0xF0, 0x9F]);
        let (_, a3) = d.push(&[0xA6, 0x80, b'!']);
        assert_eq!(format!("{a1}{a2}{a3}"), "─🦀!");

        let (r3, o1) = d.push(b"hi\x1b]7");
        let (r4, o2) = d.push(b";file://host\x07ok");
        assert!(!r3 && !r4);
        assert_eq!(format!("{o1}{o2}"), "hi\x1b]7;file://host\x07ok");
    }

    #[test]
    fn input_parser_and_host_validator_and_remote_cmd_handle_all_ops_safely() {
        assert_eq!(
            parse_input(r#"{"op":"input","data":"uname -a\r"}"#),
            InputOp::Input {
                data: "uname -a\r".to_string()
            }
        );
        assert_eq!(
            parse_input(r#"{"op":"resize","cols":132,"rows":43}"#),
            InputOp::Resize {
                cols: 132,
                rows: 43
            }
        );
        assert_eq!(parse_input(r#"{"op":"ctrl_c"}"#), InputOp::CtrlC);
        assert_eq!(parse_input(r#"{"op":"close"}"#), InputOp::Close);
        assert_eq!(
            parse_input("ls -la"),
            InputOp::Input {
                data: "ls -la\r".to_string()
            }
        );
        assert_eq!(
            validate_host(" 192.168.64.5 ").ok().as_deref(),
            Some("192.168.64.5")
        );
        assert!(validate_host("-oProxyCommand=evil").is_err());
        assert!(validate_host("not-an-ip").is_err());

        let cmd = remote_session_command("02:56:4d:4d:09:35");
        assert!(cmd.contains("02:56:4d:4d:09:35"));
        assert!(cmd.contains("exit 42"));
        assert!(cmd.contains("vmm-ready"));
        assert!(cmd.contains("vmm-shell"));
        assert!(cmd.contains("${SHELL:-/bin/bash}"));
    }

    #[test]
    fn open_raw_pty_and_resize_round_trip() -> Result<()> {
        let pty = open_raw_pty(120, 36)?;
        resize_pty(pty.master.as_fd(), None, 140, 42);
        assert_eq!(pty_sys::get_size(pty.master.as_fd())?, (140, 42));
        Ok(())
    }
}
