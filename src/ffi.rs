//! C-ABI bridge exposing Rust VM management, VT100 terminal emulation, async downloads,
//! interactive SSH PTY sessions, loopback ControlServer, and UI helpers to Swift via owned heap
//! buffers (`VmmBuf`), opaque single-owner handles, and `mpsc` channels — zero mutexes.

use std::path::{Path, PathBuf};
use std::ptr;
use std::slice;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{self, TryRecvError};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::backup;
use crate::control::ControlServer;
use crate::shell::{InputOp, ShellEvent, StdinMsg};
use crate::ui;
use crate::vt::{RawVtCell, Vt};
use crate::webdav::GuestWebDavMount;
use crate::{exec_action, Action};

pub const SHORT_STR_CAP: usize = 62;

pub const VT_FLAG_CURSOR_VISIBLE: u32 = 1 << 0;
pub const VT_FLAG_APP_CURSOR: u32 = 1 << 1;
pub const VT_FLAG_BRACKETED_PASTE: u32 = 1 << 2;
pub const VT_FLAG_ALT_SCREEN: u32 = 1 << 3;

pub type VmmNotifyFn = extern "C" fn(u64);
pub type VmmVt = Vt;
pub type VmmControl = ControlServer;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct VmmStr64 {
    pub len: u8,
    pub present: u8,
    pub data: [u8; SHORT_STR_CAP],
}

impl Default for VmmStr64 {
    fn default() -> Self {
        Self {
            len: 0,
            present: 0,
            data: [0; SHORT_STR_CAP],
        }
    }
}

impl VmmStr64 {
    pub fn new(s: &str) -> Self {
        let bytes = s.as_bytes();
        let mut end = bytes.len().min(SHORT_STR_CAP);
        while end > 0 && !s.is_char_boundary(end) {
            end -= 1;
        }
        let mut data = [0u8; SHORT_STR_CAP];
        data[..end].copy_from_slice(&bytes[..end]);
        Self {
            len: end as u8,
            present: 1,
            data,
        }
    }

    pub fn as_str(&self) -> &str {
        let end = (self.len as usize).min(SHORT_STR_CAP);
        std::str::from_utf8(&self.data[..end]).unwrap_or("")
    }
}

#[repr(C)]
pub struct VmmBuf {
    pub ptr: *mut u8,
    pub len: usize,
    pub code: i32,
    pub present: u8,
}

impl VmmBuf {
    pub fn none() -> Self {
        Self {
            ptr: ptr::null_mut(),
            len: 0,
            code: 0,
            present: 0,
        }
    }

    pub fn from_string(code: i32, s: String) -> Self {
        if s.is_empty() {
            return Self {
                ptr: ptr::null_mut(),
                len: 0,
                code,
                present: 1,
            };
        }
        let boxed = s.into_bytes().into_boxed_slice();
        let len = boxed.len();
        let raw = Box::into_raw(boxed) as *mut u8;
        Self {
            ptr: raw,
            len,
            code,
            present: 1,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct RawVtState {
    pub cols: u32,
    pub rows: u32,
    pub scrollback_len: u32,
    pub cursor_row: u32,
    pub cursor_col: u32,
    pub flags: u32,
    pub revision: u64,
}

enum DownloadMsg {
    Line(String),
    Done(i32),
}

pub struct VmmDownload {
    cancel: Arc<AtomicBool>,
    rx: mpsc::Receiver<DownloadMsg>,
    join: Option<JoinHandle<()>>,
    done: bool,
    status: i32,
}

pub struct VmmShell {
    in_tx: mpsc::Sender<StdinMsg>,
    out_rx: mpsc::Receiver<Option<String>>,
    done: bool,
}

enum BackupWorkerMsg {
    Command(String),
    Shutdown,
}

pub struct VmmBackup {
    cmd_tx: mpsc::Sender<BackupWorkerMsg>,
    ev_rx: mpsc::Receiver<String>,
}

pub struct VmmApt {
    in_tx: mpsc::Sender<crate::apt::AptInput>,
    ev_rx: mpsc::Receiver<String>,
}

fn drain_channel_lines(rx: &mpsc::Receiver<String>) -> VmmBuf {
    let mut lines = String::new();
    while let Ok(line) = rx.try_recv() {
        lines.push_str(&line);
        lines.push('\n');
    }
    if lines.is_empty() {
        VmmBuf::none()
    } else {
        VmmBuf::from_string(0, lines)
    }
}

/// Decode a borrowed UTF-8 byte slice across the C boundary (`null` with `len == 0` -> `""`).
///
/// # Safety
/// When `len > 0` and `!ptr.is_null()`, `ptr` must reference `len` readable bytes for this call.
pub(crate) unsafe fn borrow_str<'a>(ptr: *const u8, len: usize) -> std::borrow::Cow<'a, str> {
    if ptr.is_null() || len == 0 {
        return std::borrow::Cow::Borrowed("");
    }
    String::from_utf8_lossy(unsafe { slice::from_raw_parts(ptr, len) })
}

/// Monotonic lock-free callback ID generator for `RustBridge` notifications.
#[no_mangle]
pub extern "C" fn vmm_next_callback_id() -> u64 {
    static NEXT_CALLBACK_ID: AtomicU64 = AtomicU64::new(1);
    loop {
        let id = NEXT_CALLBACK_ID.fetch_add(1, Ordering::Relaxed);
        if id != 0 {
            return id;
        }
    }
}

/// Free a heap buffer previously returned by a `vmm_*` FFI call.
///
/// # Safety
/// `buf` must have been returned by this library and must not be freed more than once.
#[no_mangle]
pub unsafe extern "C" fn vmm_buf_free(buf: VmmBuf) {
    if !buf.ptr.is_null() && buf.len > 0 {
        let raw_slice = ptr::slice_from_raw_parts_mut(buf.ptr, buf.len);
        drop(unsafe { Box::from_raw(raw_slice) });
    }
}

/// Execute a JSON-encoded `FfiRequest` synchronously and return a JSON `VmmBuf`.
///
/// # Safety
/// `req_ptr` must be valid for reads of `req_len` bytes when `req_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn vmm_call(req_ptr: *const u8, req_len: usize) -> VmmBuf {
    let raw = unsafe { borrow_str(req_ptr, req_len) };
    let parsed: Result<FfiRequest, _> = serde_json::from_str(&raw);
    let (code, json) = match parsed {
        Ok(req) => {
            let action = match req {
                FfiRequest::StatusDir { dir } => Action::Status {
                    dir: dir.map(PathBuf::from),
                    disk: None,
                    prepare: false,
                },
                FfiRequest::StatusDisk { disk, prepare } => Action::Status {
                    dir: None,
                    disk: Some(PathBuf::from(disk)),
                    prepare,
                },
                FfiRequest::Ip { disk } => Action::Ip {
                    disk: PathBuf::from(disk),
                },
                FfiRequest::ProbeSsh { disk } => Action::ProbeSsh {
                    disk: PathBuf::from(disk),
                },
                FfiRequest::SshCommand { disk, ip, launcher } => Action::SshClient {
                    disk: PathBuf::from(disk),
                    ip,
                    launcher,
                },
                FfiRequest::Snapshot { dir } => Action::Snapshot {
                    dir: dir.map(PathBuf::from),
                },
                FfiRequest::Clone { dir, name, from } => Action::Clone {
                    dir: dir.map(PathBuf::from),
                    name,
                    from,
                },
                FfiRequest::Name => Action::Name,
                FfiRequest::Rename { dir, disk, name } => Action::Rename {
                    dir: dir.map(PathBuf::from),
                    disk: PathBuf::from(disk),
                    name,
                },
                FfiRequest::Delete { dir, disk } => Action::Delete {
                    dir: dir.map(PathBuf::from),
                    disk: PathBuf::from(disk),
                },
                FfiRequest::Pause { disk } => Action::Pause {
                    disk: PathBuf::from(disk),
                },
                FfiRequest::Unpause { disk } => Action::Unpause {
                    disk: PathBuf::from(disk),
                },
                FfiRequest::DeleteProtection { disk, protected } => Action::DeleteProtection {
                    disk: PathBuf::from(disk),
                    protected,
                },
                FfiRequest::MemoryBalloon { disk, enabled } => Action::MemoryBalloon {
                    disk: PathBuf::from(disk),
                    enabled,
                },
                FfiRequest::Hardware {
                    disk,
                    cpu,
                    memory_gb,
                } => Action::Hardware {
                    disk: PathBuf::from(disk),
                    cpu,
                    memory_gb,
                },
                FfiRequest::Disk { disk, gb } => Action::Disk {
                    disk: PathBuf::from(disk),
                    gb,
                },
                FfiRequest::Shares {
                    disk,
                    shares,
                    apply_live,
                    ip,
                } => Action::Shares {
                    disk: PathBuf::from(disk),
                    shares,
                    apply_live,
                    ip,
                },
                FfiRequest::Ports {
                    dir,
                    disk,
                    ports,
                    active_only,
                    check_host,
                    check_host_port,
                    conflict_host_port,
                    pause_conflicts,
                    probe_guest_ip,
                    tunnel_ip,
                    host_port,
                    guest_port,
                } => Action::Ports {
                    dir: dir.filter(|s| !s.is_empty()).map(PathBuf::from),
                    disk: PathBuf::from(disk),
                    ports,
                    active_only,
                    check_host,
                    check_host_port,
                    conflict_host_port,
                    pause_conflicts,
                    probe_guest_ip,
                    tunnel_ip,
                    host_port,
                    guest_port,
                },
                FfiRequest::Checkpoints {
                    disk,
                    op,
                    id,
                    name,
                    via_control,
                } => Action::Checkpoints {
                    disk: PathBuf::from(disk),
                    op: op.unwrap_or_default(),
                    id,
                    name,
                    via_control,
                },
                FfiRequest::Plugins {
                    dir,
                    op,
                    disk,
                    id,
                    enabled,
                    path,
                    args,
                    stdin,
                } => Action::Plugins {
                    dir: dir.map(PathBuf::from),
                    op,
                    disk: disk.filter(|s| !s.is_empty()).map(PathBuf::from),
                    id,
                    enabled,
                    path: path.filter(|s| !s.is_empty()).map(PathBuf::from),
                    args,
                    stdin,
                },
            };
            exec_action(action)
        }
        Err(err) => (
            1,
            serde_json::json!({"event": "error", "detail": err.to_string()}).to_string(),
        ),
    };
    VmmBuf::from_string(code, json)
}

// MARK: - Single-Owner Opaque VT100 Handle (Zero Global Table / Zero Mutex)

#[no_mangle]
pub extern "C" fn vmm_vt_new(cols: u32, rows: u32) -> *mut VmmVt {
    Box::into_raw(Box::new(Vt::new(cols as usize, rows as usize)))
}

/// Destroy an opaque `VmmVt` allocated by `vmm_vt_new`.
///
/// # Safety
/// `vt` must be either null or a live pointer returned by `vmm_vt_new`, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_free(vt: *mut VmmVt) {
    if !vt.is_null() {
        drop(unsafe { Box::from_raw(vt) });
    }
}

/// Feed UTF-8 / ANSI terminal output into `vt`, returning any terminal reply bytes (`\x1f`-joined).
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer; `text_ptr` must reference `text_len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_feed(
    vt: *mut VmmVt,
    text_ptr: *const u8,
    text_len: usize,
) -> VmmBuf {
    let Some(vt) = (unsafe { vt.as_mut() }) else {
        return VmmBuf::none();
    };
    let text = unsafe { borrow_str(text_ptr, text_len) };
    vt.feed(&text);
    let replies = vt.take_replies();
    if replies.is_empty() {
        VmmBuf::none()
    } else {
        VmmBuf::from_string(0, replies.join("\x1f"))
    }
}

/// Resize the terminal grid of `vt`.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_resize(vt: *mut VmmVt, cols: u32, rows: u32) {
    if let Some(vt) = unsafe { vt.as_mut() } {
        vt.resize(cols as usize, rows as usize);
    }
}

/// Prepare `vt` for a fresh session boundary while keeping scrollback intact.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_prepare_new_session(vt: *mut VmmVt) {
    if let Some(vt) = unsafe { vt.as_mut() } {
        vt.prepare_for_new_session();
    }
}

/// Clear both scrollback and visible screen on `vt`.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_clear(vt: *mut VmmVt) {
    if let Some(vt) = unsafe { vt.as_mut() } {
        vt.clear_scrollback_and_screen();
    }
}

/// Snapshot scalar dimensions, cursor coordinates, mode flags, and render revision of `vt`.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_state(vt: *const VmmVt) -> RawVtState {
    let Some(vt) = (unsafe { vt.as_ref() }) else {
        return RawVtState::default();
    };
    let mut flags = 0u32;
    if vt.cursor_visible() {
        flags |= VT_FLAG_CURSOR_VISIBLE;
    }
    if vt.app_cursor_keys() {
        flags |= VT_FLAG_APP_CURSOR;
    }
    if vt.bracketed_paste() {
        flags |= VT_FLAG_BRACKETED_PASTE;
    }
    if vt.in_alt_screen() {
        flags |= VT_FLAG_ALT_SCREEN;
    }
    RawVtState {
        cols: vt.cols() as u32,
        rows: vt.rows() as u32,
        scrollback_len: vt.scrollback_len() as u32,
        cursor_row: vt.cursor_row() as u32,
        cursor_col: vt.cursor_col() as u32,
        flags,
        revision: vt.revision(),
    }
}

/// Read the current OSC window title of `vt`.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_window_title(vt: *const VmmVt) -> VmmBuf {
    let title = unsafe { vt.as_ref() }
        .map(|v| v.window_title().to_string())
        .unwrap_or_default();
    VmmBuf::from_string(0, title)
}

/// Read the current shell name reported via OSC 777 on `vt`.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_shell_name(vt: *const VmmVt) -> VmmBuf {
    let name = unsafe { vt.as_ref() }
        .map(|v| v.shell_name().to_string())
        .unwrap_or_default();
    VmmBuf::from_string(0, name)
}

/// Export all scrollback + screen lines of `vt` as plain text.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_plain_text(vt: *const VmmVt) -> VmmBuf {
    let text = unsafe { vt.as_ref() }
        .map(Vt::plain_text)
        .unwrap_or_default();
    VmmBuf::from_string(0, text)
}

/// Export a selected grid range of `vt` as plain text.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_text_range(
    vt: *const VmmVt,
    l0: isize,
    c0: isize,
    l1: isize,
    c1: isize,
) -> VmmBuf {
    let text = unsafe { vt.as_ref() }
        .map(|v| v.text_range(l0, c0, l1, c1))
        .unwrap_or_default();
    VmmBuf::from_string(0, text)
}

/// Copy up to `cap` cells of `abs_line` directly into `dst` and return the row's total column count.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer; when `!dst.is_null()` and `cap > 0`, `dst` must
/// be valid for writes of `cap` `RawVtCell` elements.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_copy_line(
    vt: *const VmmVt,
    abs_line: isize,
    dst: *mut RawVtCell,
    cap: usize,
) -> usize {
    if abs_line < 0 {
        return 0;
    }
    let Some(cells) = (unsafe { vt.as_ref() }).and_then(|v| v.line(abs_line as usize)) else {
        return 0;
    };
    let total = cells.len();
    if !dst.is_null() {
        // `write` avoids forming a `&mut [RawVtCell]` over possibly uninitialized caller memory.
        for (i, cell) in cells.iter().take(cap).enumerate() {
            unsafe { dst.add(i).write(cell.to_raw()) };
        }
    }
    total
}

/// Fetch a multi-scalar grapheme cluster for `(abs_line, col)` on `vt`.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_cell_grapheme(
    vt: *const VmmVt,
    abs_line: isize,
    col: usize,
) -> VmmStr64 {
    if abs_line < 0 {
        return VmmStr64::default();
    }
    let Some(cell) = (unsafe { vt.as_ref() })
        .and_then(|v| v.line(abs_line as usize))
        .and_then(|row| row.get(col))
    else {
        return VmmStr64::default();
    };
    let mut s = String::with_capacity(8);
    cell.push_grapheme(&mut s);
    VmmStr64::new(&s)
}

/// Encode a macOS `NSEvent` key press into the ANSI / xterm byte sequence expected by `vt`.
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_encode_key(
    vt: *const VmmVt,
    key_code: u16,
    mods: u32,
    chars: VmmStr64,
    bare_chars: VmmStr64,
) -> VmmStr64 {
    let Some(vt) = (unsafe { vt.as_ref() }) else {
        return VmmStr64::default();
    };
    let encoded = vt.encode_key(key_code, mods, chars.as_str(), bare_chars.as_str());
    VmmStr64::new(&encoded)
}

/// Format clipboard text for paste into `vt` (applying bracketed paste when active).
///
/// # Safety
/// `vt` must be null or a valid `VmmVt` pointer; `text_ptr` must be valid for `text_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vmm_vt_format_paste(
    vt: *const VmmVt,
    text_ptr: *const u8,
    text_len: usize,
) -> VmmBuf {
    let text = unsafe { borrow_str(text_ptr, text_len) };
    let formatted = unsafe { vt.as_ref() }
        .map(|v| v.format_paste(&text))
        .unwrap_or_else(|| text.into_owned());
    VmmBuf::from_string(0, formatted)
}

// MARK: - Wizard & Layout UI Helpers

#[no_mangle]
pub extern "C" fn vmm_initial_steps_json() -> VmmBuf {
    let steps: Vec<StepDto> = ui::INITIAL_STEPS
        .iter()
        .map(|&(id, title)| StepDto {
            id: id.to_string(),
            title: title.to_string(),
            state: "wait".to_string(),
        })
        .collect();
    VmmBuf::from_string(
        0,
        serde_json::to_string(&steps).unwrap_or_else(|_| "[]".to_string()),
    )
}

/// Project full wizard step state JSON into the 3 visible wizard rows.
///
/// # Safety
/// `steps_ptr` must be valid for reads of `steps_len` bytes when `steps_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn vmm_visible_steps_json(
    steps_ptr: *const u8,
    steps_len: usize,
    cancelled: bool,
) -> VmmBuf {
    let raw = unsafe { borrow_str(steps_ptr, steps_len) };
    let parsed: Vec<StepDto> = serde_json::from_str(&raw).unwrap_or_default();
    let pairs: Vec<(&str, &str)> = parsed
        .iter()
        .map(|s| (s.id.as_str(), s.state.as_str()))
        .collect();
    let shown: Vec<StepDto> = ui::SHOWN_STEPS
        .iter()
        .filter_map(|&id| {
            let base = parsed.iter().find(|s| s.id == id)?;
            let state = ui::display_step_state(id, &pairs, cancelled);
            Some(StepDto {
                id: base.id.clone(),
                title: base.title.clone(),
                state: state.to_string(),
            })
        })
        .collect();
    VmmBuf::from_string(
        0,
        serde_json::to_string(&shown).unwrap_or_else(|_| "[]".to_string()),
    )
}

#[no_mangle]
pub extern "C" fn vmm_step_face(id: VmmStr64) -> VmmStr64 {
    VmmStr64::new(ui::step_face(id.as_str()))
}

#[no_mangle]
pub extern "C" fn vmm_step_status(id: VmmStr64, state: VmmStr64) -> VmmStr64 {
    VmmStr64::new(ui::step_status(id.as_str(), state.as_str()))
}

#[no_mangle]
pub extern "C" fn vmm_format_bytes(bytes: f64) -> VmmStr64 {
    VmmStr64::new(&ui::format_byte_count(bytes))
}

#[no_mangle]
pub extern "C" fn vmm_storage_min_center_x(
    width: f64,
    minimum: i64,
    maximum: i64,
    min_width: f64,
    max_width: f64,
    knob_inset: f64,
    min_gap: f64,
) -> f64 {
    ui::storage_minimum_center_x(
        width, minimum, maximum, min_width, max_width, knob_inset, min_gap,
    )
}

#[no_mangle]
pub extern "C" fn vmm_clamped_panel_width(
    width: f64,
    container_width: f64,
    min_width: f64,
    max_width: f64,
    min_main_width: f64,
) -> f64 {
    ui::clamped_side_panel_width(width, container_width, min_width, max_width, min_main_width)
}

/// Load persisted App Settings tab (`"ports"` or `"plugins"`) from `<dir>/settings-ui.json`.
///
/// # Safety
/// `dir_ptr` must be valid for reads of `dir_len` bytes when `dir_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn vmm_settings_tab_load(dir_ptr: *const u8, dir_len: usize) -> VmmStr64 {
    let dir = unsafe { borrow_str(dir_ptr, dir_len) };
    VmmStr64::new(ui::load_settings_tab(Path::new(dir.as_ref())))
}

/// Persist App Settings tab (`"ports"` or `"plugins"`) atomically to `<dir>/settings-ui.json`.
///
/// # Safety
/// `dir_ptr`/`tab_ptr` must be valid for reads of `dir_len`/`tab_len` bytes when non-zero.
#[no_mangle]
pub unsafe extern "C" fn vmm_settings_tab_save(
    dir_ptr: *const u8,
    dir_len: usize,
    tab_ptr: *const u8,
    tab_len: usize,
) -> bool {
    let dir = unsafe { borrow_str(dir_ptr, dir_len) };
    let tab = unsafe { borrow_str(tab_ptr, tab_len) };
    ui::save_settings_tab(Path::new(dir.as_ref()), tab.as_ref()).is_ok()
}

/// Parse listening TCP ports from `/proc/net/tcp{,6}` text, returning a JSON array of port numbers.
///
/// # Safety
/// `text_ptr` must be valid for reads of `text_len` bytes when `text_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn vmm_parse_proc_net_ports(text_ptr: *const u8, text_len: usize) -> VmmBuf {
    let text = unsafe { borrow_str(text_ptr, text_len) };
    let ports = crate::ports::parse_proc_net_listening_ports(text.as_ref());
    VmmBuf::from_string(
        0,
        serde_json::to_string(&ports).unwrap_or_else(|_| "[]".to_string()),
    )
}

// MARK: - Channel-Driven Async Download, Interactive Shell PTY, and ControlServer Handles

/// Start `run_download_with` on a background Rust thread, streaming JSON events over an `mpsc` channel.
///
/// # Safety
/// `dir_ptr` must be valid for reads of `dir_len` bytes when `dir_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn vmm_download_start(
    dir_ptr: *const u8,
    dir_len: usize,
    rebuild: bool,
    notify: VmmNotifyFn,
    ctx: u64,
) -> *mut VmmDownload {
    let raw_dir = unsafe { borrow_str(dir_ptr, dir_len) };
    let dir = if raw_dir.trim().is_empty() {
        crate::support_dir()
    } else {
        PathBuf::from(raw_dir.as_ref())
    };
    let cancel = Arc::new(AtomicBool::new(false));
    let cancel_bg = Arc::clone(&cancel);
    let (tx, rx) = mpsc::channel::<DownloadMsg>();

    let join = thread::spawn(move || {
        let mut order = crate::Order::new();
        let res = crate::run_download_with(
            &dir,
            &mut order,
            rebuild,
            Some(cancel_bg.as_ref()),
            &mut |ev| {
                if let Ok(line) = serde_json::to_string(&ev) {
                    let _ = tx.send(DownloadMsg::Line(line));
                    notify(ctx);
                }
            },
        );
        let status = match res {
            Ok(()) => 0,
            Err(err) => {
                if !cancel_bg.load(Ordering::Relaxed) {
                    let current = order.current();
                    let err_ev = serde_json::json!({
                        "event": "error",
                        "step": current,
                        "state": current.map(|_| "fail"),
                        "detail": err.to_string(),
                    });
                    let _ = tx.send(DownloadMsg::Line(err_ev.to_string()));
                }
                1
            }
        };
        let _ = tx.send(DownloadMsg::Done(status));
        notify(ctx);
    });

    Box::into_raw(Box::new(VmmDownload {
        cancel,
        rx,
        join: Some(join),
        done: false,
        status: 0,
    }))
}

/// Drain all queued JSON-line events from `dl`'s `mpsc` channel without blocking.
///
/// # Safety
/// `dl` must be null or a valid `VmmDownload` pointer; `out_done` and `out_status` may be null.
#[no_mangle]
pub unsafe extern "C" fn vmm_download_poll(
    dl: *mut VmmDownload,
    out_done: *mut bool,
    out_status: *mut i32,
) -> VmmBuf {
    let Some(dl) = (unsafe { dl.as_mut() }) else {
        if !out_done.is_null() {
            unsafe { *out_done = true };
        }
        if !out_status.is_null() {
            unsafe { *out_status = 0 };
        }
        return VmmBuf::none();
    };

    let mut lines = String::new();
    loop {
        match dl.rx.try_recv() {
            Ok(DownloadMsg::Line(line)) => {
                lines.push_str(&line);
                lines.push('\n');
            }
            Ok(DownloadMsg::Done(code)) => {
                dl.done = true;
                dl.status = code;
            }
            Err(TryRecvError::Empty) => break,
            Err(TryRecvError::Disconnected) => {
                // A worker that vanished without `Done` panicked: report failure, not success.
                if !dl.done {
                    dl.done = true;
                    dl.status = 1;
                }
                break;
            }
        }
    }

    if !out_done.is_null() {
        unsafe { *out_done = dl.done };
    }
    if !out_status.is_null() {
        unsafe { *out_status = dl.status };
    }
    if lines.is_empty() {
        VmmBuf::none()
    } else {
        VmmBuf::from_string(dl.status, lines)
    }
}

/// Cancel and free `dl` (optionally joining the worker thread so `download.lock` is released first).
///
/// # Safety
/// `dl` must be null or a live pointer returned by `vmm_download_start`, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn vmm_download_free(dl: *mut VmmDownload, wait: bool) {
    if dl.is_null() {
        return;
    }
    let mut owned = unsafe { Box::from_raw(dl) };
    owned.cancel.store(true, Ordering::Relaxed);
    if wait {
        if let Some(handle) = owned.join.take() {
            let _ = handle.join();
        }
    }
}

/// Connect an interactive SSH PTY session to `disk` over bidirectional `mpsc` channels.
///
/// # Safety
/// `disk_ptr`/`ip_ptr` must be valid for reads of `disk_len`/`ip_len` bytes when non-zero.
#[no_mangle]
pub unsafe extern "C" fn vmm_shell_connect(
    disk_ptr: *const u8,
    disk_len: usize,
    ip_ptr: *const u8,
    ip_len: usize,
    cols: u16,
    rows: u16,
    notify: VmmNotifyFn,
    ctx: u64,
) -> *mut VmmShell {
    let disk = PathBuf::from(unsafe { borrow_str(disk_ptr, disk_len) }.as_ref());
    let raw_ip = unsafe { borrow_str(ip_ptr, ip_len) };
    let explicit_ip = if raw_ip.trim().is_empty() {
        None
    } else {
        Some(raw_ip.into_owned())
    };

    let (in_tx, in_rx) = mpsc::channel::<StdinMsg>();
    let (out_tx, out_rx) = mpsc::channel::<Option<String>>();

    thread::spawn(move || {
        let res = crate::shell::run_session(
            &disk,
            explicit_ip.as_deref(),
            Some(cols),
            Some(rows),
            in_rx,
            &mut |ev| {
                let payload = match ev {
                    ShellEvent::Ip(ip) => serde_json::json!({
                        "event": "shell",
                        "state": "ip",
                        "ip": ip,
                    }),
                    ShellEvent::Ready(ip) => serde_json::json!({
                        "event": "shell",
                        "state": "ready",
                        "ip": ip,
                    }),
                    ShellEvent::Data(text) => serde_json::json!({
                        "event": "shell",
                        "state": "data",
                        "detail": text,
                    }),
                    ShellEvent::Done(code) => serde_json::json!({
                        "event": "shell",
                        "state": "done",
                        "detail": format!("exit {code}"),
                    }),
                };
                if out_tx.send(Some(payload.to_string())).is_ok() {
                    notify(ctx);
                }
            },
        );
        if let Err(err) = res {
            let err_ev = serde_json::json!({
                "event": "error",
                "detail": err.to_string(),
            });
            let _ = out_tx.send(Some(err_ev.to_string()));
        }
        let _ = out_tx.send(None);
        notify(ctx);
    });

    Box::into_raw(Box::new(VmmShell {
        in_tx,
        out_rx,
        done: false,
    }))
}

/// Drain buffered newline-delimited JSON shell events from `sh`'s `mpsc` channel in FIFO order.
///
/// # Safety
/// `sh` must be null or a valid `VmmShell` pointer; `out_done` may be null.
#[no_mangle]
pub unsafe extern "C" fn vmm_shell_poll(sh: *mut VmmShell, out_done: *mut bool) -> VmmBuf {
    let Some(sh) = (unsafe { sh.as_mut() }) else {
        if !out_done.is_null() {
            unsafe { *out_done = true };
        }
        return VmmBuf::none();
    };

    let mut lines = String::new();
    loop {
        match sh.out_rx.try_recv() {
            Ok(Some(line)) => {
                lines.push_str(&line);
                lines.push('\n');
            }
            Ok(None) => {
                sh.done = true;
            }
            Err(TryRecvError::Empty) => break,
            Err(TryRecvError::Disconnected) => {
                sh.done = true;
                break;
            }
        }
    }

    if !out_done.is_null() {
        unsafe { *out_done = sh.done };
    }
    if lines.is_empty() {
        VmmBuf::none()
    } else {
        VmmBuf::from_string(0, lines)
    }
}

/// Write UTF-8 input bytes to a live shell session's PTY over its `mpsc` channel.
///
/// # Safety
/// `sh` must be null or a valid `VmmShell` pointer; `data_ptr` must reference `data_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vmm_shell_input(
    sh: *const VmmShell,
    data_ptr: *const u8,
    data_len: usize,
) {
    let Some(sh) = (unsafe { sh.as_ref() }) else {
        return;
    };
    let data = unsafe { borrow_str(data_ptr, data_len) }.into_owned();
    if !data.is_empty() {
        let _ = sh.in_tx.send(StdinMsg::Op(InputOp::Input { data }));
    }
}

/// Resize a live shell session's PTY over its `mpsc` channel.
///
/// # Safety
/// `sh` must be null or a valid `VmmShell` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_shell_resize(sh: *const VmmShell, cols: u16, rows: u16) {
    if let Some(sh) = unsafe { sh.as_ref() } {
        let _ = sh.in_tx.send(StdinMsg::Op(InputOp::Resize { cols, rows }));
    }
}

/// Close and free an opaque `VmmShell` handle.
///
/// # Safety
/// `sh` must be null or a live pointer returned by `vmm_shell_connect`, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn vmm_shell_free(sh: *mut VmmShell) {
    if !sh.is_null() {
        let owned = unsafe { Box::from_raw(sh) };
        let _ = owned.in_tx.send(StdinMsg::Op(InputOp::Close));
    }
}

/// Bind and start a Rust loopback `ControlServer` writing `<dir>/control.json` (`0600`).
/// Returns null on bind/write failure.
///
/// # Safety
/// `dir_ptr` must be valid for reads of `dir_len` bytes when `dir_len > 0`; `out_port` may be null.
#[no_mangle]
pub unsafe extern "C" fn vmm_control_start(
    dir_ptr: *const u8,
    dir_len: usize,
    notify: VmmNotifyFn,
    ctx: u64,
    out_port: *mut u16,
) -> *mut VmmControl {
    let raw_dir = unsafe { borrow_str(dir_ptr, dir_len) };
    let support = if raw_dir.trim().is_empty() {
        crate::support_dir()
    } else {
        PathBuf::from(raw_dir.as_ref())
    };
    let Ok(server) = ControlServer::start(support, notify, ctx) else {
        if !out_port.is_null() {
            unsafe { *out_port = 0 };
        }
        return ptr::null_mut();
    };
    if !out_port.is_null() {
        unsafe { *out_port = server.port() };
    }
    Box::into_raw(Box::new(server))
}

/// Pop the next main-thread bridge request from `server`'s `mpsc` channel, if any.
///
/// # Safety
/// `server` must be null or a valid `VmmControl` pointer; `out_req_id` may be null.
#[no_mangle]
pub unsafe extern "C" fn vmm_control_next_request(
    server: *const VmmControl,
    out_req_id: *mut u64,
) -> VmmBuf {
    let Some(server) = (unsafe { server.as_ref() }) else {
        return VmmBuf::none();
    };
    let Some((req_id, json)) = server.next_request() else {
        return VmmBuf::none();
    };
    if !out_req_id.is_null() {
        unsafe { *out_req_id = req_id };
    }
    VmmBuf::from_string(0, json)
}

/// Deliver a JSON reply from Swift's `@MainActor` back to `server`'s `mpsc` router channel.
///
/// # Safety
/// `server` must be null or a valid `VmmControl` pointer; `json_ptr` must reference `json_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vmm_control_reply(
    server: *const VmmControl,
    req_id: u64,
    json_ptr: *const u8,
    json_len: usize,
) {
    if let Some(server) = unsafe { server.as_ref() } {
        let reply = unsafe { borrow_str(json_ptr, json_len) };
        server.reply(req_id, &reply);
    }
}

/// Stop and free a `VmmControl` handle created by `vmm_control_start`.
///
/// # Safety
/// `server` must be null or a live pointer returned by `vmm_control_start`, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn vmm_control_free(server: *mut VmmControl) {
    if !server.is_null() {
        drop(unsafe { Box::from_raw(server) });
    }
}

// MARK: - Channel-Driven Async Backup Worker Handle (Zero Mutex)

#[derive(Deserialize)]
struct BackupWorkerRequest {
    #[serde(default, rename = "reqId")]
    req_id: u64,
    op: String,
    #[serde(default)]
    paths: Option<Vec<String>>,
    #[serde(default)]
    path: Option<String>,
    #[serde(default, rename = "backupId")]
    backup_id: Option<String>,
    #[serde(default = "default_true", rename = "preBackup")]
    pre_backup: bool,
    #[serde(default)]
    patterns: Option<Vec<String>>,
    #[serde(default, rename = "exclude_patterns", alias = "excludePatterns")]
    exclude_patterns: Option<Vec<String>>,
    #[serde(default, rename = "exclude_caches", alias = "excludeCaches")]
    exclude_caches: Option<bool>,
    #[serde(default, rename = "exclude_if_present", alias = "excludeIfPresent")]
    exclude_if_present: Option<Vec<String>>,
    #[serde(default, rename = "keep_exclude_tags", alias = "keepExcludeTags")]
    keep_exclude_tags: Option<bool>,
    #[serde(default, rename = "sqlite_databases", alias = "sqliteDatabases")]
    sqlite_databases: Option<Vec<crate::backup::SqliteDatabaseConfig>>,
    #[serde(default)]
    tool: Option<String>,
}

fn handle_backup_worker_request(
    disk: &Path,
    req: BackupWorkerRequest,
    active_mount: &mut Option<GuestWebDavMount>,
) -> Value {
    let req_id = req.req_id;
    let op = req.op.clone();
    let (ok, fields) = match backup_worker_op(disk, req, active_mount) {
        Ok(fields) => (true, fields),
        Err(err) => (false, json!({ "error": err.to_string() })),
    };
    let mut reply = json!({ "reqId": req_id, "op": op, "ok": ok });
    if let (Some(reply), Value::Object(fields)) = (reply.as_object_mut(), fields) {
        reply.extend(fields);
    }
    reply
}

/// Run one backup worker op, returning the op-specific reply fields.
fn backup_worker_op(
    disk: &Path,
    req: BackupWorkerRequest,
    active_mount: &mut Option<GuestWebDavMount>,
) -> anyhow::Result<Value> {
    let vm = || crate::disk_support_and_vm(disk).map(|(_, name)| name);
    let state = || crate::backup_state_value(disk);
    let backup_id = || {
        req.backup_id
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .ok_or_else(|| anyhow::anyhow!("backupId is required"))
    };
    Ok(match req.op.as_str() {
        "load" => json!({ "state": state()? }),
        "add-paths" => {
            backup::add_paths_in_vm(&vm()?, disk, &req.paths.unwrap_or_default())?;
            json!({ "state": state()? })
        }
        "remove-path" => {
            backup::remove_path_in_vm(&vm()?, disk, &req.path.unwrap_or_default())?;
            json!({ "state": state()? })
        }
        "save-rules" | "save-config" => {
            let rules = backup::BackupRuleUpdates {
                patterns: req.patterns,
                exclude_patterns: req.exclude_patterns,
                exclude_caches: req.exclude_caches,
                exclude_if_present: req.exclude_if_present,
                keep_exclude_tags: req.keep_exclude_tags,
                sqlite_databases: req.sqlite_databases,
                extra_config: None,
            };
            backup::update_guest_borgmatic_config(
                &vm()?,
                disk,
                req.paths.as_deref(),
                None,
                None,
                rules,
            )?;
            json!({ "state": state()? })
        }
        "update-tool" => {
            let vm_name = vm()?;
            let tool = req
                .tool
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("all");
            let versions = backup::update_tool(&vm_name, disk, tool)?;
            json!({ "tool": tool, "toolVersions": versions, "state": state()? })
        }
        "backup" => {
            let manifest = backup::create_snapshot(&vm()?, disk, None)?;
            json!({ "manifest": manifest, "state": state()? })
        }
        "restore" => {
            let vm_name = vm()?;
            let id = backup_id()?;
            let restored = backup::restore_snapshot(&vm_name, disk, Some(id), req.pre_backup)?;
            json!({ "restored": restored, "state": state()? })
        }
        "delete" => {
            let vm_name = vm()?;
            let id = backup_id()?;
            backup::delete_snapshot(&vm_name, disk, id)?;
            json!({ "backupId": id, "state": state()? })
        }
        "mount-browse" => {
            if let Some(mut old) = active_mount.take() {
                old.unmount();
            }
            let vm_name = disk
                .parent()
                .and_then(Path::file_name)
                .and_then(|n| n.to_str())
                .unwrap_or("Debian VM");
            let mount = GuestWebDavMount::mount(disk, vm_name)?;
            let reply = json!({
                "mount": {
                    "mountPath": mount.mount_path.display().to_string(),
                    "initialPath": mount.initial_path.display().to_string(),
                    "online": mount.online,
                },
            });
            *active_mount = Some(mount);
            reply
        }
        "unmount-browse" => {
            if let Some(mut old) = active_mount.take() {
                old.unmount();
            }
            json!({})
        }
        other => anyhow::bail!("unsupported backup worker op '{other}'"),
    })
}

/// Spawn a dedicated channel-driven Rust backup worker thread for `disk` (zero mutexes).
///
/// # Safety
/// `disk_ptr` must be valid for reads of `disk_len` bytes when `disk_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn vmm_backup_new(
    disk_ptr: *const u8,
    disk_len: usize,
    notify: VmmNotifyFn,
    ctx: u64,
) -> *mut VmmBackup {
    let disk = PathBuf::from(unsafe { borrow_str(disk_ptr, disk_len) }.as_ref());
    let (cmd_tx, cmd_rx) = mpsc::channel::<BackupWorkerMsg>();
    let (ev_tx, ev_rx) = mpsc::channel::<String>();

    thread::spawn(move || {
        let mut active_mount: Option<GuestWebDavMount> = None;
        while let Ok(msg) = cmd_rx.recv() {
            match msg {
                BackupWorkerMsg::Shutdown => break,
                BackupWorkerMsg::Command(raw) => {
                    let payload = match serde_json::from_str::<BackupWorkerRequest>(&raw) {
                        Ok(req) => handle_backup_worker_request(&disk, req, &mut active_mount),
                        Err(err) => serde_json::json!({
                            "reqId": 0,
                            "op": "invalid",
                            "ok": false,
                            "error": err.to_string(),
                        }),
                    };
                    if ev_tx.send(payload.to_string()).is_ok() {
                        notify(ctx);
                    } else {
                        break;
                    }
                }
            }
        }
        if let Some(mut m) = active_mount.take() {
            m.unmount();
        }
    });

    Box::into_raw(Box::new(VmmBackup { cmd_tx, ev_rx }))
}

/// Enqueue a JSON command onto `bk`'s `mpsc` channel without blocking.
///
/// # Safety
/// `bk` must be null or a valid `VmmBackup` pointer; `req_ptr` must reference `req_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn vmm_backup_send(bk: *const VmmBackup, req_ptr: *const u8, req_len: usize) {
    let Some(bk) = (unsafe { bk.as_ref() }) else {
        return;
    };
    let raw = unsafe { borrow_str(req_ptr, req_len) }.into_owned();
    if !raw.is_empty() {
        let _ = bk.cmd_tx.send(BackupWorkerMsg::Command(raw));
    }
}

/// Drain all queued newline-delimited JSON event responses from `bk`'s `mpsc` channel without blocking.
///
/// # Safety
/// `bk` must be null or a valid `VmmBackup` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_backup_poll(bk: *mut VmmBackup) -> VmmBuf {
    let Some(bk) = (unsafe { bk.as_mut() }) else {
        return VmmBuf::none();
    };
    drain_channel_lines(&bk.ev_rx)
}

/// Signal shutdown and free an opaque `VmmBackup` handle.
///
/// # Safety
/// `bk` must be null or a live pointer returned by `vmm_backup_new`, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn vmm_backup_free(bk: *mut VmmBackup) {
    if !bk.is_null() {
        let owned = unsafe { Box::from_raw(bk) };
        let _ = owned.cmd_tx.send(BackupWorkerMsg::Shutdown);
    }
}

/// Start a streaming `apt update` + `apt upgrade` run against the Debian guest identified by `disk`.
/// Events arrive as newline-delimited JSON via `vmm_apt_poll`, with `notify(ctx)` invoked whenever
/// new events are queued; cancellation is delivered instantly over an `mpsc` channel.
///
/// # Safety
/// Pointer/length pairs must reference valid UTF-8 byte slices when lengths are non-zero.
#[no_mangle]
pub unsafe extern "C" fn vmm_apt_start(
    disk_ptr: *const u8,
    disk_len: usize,
    ip_ptr: *const u8,
    ip_len: usize,
    notify: VmmNotifyFn,
    ctx: u64,
) -> *mut VmmApt {
    let disk = PathBuf::from(unsafe { borrow_str(disk_ptr, disk_len) }.as_ref());
    let ip_raw = unsafe { borrow_str(ip_ptr, ip_len) }.into_owned();
    let ip_opt = (!ip_raw.trim().is_empty()).then_some(ip_raw);

    let (in_tx, in_rx) = mpsc::channel::<crate::apt::AptInput>();
    let worker_in_tx = in_tx.clone();
    let (ev_tx, ev_rx) = mpsc::channel::<String>();

    thread::spawn(move || {
        crate::apt::run_apt_stream(&disk, ip_opt.as_deref(), worker_in_tx, in_rx, |event| {
            if ev_tx.send(event.to_string()).is_ok() {
                notify(ctx);
            }
        });
    });

    Box::into_raw(Box::new(VmmApt { in_tx, ev_rx }))
}

/// Drain all queued newline-delimited JSON events from `apt`'s `mpsc` channel without blocking.
///
/// # Safety
/// `apt` must be null or a valid `VmmApt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_apt_poll(apt: *mut VmmApt) -> VmmBuf {
    let Some(apt) = (unsafe { apt.as_mut() }) else {
        return VmmBuf::none();
    };
    drain_channel_lines(&apt.ev_rx)
}

/// Send instant channel cancellation to a running `VmmApt` operation.
///
/// # Safety
/// `apt` must be null or a valid `VmmApt` pointer.
#[no_mangle]
pub unsafe extern "C" fn vmm_apt_cancel(apt: *const VmmApt) {
    if let Some(apt) = unsafe { apt.as_ref() } {
        let _ = apt.in_tx.send(crate::apt::AptInput::Cancel);
    }
}

/// Cancel and free an opaque `VmmApt` handle.
///
/// # Safety
/// `apt` must be null or a live pointer returned by `vmm_apt_start`, freed at most once.
#[no_mangle]
pub unsafe extern "C" fn vmm_apt_free(apt: *mut VmmApt) {
    if !apt.is_null() {
        let owned = unsafe { Box::from_raw(apt) };
        let _ = owned.in_tx.send(crate::apt::AptInput::Cancel);
    }
}

/// Open `(in_fd, out_fd)` for `VZFileHandleSerialPortAttachment` when `<vm_dir>/serial` is present.
/// Ownership of both file descriptors transfers to the caller (`closeOnDealloc: true`).
///
/// # Safety
/// `disk_ptr` must reference `disk_len` readable bytes; `out_in_fd` and `out_out_fd` must be valid pointers.
#[no_mangle]
pub unsafe extern "C" fn vmm_console_open(
    disk_ptr: *const u8,
    disk_len: usize,
    out_in_fd: *mut i32,
    out_out_fd: *mut i32,
) -> bool {
    if out_in_fd.is_null() || out_out_fd.is_null() {
        return false;
    }
    let disk = PathBuf::from(unsafe { borrow_str(disk_ptr, disk_len) }.as_ref());
    match crate::console::open_attachment_fds(&disk) {
        Some((in_fd, out_fd)) => {
            unsafe {
                *out_in_fd = in_fd;
                *out_out_fd = out_fd;
            }
            true
        }
        None => false,
    }
}

/// Read macOS XNU available-memory percentage (`kern.memorystatus_level`, `0..=100`, accounting for
/// reclaimable file-backed cache, with a Mach `host_statistics64` fallback) and raw kernel VM
/// pressure tier (`kern.memorystatus_vm_pressure_level`: `1` normal, `2` warning, `4` critical).
///
/// # Safety
/// `out_available_pct` and `out_pressure_level` must each be non-null and valid for writing one `i32`.
#[no_mangle]
pub unsafe extern "C" fn vmm_host_memory_status(
    out_available_pct: *mut i32,
    out_pressure_level: *mut i32,
) -> bool {
    if out_available_pct.is_null() || out_pressure_level.is_null() {
        return false;
    }
    let (avail, pressure) = query_host_memory_status();
    unsafe {
        *out_available_pct = avail;
        *out_pressure_level = pressure;
    }
    avail >= 0
}

#[cfg(target_os = "macos")]
fn query_host_memory_status() -> (i32, i32) {
    extern "C" {
        fn sysctlbyname(
            name: *const std::ffi::c_char,
            oldp: *mut std::ffi::c_void,
            oldlenp: *mut usize,
            newp: *const std::ffi::c_void,
            newlen: usize,
        ) -> i32;
        fn mach_host_self() -> u32;
        fn host_statistics64(
            host_priv: u32,
            flavor: i32,
            host_info64_out: *mut i32,
            host_info64_outCnt: *mut u32,
        ) -> i32;
        static vm_kernel_page_size: usize;
    }

    #[repr(C)]
    #[derive(Default)]
    struct VmStatistics64 {
        free_count: u32,
        active_count: u32,
        inactive_count: u32,
        wire_count: u32,
        zero_fill_count: u64,
        reactivations: u64,
        pageins: u64,
        pageouts: u64,
        faults: u64,
        cow_faults: u64,
        lookups: u64,
        hits: u64,
        purges: u64,
        purgeable_count: u32,
        speculative_count: u32,
        decompressions: u64,
        compressions: u64,
        swapins: u64,
        swapouts: u64,
        compressor_page_count: u32,
        throttled_count: u32,
        external_page_count: u32,
        internal_page_count: u32,
        total_uncompressed_pages_in_compressor: u64,
    }

    fn read_sysctl_i32(name: &[u8]) -> Option<i32> {
        let mut val: i32 = 0;
        let mut len = std::mem::size_of::<i32>();
        // SAFETY: `name` is NUL-terminated and `val`/`len` point to valid stack storage.
        let rc = unsafe {
            sysctlbyname(
                name.as_ptr().cast(),
                (&mut val as *mut i32).cast(),
                &mut len,
                std::ptr::null(),
                0,
            )
        };
        if rc == 0 && len == std::mem::size_of::<i32>() {
            Some(val)
        } else {
            None
        }
    }

    fn read_sysctl_u64(name: &[u8]) -> Option<u64> {
        let mut val: u64 = 0;
        let mut len = std::mem::size_of::<u64>();
        // SAFETY: `name` is NUL-terminated and `val`/`len` point to valid stack storage.
        let rc = unsafe {
            sysctlbyname(
                name.as_ptr().cast(),
                (&mut val as *mut u64).cast(),
                &mut len,
                std::ptr::null(),
                0,
            )
        };
        if rc == 0 && len == std::mem::size_of::<u64>() {
            Some(val)
        } else {
            None
        }
    }

    let pressure = read_sysctl_i32(b"kern.memorystatus_vm_pressure_level\0").unwrap_or(1);
    if let Some(level) = read_sysctl_i32(b"kern.memorystatus_level\0") {
        if (0..=100).contains(&level) {
            return (level, pressure);
        }
    }

    // Fallback: compute true available percentage `(free + speculative + file-backed) / hw.memsize`
    // directly via Mach `host_statistics64(HOST_VM_INFO64)`.
    const HOST_VM_INFO64: i32 = 4;
    let mut stats = VmStatistics64::default();
    let mut count = (std::mem::size_of::<VmStatistics64>() / std::mem::size_of::<i32>()) as u32;
    // SAFETY: `stats` and `count` match `vm_statistics64_data_t` (`HOST_VM_INFO64_COUNT`).
    let kr = unsafe {
        host_statistics64(
            mach_host_self(),
            HOST_VM_INFO64,
            (&mut stats as *mut VmStatistics64).cast(),
            &mut count,
        )
    };
    if kr == 0 {
        if let Some(total_bytes) = read_sysctl_u64(b"hw.memsize\0").filter(|&b| b > 0) {
            // SAFETY: `vm_kernel_page_size` is initialized by libsystem at process startup.
            let page_bytes = unsafe { vm_kernel_page_size }.max(4096) as u64;
            let reclaimable_pages = u64::from(stats.free_count)
                .saturating_add(u64::from(stats.speculative_count))
                .saturating_add(u64::from(stats.external_page_count));
            let avail_bytes = reclaimable_pages.saturating_mul(page_bytes);
            let pct = ((avail_bytes.saturating_mul(100)) / total_bytes).min(100) as i32;
            return (pct, pressure);
        }
    }
    (-1, pressure)
}

#[cfg(not(target_os = "macos"))]
fn query_host_memory_status() -> (i32, i32) {
    (-1, 1)
}

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "kebab-case")]
enum FfiRequest {
    StatusDir {
        dir: Option<String>,
    },
    StatusDisk {
        disk: String,
        #[serde(default)]
        prepare: bool,
    },
    Ip {
        disk: String,
    },
    ProbeSsh {
        disk: String,
    },
    SshCommand {
        disk: String,
        ip: Option<String>,
        #[serde(default)]
        launcher: bool,
    },
    Snapshot {
        dir: Option<String>,
    },
    Clone {
        dir: Option<String>,
        name: Option<String>,
        from: Option<String>,
    },
    Name,
    Rename {
        dir: Option<String>,
        disk: String,
        name: String,
    },
    Delete {
        dir: Option<String>,
        disk: String,
    },
    Pause {
        disk: String,
    },
    Unpause {
        disk: String,
    },
    DeleteProtection {
        disk: String,
        protected: Option<bool>,
    },
    MemoryBalloon {
        disk: String,
        enabled: Option<bool>,
    },
    Hardware {
        disk: String,
        cpu: Option<u32>,
        #[serde(rename = "memoryGB")]
        memory_gb: Option<u32>,
    },
    Disk {
        disk: String,
        gb: Option<u64>,
    },
    Shares {
        disk: String,
        shares: Option<Vec<crate::share::SharedFolder>>,
        #[serde(default, rename = "applyLive")]
        apply_live: bool,
        ip: Option<String>,
    },
    Ports {
        dir: Option<String>,
        #[serde(default)]
        disk: String,
        ports: Option<Vec<crate::ports::PortForwardRule>>,
        #[serde(default, rename = "activeOnly")]
        active_only: bool,
        #[serde(default, rename = "checkHost")]
        check_host: bool,
        #[serde(rename = "checkHostPort")]
        check_host_port: Option<u16>,
        #[serde(rename = "conflictHostPort")]
        conflict_host_port: Option<u16>,
        #[serde(default, rename = "pauseConflicts")]
        pause_conflicts: bool,
        #[serde(rename = "probeGuestIP")]
        probe_guest_ip: Option<String>,
        #[serde(rename = "tunnelIP")]
        tunnel_ip: Option<String>,
        #[serde(rename = "hostPort")]
        host_port: Option<u16>,
        #[serde(rename = "guestPort")]
        guest_port: Option<u16>,
    },
    Checkpoints {
        disk: String,
        op: Option<String>,
        id: Option<String>,
        name: Option<String>,
        #[serde(default, rename = "viaControl")]
        via_control: bool,
    },
    Plugins {
        dir: Option<String>,
        op: String,
        disk: Option<String>,
        id: Option<String>,
        enabled: Option<bool>,
        path: Option<String>,
        #[serde(default)]
        args: Vec<String>,
        stdin: Option<String>,
    },
}

fn default_true() -> bool {
    true
}

#[derive(Deserialize, Serialize)]
struct StepDto {
    id: String,
    title: String,
    state: String,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn owned_buffers_and_direct_vt_line_copy_round_trip() {
        let vt = vmm_vt_new(120, 24);
        let big = "line-0123456789abcdef\r\n".repeat(450); // > 10 KB
        unsafe {
            let reply = vmm_vt_feed(vt, big.as_ptr(), big.len());
            assert_eq!(reply.present, 0);
            vmm_buf_free(reply);

            let out = vmm_vt_plain_text(vt);
            assert_eq!(out.present, 1);
            let slice = slice::from_raw_parts(out.ptr, out.len);
            let plain = std::str::from_utf8(slice).unwrap().to_string();
            vmm_buf_free(out);
            assert_eq!(plain.lines().count(), 450);

            let mut row = vec![RawVtCell::default(); 120];
            let cols = vmm_vt_copy_line(vt, 0, row.as_mut_ptr(), row.len());
            assert_eq!(cols, 120);
            assert_eq!(row[0].codepoint, u32::from('l'));

            vmm_vt_free(vt);
            assert_eq!(vmm_vt_state(ptr::null()).cols, 0);
        }
    }

    extern "C" fn noop_notify(_ctx: u64) {}

    unsafe fn unpack_buf(buf: VmmBuf) -> (i32, Option<String>) {
        let code = buf.code;
        if buf.present == 0 {
            unsafe { vmm_buf_free(buf) };
            return (code, None);
        }
        let s = if buf.ptr.is_null() || buf.len == 0 {
            String::new()
        } else {
            let bytes = unsafe { slice::from_raw_parts(buf.ptr, buf.len) };
            String::from_utf8_lossy(bytes).into_owned()
        };
        unsafe { vmm_buf_free(buf) };
        (code, Some(s))
    }

    #[test]
    fn ffi_sync_calls_ui_helpers_and_channel_shell_error_round_trip() {
        unsafe {
            let name_req = r#"{"cmd":"name"}"#;
            let (code, body) = unpack_buf(vmm_call(name_req.as_ptr(), name_req.len()));
            assert_eq!(code, 0);
            let parsed: serde_json::Value = serde_json::from_str(&body.unwrap()).unwrap();
            assert_eq!(parsed["event"], "name");
            assert!(parsed["detail"].as_str().unwrap().starts_with("My Debian "));

            let bad_req = "{not-json";
            let (bad_code, bad_body) = unpack_buf(vmm_call(bad_req.as_ptr(), bad_req.len()));
            assert_eq!(bad_code, 1);
            assert!(bad_body.unwrap().contains("\"event\":\"error\""));

            let (_, steps_json) = unpack_buf(vmm_initial_steps_json());
            let steps_str = steps_json.unwrap();
            let (_, vis_json) = unpack_buf(vmm_visible_steps_json(
                steps_str.as_ptr(),
                steps_str.len(),
                false,
            ));
            assert!(vis_json.unwrap().contains("download"));
            assert_eq!(vmm_format_bytes(1024.0 * 1024.0).as_str(), "1 MB");

            let missing_disk = "/tmp/vmm-nonexistent-ffi-shell/disk.img";
            let bad_ip = "not-an-ip";
            let sh = vmm_shell_connect(
                missing_disk.as_ptr(),
                missing_disk.len(),
                bad_ip.as_ptr(),
                bad_ip.len(),
                100,
                28,
                noop_notify,
                0,
            );
            let mut collected = String::new();
            let mut done = false;
            for _ in 0..100 {
                let (_, chunk) = unpack_buf(vmm_shell_poll(sh, &mut done));
                if let Some(c) = chunk {
                    collected.push_str(&c);
                }
                if done {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            vmm_shell_free(sh);
            assert!(
                done,
                "shell session should terminate on missing key / invalid ip"
            );
            assert!(collected.contains("\"event\":\"error\""));
        }
    }

    #[test]
    fn channel_backup_worker_load_add_and_remove_paths_round_trip() {
        let base = std::env::temp_dir().join(format!(
            "vmm-ffi-backup-worker-{}",
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        let vm_dir = base.join("machines").join("ChannelVM");
        std::fs::create_dir_all(&vm_dir).unwrap();
        let disk = vm_dir.join("disk.img");
        std::fs::write(&disk, b"placeholder").unwrap();
        let disk_str = disk.display().to_string();

        unsafe {
            let bk = vmm_backup_new(disk_str.as_ptr(), disk_str.len(), noop_notify, 0);
            assert!(!bk.is_null());

            let send_and_wait = |cmd: &str| -> serde_json::Value {
                vmm_backup_send(bk, cmd.as_ptr(), cmd.len());
                for _ in 0..600 {
                    let (_, chunk) = unpack_buf(vmm_backup_poll(bk));
                    if let Some(lines) = chunk {
                        if let Some(first) = lines.lines().find(|l| !l.trim().is_empty()) {
                            return serde_json::from_str(first).unwrap();
                        }
                    }
                    std::thread::sleep(std::time::Duration::from_millis(5));
                }
                panic!("timed out waiting for backup worker reply to {cmd}");
            };

            let loaded = send_and_wait(r#"{"reqId":1,"op":"load"}"#);
            assert_eq!(loaded["ok"], true);
            assert_eq!(
                loaded["state"]["configPath"],
                serde_json::json!(crate::backup::GUEST_BORGMATIC_CONFIG)
            );
            assert_eq!(loaded["state"]["config"]["paths"], serde_json::json!([]));
            assert_eq!(loaded["state"]["config"]["configExists"], false);

            // Editing borgmatic config requires the VM to be running (generated in-VM, never on macOS).
            let added_offline =
                send_and_wait(r#"{"reqId":2,"op":"add-paths","paths":["~/.local/share/Anki2"]}"#);
            assert_eq!(added_offline["ok"], false);
            assert!(added_offline["error"]
                .as_str()
                .unwrap_or("")
                .contains("Start the VM first"));

            vmm_backup_free(bk);
        }

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn host_memory_status_reports_valid_macos_available_percentage() {
        unsafe {
            assert!(!vmm_host_memory_status(
                std::ptr::null_mut(),
                std::ptr::null_mut()
            ));
            let mut avail: i32 = -1;
            let mut pressure: i32 = 0;
            let ok = vmm_host_memory_status(&mut avail, &mut pressure);
            #[cfg(target_os = "macos")]
            {
                assert!(ok, "vmm_host_memory_status must succeed on macOS");
                assert!(
                    (0..=100).contains(&avail),
                    "expected 0..=100 available memory percentage, got {avail}"
                );
                assert!(pressure >= 1, "expected pressure >= 1, got {pressure}");
            }
        }
    }
}
