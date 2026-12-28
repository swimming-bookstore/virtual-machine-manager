//! Pure-Rust offline guest disk filesystem reader and targeted `authorized_keys` patcher
//! (GPT/MBR + LVM2 + ext2/3/4).
//!
//! Used to perform offline file-level incremental backups, guest directory browsing, and
//! pre-boot `/home/debian/.ssh/authorized_keys` self-healing when a Debian VM is stopped.

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};

const SECTOR: u64 = 512;
const EXT4_SUPER_OFFSET: u64 = 1024;
const EXT4_SUPER_MAGIC: u16 = 0xEF53;
const EXT4_ROOT_INO: u32 = 2;

const EXT4_INCOMPAT_FILETYPE: u32 = 0x0002;
const EXT4_INCOMPAT_RECOVER: u32 = 0x0004;
const EXT4_INCOMPAT_64BIT: u32 = 0x0080;
const EXT4_INCOMPAT_CSUM_SEED: u32 = 0x2000;

const EXT4_RO_COMPAT_GDT_CSUM: u32 = 0x0010;
const EXT4_RO_COMPAT_BIGALLOC: u32 = 0x0200;
const EXT4_RO_COMPAT_METADATA_CSUM: u32 = 0x0400;
const EXT4_RO_COMPAT_READONLY: u32 = 0x1000;
const EXT4_RO_COMPAT_ORPHAN_PRESENT: u32 = 0x10000;

const EXT4_BG_INODE_UNINIT: u16 = 0x0001;
const EXT4_BG_BLOCK_UNINIT: u16 = 0x0002;

const EXT4_INDEX_FL: u32 = 0x0000_1000;
const EXT4_EXTENTS_FL: u32 = 0x0008_0000;
const EXT4_INLINE_DATA_FL: u32 = 0x1000_0000;
const EXT4_EXTENT_MAGIC: u16 = 0xF30A;
const EXT4_FT_REG_FILE: u8 = 1;
const EXT4_FT_DIR: u8 = 2;
const EXT4_FT_DIR_CSUM: u8 = 0xDE;

const S_IFMT: u16 = 0o170000;
const S_IFREG: u16 = 0o100000;
const S_IFDIR: u16 = 0o040000;
const S_IFLNK: u16 = 0o120000;

const MAX_SYMLINK_DEPTH: usize = 32;
const MAX_BUFFERED_FILE: u64 = 256 * 1024 * 1024;
/// ext4 extent trees are at most 5 levels deep; bounds recursion on corrupt images.
const MAX_EXTENT_DEPTH: u16 = 5;
/// Bounds recursion of the LVM metadata parser on corrupt or hostile metadata.
const MAX_LVM_NESTING: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryKind {
    File,
    Dir,
    Symlink,
    Other,
}

#[derive(Debug, Clone)]
pub struct InodeMeta {
    pub ino: u32,
    pub kind: EntryKind,
    pub mode: u32,
    pub size: u64,
    pub mtime_ns: i64,
    flags: u32,
    blocks_lo: u32,
    block_data: [u8; 60],
}

#[derive(Debug, Clone)]
pub struct DirEntry {
    pub name: String,
    pub ino: u32,
}

/// Linear extent mapping from logical volume byte offset to host `disk.img` byte offset.
#[derive(Debug, Clone)]
struct MappedExtent {
    logical_start: u64,
    physical_start: u64,
    len: u64,
}

struct MappedVolume {
    file: File,
    extents: Vec<MappedExtent>,
    total_len: u64,
}

impl MappedVolume {
    fn single(file: File, offset: u64, len: u64) -> Self {
        Self {
            file,
            extents: vec![MappedExtent {
                logical_start: 0,
                physical_start: offset,
                len,
            }],
            total_len: len,
        }
    }

    fn from_extents(file: File, mut extents: Vec<MappedExtent>) -> Self {
        extents.sort_by_key(|e| e.logical_start);
        let total_len = extents
            .iter()
            .map(|e| e.logical_start.saturating_add(e.len))
            .max()
            .unwrap_or(0);
        Self {
            file,
            extents,
            total_len,
        }
    }

    fn read_exact_at(&self, mut offset: u64, mut buf: &mut [u8]) -> Result<()> {
        while !buf.is_empty() {
            if offset >= self.total_len {
                bail!("read past end of guest volume (offset {offset}, len {})", self.total_len);
            }
            let Some(ext) = self
                .extents
                .iter()
                .find(|e| offset >= e.logical_start && offset < e.logical_start.saturating_add(e.len))
            else {
                // Unmapped gap -> read zeros up to next extent or end of buffer.
                let next_start = self
                    .extents
                    .iter()
                    .filter(|e| e.logical_start > offset)
                    .map(|e| e.logical_start)
                    .min()
                    .unwrap_or(self.total_len);
                let chunk = ((next_start - offset).min(buf.len() as u64)) as usize;
                buf[..chunk].fill(0);
                offset += chunk as u64;
                buf = &mut buf[chunk..];
                continue;
            };
            let within = offset - ext.logical_start;
            let avail = ext.len - within;
            let want = (avail.min(buf.len() as u64)) as usize;
            let phys = ext.physical_start.checked_add(within).ok_or_else(|| {
                anyhow!("physical offset overflow in guest volume")
            })?;
            read_file_exact_at(&self.file, phys, &mut buf[..want])?;
            offset += want as u64;
            buf = &mut buf[want..];
        }
        Ok(())
    }

    fn write_exact_at(&self, mut offset: u64, mut buf: &[u8]) -> Result<()> {
        while !buf.is_empty() {
            if offset >= self.total_len {
                bail!(
                    "write past end of guest volume (offset {offset}, len {})",
                    self.total_len
                );
            }
            let Some(ext) = self.extents.iter().find(|e| {
                offset >= e.logical_start && offset < e.logical_start.saturating_add(e.len)
            }) else {
                bail!("cannot write to unmapped LVM gap at logical offset {offset}");
            };
            let within = offset - ext.logical_start;
            let avail = ext.len - within;
            let want = (avail.min(buf.len() as u64)) as usize;
            let phys = ext
                .physical_start
                .checked_add(within)
                .ok_or_else(|| anyhow!("physical offset overflow in guest volume write"))?;
            write_file_exact_at(&self.file, phys, &buf[..want])?;
            offset += want as u64;
            buf = &buf[want..];
        }
        Ok(())
    }

    fn sync(&self) -> Result<()> {
        self.file.sync_all()?;
        Ok(())
    }
}

fn read_file_exact_at(file: &File, mut offset: u64, mut buf: &mut [u8]) -> Result<()> {
    while !buf.is_empty() {
        match file.read_at(buf, offset) {
            Ok(0) => bail!("unexpected EOF reading guest disk at offset {offset}"),
            Ok(n) => {
                offset += n as u64;
                buf = &mut buf[n..];
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err.into()),
        }
    }
    Ok(())
}

fn write_file_exact_at(file: &File, mut offset: u64, mut buf: &[u8]) -> Result<()> {
    while !buf.is_empty() {
        match file.write_at(buf, offset) {
            Ok(0) => bail!("write_at returned 0 bytes at offset {offset}"),
            Ok(n) => {
                offset += n as u64;
                buf = &buf[n..];
            }
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(err.into()),
        }
    }
    Ok(())
}

fn le_u16(buf: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([buf[at], buf[at + 1]])
}

fn le_u32(buf: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([buf[at], buf[at + 1], buf[at + 2], buf[at + 3]])
}

fn le_u64(buf: &[u8], at: usize) -> u64 {
    u64::from_le_bytes([
        buf[at],
        buf[at + 1],
        buf[at + 2],
        buf[at + 3],
        buf[at + 4],
        buf[at + 5],
        buf[at + 6],
        buf[at + 7],
    ])
}

#[derive(Debug, Clone)]
struct Partition {
    offset: u64,
    len: u64,
}

fn scan_partitions(file: &File, disk_len: u64) -> Vec<Partition> {
    if disk_len < SECTOR {
        return Vec::new();
    }
    let mut mbr = [0u8; 512];
    if read_file_exact_at(file, 0, &mut mbr).is_err() {
        return Vec::new();
    }
    if mbr[510] != 0x55 || mbr[511] != 0xAA {
        return Vec::new();
    }

    let is_gpt = (0..4).any(|i| mbr[446 + i * 16 + 4] == 0xEE);
    if is_gpt {
        if let Some(parts) = scan_gpt(file, disk_len) {
            if !parts.is_empty() {
                return parts;
            }
        }
    }

    let mut parts = Vec::new();
    for i in 0..4 {
        let at = 446 + i * 16;
        let kind = mbr[at + 4];
        let start = u64::from(le_u32(&mbr, at + 8));
        let count = u64::from(le_u32(&mbr, at + 12));
        if kind == 0 || kind == 0xEE || count == 0 {
            continue;
        }
        if kind == 0x05 || kind == 0x0F {
            scan_ebr(file, disk_len, start, &mut parts);
        } else {
            let offset = start.saturating_mul(SECTOR);
            let len = count.saturating_mul(SECTOR);
            if offset < disk_len && len > 0 {
                parts.push(Partition {
                    offset,
                    len: len.min(disk_len - offset),
                });
            }
        }
    }
    parts
}

fn scan_ebr(file: &File, disk_len: u64, base_lba: u64, out: &mut Vec<Partition>) {
    let mut current_lba = base_lba;
    for _ in 0..64 {
        let off = current_lba.saturating_mul(SECTOR);
        if off + SECTOR > disk_len {
            break;
        }
        let mut ebr = [0u8; 512];
        if read_file_exact_at(file, off, &mut ebr).is_err() {
            break;
        }
        if ebr[510] != 0x55 || ebr[511] != 0xAA {
            break;
        }
        let kind0 = ebr[446 + 4];
        let start0 = u64::from(le_u32(&ebr, 446 + 8));
        let count0 = u64::from(le_u32(&ebr, 446 + 12));
        if kind0 != 0 && count0 > 0 {
            let p_off = current_lba.saturating_add(start0).saturating_mul(SECTOR);
            let p_len = count0.saturating_mul(SECTOR);
            if p_off < disk_len {
                out.push(Partition {
                    offset: p_off,
                    len: p_len.min(disk_len - p_off),
                });
            }
        }
        let kind1 = ebr[446 + 16 + 4];
        let start1 = u64::from(le_u32(&ebr, 446 + 16 + 8));
        if kind1 == 0 || start1 == 0 {
            break;
        }
        current_lba = base_lba.saturating_add(start1);
    }
}

fn scan_gpt(file: &File, disk_len: u64) -> Option<Vec<Partition>> {
    if disk_len < 2 * SECTOR {
        return None;
    }
    let mut hdr = [0u8; 512];
    read_file_exact_at(file, SECTOR, &mut hdr).ok()?;
    if &hdr[0..8] != b"EFI PART" {
        return None;
    }
    let entry_lba = le_u64(&hdr, 72);
    let count = le_u32(&hdr, 80) as usize;
    let entry_size = le_u32(&hdr, 84) as usize;
    if !(1..=1024).contains(&count) || !(128..=4096).contains(&entry_size) {
        return None;
    }
    let table_off = entry_lba.checked_mul(SECTOR)?;
    let table_len = (count as u64).checked_mul(entry_size as u64)?;
    if table_off.checked_add(table_len)? > disk_len {
        return None;
    }
    let mut table = vec![0u8; table_len as usize];
    read_file_exact_at(file, table_off, &mut table).ok()?;
    let mut parts = Vec::new();
    for i in 0..count {
        let entry = &table[i * entry_size..(i + 1) * entry_size];
        if entry[0..16].iter().all(|&b| b == 0) {
            continue;
        }
        let first_lba = le_u64(entry, 32);
        let last_lba = le_u64(entry, 40);
        if last_lba < first_lba {
            continue;
        }
        let offset = first_lba.saturating_mul(SECTOR);
        let len = (last_lba - first_lba).saturating_add(1).saturating_mul(SECTOR);
        if offset < disk_len && len > 0 {
            parts.push(Partition {
                offset,
                len: len.min(disk_len - offset),
            });
        }
    }
    Some(parts)
}

// MARK: - LVM2 Parser

struct LvmVolume {
    name: String,
    extents: Vec<MappedExtent>,
}

fn try_parse_lvm2_partition(file: &File, part: &Partition) -> Option<Vec<LvmVolume>> {
    // Check sectors 0..4 for LABELONE + "LVM2 001"
    let mut label_sec = [0u8; 512];
    let mut label_off = None;
    for s in 0..4u64 {
        let off = part.offset.checked_add(s * SECTOR)?;
        if off + SECTOR > part.offset + part.len {
            break;
        }
        if read_file_exact_at(file, off, &mut label_sec).is_err() {
            continue;
        }
        if &label_sec[0..8] == b"LABELONE" && &label_sec[24..32] == b"LVM2 001" {
            label_off = Some(off);
            break;
        }
    }
    let label_off = label_off?;
    // LVM2 label_header:
    //   0..8   id ("LABELONE")
    //   8..16  sector_xl (u64)
    //   16..20 crc_xl (u32)
    //   20..24 offset_xl (u32, byte offset from label_header to pv_header, typically 32)
    //   24..32 type ("LVM2 001")
    let pv_hdr_rel = u64::from(le_u32(&label_sec, 20));
    if !(32..=4096).contains(&pv_hdr_rel) {
        return None;
    }

    let mut pv_hdr = [0u8; 512];
    read_file_exact_at(file, label_off.checked_add(pv_hdr_rel)?, &mut pv_hdr).ok()?;

    // Skip pv_uuid (32 bytes) + device_size (8 bytes) = 40 bytes.
    let mut pos = 40usize;
    // Skip data area descriptors until (0, 0)
    while pos + 16 <= pv_hdr.len() {
        let off = le_u64(&pv_hdr, pos);
        let sz = le_u64(&pv_hdr, pos + 8);
        pos += 16;
        if off == 0 && sz == 0 {
            break;
        }
    }
    // Read metadata area (MDA) descriptors until (0, 0)
    let mut mdas = Vec::new();
    while pos + 16 <= pv_hdr.len() {
        let off = le_u64(&pv_hdr, pos);
        let sz = le_u64(&pv_hdr, pos + 8);
        pos += 16;
        if off == 0 && sz == 0 {
            break;
        }
        if off > 0 && sz >= 1024 {
            mdas.push((off, sz));
        }
    }

    for (mda_off, mda_size) in mdas {
        if mda_off.saturating_add(512) > part.len {
            continue;
        }
        let mut mda_hdr = [0u8; 512];
        if read_file_exact_at(file, part.offset + mda_off, &mut mda_hdr).is_err() {
            continue;
        }
        if &mda_hdr[4..20] != b" LVM2 x[5A%r0N*>" {
            continue;
        }
        let total_size = le_u64(&mda_hdr, 32).max(mda_size);
        if total_size <= 512 || mda_off.saturating_add(total_size) > part.len {
            continue;
        }
        // raw_locns start at offset 40, each 24 bytes: offset(u64), size(u64), checksum(u32), flags(u32)
        let mut rpos = 40usize;
        while rpos + 24 <= 512 {
            let loc_off = le_u64(&mda_hdr, rpos);
            let loc_size = le_u64(&mda_hdr, rpos + 8);
            let loc_flags = le_u32(&mda_hdr, rpos + 20);
            rpos += 24;
            if loc_off == 0 {
                break;
            }
            if (loc_flags & 1) != 0 || loc_size == 0 || loc_size > 16 * 1024 * 1024 {
                continue;
            }
            let text = read_lvm_circular_metadata(file, part.offset + mda_off, total_size, loc_off, loc_size)?;
            let vols = parse_lvm2_metadata_text(&text, part.offset);
            if !vols.is_empty() {
                return Some(vols);
            }
        }
    }
    None
}

fn read_lvm_circular_metadata(
    file: &File,
    mda_abs_start: u64,
    mda_total_size: u64,
    loc_off: u64,
    loc_size: u64,
) -> Option<String> {
    if loc_off < 512 || loc_off >= mda_total_size {
        return None;
    }
    let mut out = vec![0u8; loc_size as usize];
    let first_part = (mda_total_size - loc_off).min(loc_size) as usize;
    read_file_exact_at(file, mda_abs_start + loc_off, &mut out[..first_part]).ok()?;
    if first_part < out.len() {
        let rest = out.len() - first_part;
        if 512 + (rest as u64) > mda_total_size {
            return None;
        }
        read_file_exact_at(file, mda_abs_start + 512, &mut out[first_part..]).ok()?;
    }
    let end = out.iter().position(|&b| b == 0).unwrap_or(out.len());
    Some(String::from_utf8_lossy(&out[..end]).into_owned())
}

#[derive(Debug)]
enum LvmValue {
    Int(u64),
    Str(String),
    List(Vec<LvmValue>),
    Block(HashMap<String, LvmValue>),
}

struct LvmLexer<'a> {
    bytes: &'a [u8],
    pos: usize,
    nesting: usize,
}

impl<'a> LvmLexer<'a> {
    fn new(s: &'a str) -> Self {
        Self {
            bytes: s.as_bytes(),
            pos: 0,
            nesting: 0,
        }
    }

    fn skip_ws_and_comments(&mut self) {
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b.is_ascii_whitespace() {
                self.pos += 1;
            } else if b == b'#' {
                while self.pos < self.bytes.len() && self.bytes[self.pos] != b'\n' {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws_and_comments();
        self.bytes.get(self.pos).copied()
    }

    fn parse_ident(&mut self) -> Option<String> {
        self.skip_ws_and_comments();
        let start = self.pos;
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'+') {
                self.pos += 1;
            } else {
                break;
            }
        }
        if self.pos == start {
            None
        } else {
            Some(String::from_utf8_lossy(&self.bytes[start..self.pos]).into_owned())
        }
    }

    fn parse_string(&mut self) -> Option<String> {
        self.skip_ws_and_comments();
        if self.bytes.get(self.pos) != Some(&b'"') {
            return None;
        }
        self.pos += 1;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            self.pos += 1;
            if b == b'"' {
                return Some(out);
            }
            if b == b'\\' && self.pos < self.bytes.len() {
                out.push(self.bytes[self.pos] as char);
                self.pos += 1;
            } else {
                out.push(b as char);
            }
        }
        Some(out)
    }

    fn parse_value(&mut self) -> Option<LvmValue> {
        match self.peek()? {
            b'"' => self.parse_string().map(LvmValue::Str),
            b'[' => {
                if self.nesting >= MAX_LVM_NESTING {
                    return None;
                }
                self.nesting += 1;
                self.pos += 1;
                let mut items = Vec::new();
                loop {
                    match self.peek() {
                        Some(b']') => {
                            self.pos += 1;
                            break;
                        }
                        Some(b',') => {
                            self.pos += 1;
                        }
                        Some(_) => {
                            if let Some(v) = self.parse_value() {
                                items.push(v);
                            } else {
                                break;
                            }
                        }
                        None => break,
                    }
                }
                self.nesting -= 1;
                Some(LvmValue::List(items))
            }
            b'{' => self.parse_block().map(LvmValue::Block),
            _ => {
                let tok = self.parse_ident()?;
                if let Ok(n) = tok.parse::<u64>() {
                    Some(LvmValue::Int(n))
                } else {
                    Some(LvmValue::Str(tok))
                }
            }
        }
    }

    fn parse_block(&mut self) -> Option<HashMap<String, LvmValue>> {
        self.skip_ws_and_comments();
        if self.bytes.get(self.pos) != Some(&b'{') || self.nesting >= MAX_LVM_NESTING {
            return None;
        }
        self.nesting += 1;
        self.pos += 1;
        let mut map = HashMap::new();
        loop {
            match self.peek() {
                None => break,
                Some(b'}') => {
                    self.pos += 1;
                    break;
                }
                Some(_) => {
                    let Some(key) = self.parse_ident() else {
                        self.pos += 1;
                        continue;
                    };
                    match self.peek() {
                        Some(b'=') => {
                            self.pos += 1;
                            if let Some(v) = self.parse_value() {
                                map.insert(key, v);
                            }
                        }
                        Some(b'{') => {
                            if let Some(b) = self.parse_block() {
                                map.insert(key, LvmValue::Block(b));
                            }
                        }
                        _ => {}
                    }
                }
            }
        }
        self.nesting -= 1;
        Some(map)
    }

    fn parse_root(&mut self) -> HashMap<String, LvmValue> {
        let mut map = HashMap::new();
        while self.peek().is_some() {
            let Some(key) = self.parse_ident() else {
                self.pos += 1;
                continue;
            };
            match self.peek() {
                Some(b'=') => {
                    self.pos += 1;
                    if let Some(v) = self.parse_value() {
                        map.insert(key, v);
                    }
                }
                Some(b'{') => {
                    if let Some(b) = self.parse_block() {
                        map.insert(key, LvmValue::Block(b));
                    }
                }
                _ => {}
            }
        }
        map
    }
}

fn parse_lvm2_metadata_text(text: &str, part_offset: u64) -> Vec<LvmVolume> {
    let root = LvmLexer::new(text).parse_root();
    let mut volumes = Vec::new();
    for (_vg_name, val) in root {
        let LvmValue::Block(vg) = val else {
            continue;
        };
        let Some(LvmValue::Int(extent_size_sectors)) = vg.get("extent_size") else {
            continue;
        };
        let extent_bytes = extent_size_sectors.saturating_mul(SECTOR);
        if extent_bytes == 0 {
            continue;
        }
        let mut pv_starts: HashMap<String, u64> = HashMap::new();
        if let Some(LvmValue::Block(pvs)) = vg.get("physical_volumes") {
            for (pv_name, pv_val) in pvs {
                if let LvmValue::Block(pv_map) = pv_val {
                    if let Some(LvmValue::Int(pe_start)) = pv_map.get("pe_start") {
                        pv_starts.insert(pv_name.clone(), *pe_start);
                    }
                }
            }
        }
        let Some(LvmValue::Block(lvs)) = vg.get("logical_volumes") else {
            continue;
        };
        for (lv_name, lv_val) in lvs {
            let LvmValue::Block(lv_map) = lv_val else {
                continue;
            };
            let mut extents = Vec::new();
            for (seg_key, seg_val) in lv_map {
                if !seg_key.starts_with("segment") {
                    continue;
                }
                let LvmValue::Block(seg) = seg_val else {
                    continue;
                };
                let Some(LvmValue::Int(start_extent)) = seg.get("start_extent") else {
                    continue;
                };
                let Some(LvmValue::Int(extent_count)) = seg.get("extent_count") else {
                    continue;
                };
                let seg_type = match seg.get("type") {
                    Some(LvmValue::Str(s)) => s.as_str(),
                    _ => "",
                };
                let stripe_count = match seg.get("stripe_count") {
                    Some(LvmValue::Int(n)) => *n,
                    _ => 1,
                };
                if seg_type != "striped" || stripe_count != 1 {
                    continue;
                }
                let Some(LvmValue::List(stripes)) = seg.get("stripes") else {
                    continue;
                };
                if stripes.len() < 2 {
                    continue;
                }
                let pv_name = match &stripes[0] {
                    LvmValue::Str(s) => s,
                    _ => continue,
                };
                let pv_start_pe = match &stripes[1] {
                    LvmValue::Int(n) => *n,
                    _ => continue,
                };
                let Some(&pe_start_sectors) = pv_starts.get(pv_name) else {
                    continue;
                };
                let physical_start = part_offset
                    .saturating_add(pe_start_sectors.saturating_mul(SECTOR))
                    .saturating_add(pv_start_pe.saturating_mul(extent_bytes));
                extents.push(MappedExtent {
                    logical_start: start_extent.saturating_mul(extent_bytes),
                    physical_start,
                    len: extent_count.saturating_mul(extent_bytes),
                });
            }
            if !extents.is_empty() {
                volumes.push(LvmVolume {
                    name: lv_name.clone(),
                    extents,
                });
            }
        }
    }
    volumes
}

// MARK: - Ext4 Filesystem Reader

struct Superblock {
    block_size: u64,
    blocks_count: u64,
    first_data_block: u64,
    blocks_per_group: u32,
    clusters_per_group: u32,
    inodes_per_group: u32,
    first_ino: u32,
    inode_size: u16,
    want_extra_isize: u16,
    desc_size: u16,
    incompat_flags: u32,
    ro_compat_flags: u32,
    inodes_count: u32,
    csum_type: u8,
    csum_seed: u32,
    uuid: [u8; 16],
}

pub struct OfflineFs {
    vol: MappedVolume,
    sb: Superblock,
}

impl OfflineFs {
    /// Open a guest `disk.img` strictly read-only and locate the Debian root ext2/3/4 filesystem
    /// (handling GPT/MBR partitions, LVM2 logical volumes, and raw ext4 images).
    pub fn open(disk: &Path) -> Result<Self> {
        Self::open_with_mode(disk, false)
    }

    fn open_rw(disk: &Path) -> Result<Self> {
        Self::open_with_mode(disk, true)
    }

    fn open_with_mode(disk: &Path, writable: bool) -> Result<Self> {
        if !disk.is_file() {
            bail!("guest disk is missing: {}", disk.display());
        }
        let disk_len = disk.metadata()?.len();
        let file = OpenOptions::new()
            .read(true)
            .write(writable)
            .open(disk)?;

        let mut candidates: Vec<(String, MappedVolume)> = Vec::new();
        let partitions = scan_partitions(&file, disk_len);

        for (idx, part) in partitions.iter().enumerate() {
            if let Some(lvm_vols) = try_parse_lvm2_partition(&file, part) {
                for lv in lvm_vols {
                    if let Ok(dup) = file.try_clone() {
                        let vol = MappedVolume::from_extents(dup, lv.extents);
                        if has_ext4_superblock(&vol) {
                            candidates.push((lv.name, vol));
                        }
                    }
                }
            } else if let Ok(dup) = file.try_clone() {
                let vol = MappedVolume::single(dup, part.offset, part.len);
                if has_ext4_superblock(&vol) {
                    candidates.push((format!("part{}", idx + 1), vol));
                }
            }
        }

        // Also support raw unpartitioned ext4 images (e.g. unit tests or direct fs images).
        if candidates.is_empty() {
            let vol = MappedVolume::single(file, 0, disk_len);
            if has_ext4_superblock(&vol) {
                candidates.push(("raw".to_string(), vol));
            }
        }

        if candidates.is_empty() {
            bail!(
                "no readable ext2/3/4 Linux root filesystem found in {}",
                disk.display()
            );
        }

        // Score candidates: prefer an LV/partition that actually contains /etc or /home,
        // and prefer LV named "root", then largest volume size.
        let mut best: Option<(u8, u64, OfflineFs)> = None;
        for (name, vol) in candidates {
            let vol_len = vol.total_len;
            let Ok(fs) = Self::from_volume(vol) else {
                continue;
            };
            let mut score = 0u8;
            if fs.lstat("/etc").is_ok() || fs.lstat("/home").is_ok() {
                score += 4;
            }
            if name.eq_ignore_ascii_case("root") {
                score += 2;
            }
            let replace = match &best {
                None => true,
                Some((best_score, best_len, _)) => {
                    score > *best_score || (score == *best_score && vol_len > *best_len)
                }
            };
            if replace {
                best = Some((score, vol_len, fs));
            }
        }

        best.map(|(_, _, fs)| fs).ok_or_else(|| {
            anyhow!(
                "could not mount any ext2/3/4 filesystem from {}",
                disk.display()
            )
        })
    }

    fn from_volume(vol: MappedVolume) -> Result<Self> {
        let mut sb_buf = [0u8; 1024];
        vol.read_exact_at(EXT4_SUPER_OFFSET, &mut sb_buf)?;
        let magic = le_u16(&sb_buf, 0x38);
        if magic != EXT4_SUPER_MAGIC {
            bail!("not an ext2/3/4 filesystem (magic 0x{magic:04x})");
        }
        let log_block_size = le_u32(&sb_buf, 0x18);
        if log_block_size > 6 {
            bail!("unsupported ext4 block size shift {log_block_size}");
        }
        let block_size = 1024u64 << log_block_size;
        let inodes_count = le_u32(&sb_buf, 0x00);
        let first_data_block = u64::from(le_u32(&sb_buf, 0x14));
        let blocks_per_group = le_u32(&sb_buf, 0x20);
        let clusters_per_group = le_u32(&sb_buf, 0x24);
        let inodes_per_group = le_u32(&sb_buf, 0x28);
        if inodes_per_group == 0 {
            bail!("invalid ext4 superblock: inodes_per_group is 0");
        }
        let rev_level = le_u32(&sb_buf, 0x4C);
        let first_ino = if rev_level >= 1 {
            le_u32(&sb_buf, 0x54).max(11)
        } else {
            11
        };
        let inode_size = if rev_level >= 1 {
            le_u16(&sb_buf, 0x58).max(128)
        } else {
            128
        };
        let incompat_flags = le_u32(&sb_buf, 0x60);
        let ro_compat_flags = le_u32(&sb_buf, 0x64);
        let is_64bit = (incompat_flags & EXT4_INCOMPAT_64BIT) != 0;
        let blocks_count = u64::from(le_u32(&sb_buf, 0x04))
            | if is_64bit {
                u64::from(le_u32(&sb_buf, 0x150)) << 32
            } else {
                0
            };
        let want_extra_isize = le_u16(&sb_buf, 0x15C);
        let raw_desc_size = le_u16(&sb_buf, 0xFE);
        let desc_size = if is_64bit && raw_desc_size >= 64 {
            raw_desc_size
        } else {
            32
        };
        let mut uuid = [0u8; 16];
        uuid.copy_from_slice(&sb_buf[0x68..0x78]);
        let csum_type = sb_buf[0x175];
        let csum_seed = if (incompat_flags & EXT4_INCOMPAT_CSUM_SEED) != 0 {
            le_u32(&sb_buf, 0x270)
        } else {
            crc32c_update(0xFFFF_FFFF, &uuid)
        };

        Ok(Self {
            vol,
            sb: Superblock {
                block_size,
                blocks_count,
                first_data_block,
                blocks_per_group,
                clusters_per_group,
                inodes_per_group,
                first_ino,
                inode_size,
                want_extra_isize,
                desc_size,
                incompat_flags,
                ro_compat_flags,
                inodes_count,
                csum_type,
                csum_seed,
                uuid,
            },
        })
    }

    pub fn read_inode(&self, ino: u32) -> Result<InodeMeta> {
        if ino == 0 || ino > self.sb.inodes_count {
            bail!("invalid inode number {ino}");
        }
        let group = u64::from((ino - 1) / self.sb.inodes_per_group);
        let index = u64::from((ino - 1) % self.sb.inodes_per_group);

        let gdt_offset = if self.sb.block_size == 1024 {
            2048
        } else {
            self.sb.block_size
        };
        let desc_off = gdt_offset + group * u64::from(self.sb.desc_size);
        let mut desc = vec![0u8; usize::from(self.sb.desc_size)];
        self.vol.read_exact_at(desc_off, &mut desc)?;

        let mut inode_table_blk = u64::from(le_u32(&desc, 8));
        if self.sb.desc_size >= 64 && (self.sb.incompat_flags & EXT4_INCOMPAT_64BIT) != 0 {
            inode_table_blk |= u64::from(le_u32(&desc, 40)) << 32;
        }

        let inode_off = inode_table_blk
            .checked_mul(self.sb.block_size)
            .and_then(|b| b.checked_add(index * u64::from(self.sb.inode_size)))
            .ok_or_else(|| anyhow!("inode offset overflow for inode {ino}"))?;
        let mut raw = vec![0u8; usize::from(self.sb.inode_size)];
        self.vol.read_exact_at(inode_off, &mut raw)?;

        let raw_mode = le_u16(&raw, 0x00);
        let kind = match raw_mode & S_IFMT {
            S_IFREG => EntryKind::File,
            S_IFDIR => EntryKind::Dir,
            S_IFLNK => EntryKind::Symlink,
            _ => EntryKind::Other,
        };
        let mode = u32::from(raw_mode & 0o7777);
        let size_lo = u64::from(le_u32(&raw, 0x04));
        let size = if kind == EntryKind::File {
            size_lo | (u64::from(le_u32(&raw, 0x6C)) << 32)
        } else {
            size_lo
        };

        let mut mtime_sec = i64::from(le_u32(&raw, 0x10) as i32);
        let mut mtime_extra_ns = 0i64;
        if raw.len() >= 0x90 {
            let extra_isize = le_u16(&raw, 0x80) as usize;
            if extra_isize >= 0x10 {
                let extra = le_u32(&raw, 0x8C);
                // Lower 2 bits extend seconds (unsigned epoch extension); upper 30 bits are nanoseconds.
                let epoch_ext = i64::from(extra & 0x3);
                if epoch_ext != 0 {
                    mtime_sec = i64::from(le_u32(&raw, 0x10)) + (epoch_ext << 32);
                }
                mtime_extra_ns = i64::from(extra >> 2).min(999_999_999);
            }
        }
        let mtime_ns = mtime_sec
            .saturating_mul(1_000_000_000)
            .saturating_add(mtime_extra_ns);

        let blocks_lo = le_u32(&raw, 0x1C);
        let flags = le_u32(&raw, 0x20);
        let mut block_data = [0u8; 60];
        block_data.copy_from_slice(&raw[0x28..0x64]);

        Ok(InodeMeta {
            ino,
            kind,
            mode,
            size,
            mtime_ns,
            flags,
            blocks_lo,
            block_data,
        })
    }

    /// Resolve `path` without following a final symlink (`lstat`). Intermediate symlinks are followed.
    pub fn lstat(&self, path: &str) -> Result<InodeMeta> {
        self.resolve_path(path, false, 0)
    }

    /// Resolve `path`, following a final symlink (`stat`).
    pub fn stat(&self, path: &str) -> Result<InodeMeta> {
        self.resolve_path(path, true, 0)
    }

    fn resolve_path(&self, path: &str, follow_final: bool, depth: usize) -> Result<InodeMeta> {
        if depth > MAX_SYMLINK_DEPTH {
            bail!("too many symlink levels resolving '{path}'");
        }
        let comps: Vec<&str> = path
            .split('/')
            .filter(|c| !c.is_empty() && *c != ".")
            .collect();
        let mut current = self.read_inode(EXT4_ROOT_INO)?;
        // Inodes of the directories above `current`, so `..` pops back without re-resolving.
        let mut parents: Vec<InodeMeta> = Vec::new();
        let mut resolved: Vec<&str> = Vec::new();

        for (idx, &comp) in comps.iter().enumerate() {
            if comp == ".." {
                if let Some(parent) = parents.pop() {
                    current = parent;
                    resolved.pop();
                }
                continue;
            }
            if current.kind != EntryKind::Dir {
                bail!("not a directory while resolving '{path}'");
            }
            let entry = self
                .find_dir_entry(&current, comp)?
                .ok_or_else(|| anyhow!("no such file or directory: '{path}'"))?;
            let next = self.read_inode(entry.ino)?;
            let rest = comps.get(idx + 1..).unwrap_or_default();
            if next.kind == EntryKind::Symlink && (!rest.is_empty() || follow_final) {
                let target = self.read_symlink(&next)?;
                let base: &[&str] = if target.starts_with('/') { &[] } else { &resolved };
                let next_path = format!("/{}/{target}/{}", base.join("/"), rest.join("/"));
                return self.resolve_path(&next_path, follow_final, depth + 1);
            }
            resolved.push(comp);
            parents.push(std::mem::replace(&mut current, next));
        }
        Ok(current)
    }

    pub fn read_symlink(&self, inode: &InodeMeta) -> Result<String> {
        if inode.kind != EntryKind::Symlink {
            bail!("inode {} is not a symlink", inode.ino);
        }
        if inode.size <= 60 && inode.blocks_lo == 0 && (inode.flags & EXT4_EXTENTS_FL) == 0 {
            let len = inode.size as usize;
            return Ok(String::from_utf8_lossy(&inode.block_data[..len]).into_owned());
        }
        let bytes = self.read_all(inode)?;
        Ok(String::from_utf8_lossy(&bytes).into_owned())
    }

    pub fn read_dir(&self, inode: &InodeMeta) -> Result<Vec<DirEntry>> {
        if inode.kind != EntryKind::Dir {
            bail!("inode {} is not a directory", inode.ino);
        }
        let mut entries = Vec::new();
        let bs = self.sb.block_size as usize;
        let num_blocks = inode.size.div_ceil(self.sb.block_size);
        let mut block = vec![0u8; bs];

        for lblk in 0..num_blocks {
            if !self.read_inode_block(inode, lblk, &mut block)? {
                continue;
            }
            let mut off = 0usize;
            while off + 8 <= bs {
                let child_ino = le_u32(&block, off);
                let rec_len = usize::from(le_u16(&block, off + 4));
                if rec_len < 8 || off + rec_len > bs {
                    break;
                }
                let name_len = if (self.sb.incompat_flags & EXT4_INCOMPAT_FILETYPE) != 0 {
                    usize::from(block[off + 6])
                } else {
                    usize::from(le_u16(&block, off + 6))
                };
                if child_ino != 0 && off + 8 + name_len <= off + rec_len {
                    let name = String::from_utf8_lossy(&block[off + 8..off + 8 + name_len])
                        .into_owned();
                    if name != "." && name != ".." && !name.is_empty() {
                        entries.push(DirEntry {
                            name,
                            ino: child_ino,
                        });
                    }
                }
                off += rec_len;
            }
        }
        Ok(entries)
    }

    fn find_dir_entry(&self, dir: &InodeMeta, want: &str) -> Result<Option<DirEntry>> {
        let entries = self.read_dir(dir)?;
        Ok(entries.into_iter().find(|e| e.name == want))
    }

    /// Read up to `max_len` bytes from the beginning of an inode.
    pub fn read_prefix(&self, inode: &InodeMeta, max_len: usize) -> Result<Vec<u8>> {
        self.read_range(inode, 0, max_len as u64)
    }

    pub fn read_all(&self, inode: &InodeMeta) -> Result<Vec<u8>> {
        if inode.size > MAX_BUFFERED_FILE {
            bail!("file too large to buffer in memory ({} bytes)", inode.size);
        }
        self.read_range(inode, 0, inode.size)
    }

    /// Read up to `max_len` bytes of an inode starting at byte `start` (empty past the end).
    pub fn read_range(&self, inode: &InodeMeta, start: u64, max_len: u64) -> Result<Vec<u8>> {
        let want = inode.size.saturating_sub(start).min(max_len);
        let mut out = Vec::with_capacity(want.min(MAX_BUFFERED_FILE) as usize);
        let reader = Ext4FileReader {
            fs: self,
            inode,
            pos: start,
            cached_lblk: u64::MAX,
            block_buf: vec![0u8; self.sb.block_size as usize],
        };
        reader.take(want).read_to_end(&mut out)?;
        Ok(out)
    }

    /// Read logical block `lblk` of `inode` into `buf` (length == `block_size`).
    /// Returns `Ok(true)` if the block was backed by physical storage, or `Ok(false)` for a sparse/unwritten hole (still zero-filled).
    fn read_inode_block(&self, inode: &InodeMeta, lblk: u64, buf: &mut [u8]) -> Result<bool> {
        if (inode.flags & EXT4_INLINE_DATA_FL) != 0 {
            if lblk == 0 {
                buf.fill(0);
                let copy = (inode.size.min(60) as usize).min(buf.len());
                buf[..copy].copy_from_slice(&inode.block_data[..copy]);
                return Ok(true);
            }
            buf.fill(0);
            return Ok(false);
        }

        let phys = if (inode.flags & EXT4_EXTENTS_FL) != 0 {
            self.map_extent_block(&inode.block_data, lblk, MAX_EXTENT_DEPTH)?
        } else {
            self.map_indirect_block(inode, lblk)?
        };

        match phys {
            Some(pblk) => {
                let off = pblk
                    .checked_mul(self.sb.block_size)
                    .ok_or_else(|| anyhow!("physical block overflow"))?;
                self.vol.read_exact_at(off, buf)?;
                Ok(true)
            }
            None => {
                buf.fill(0);
                Ok(false)
            }
        }
    }

    /// Map `lblk` through an extent tree node whose depth must not exceed `max_depth`
    /// (each level down must be strictly shallower, so corrupt self-referencing trees terminate).
    fn map_extent_block(&self, node: &[u8], lblk: u64, max_depth: u16) -> Result<Option<u64>> {
        if node.len() < 12 {
            bail!("truncated ext4 extent header");
        }
        let magic = le_u16(node, 0);
        if magic != EXT4_EXTENT_MAGIC {
            bail!("invalid ext4 extent magic 0x{magic:04x}");
        }
        let entries = usize::from(le_u16(node, 2));
        let depth = le_u16(node, 6);
        if depth > max_depth {
            bail!("ext4 extent tree depth {depth} exceeds {max_depth}");
        }
        if 12 + entries * 12 > node.len() {
            bail!("ext4 extent entry count {entries} exceeds node size {}", node.len());
        }

        if depth == 0 {
            for i in 0..entries {
                let off = 12 + i * 12;
                let ee_block = u64::from(le_u32(node, off));
                let raw_len = le_u16(node, off + 4);
                let unwritten = raw_len > 32768;
                let ee_len = u64::from(if unwritten { raw_len - 32768 } else { raw_len });
                if lblk >= ee_block && lblk < ee_block + ee_len {
                    if unwritten {
                        return Ok(None);
                    }
                    let start_hi = u64::from(le_u16(node, off + 6));
                    let start_lo = u64::from(le_u32(node, off + 8));
                    let start = (start_hi << 32) | start_lo;
                    return Ok(Some(start + (lblk - ee_block)));
                }
            }
            return Ok(None);
        }

        // Internal index node: find the last index entry with ei_block <= lblk.
        let mut chosen: Option<u64> = None;
        for i in 0..entries {
            let off = 12 + i * 12;
            let ei_block = u64::from(le_u32(node, off));
            if ei_block <= lblk {
                let leaf_lo = u64::from(le_u32(node, off + 4));
                let leaf_hi = u64::from(le_u16(node, off + 8));
                chosen = Some((leaf_hi << 32) | leaf_lo);
            } else {
                break;
            }
        }
        let Some(child_blk) = chosen else {
            return Ok(None);
        };
        let child_off = child_blk
            .checked_mul(self.sb.block_size)
            .ok_or_else(|| anyhow!("extent index block overflow"))?;
        let mut child_buf = vec![0u8; self.sb.block_size as usize];
        self.vol.read_exact_at(child_off, &mut child_buf)?;
        self.map_extent_block(&child_buf, lblk, depth - 1)
    }

    fn map_indirect_block(&self, inode: &InodeMeta, lblk: u64) -> Result<Option<u64>> {
        let ptrs_per_block = self.sb.block_size / 4;
        if lblk < 12 {
            let p = le_u32(&inode.block_data, (lblk as usize) * 4);
            return Ok((p != 0).then_some(u64::from(p)));
        }
        let mut rem = lblk - 12;
        if rem < ptrs_per_block {
            let ind = le_u32(&inode.block_data, 12 * 4);
            if ind == 0 {
                return Ok(None);
            }
            return self.read_u32_ptr(u64::from(ind), rem);
        }
        rem -= ptrs_per_block;
        let sq = ptrs_per_block * ptrs_per_block;
        if rem < sq {
            let dind = le_u32(&inode.block_data, 13 * 4);
            if dind == 0 {
                return Ok(None);
            }
            let Some(ind) = self.read_u32_ptr(u64::from(dind), rem / ptrs_per_block)? else {
                return Ok(None);
            };
            return self.read_u32_ptr(ind, rem % ptrs_per_block);
        }
        rem -= sq;
        if rem / sq >= ptrs_per_block {
            return Ok(None);
        }
        let tind = le_u32(&inode.block_data, 14 * 4);
        if tind == 0 {
            return Ok(None);
        }
        let Some(dind) = self.read_u32_ptr(u64::from(tind), rem / sq)? else {
            return Ok(None);
        };
        let sub = rem % sq;
        let Some(ind) = self.read_u32_ptr(dind, sub / ptrs_per_block)? else {
            return Ok(None);
        };
        self.read_u32_ptr(ind, sub % ptrs_per_block)
    }

    fn read_u32_ptr(&self, block_num: u64, index: u64) -> Result<Option<u64>> {
        let off = block_num
            .checked_mul(self.sb.block_size)
            .and_then(|b| b.checked_add(index * 4))
            .ok_or_else(|| anyhow!("indirect block offset overflow"))?;
        let mut raw = [0u8; 4];
        self.vol.read_exact_at(off, &mut raw)?;
        let val = u32::from_le_bytes(raw);
        Ok((val != 0).then_some(u64::from(val)))
    }
}

struct Ext4FileReader<'a> {
    fs: &'a OfflineFs,
    inode: &'a InodeMeta,
    pos: u64,
    cached_lblk: u64,
    block_buf: Vec<u8>,
}

impl<'a> Read for Ext4FileReader<'a> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        if self.pos >= self.inode.size || out.is_empty() {
            return Ok(0);
        }
        let bs = self.fs.sb.block_size;
        let lblk = self.pos / bs;
        let within = (self.pos % bs) as usize;
        if lblk != self.cached_lblk {
            self.fs
                .read_inode_block(self.inode, lblk, &mut self.block_buf)
                .map_err(|err| io::Error::other(err.to_string()))?;
            self.cached_lblk = lblk;
        }
        let remaining_in_file = self.inode.size - self.pos;
        let remaining_in_block = (bs as usize) - within;
        let n = out
            .len()
            .min(remaining_in_block)
            .min(remaining_in_file as usize);
        out[..n].copy_from_slice(&self.block_buf[within..within + n]);
        self.pos += n as u64;
        Ok(n)
    }
}

fn has_ext4_superblock(vol: &MappedVolume) -> bool {
    if vol.total_len < EXT4_SUPER_OFFSET + 1024 {
        return false;
    }
    let mut sb = [0u8; 1024];
    if vol.read_exact_at(EXT4_SUPER_OFFSET, &mut sb).is_err() {
        return false;
    }
    le_u16(&sb, 0x38) == EXT4_SUPER_MAGIC
}

/// Castagnoli CRC32C (`0x82F63B78`) matching Linux `crc32c_le(seed, data)` (no final XOR).
fn crc32c_update(mut crc: u32, data: &[u8]) -> u32 {
    for &b in data {
        crc ^= u32::from(b);
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0x82F6_3B78 & mask);
        }
    }
    crc
}

/// Legacy ext4 `GDT_CSUM` CRC16 (`0xA001` reflected) used when `RO_COMPAT_GDT_CSUM` is set without `METADATA_CSUM`.
fn crc16_update(mut crc: u16, data: &[u8]) -> u16 {
    for &b in data {
        crc ^= u16::from(b);
        for _ in 0..8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0xA001;
            } else {
                crc >>= 1;
            }
        }
    }
    crc
}

fn put_u16(buf: &mut [u8], at: usize, val: u16) {
    buf[at..at + 2].copy_from_slice(&val.to_le_bytes());
}

fn put_u32(buf: &mut [u8], at: usize, val: u32) {
    buf[at..at + 4].copy_from_slice(&val.to_le_bytes());
}

fn now_unix_u32() -> u32 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs().min(u64::from(u32::MAX)) as u32)
        .unwrap_or(1_735_000_000)
}

fn has_all_key_lines(existing_bytes: &[u8], want_keys: &[&str]) -> bool {
    let Ok(existing) = std::str::from_utf8(existing_bytes) else {
        return false;
    };
    want_keys
        .iter()
        .all(|want| existing.lines().any(|line| line.trim() == *want))
}

/// Offline pre-boot patcher: inspect `/home/debian/.ssh/authorized_keys` directly inside `disk.img`
/// (GPT/MBR + LVM2 + ext4) while the VM is stopped and append any missing `keys` lines without
/// removing existing user keys.
///
/// Returns `Ok(true)` if `disk.img` was modified, or `Ok(false)` if all keys were already present.
pub fn ensure_authorized_keys(disk: &Path, keys: &[String]) -> Result<bool> {
    let clean_keys: Vec<&str> = keys
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty() && !s.contains('\n') && !s.contains('\r'))
        .collect();
    if clean_keys.is_empty() {
        return Ok(false);
    }

    let user_home = format!("/home/{}", crate::preseed::USER);
    let ssh_dir_path = format!("{user_home}/.ssh");
    let ak_path = format!("{ssh_dir_path}/authorized_keys");

    // Fast read-only pre-check: 99.9% of boots already have the host key + strict modes and touch 0 bytes.
    {
        let ro = OfflineFs::open(disk)?;
        let home_ok = ro
            .lstat(&user_home)
            .is_ok_and(|m| m.kind == EntryKind::Dir && (m.mode & 0o022) == 0);
        let dir_ok = ro
            .lstat(&ssh_dir_path)
            .is_ok_and(|m| m.kind == EntryKind::Dir && m.mode == 0o700);
        if home_ok && dir_ok {
            if let Ok(ak_meta) = ro.lstat(&ak_path) {
                if ak_meta.kind == EntryKind::File && ak_meta.mode == 0o600 {
                    if let Ok(bytes) = ro.read_all(&ak_meta) {
                        if has_all_key_lines(&bytes, &clean_keys) {
                            return Ok(false);
                        }
                    }
                }
            }
        }
    }

    let fs = OfflineFs::open_rw(disk)?;
    fs.validate_writable()?;

    let home_meta = fs.lstat(&user_home)?;
    if home_meta.kind != EntryKind::Dir {
        bail!("{user_home} is not a directory");
    }
    let mut home_raw = fs.read_raw_inode(home_meta.ino)?;
    let owner_uid = u32::from(le_u16(&home_raw, 0x02)) | (u32::from(le_u16(&home_raw, 0x78)) << 16);
    let owner_gid = u32::from(le_u16(&home_raw, 0x18)) | (u32::from(le_u16(&home_raw, 0x7A)) << 16);
    let now = now_unix_u32();
    let preferred_group = (home_meta.ino - 1) / fs.sb.inodes_per_group;
    let mut modified = false;

    // Ensure `/home/debian` is not group/world-writable (`sshd` `StrictModes`).
    let home_mode = le_u16(&home_raw, 0x00);
    if (home_mode & 0o022) != 0 {
        put_u16(&mut home_raw, 0x00, home_mode & !0o022);
        put_u32(&mut home_raw, 0x0C, now);
        fs.write_raw_inode(home_meta.ino, &mut home_raw)?;
        modified = true;
    }

    // 1. Ensure `/home/debian/.ssh` exists as a `0700` directory owned by `debian:debian`.
    let ssh_dir_ino = match fs.find_dir_entry(&home_meta, ".ssh")? {
        Some(entry) => {
            let meta = fs.read_inode(entry.ino)?;
            if meta.kind != EntryKind::Dir {
                bail!("{ssh_dir_path} exists but is not a directory");
            }
            let mut raw = fs.read_raw_inode(entry.ino)?;
            if fs.ensure_inode_owner_and_mode(&mut raw, S_IFDIR | 0o700, owner_uid, owner_gid, now) {
                fs.write_raw_inode(entry.ino, &mut raw)?;
                modified = true;
            }
            entry.ino
        }
        None => {
            let new_ino = fs.alloc_inode(preferred_group, true)?;
            let new_blk = fs.alloc_block(preferred_group)?;
            let gen = now ^ new_ino;
            let mut dir_raw = fs.make_fresh_inode(
                S_IFDIR | 0o700,
                owner_uid,
                owner_gid,
                fs.sb.block_size,
                2,
                &[(0, new_blk, 1)],
                gen,
                now,
            );
            fs.write_raw_inode(new_ino, &mut dir_raw)?;

            let mut dir_block = fs.format_empty_dir_block(new_ino, gen, home_meta.ino);
            fs.finalize_dir_block_csum(new_ino, gen, &mut dir_block);
            fs.vol
                .write_exact_at(new_blk * fs.sb.block_size, &dir_block)?;

            // Reload `home_raw` + `home_meta` in case group/bitmap allocation ran, insert `.ssh`,
            // and bump `/home/debian`'s link count for `.ssh/..`.
            let fresh_home = fs.read_inode(home_meta.ino)?;
            fs.insert_dir_entry(&fresh_home, ".ssh", new_ino, EXT4_FT_DIR, preferred_group, now)?;
            let mut parent_raw = fs.read_raw_inode(home_meta.ino)?;
            let links = le_u16(&parent_raw, 0x1A).saturating_add(1);
            put_u16(&mut parent_raw, 0x1A, links);
            put_u32(&mut parent_raw, 0x0C, now);
            put_u32(&mut parent_raw, 0x10, now);
            fs.write_raw_inode(home_meta.ino, &mut parent_raw)?;
            modified = true;
            new_ino
        }
    };

    // 2. Ensure `/home/debian/.ssh/authorized_keys` exists (`0600`, `debian:debian`) and contains all `clean_keys`.
    let ssh_dir_meta = fs.read_inode(ssh_dir_ino)?;
    match fs.find_dir_entry(&ssh_dir_meta, "authorized_keys")? {
        Some(entry) => {
            let ak_meta = fs.read_inode(entry.ino)?;
            if ak_meta.kind != EntryKind::File {
                bail!("{ak_path} exists but is not a regular file");
            }
            let existing = fs.read_all(&ak_meta)?;
            let need_append = !has_all_key_lines(&existing, &clean_keys);
            let mut raw = fs.read_raw_inode(entry.ino)?;
            let perm_changed =
                fs.ensure_inode_owner_and_mode(&mut raw, S_IFREG | 0o600, owner_uid, owner_gid, now);
            if need_append {
                let mut updated = existing;
                if !updated.is_empty() && !updated.ends_with(b"\n") {
                    updated.push(b'\n');
                }
                for key in &clean_keys {
                    if !has_all_key_lines(&updated, &[key]) {
                        updated.extend_from_slice(key.as_bytes());
                        updated.push(b'\n');
                    }
                }
                fs.write_extent_file_payload(entry.ino, &mut raw, &updated, preferred_group, now)?;
                modified = true;
            } else if perm_changed {
                fs.write_raw_inode(entry.ino, &mut raw)?;
                modified = true;
            }
        }
        None => {
            let mut payload = String::new();
            for key in &clean_keys {
                payload.push_str(key);
                payload.push('\n');
            }
            let bytes = payload.as_bytes();
            let bs = fs.sb.block_size as usize;
            let needed_blocks = bytes.len().div_ceil(bs).max(1);
            if needed_blocks > 4 {
                bail!("initial authorized_keys exceeds 4 ext4 blocks ({} bytes)", bytes.len());
            }
            let new_ino = fs.alloc_inode(preferred_group, false)?;
            let mut extents: Vec<(u32, u64, u16)> = Vec::new();
            for idx in 0..needed_blocks {
                let pblk = fs.alloc_block(preferred_group)?;
                let mut blk_buf = vec![0u8; bs];
                let start = idx * bs;
                if start < bytes.len() {
                    let end = (start + bs).min(bytes.len());
                    blk_buf[..end - start].copy_from_slice(&bytes[start..end]);
                }
                fs.vol.write_exact_at(pblk * fs.sb.block_size, &blk_buf)?;
                if let Some(last) = extents.last_mut() {
                    if last.1 + u64::from(last.2) == pblk && last.2 < 32767 {
                        last.2 += 1;
                        continue;
                    }
                }
                extents.push((idx as u32, pblk, 1));
            }
            let gen = now ^ new_ino;
            let mut file_raw = fs.make_fresh_inode(
                S_IFREG | 0o600,
                owner_uid,
                owner_gid,
                bytes.len() as u64,
                1,
                &extents,
                gen,
                now,
            );
            fs.write_raw_inode(new_ino, &mut file_raw)?;
            let fresh_ssh_dir = fs.read_inode(ssh_dir_ino)?;
            fs.insert_dir_entry(
                &fresh_ssh_dir,
                "authorized_keys",
                new_ino,
                EXT4_FT_REG_FILE,
                preferred_group,
                now,
            )?;
            modified = true;
        }
    }

    if modified {
        fs.touch_superblock_wtime(now)?;
        fs.vol.sync()?;
    }
    Ok(modified)
}

impl OfflineFs {
    fn has_metadata_csum(&self) -> bool {
        (self.sb.ro_compat_flags & EXT4_RO_COMPAT_METADATA_CSUM) != 0
    }

    fn has_gdt_csum(&self) -> bool {
        !self.has_metadata_csum() && (self.sb.ro_compat_flags & EXT4_RO_COMPAT_GDT_CSUM) != 0
    }

    fn is_64bit(&self) -> bool {
        (self.sb.incompat_flags & EXT4_INCOMPAT_64BIT) != 0
    }

    fn groups_count(&self) -> u32 {
        if self.sb.blocks_per_group == 0 {
            return 0;
        }
        self.sb
            .blocks_count
            .saturating_sub(self.sb.first_data_block)
            .div_ceil(u64::from(self.sb.blocks_per_group)) as u32
    }

    fn gdt_offset(&self) -> u64 {
        if self.sb.block_size == 1024 {
            2048
        } else {
            self.sb.block_size
        }
    }

    fn validate_writable(&self) -> Result<()> {
        if (self.sb.incompat_flags & EXT4_INCOMPAT_RECOVER) != 0 {
            bail!("ext4 filesystem needs journal recovery (unclean shutdown); skipping offline write");
        }
        if (self.sb.ro_compat_flags & EXT4_RO_COMPAT_ORPHAN_PRESENT) != 0 {
            bail!("ext4 filesystem has orphan inodes present; skipping offline write");
        }
        if (self.sb.ro_compat_flags & EXT4_RO_COMPAT_READONLY) != 0 {
            bail!("ext4 filesystem is marked read-only");
        }
        if (self.sb.ro_compat_flags & EXT4_RO_COMPAT_BIGALLOC) != 0
            || (self.sb.clusters_per_group != 0
                && self.sb.clusters_per_group != self.sb.blocks_per_group)
        {
            bail!("ext4 bigalloc volumes are not supported for offline writes");
        }
        if self.has_metadata_csum() && self.sb.csum_type != 1 {
            bail!("unsupported ext4 metadata checksum algorithm {}", self.sb.csum_type);
        }
        if self.sb.blocks_per_group == 0 || self.groups_count() == 0 {
            bail!("invalid ext4 block group geometry");
        }
        Ok(())
    }

    fn inode_seed(&self, ino: u32, generation: u32) -> u32 {
        let c = crc32c_update(self.sb.csum_seed, &ino.to_le_bytes());
        crc32c_update(c, &generation.to_le_bytes())
    }

    fn inode_disk_offset(&self, ino: u32) -> Result<u64> {
        if ino == 0 || ino > self.sb.inodes_count {
            bail!("invalid inode number {ino}");
        }
        let group = (ino - 1) / self.sb.inodes_per_group;
        let index = u64::from((ino - 1) % self.sb.inodes_per_group);
        let desc = self.read_group_desc(group)?;
        let mut inode_table_blk = u64::from(le_u32(&desc, 8));
        if self.sb.desc_size >= 64 && self.is_64bit() {
            inode_table_blk |= u64::from(le_u32(&desc, 40)) << 32;
        }
        inode_table_blk
            .checked_mul(self.sb.block_size)
            .and_then(|b| b.checked_add(index * u64::from(self.sb.inode_size)))
            .ok_or_else(|| anyhow!("inode offset overflow for inode {ino}"))
    }

    fn read_raw_inode(&self, ino: u32) -> Result<Vec<u8>> {
        let off = self.inode_disk_offset(ino)?;
        let mut raw = vec![0u8; usize::from(self.sb.inode_size)];
        self.vol.read_exact_at(off, &mut raw)?;
        Ok(raw)
    }

    fn write_raw_inode(&self, ino: u32, raw: &mut [u8]) -> Result<()> {
        if self.has_metadata_csum() {
            let gen = le_u32(raw, 0x64);
            let seed = self.inode_seed(ino, gen);
            put_u16(raw, 0x7C, 0);
            let has_hi = raw.len() > 128 && usize::from(le_u16(raw, 0x80)) >= 4;
            if has_hi {
                put_u16(raw, 0x82, 0);
            }
            let csum = crc32c_update(seed, raw);
            put_u16(raw, 0x7C, (csum & 0xFFFF) as u16);
            if has_hi {
                put_u16(raw, 0x82, (csum >> 16) as u16);
            }
        }
        let off = self.inode_disk_offset(ino)?;
        self.vol.write_exact_at(off, raw)
    }

    fn ensure_inode_owner_and_mode(
        &self,
        raw: &mut [u8],
        want_mode: u16,
        uid: u32,
        gid: u32,
        now: u32,
    ) -> bool {
        let cur_mode = le_u16(raw, 0x00);
        let cur_uid = u32::from(le_u16(raw, 0x02)) | (u32::from(le_u16(raw, 0x78)) << 16);
        let cur_gid = u32::from(le_u16(raw, 0x18)) | (u32::from(le_u16(raw, 0x7A)) << 16);
        if cur_mode == want_mode && cur_uid == uid && cur_gid == gid {
            return false;
        }
        put_u16(raw, 0x00, want_mode);
        put_u16(raw, 0x02, (uid & 0xFFFF) as u16);
        put_u16(raw, 0x78, (uid >> 16) as u16);
        put_u16(raw, 0x18, (gid & 0xFFFF) as u16);
        put_u16(raw, 0x7A, (gid >> 16) as u16);
        put_u32(raw, 0x0C, now);
        true
    }

    #[allow(clippy::too_many_arguments)]
    fn make_fresh_inode(
        &self,
        mode: u16,
        uid: u32,
        gid: u32,
        size: u64,
        links: u16,
        extents: &[(u32, u64, u16)],
        generation: u32,
        now: u32,
    ) -> Vec<u8> {
        let mut raw = vec![0u8; usize::from(self.sb.inode_size)];
        put_u16(&mut raw, 0x00, mode);
        put_u16(&mut raw, 0x02, (uid & 0xFFFF) as u16);
        put_u32(&mut raw, 0x04, (size & 0xFFFF_FFFF) as u32);
        put_u32(&mut raw, 0x08, now); // atime
        put_u32(&mut raw, 0x0C, now); // ctime
        put_u32(&mut raw, 0x10, now); // mtime
        put_u16(&mut raw, 0x18, (gid & 0xFFFF) as u16);
        put_u16(&mut raw, 0x1A, links);

        let total_fs_blocks: u64 = extents.iter().map(|(_, _, len)| u64::from(*len)).sum();
        let sectors = total_fs_blocks * (self.sb.block_size / SECTOR);
        put_u32(&mut raw, 0x1C, (sectors & 0xFFFF_FFFF) as u32);
        put_u16(&mut raw, 0x74, ((sectors >> 32) & 0xFFFF) as u16);
        put_u32(&mut raw, 0x20, EXT4_EXTENTS_FL);

        // Root extent header + up to 4 leaf extents in `i_block[0..60]`.
        let ib = &mut raw[0x28..0x64];
        put_u16(ib, 0, EXT4_EXTENT_MAGIC);
        put_u16(ib, 2, extents.len() as u16);
        put_u16(ib, 4, 4); // eh_max
        put_u16(ib, 6, 0); // eh_depth
        for (i, &(lblk, pblk, len)) in extents.iter().take(4).enumerate() {
            let off = 12 + i * 12;
            put_u32(ib, off, lblk);
            put_u16(ib, off + 4, len);
            put_u16(ib, off + 6, ((pblk >> 32) & 0xFFFF) as u16);
            put_u32(ib, off + 8, (pblk & 0xFFFF_FFFF) as u32);
        }

        put_u32(&mut raw, 0x64, generation);
        if (mode & S_IFMT) == S_IFREG {
            put_u32(&mut raw, 0x6C, (size >> 32) as u32);
        }
        put_u16(&mut raw, 0x78, (uid >> 16) as u16);
        put_u16(&mut raw, 0x7A, (gid >> 16) as u16);

        if raw.len() > 128 {
            let max_extra = (raw.len() - 128) as u16;
            let extra = self.sb.want_extra_isize.max(32).min(max_extra);
            put_u16(&mut raw, 0x80, extra);
            if usize::from(extra) >= 24 && raw.len() >= 0x94 {
                put_u32(&mut raw, 0x90, now); // crtime
            }
        }
        raw
    }

    fn read_group_desc(&self, group: u32) -> Result<Vec<u8>> {
        let off = self.gdt_offset() + u64::from(group) * u64::from(self.sb.desc_size);
        let mut desc = vec![0u8; usize::from(self.sb.desc_size)];
        self.vol.read_exact_at(off, &mut desc)?;
        Ok(desc)
    }

    fn write_group_desc(&self, group: u32, desc: &mut [u8]) -> Result<()> {
        if self.has_metadata_csum() {
            put_u16(desc, 0x1E, 0);
            let c = crc32c_update(self.sb.csum_seed, &group.to_le_bytes());
            let csum = (crc32c_update(c, desc) & 0xFFFF) as u16;
            put_u16(desc, 0x1E, csum);
        } else if self.has_gdt_csum() {
            let c = crc16_update(0xFFFF, &self.sb.uuid);
            let c = crc16_update(c, &group.to_le_bytes());
            let c = crc16_update(c, &desc[..0x1E]);
            let csum = if desc.len() > 0x20 {
                crc16_update(c, &desc[0x20..])
            } else {
                c
            };
            put_u16(desc, 0x1E, csum);
        }
        let off = self.gdt_offset() + u64::from(group) * u64::from(self.sb.desc_size);
        self.vol.write_exact_at(off, desc)
    }

    fn gd_u64(&self, desc: &[u8], lo_off: usize, hi_off: usize) -> u64 {
        let mut v = u64::from(le_u32(desc, lo_off));
        if self.sb.desc_size >= 64 && self.is_64bit() {
            v |= u64::from(le_u32(desc, hi_off)) << 32;
        }
        v
    }

    fn gd_u32(&self, desc: &[u8], lo_off: usize, hi_off: usize) -> u32 {
        let mut v = u32::from(le_u16(desc, lo_off));
        if self.sb.desc_size >= 64 && self.is_64bit() {
            v |= u32::from(le_u16(desc, hi_off)) << 16;
        }
        v
    }

    fn set_gd_u32(&self, desc: &mut [u8], lo_off: usize, hi_off: usize, val: u32) {
        put_u16(desc, lo_off, (val & 0xFFFF) as u16);
        if self.sb.desc_size >= 64 && self.is_64bit() {
            put_u16(desc, hi_off, (val >> 16) as u16);
        }
    }

    fn adjust_superblock_counts(&self, block_delta: i64, inode_delta: i32, now: u32) -> Result<()> {
        let mut sb_buf = [0u8; 1024];
        self.vol.read_exact_at(EXT4_SUPER_OFFSET, &mut sb_buf)?;
        if block_delta != 0 {
            let cur = u64::from(le_u32(&sb_buf, 0x0C))
                | if self.is_64bit() {
                    u64::from(le_u32(&sb_buf, 0x154)) << 32
                } else {
                    0
                };
            let next = if block_delta < 0 {
                cur.saturating_sub((-block_delta) as u64)
            } else {
                cur.saturating_add(block_delta as u64)
            };
            put_u32(&mut sb_buf, 0x0C, (next & 0xFFFF_FFFF) as u32);
            if self.is_64bit() {
                put_u32(&mut sb_buf, 0x154, (next >> 32) as u32);
            }
        }
        if inode_delta != 0 {
            let cur = le_u32(&sb_buf, 0x10);
            let next = if inode_delta < 0 {
                cur.saturating_sub((-inode_delta) as u32)
            } else {
                cur.saturating_add(inode_delta as u32)
            };
            put_u32(&mut sb_buf, 0x10, next);
        }
        put_u32(&mut sb_buf, 0x30, now);
        if self.has_metadata_csum() {
            let csum = crc32c_update(0xFFFF_FFFF, &sb_buf[..0x3FC]);
            put_u32(&mut sb_buf, 0x3FC, csum);
        }
        self.vol.write_exact_at(EXT4_SUPER_OFFSET, &sb_buf)
    }

    fn touch_superblock_wtime(&self, now: u32) -> Result<()> {
        self.adjust_superblock_counts(0, 0, now)
    }

    fn alloc_inode(&self, preferred_group: u32, is_dir: bool) -> Result<u32> {
        let ngroups = self.groups_count();
        let bs = self.sb.block_size as usize;
        let ipg = self.sb.inodes_per_group as usize;
        let bitmap_bytes = ipg.div_ceil(8);
        if bitmap_bytes > bs {
            bail!("ext4 inode bitmap exceeds block size");
        }

        for step in 0..ngroups {
            let group = (preferred_group + step) % ngroups;
            let mut desc = self.read_group_desc(group)?;
            let flags = le_u16(&desc, 0x12);
            if (flags & EXT4_BG_INODE_UNINIT) != 0 {
                continue;
            }
            let free_inodes = self.gd_u32(&desc, 0x0E, 0x2E);
            let ib_blk = self.gd_u64(&desc, 0x04, 0x24);
            if free_inodes == 0 || ib_blk == 0 {
                continue;
            }

            let mut bitmap = vec![0u8; bs];
            self.vol
                .read_exact_at(ib_blk * self.sb.block_size, &mut bitmap)?;

            for bit in 0..ipg {
                let ino = group * self.sb.inodes_per_group + (bit as u32) + 1;
                if ino < self.sb.first_ino || ino > self.sb.inodes_count {
                    continue;
                }
                let byte_idx = bit / 8;
                let mask = 1u8 << (bit % 8);
                if (bitmap[byte_idx] & mask) != 0 {
                    continue;
                }

                bitmap[byte_idx] |= mask;
                self.vol
                    .write_exact_at(ib_blk * self.sb.block_size, &bitmap)?;

                self.set_gd_u32(&mut desc, 0x0E, 0x2E, free_inodes - 1);
                if is_dir {
                    let dirs = self.gd_u32(&desc, 0x10, 0x30);
                    self.set_gd_u32(&mut desc, 0x10, 0x30, dirs.saturating_add(1));
                }
                let cur_unused = self.gd_u32(&desc, 0x1C, 0x3C);
                let max_unused = self.sb.inodes_per_group.saturating_sub((bit as u32) + 1);
                if cur_unused > max_unused {
                    self.set_gd_u32(&mut desc, 0x1C, 0x3C, max_unused);
                }
                if self.has_metadata_csum() {
                    let ib_csum = crc32c_update(self.sb.csum_seed, &bitmap[..bitmap_bytes]);
                    self.set_gd_u32(&mut desc, 0x1A, 0x3A, ib_csum);
                }
                self.write_group_desc(group, &mut desc)?;
                self.adjust_superblock_counts(0, -1, now_unix_u32())?;
                return Ok(ino);
            }
        }
        bail!("no free ext4 inodes available in initialized block groups")
    }

    fn alloc_block(&self, preferred_group: u32) -> Result<u64> {
        let ngroups = self.groups_count();
        let bs = self.sb.block_size as usize;
        let bpg = self.sb.blocks_per_group as usize;
        let csum_bytes = bpg / 8;
        if csum_bytes > bs {
            bail!("ext4 block bitmap exceeds block size");
        }

        for step in 0..ngroups {
            let group = (preferred_group + step) % ngroups;
            let mut desc = self.read_group_desc(group)?;
            let flags = le_u16(&desc, 0x12);
            if (flags & EXT4_BG_BLOCK_UNINIT) != 0 {
                continue;
            }
            let free_blocks = self.gd_u32(&desc, 0x0C, 0x2C);
            let bb_blk = self.gd_u64(&desc, 0x00, 0x20);
            if free_blocks == 0 || bb_blk == 0 {
                continue;
            }

            let group_start = self.sb.first_data_block + u64::from(group) * u64::from(self.sb.blocks_per_group);
            if group_start >= self.sb.blocks_count {
                continue;
            }
            let blocks_in_group = ((self.sb.blocks_count - group_start)
                .min(u64::from(self.sb.blocks_per_group))) as usize;

            let mut bitmap = vec![0u8; bs];
            self.vol
                .read_exact_at(bb_blk * self.sb.block_size, &mut bitmap)?;

            for bit in 0..blocks_in_group {
                let pblk = group_start + (bit as u64);
                if pblk == 0 {
                    continue;
                }
                let byte_idx = bit / 8;
                let mask = 1u8 << (bit % 8);
                if (bitmap[byte_idx] & mask) != 0 {
                    continue;
                }

                bitmap[byte_idx] |= mask;
                let zeros = vec![0u8; bs];
                self.vol.write_exact_at(pblk * self.sb.block_size, &zeros)?;
                self.vol
                    .write_exact_at(bb_blk * self.sb.block_size, &bitmap)?;

                self.set_gd_u32(&mut desc, 0x0C, 0x2C, free_blocks - 1);
                if self.has_metadata_csum() {
                    let bb_csum = crc32c_update(self.sb.csum_seed, &bitmap[..csum_bytes]);
                    self.set_gd_u32(&mut desc, 0x18, 0x38, bb_csum);
                }
                self.write_group_desc(group, &mut desc)?;
                self.adjust_superblock_counts(-1, 0, now_unix_u32())?;
                return Ok(pblk);
            }
        }
        bail!("no free ext4 data blocks available in initialized block groups")
    }

    fn format_empty_dir_block(&self, dir_ino: u32, _dir_gen: u32, parent_ino: u32) -> Vec<u8> {
        let bs = self.sb.block_size as usize;
        let mut blk = vec![0u8; bs];
        let has_ftype = (self.sb.incompat_flags & EXT4_INCOMPAT_FILETYPE) != 0;
        let tail_reserve = if self.has_metadata_csum() { 12 } else { 0 };

        // `.`
        put_u32(&mut blk, 0, dir_ino);
        put_u16(&mut blk, 4, 12);
        blk[6] = 1;
        blk[7] = if has_ftype { EXT4_FT_DIR } else { 0 };
        blk[8] = b'.';

        // `..`
        let dotdot_rec = (bs - 12 - tail_reserve) as u16;
        put_u32(&mut blk, 12, parent_ino);
        put_u16(&mut blk, 16, dotdot_rec);
        blk[18] = 2;
        blk[19] = if has_ftype { EXT4_FT_DIR } else { 0 };
        blk[20] = b'.';
        blk[21] = b'.';

        if self.has_metadata_csum() {
            let t = bs - 12;
            put_u32(&mut blk, t, 0);
            put_u16(&mut blk, t + 4, 12);
            blk[t + 6] = 0;
            blk[t + 7] = EXT4_FT_DIR_CSUM;
        }
        blk
    }

    fn finalize_dir_block_csum(&self, dir_ino: u32, dir_gen: u32, blk: &mut [u8]) {
        if !self.has_metadata_csum() || blk.len() < 24 {
            return;
        }
        let t = blk.len() - 12;
        put_u32(blk, t, 0);
        put_u16(blk, t + 4, 12);
        blk[t + 6] = 0;
        blk[t + 7] = EXT4_FT_DIR_CSUM;
        let seed = self.inode_seed(dir_ino, dir_gen);
        let csum = crc32c_update(seed, &blk[..t]);
        put_u32(blk, t + 8, csum);
    }

    fn insert_dir_entry(
        &self,
        dir: &InodeMeta,
        name: &str,
        target_ino: u32,
        ftype: u8,
        preferred_group: u32,
        now: u32,
    ) -> Result<()> {
        let name_bytes = name.as_bytes();
        if name_bytes.is_empty() || name_bytes.len() > 255 {
            bail!("invalid ext4 directory entry name '{name}'");
        }
        let needed = (8 + name_bytes.len()).div_ceil(4) * 4;
        let has_ftype = (self.sb.incompat_flags & EXT4_INCOMPAT_FILETYPE) != 0;
        let bs = self.sb.block_size as usize;
        let mut dir_raw = self.read_raw_inode(dir.ino)?;
        let dir_gen = le_u32(&dir_raw, 0x64);
        let is_htree = (dir.flags & EXT4_INDEX_FL) != 0;
        let num_blocks = dir.size.div_ceil(self.sb.block_size);
        let start_lblk = if is_htree { 1 } else { 0 };
        let mut block = vec![0u8; bs];

        for lblk in start_lblk..num_blocks {
            let Some(pblk) = self.map_inode_phys_block(dir, lblk)? else {
                continue;
            };
            self.vol
                .read_exact_at(pblk * self.sb.block_size, &mut block)?;
            let limit = if self.has_metadata_csum()
                && block[bs - 12 + 7] == EXT4_FT_DIR_CSUM
                && le_u32(&block, bs - 12) == 0
                && le_u16(&block, bs - 8) == 12
            {
                bs - 12
            } else {
                bs
            };

            let mut off = 0usize;
            while off + 8 <= limit {
                let entry_ino = le_u32(&block, off);
                let rec_len = usize::from(le_u16(&block, off + 4));
                if rec_len < 8 || (rec_len % 4) != 0 || off + rec_len > limit {
                    break;
                }
                if entry_ino == 0 {
                    if rec_len >= needed {
                        put_u32(&mut block, off, target_ino);
                        put_u16(&mut block, off + 4, rec_len as u16);
                        block[off + 6] = name_bytes.len() as u8;
                        block[off + 7] = if has_ftype { ftype } else { 0 };
                        block[off + 8..off + 8 + name_bytes.len()].copy_from_slice(name_bytes);
                        self.finalize_dir_block_csum(dir.ino, dir_gen, &mut block);
                        self.vol
                            .write_exact_at(pblk * self.sb.block_size, &block)?;
                        if is_htree {
                            let fl = le_u32(&dir_raw, 0x20) & !EXT4_INDEX_FL;
                            put_u32(&mut dir_raw, 0x20, fl);
                        }
                        put_u32(&mut dir_raw, 0x0C, now);
                        put_u32(&mut dir_raw, 0x10, now);
                        self.write_raw_inode(dir.ino, &mut dir_raw)?;
                        return Ok(());
                    }
                } else {
                    let nlen = if has_ftype {
                        usize::from(block[off + 6])
                    } else {
                        usize::from(le_u16(&block, off + 6))
                    };
                    let min_len = (8 + nlen).div_ceil(4) * 4;
                    if rec_len >= min_len + needed {
                        let new_off = off + min_len;
                        let new_rec = rec_len - min_len;
                        put_u16(&mut block, off + 4, min_len as u16);
                        put_u32(&mut block, new_off, target_ino);
                        put_u16(&mut block, new_off + 4, new_rec as u16);
                        block[new_off + 6] = name_bytes.len() as u8;
                        block[new_off + 7] = if has_ftype { ftype } else { 0 };
                        block[new_off + 8..new_off + 8 + name_bytes.len()]
                            .copy_from_slice(name_bytes);
                        self.finalize_dir_block_csum(dir.ino, dir_gen, &mut block);
                        self.vol
                            .write_exact_at(pblk * self.sb.block_size, &block)?;
                        if is_htree {
                            let fl = le_u32(&dir_raw, 0x20) & !EXT4_INDEX_FL;
                            put_u32(&mut dir_raw, 0x20, fl);
                        }
                        put_u32(&mut dir_raw, 0x0C, now);
                        put_u32(&mut dir_raw, 0x10, now);
                        self.write_raw_inode(dir.ino, &mut dir_raw)?;
                        return Ok(());
                    }
                }
                off += rec_len;
            }
        }

        // All existing directory blocks are full: append a new directory leaf block to `dir`.
        let new_pblk = self.alloc_block(preferred_group)?;
        self.append_root_extent_block(&mut dir_raw, num_blocks as u32, new_pblk)?;
        let mut new_blk = vec![0u8; bs];
        let tail_reserve = if self.has_metadata_csum() { 12 } else { 0 };
        put_u32(&mut new_blk, 0, target_ino);
        put_u16(&mut new_blk, 4, (bs - tail_reserve) as u16);
        new_blk[6] = name_bytes.len() as u8;
        new_blk[7] = if has_ftype { ftype } else { 0 };
        new_blk[8..8 + name_bytes.len()].copy_from_slice(name_bytes);
        self.finalize_dir_block_csum(dir.ino, dir_gen, &mut new_blk);
        self.vol
            .write_exact_at(new_pblk * self.sb.block_size, &new_blk)?;

        let new_size = (num_blocks + 1) * self.sb.block_size;
        put_u32(&mut dir_raw, 0x04, new_size as u32);
        if is_htree {
            let fl = le_u32(&dir_raw, 0x20) & !EXT4_INDEX_FL;
            put_u32(&mut dir_raw, 0x20, fl);
        }
        put_u32(&mut dir_raw, 0x0C, now);
        put_u32(&mut dir_raw, 0x10, now);
        self.write_raw_inode(dir.ino, &mut dir_raw)
    }

    fn map_inode_phys_block(&self, inode: &InodeMeta, lblk: u64) -> Result<Option<u64>> {
        if (inode.flags & EXT4_INLINE_DATA_FL) != 0 {
            return Ok(None);
        }
        if (inode.flags & EXT4_EXTENTS_FL) != 0 {
            self.map_extent_block(&inode.block_data, lblk, MAX_EXTENT_DEPTH)
        } else {
            self.map_indirect_block(inode, lblk)
        }
    }

    fn append_root_extent_block(&self, raw: &mut [u8], lblk: u32, pblk: u64) -> Result<()> {
        let flags = le_u32(raw, 0x20);
        if (flags & EXT4_EXTENTS_FL) == 0 || (flags & EXT4_INLINE_DATA_FL) != 0 {
            bail!("cannot append extent block to non-extent inode");
        }
        {
            let ib = &mut raw[0x28..0x64];
            if le_u16(ib, 0) != EXT4_EXTENT_MAGIC || le_u16(ib, 6) != 0 {
                bail!("ext4 inode extent tree is multi-level; cannot append inline leaf extent");
            }
            let entries = usize::from(le_u16(ib, 2));
            let max_entries = usize::from(le_u16(ib, 4)).min(4);
            let mut merged = false;
            if entries > 0 {
                let last_off = 12 + (entries - 1) * 12;
                let last_lblk = le_u32(ib, last_off);
                let last_len = le_u16(ib, last_off + 4);
                let last_pblk =
                    (u64::from(le_u16(ib, last_off + 6)) << 32) | u64::from(le_u32(ib, last_off + 8));
                if last_len < 32767
                    && last_lblk.saturating_add(u32::from(last_len)) == lblk
                    && last_pblk + u64::from(last_len) == pblk
                {
                    put_u16(ib, last_off + 4, last_len + 1);
                    merged = true;
                }
            }
            if !merged {
                if entries >= max_entries {
                    bail!("ext4 inline extent header is full ({entries}/{max_entries})");
                }
                let off = 12 + entries * 12;
                put_u32(ib, off, lblk);
                put_u16(ib, off + 4, 1);
                put_u16(ib, off + 6, ((pblk >> 32) & 0xFFFF) as u16);
                put_u32(ib, off + 8, (pblk & 0xFFFF_FFFF) as u32);
                put_u16(ib, 2, (entries + 1) as u16);
            }
        }
        let add_sectors = self.sb.block_size / SECTOR;
        let cur_sectors =
            u64::from(le_u32(raw, 0x1C)) | (u64::from(le_u16(raw, 0x74)) << 32);
        let next_sectors = cur_sectors + add_sectors;
        put_u32(raw, 0x1C, (next_sectors & 0xFFFF_FFFF) as u32);
        put_u16(raw, 0x74, ((next_sectors >> 32) & 0xFFFF) as u16);
        Ok(())
    }

    fn write_extent_file_payload(
        &self,
        ino: u32,
        raw: &mut [u8],
        payload: &[u8],
        preferred_group: u32,
        now: u32,
    ) -> Result<()> {
        let bs = self.sb.block_size as usize;
        let needed_blocks = payload.len().div_ceil(bs).max(1);
        let flags = le_u32(raw, 0x20);

        // Convert inline-data files (`EXT4_INLINE_DATA_FL`) or unallocated 0-block extent files cleanly.
        if (flags & EXT4_INLINE_DATA_FL) != 0 {
            put_u32(raw, 0x20, (flags & !EXT4_INLINE_DATA_FL) | EXT4_EXTENTS_FL);
            raw[0x28..0x64].fill(0);
            put_u16(&mut raw[0x28..0x64], 0, EXT4_EXTENT_MAGIC);
            put_u16(&mut raw[0x28..0x64], 4, 4);
        }

        for lblk in 0..needed_blocks {
            let mut block_data = [0u8; 60];
            block_data.copy_from_slice(&raw[0x28..0x64]);
            let pblk = if (le_u32(raw, 0x20) & EXT4_EXTENTS_FL) != 0 {
                match self.map_extent_block(&block_data, lblk as u64, MAX_EXTENT_DEPTH)? {
                    Some(existing) => existing,
                    None => {
                        let allocated = self.alloc_block(preferred_group)?;
                        self.append_root_extent_block(raw, lblk as u32, allocated)?;
                        allocated
                    }
                }
            } else {
                let meta = self.read_inode(ino)?;
                self.map_indirect_block(&meta, lblk as u64)?
                    .ok_or_else(|| anyhow!("cannot extend legacy indirect-mapped authorized_keys"))?
            };

            let mut blk_buf = vec![0u8; bs];
            let start = lblk * bs;
            if start < payload.len() {
                let end = (start + bs).min(payload.len());
                blk_buf[..end - start].copy_from_slice(&payload[start..end]);
            }
            self.vol.write_exact_at(pblk * self.sb.block_size, &blk_buf)?;
        }

        let size = payload.len() as u64;
        put_u32(raw, 0x04, (size & 0xFFFF_FFFF) as u32);
        put_u32(raw, 0x6C, (size >> 32) as u32);
        put_u32(raw, 0x0C, now);
        put_u32(raw, 0x10, now);
        self.write_raw_inode(ino, raw)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::fs;
    use std::io::Write;

    /// Build a minimal valid ext4 filesystem image in memory (4 KiB blocks, 64-bit group desc, extent trees).
    pub(crate) fn build_synthetic_ext4() -> Vec<u8> {
        let bs = 4096usize;
        let total_blocks = 64usize;
        let mut img = vec![0u8; total_blocks * bs];

        // Superblock at offset 1024
        let sb = &mut img[1024..2048];
        sb[0x00..0x04].copy_from_slice(&32u32.to_le_bytes()); // s_inodes_count
        sb[0x04..0x08].copy_from_slice(&(total_blocks as u32).to_le_bytes()); // s_blocks_count_lo
        sb[0x0C..0x10].copy_from_slice(&44u32.to_le_bytes()); // s_free_blocks_count_lo (blocks 20..63)
        sb[0x10..0x14].copy_from_slice(&17u32.to_le_bytes()); // s_free_inodes_count (inodes 16..32)
        sb[0x18..0x1C].copy_from_slice(&2u32.to_le_bytes()); // s_log_block_size (4096)
        sb[0x20..0x24].copy_from_slice(&(total_blocks as u32).to_le_bytes()); // s_blocks_per_group
        sb[0x24..0x28].copy_from_slice(&(total_blocks as u32).to_le_bytes()); // s_clusters_per_group
        sb[0x28..0x2C].copy_from_slice(&32u32.to_le_bytes()); // s_inodes_per_group
        sb[0x38..0x3A].copy_from_slice(&EXT4_SUPER_MAGIC.to_le_bytes());
        sb[0x4C..0x50].copy_from_slice(&1u32.to_le_bytes()); // s_rev_level = 1
        sb[0x54..0x58].copy_from_slice(&11u32.to_le_bytes()); // s_first_ino = 11
        sb[0x58..0x5A].copy_from_slice(&256u16.to_le_bytes()); // s_inode_size = 256
        let incompat = EXT4_INCOMPAT_FILETYPE | EXT4_INCOMPAT_64BIT;
        sb[0x60..0x64].copy_from_slice(&incompat.to_le_bytes());
        sb[0xFE..0x100].copy_from_slice(&64u16.to_le_bytes()); // s_desc_size = 64

        // Group descriptor table at block 1 (offset 4096):
        // inode table = blocks 2..3 (32 * 256 = 8192 bytes), block bitmap = block 4, inode bitmap = block 5
        let gdt = &mut img[bs..bs + 64];
        gdt[0..4].copy_from_slice(&4u32.to_le_bytes()); // bg_block_bitmap_lo = block 4
        gdt[4..8].copy_from_slice(&5u32.to_le_bytes()); // bg_inode_bitmap_lo = block 5
        gdt[8..12].copy_from_slice(&2u32.to_le_bytes()); // bg_inode_table_lo = block 2
        gdt[0x0C..0x0E].copy_from_slice(&44u16.to_le_bytes()); // bg_free_blocks_count_lo
        gdt[0x0E..0x10].copy_from_slice(&17u16.to_le_bytes()); // bg_free_inodes_count_lo
        gdt[0x10..0x12].copy_from_slice(&4u16.to_le_bytes()); // bg_used_dirs_count_lo
        gdt[0x1C..0x1E].copy_from_slice(&17u16.to_le_bytes()); // bg_itable_unused_lo

        // Mark blocks 0..20 as used in block bitmap (block 4)
        for b in 0..20usize {
            img[4 * bs + (b / 8)] |= 1u8 << (b % 8);
        }
        // Mark inodes 1..=15 as used in inode bitmap (block 5)
        for ino_idx in 0..15usize {
            img[5 * bs + (ino_idx / 8)] |= 1u8 << (ino_idx % 8);
        }

        let write_inode = |img: &mut [u8],
                           ino: u32,
                           mode: u16,
                           size: u64,
                           mtime_sec: u32,
                           mtime_ns: u32,
                           flags: u32,
                           blocks_lo: u32,
                           block_data: &[u8; 60]| {
            let off = 2 * bs + ((ino - 1) as usize) * 256;
            img[off..off + 2].copy_from_slice(&mode.to_le_bytes());
            img[off + 4..off + 8].copy_from_slice(&(size as u32).to_le_bytes());
            img[off + 0x10..off + 0x14].copy_from_slice(&mtime_sec.to_le_bytes());
            img[off + 0x1C..off + 0x20].copy_from_slice(&blocks_lo.to_le_bytes());
            img[off + 0x20..off + 0x24].copy_from_slice(&flags.to_le_bytes());
            img[off + 0x28..off + 0x64].copy_from_slice(block_data);
            img[off + 0x6C..off + 0x70].copy_from_slice(&((size >> 32) as u32).to_le_bytes());
            img[off + 0x80..off + 0x82].copy_from_slice(&32u16.to_le_bytes()); // i_extra_isize
            img[off + 0x8C..off + 0x90].copy_from_slice(&(mtime_ns << 2).to_le_bytes());
        };

        let make_single_extent = |phys_blk: u32, len: u16| -> [u8; 60] {
            let mut b = [0u8; 60];
            b[0..2].copy_from_slice(&EXT4_EXTENT_MAGIC.to_le_bytes());
            b[2..4].copy_from_slice(&1u16.to_le_bytes()); // eh_entries
            b[4..6].copy_from_slice(&4u16.to_le_bytes()); // eh_max
            b[6..8].copy_from_slice(&0u16.to_le_bytes()); // eh_depth
            b[12..16].copy_from_slice(&0u32.to_le_bytes()); // ee_block
            b[16..18].copy_from_slice(&len.to_le_bytes()); // ee_len
            b[18..20].copy_from_slice(&0u16.to_le_bytes()); // ee_start_hi
            b[20..24].copy_from_slice(&phys_blk.to_le_bytes()); // ee_start_lo
            b
        };

        let write_dir_block = |img: &mut [u8], blk: usize, entries: &[(u32, u8, &str)]| {
            let mut off = blk * bs;
            let end = (blk + 1) * bs;
            for (idx, (ino, ftype, name)) in entries.iter().enumerate() {
                let nbytes = name.as_bytes();
                let min_len = (8 + nbytes.len()).div_ceil(4) * 4;
                let rec_len = if idx + 1 == entries.len() {
                    end - off
                } else {
                    min_len
                };
                img[off..off + 4].copy_from_slice(&ino.to_le_bytes());
                img[off + 4..off + 6].copy_from_slice(&(rec_len as u16).to_le_bytes());
                img[off + 6] = nbytes.len() as u8;
                img[off + 7] = *ftype;
                img[off + 8..off + 8 + nbytes.len()].copy_from_slice(nbytes);
                off += rec_len;
            }
        };

        // Inode 2: root dir `/` at block 10
        write_inode(
            &mut img,
            2,
            S_IFDIR | 0o755,
            bs as u64,
            1_700_000_000,
            123_456_789,
            EXT4_EXTENTS_FL,
            8,
            &make_single_extent(10, 1),
        );
        write_dir_block(
            &mut img,
            10,
            &[(2, 2, "."), (2, 2, ".."), (11, 2, "home"), (12, 2, "etc")],
        );

        // Inode 11: `/home` at block 11
        write_inode(
            &mut img,
            11,
            S_IFDIR | 0o755,
            bs as u64,
            1_700_000_001,
            0,
            EXT4_EXTENTS_FL,
            8,
            &make_single_extent(11, 1),
        );
        write_dir_block(&mut img, 11, &[(11, 2, "."), (2, 2, ".."), (13, 2, "debian")]);

        // Inode 12: `/etc` at block 12
        write_inode(
            &mut img,
            12,
            S_IFDIR | 0o755,
            bs as u64,
            1_700_000_002,
            0,
            EXT4_EXTENTS_FL,
            8,
            &make_single_extent(12, 1),
        );
        write_dir_block(&mut img, 12, &[(12, 2, "."), (2, 2, "..")]);

        // Inode 13: `/home/debian` at block 13 (owned by uid=1000, gid=1000)
        write_inode(
            &mut img,
            13,
            S_IFDIR | 0o755,
            bs as u64,
            1_700_000_003,
            0,
            EXT4_EXTENTS_FL,
            8,
            &make_single_extent(13, 1),
        );
        let deb_off = 2 * bs + 12 * 256;
        img[deb_off + 0x02..deb_off + 0x04].copy_from_slice(&1000u16.to_le_bytes());
        img[deb_off + 0x18..deb_off + 0x1A].copy_from_slice(&1000u16.to_le_bytes());
        img[deb_off + 0x1A..deb_off + 0x1C].copy_from_slice(&2u16.to_le_bytes());
        write_dir_block(
            &mut img,
            13,
            &[
                (13, 2, "."),
                (11, 2, ".."),
                (14, 1, "notes.txt"),
                (15, 7, "latest.txt"),
            ],
        );

        // Inode 14: `/home/debian/notes.txt` at block 14
        let payload = b"hello from offline ext4!";
        img[14 * bs..14 * bs + payload.len()].copy_from_slice(payload);
        write_inode(
            &mut img,
            14,
            S_IFREG | 0o644,
            payload.len() as u64,
            1_700_000_100,
            555_000_111,
            EXT4_EXTENTS_FL,
            8,
            &make_single_extent(14, 1),
        );

        // Inode 15: fast symlink `/home/debian/latest.txt` -> `notes.txt`
        let target = b"notes.txt";
        let mut link_data = [0u8; 60];
        link_data[..target.len()].copy_from_slice(target);
        write_inode(
            &mut img,
            15,
            S_IFLNK | 0o777,
            target.len() as u64,
            1_700_000_101,
            0,
            0,
            0,
            &link_data,
        );

        img
    }

    #[test]
    fn reads_raw_ext4_files_dirs_symlinks_and_mtime_ns() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-ext4-raw-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let img_path = dir.join("disk.img");
        fs::write(&img_path, build_synthetic_ext4())?;

        let fs_reader = OfflineFs::open(&img_path)?;
        let meta = fs_reader.lstat("/home/debian/notes.txt")?;
        assert_eq!(meta.kind, EntryKind::File);
        assert_eq!(meta.mode, 0o644);
        assert_eq!(meta.mtime_ns, 1_700_000_100_555_000_111);
        assert_eq!(fs_reader.read_all(&meta)?, b"hello from offline ext4!");

        let lmeta = fs_reader.lstat("/home/debian/latest.txt")?;
        assert_eq!(lmeta.kind, EntryKind::Symlink);
        assert_eq!(fs_reader.read_symlink(&lmeta)?, "notes.txt");

        let smeta = fs_reader.stat("/home/debian/latest.txt")?;
        assert_eq!(smeta.kind, EntryKind::File);
        assert_eq!(fs_reader.read_all(&smeta)?, b"hello from offline ext4!");

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn reads_gpt_lvm2_ext4_disk_image() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-ext4-lvm-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let img_path = dir.join("disk.img");

        let ext4 = build_synthetic_ext4();
        let part_lba = 2048u64;
        let part_off = part_lba * SECTOR;
        let pe_start_sectors = 2048u64; // 1 MiB into partition
        let extent_size_sectors = 512u64; // 256 KiB extents
        let total_size = part_off + pe_start_sectors * SECTOR + ext4.len() as u64 + 64 * SECTOR;
        let mut disk = vec![0u8; total_size as usize];

        // Protective MBR
        disk[446 + 4] = 0xEE;
        disk[446 + 8..446 + 12].copy_from_slice(&1u32.to_le_bytes());
        disk[446 + 12..446 + 16].copy_from_slice(&((total_size / SECTOR - 1) as u32).to_le_bytes());
        disk[510] = 0x55;
        disk[511] = 0xAA;

        // GPT header at LBA 1
        let gpt = &mut disk[512..1024];
        gpt[0..8].copy_from_slice(b"EFI PART");
        gpt[72..80].copy_from_slice(&2u64.to_le_bytes()); // entry_lba
        gpt[80..84].copy_from_slice(&128u32.to_le_bytes()); // count
        gpt[84..88].copy_from_slice(&128u32.to_le_bytes()); // entry_size

        // GPT partition 1 at LBA 2
        let p1 = &mut disk[1024..1152];
        p1[0] = 0x79; // non-zero type GUID
        let last_lba = total_size / SECTOR - 34;
        p1[32..40].copy_from_slice(&part_lba.to_le_bytes());
        p1[40..48].copy_from_slice(&last_lba.to_le_bytes());

        // LVM2 label at partition sector 1 (include realistic non-zero CRC at 16..20 and u32 offset at 20..24)
        let lbl_off = (part_off + SECTOR) as usize;
        disk[lbl_off..lbl_off + 8].copy_from_slice(b"LABELONE");
        disk[lbl_off + 8..lbl_off + 16].copy_from_slice(&1u64.to_le_bytes());
        disk[lbl_off + 16..lbl_off + 20].copy_from_slice(&0xDEAD_BEEFu32.to_le_bytes());
        disk[lbl_off + 20..lbl_off + 24].copy_from_slice(&32u32.to_le_bytes());
        disk[lbl_off + 24..lbl_off + 32].copy_from_slice(b"LVM2 001");
        // PV header at lbl_off + 32: skip 40 bytes, write empty data area (0,0), then MDA at offset 4096 size 65536
        let mda_desc = lbl_off + 32 + 40 + 16;
        disk[mda_desc..mda_desc + 8].copy_from_slice(&4096u64.to_le_bytes());
        disk[mda_desc + 8..mda_desc + 16].copy_from_slice(&65536u64.to_le_bytes());

        // MDA header at part_off + 4096
        let mda_off = (part_off + 4096) as usize;
        let meta_text = format!(
            "debian-vg {{\n  extent_size = {extent_size_sectors}\n  physical_volumes {{\n    pv0 {{\n      pe_start = {pe_start_sectors}\n    }}\n  }}\n  logical_volumes {{\n    root {{\n      segment1 {{\n        start_extent = 0\n        extent_count = 1\n        type = \"striped\"\n        stripe_count = 1\n        stripes = [ \"pv0\", 0 ]\n      }}\n    }}\n  }}\n}}\n"
        );
        disk[mda_off + 4..mda_off + 20].copy_from_slice(b" LVM2 x[5A%r0N*>");
        disk[mda_off + 32..mda_off + 40].copy_from_slice(&65536u64.to_le_bytes());
        disk[mda_off + 40..mda_off + 48].copy_from_slice(&512u64.to_le_bytes()); // loc_off
        disk[mda_off + 48..mda_off + 56].copy_from_slice(&(meta_text.len() as u64).to_le_bytes());
        disk[mda_off + 512..mda_off + 512 + meta_text.len()].copy_from_slice(meta_text.as_bytes());

        // Copy ext4 filesystem into PE 0
        let pe0_off = (part_off + pe_start_sectors * SECTOR) as usize;
        disk[pe0_off..pe0_off + ext4.len()].copy_from_slice(&ext4);

        let mut f = File::create(&img_path)?;
        f.write_all(&disk)?;
        drop(f);

        let fs_reader = OfflineFs::open(&img_path)?;
        let meta = fs_reader.lstat("/home/debian/notes.txt")?;
        assert_eq!(fs_reader.read_all(&meta)?, b"hello from offline ext4!");

        // Also test `ensure_authorized_keys` directly on the GPT + LVM2 + ext4 disk image:
        // 1. Creates `/home/debian/.ssh` (0700) and `/home/debian/.ssh/authorized_keys` (0600) with key1.
        let key1 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKey1 host@mac".to_string();
        let key2 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHostKey2 extra@mac".to_string();
        assert!(ensure_authorized_keys(&img_path, std::slice::from_ref(&key1))?);

        // 2. Re-running with the same key is a zero-write no-op (`Ok(false)`).
        assert!(!ensure_authorized_keys(&img_path, std::slice::from_ref(&key1))?);

        // 3. Running with `[key1, key2]` appends `key2` without duplicating `key1`.
        assert!(ensure_authorized_keys(&img_path, &[key1.clone(), key2.clone()])?);
        assert!(!ensure_authorized_keys(&img_path, &[key1.clone(), key2.clone()])?);

        let verify_fs = OfflineFs::open(&img_path)?;
        let ssh_dir = verify_fs.lstat("/home/debian/.ssh")?;
        assert_eq!(ssh_dir.kind, EntryKind::Dir);
        assert_eq!(ssh_dir.mode, 0o700);
        let ak_meta = verify_fs.lstat("/home/debian/.ssh/authorized_keys")?;
        assert_eq!(ak_meta.kind, EntryKind::File);
        assert_eq!(ak_meta.mode, 0o600);
        let ak_text = String::from_utf8(verify_fs.read_all(&ak_meta)?)?;
        assert_eq!(ak_text, format!("{key1}\n{key2}\n"));
        // Existing sibling files in `/home/debian` remain untouched.
        let notes = verify_fs.lstat("/home/debian/notes.txt")?;
        assert_eq!(verify_fs.read_all(&notes)?, b"hello from offline ext4!");

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
