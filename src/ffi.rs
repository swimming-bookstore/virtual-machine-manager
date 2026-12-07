//! Safe, pointer-free C-ABI bridge exposing Rust VM management, VT100 terminal emulation,
//! and UI math to Swift via integer handles and by-value `#[repr(C)]` chunks.

macro_rules! c_export {
    ($(pub extern "C" fn $name:ident($($arg:ident : $ty:ty),* $(,)?) $(-> $ret:ty)? $body:block)*) => {
        $(
            #[allow(unsafe_code)]
            #[no_mangle]
            pub extern "C" fn $name($($arg : $ty),*) $(-> $ret)? {
                #[forbid(unsafe_code)]
                { $body }
            }
        )*
    };
}

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::ui;
use crate::vt::{RawVtCell, Vt};
use crate::{exec_action, Action};

pub const CHUNK_CAP: usize = 4080;
pub const LINE_CELL_CAP: usize = 64;
pub const SHORT_STR_CAP: usize = 62;

pub const VT_FLAG_CURSOR_VISIBLE: u32 = 1 << 0;
pub const VT_FLAG_APP_CURSOR: u32 = 1 << 1;
pub const VT_FLAG_BRACKETED_PASTE: u32 = 1 << 2;
pub const VT_FLAG_ALT_SCREEN: u32 = 1 << 3;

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
    fn from_str(s: &str) -> Self {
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

    fn as_str(&self) -> &str {
        let end = (self.len as usize).min(SHORT_STR_CAP);
        std::str::from_utf8(&self.data[..end]).unwrap_or("")
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct VmmInChunk {
    pub stream_id: u64,
    pub len: u16,
    pub finish: u8,
    pub _pad: [u8; 5],
    pub data: [u8; CHUNK_CAP],
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct VmmOutChunk {
    pub stream_id: u64,
    pub code: i32,
    pub len: u16,
    pub present: u8,
    pub more: u8,
    pub data: [u8; CHUNK_CAP],
}

impl VmmOutChunk {
    fn none() -> Self {
        Self {
            stream_id: 0,
            code: 0,
            len: 0,
            present: 0,
            more: 0,
            data: [0; CHUNK_CAP],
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

#[repr(C)]
#[derive(Clone, Copy)]
pub struct RawVtLineChunk {
    pub len: u16,
    pub total_cols: u16,
    pub _pad: u32,
    pub cells: [RawVtCell; LINE_CELL_CAP],
}

impl Default for RawVtLineChunk {
    fn default() -> Self {
        Self {
            len: 0,
            total_cols: 0,
            _pad: 0,
            cells: [RawVtCell::default(); LINE_CELL_CAP],
        }
    }
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static IN_STREAMS: Mutex<BTreeMap<u64, Vec<u8>>> = Mutex::new(BTreeMap::new());
static OUT_STREAMS: Mutex<BTreeMap<u64, (usize, Vec<u8>)>> = Mutex::new(BTreeMap::new());
static VT_TABLE: Mutex<BTreeMap<u64, Vt>> = Mutex::new(BTreeMap::new());

fn alloc_id() -> u64 {
    NEXT_ID.fetch_add(1, Ordering::Relaxed)
}

fn consume_input(chunk: &VmmInChunk) -> String {
    let n = (chunk.len as usize).min(CHUNK_CAP);
    let slice = &chunk.data[..n];
    if chunk.stream_id == 0 {
        return String::from_utf8_lossy(slice).into_owned();
    }
    let mut map = IN_STREAMS.lock().unwrap_or_else(|e| e.into_inner());
    let mut buf = map.remove(&chunk.stream_id).unwrap_or_default();
    buf.extend_from_slice(slice);
    String::from_utf8_lossy(&buf).into_owned()
}

fn emit_output(code: i32, s: String) -> VmmOutChunk {
    let bytes = s.into_bytes();
    let mut data = [0u8; CHUNK_CAP];
    if bytes.len() <= CHUNK_CAP {
        data[..bytes.len()].copy_from_slice(&bytes);
        return VmmOutChunk {
            stream_id: 0,
            code,
            len: bytes.len() as u16,
            present: 1,
            more: 0,
            data,
        };
    }
    data.copy_from_slice(&bytes[..CHUNK_CAP]);
    let id = alloc_id();
    let mut map = OUT_STREAMS.lock().unwrap_or_else(|e| e.into_inner());
    map.insert(id, (CHUNK_CAP, bytes));
    VmmOutChunk {
        stream_id: id,
        code,
        len: CHUNK_CAP as u16,
        present: 1,
        more: 1,
        data,
    }
}

c_export! {
    pub extern "C" fn vmm_in_push(chunk: VmmInChunk) -> u64 {
        let n = (chunk.len as usize).min(CHUNK_CAP);
        let id = if chunk.stream_id == 0 {
            alloc_id()
        } else {
            chunk.stream_id
        };
        let mut map = IN_STREAMS.lock().unwrap_or_else(|e| e.into_inner());
        map.entry(id).or_default().extend_from_slice(&chunk.data[..n]);
        id
    }

    pub extern "C" fn vmm_out_pull(stream_id: u64) -> VmmOutChunk {
        let mut map = OUT_STREAMS.lock().unwrap_or_else(|e| e.into_inner());
        let Some((mut offset, bytes)) = map.remove(&stream_id) else {
            return VmmOutChunk::none();
        };
        let remaining = bytes.len().saturating_sub(offset);
        let n = remaining.min(CHUNK_CAP);
        let mut data = [0u8; CHUNK_CAP];
        data[..n].copy_from_slice(&bytes[offset..offset + n]);
        offset += n;
        let more = u8::from(offset < bytes.len());
        if more != 0 {
            map.insert(stream_id, (offset, bytes));
        }
        VmmOutChunk {
            stream_id: if more != 0 { stream_id } else { 0 },
            code: 0,
            len: n as u16,
            present: 1,
            more,
            data,
        }
    }

    pub extern "C" fn vmm_call(req_chunk: VmmInChunk) -> VmmOutChunk {
        let raw = consume_input(&req_chunk);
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
                    FfiRequest::SshCommand { disk, ip, launcher } => Action::SshClient {
                        disk: PathBuf::from(disk),
                        ip,
                        launcher,
                    },
                    FfiRequest::Snapshot { dir } => Action::Snapshot {
                        dir: dir.map(PathBuf::from),
                    },
                    FfiRequest::Clone { dir, name } => Action::Clone {
                        dir: dir.map(PathBuf::from),
                        name,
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
                };
                exec_action(action)
            }
            Err(err) => (
                1,
                serde_json::json!({"event": "error", "detail": err.to_string()}).to_string(),
            ),
        };
        emit_output(code, json)
    }

    pub extern "C" fn vmm_vt_new(cols: u32, rows: u32) -> u64 {
        let id = alloc_id();
        let mut table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        table.insert(id, Vt::new(cols as usize, rows as usize));
        id
    }

    pub extern "C" fn vmm_vt_free(vt_id: u64) {
        let mut table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        table.remove(&vt_id);
    }

    pub extern "C" fn vmm_vt_feed(vt_id: u64, text_chunk: VmmInChunk) -> VmmOutChunk {
        let text = consume_input(&text_chunk);
        let mut table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let Some(vt) = table.get_mut(&vt_id) else {
            return VmmOutChunk::none();
        };
        vt.feed(&text);
        let replies = vt.take_replies();
        if replies.is_empty() {
            VmmOutChunk::none()
        } else {
            emit_output(0, replies.join("\x1f"))
        }
    }

    pub extern "C" fn vmm_vt_resize(vt_id: u64, cols: u32, rows: u32) {
        let mut table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(vt) = table.get_mut(&vt_id) {
            vt.resize(cols as usize, rows as usize);
        }
    }

    pub extern "C" fn vmm_vt_reset(vt_id: u64) {
        let mut table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(vt) = table.get_mut(&vt_id) {
            vt.reset();
        }
    }

    pub extern "C" fn vmm_vt_prepare_new_session(vt_id: u64) {
        let mut table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(vt) = table.get_mut(&vt_id) {
            vt.prepare_for_new_session();
        }
    }

    pub extern "C" fn vmm_vt_clear(vt_id: u64) {
        let mut table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(vt) = table.get_mut(&vt_id) {
            vt.clear_scrollback_and_screen();
        }
    }

    pub extern "C" fn vmm_vt_state(vt_id: u64) -> RawVtState {
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let Some(vt) = table.get(&vt_id) else {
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

    pub extern "C" fn vmm_vt_window_title(vt_id: u64) -> VmmOutChunk {
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let title = table
            .get(&vt_id)
            .map(|vt| vt.window_title().to_string())
            .unwrap_or_default();
        emit_output(0, title)
    }

    pub extern "C" fn vmm_vt_shell_name(vt_id: u64) -> VmmOutChunk {
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let name = table
            .get(&vt_id)
            .map(|vt| vt.shell_name().to_string())
            .unwrap_or_default();
        emit_output(0, name)
    }

    pub extern "C" fn vmm_vt_plain_text(vt_id: u64) -> VmmOutChunk {
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let text = table
            .get(&vt_id)
            .map(Vt::plain_text)
            .unwrap_or_default();
        emit_output(0, text)
    }

    pub extern "C" fn vmm_vt_text_range(
        vt_id: u64,
        l0: isize,
        c0: isize,
        l1: isize,
        c1: isize,
    ) -> VmmOutChunk {
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let text = table
            .get(&vt_id)
            .map(|vt| vt.text_range(l0, c0, l1, c1))
            .unwrap_or_default();
        emit_output(0, text)
    }

    pub extern "C" fn vmm_vt_line_chunk(
        vt_id: u64,
        abs_line: isize,
        start_col: usize,
    ) -> RawVtLineChunk {
        if abs_line < 0 {
            return RawVtLineChunk::default();
        }
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let Some(cells) = table.get(&vt_id).and_then(|vt| vt.line(abs_line as usize)) else {
            return RawVtLineChunk::default();
        };
        let total_cols = cells.len();
        if start_col >= total_cols {
            return RawVtLineChunk {
                len: 0,
                total_cols: total_cols as u16,
                _pad: 0,
                cells: [RawVtCell::default(); LINE_CELL_CAP],
            };
        }
        let slice = &cells[start_col..total_cols.min(start_col + LINE_CELL_CAP)];
        let mut out = [RawVtCell::default(); LINE_CELL_CAP];
        for (dst, src) in out.iter_mut().zip(slice.iter()) {
            *dst = src.to_raw();
        }
        RawVtLineChunk {
            len: slice.len() as u16,
            total_cols: total_cols as u16,
            _pad: 0,
            cells: out,
        }
    }

    pub extern "C" fn vmm_vt_cell_grapheme(vt_id: u64, abs_line: isize, col: usize) -> VmmStr64 {
        if abs_line < 0 {
            return VmmStr64::default();
        }
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let Some(cell) = table
            .get(&vt_id)
            .and_then(|vt| vt.line(abs_line as usize))
            .and_then(|row| row.get(col))
        else {
            return VmmStr64::default();
        };
        let mut s = String::with_capacity(8);
        s.push(cell.ch);
        if let Some(extra) = &cell.extra {
            s.push_str(extra);
        }
        VmmStr64::from_str(&s)
    }

    pub extern "C" fn vmm_vt_encode_key(
        vt_id: u64,
        key_code: u16,
        mods: u32,
        chars: VmmStr64,
        bare_chars: VmmStr64,
    ) -> VmmStr64 {
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let Some(vt) = table.get(&vt_id) else {
            return VmmStr64::default();
        };
        let encoded = vt.encode_key(key_code, mods, chars.as_str(), bare_chars.as_str());
        VmmStr64::from_str(&encoded)
    }

    pub extern "C" fn vmm_vt_format_paste(vt_id: u64, text_chunk: VmmInChunk) -> VmmOutChunk {
        let text = consume_input(&text_chunk);
        let table = VT_TABLE.lock().unwrap_or_else(|e| e.into_inner());
        let formatted = table
            .get(&vt_id)
            .map(|vt| vt.format_paste(&text))
            .unwrap_or(text);
        emit_output(0, formatted)
    }

    pub extern "C" fn vmm_initial_steps_json() -> VmmOutChunk {
        let steps: Vec<StepDto> = ui::INITIAL_STEPS
            .iter()
            .map(|&(id, title)| StepDto {
                id: id.to_string(),
                title: title.to_string(),
                state: "wait".to_string(),
            })
            .collect();
        emit_output(
            0,
            serde_json::to_string(&steps).unwrap_or_else(|_| "[]".to_string()),
        )
    }

    pub extern "C" fn vmm_visible_steps_json(steps_chunk: VmmInChunk, cancelled: bool) -> VmmOutChunk {
        let raw = consume_input(&steps_chunk);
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
        emit_output(
            0,
            serde_json::to_string(&shown).unwrap_or_else(|_| "[]".to_string()),
        )
    }

    pub extern "C" fn vmm_step_face(id: VmmStr64) -> VmmStr64 {
        VmmStr64::from_str(ui::step_face(id.as_str()))
    }

    pub extern "C" fn vmm_step_status(id: VmmStr64, state: VmmStr64) -> VmmStr64 {
        VmmStr64::from_str(ui::step_status(id.as_str(), state.as_str()))
    }

    pub extern "C" fn vmm_format_bytes(bytes: f64) -> VmmStr64 {
        VmmStr64::from_str(&ui::format_byte_count(bytes))
    }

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

    pub extern "C" fn vmm_clamped_panel_width(
        width: f64,
        container_width: f64,
        min_width: f64,
        max_width: f64,
        min_main_width: f64,
    ) -> f64 {
        ui::clamped_side_panel_width(width, container_width, min_width, max_width, min_main_width)
    }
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
    fn multi_chunk_streams_and_safe_vt_handles_round_trip() {
        let vt = vmm_vt_new(80, 24);
        let big = "line-0123456789abcdef\r\n".repeat(450); // > 10 KB (3 chunks)
        let bytes = big.as_bytes();
        let mut sid = 0u64;
        let mut off = 0usize;
        while bytes.len() - off > CHUNK_CAP {
            let mut data = [0u8; CHUNK_CAP];
            data.copy_from_slice(&bytes[off..off + CHUNK_CAP]);
            sid = vmm_in_push(VmmInChunk {
                stream_id: sid,
                len: CHUNK_CAP as u16,
                finish: 0,
                _pad: [0; 5],
                data,
            });
            off += CHUNK_CAP;
        }
        let rem = bytes.len() - off;
        let mut tail = [0u8; CHUNK_CAP];
        tail[..rem].copy_from_slice(&bytes[off..]);
        let _ = vmm_vt_feed(
            vt,
            VmmInChunk {
                stream_id: sid,
                len: rem as u16,
                finish: 1,
                _pad: [0; 5],
                data: tail,
            },
        );
        let mut out = vmm_vt_plain_text(vt);
        assert_eq!(out.present, 1);
        assert_eq!(out.more, 1);
        let mut acc = Vec::from(&out.data[..out.len as usize]);
        while out.more != 0 {
            out = vmm_out_pull(out.stream_id);
            acc.extend_from_slice(&out.data[..out.len as usize]);
        }
        let plain = String::from_utf8(acc).unwrap();
        assert_eq!(plain.lines().count(), 450);
        vmm_vt_free(vt);
        assert_eq!(vmm_vt_state(vt).cols, 0);
    }
}
