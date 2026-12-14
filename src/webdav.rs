//! Zero-dependency read-only localhost WebDAV (`DAV: 1`) server + macOS `mount_webdav` helper.
//!
//! Mounts a Debian VM's filesystem (either live over SSH or offline directly from `disk.img` via
//! `OfflineFs`) onto a temporary macOS directory with `mount_webdav -S -o rdonly,nobrowse`, so
//! the native macOS `NSOpenPanel` file picker can browse the VM filesystem directly without root,
//! kexts, or macFUSE.

use std::collections::HashMap;
use std::fmt::Write as _;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{self, Sender, SyncSender, TryRecvError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Context, Result};

use crate::backup::{self, GuestDirListing, GuestFsEntry};
use crate::offline_fs::{EntryKind, InodeMeta, OfflineFs};
use crate::ssh::{self, shell_quote};

static MOUNT_SEQ: AtomicU64 = AtomicU64::new(1);

const ONLINE_CACHE_TTL: Duration = Duration::from_secs(5);
/// GET bodies are streamed from the backend in chunks of at most this many bytes.
const CHUNK_BYTES: u64 = 8 * 1024 * 1024;
const MAX_LINE_BYTES: u64 = 16 * 1024;
const MAX_HEADERS: usize = 100;
const MAX_BODY_BYTES: u64 = 1024 * 1024;

#[derive(Debug, Clone)]
struct DavEntry {
    name: String,
    path: String,
    is_dir: bool,
    size: u64,
    modified_at: i64,
}

impl DavEntry {
    fn new(path: String, is_dir: bool, size: u64, modified_at: i64) -> Self {
        Self {
            name: base_name(&path).to_string(),
            path,
            is_dir,
            size: if is_dir { 0 } else { size },
            modified_at,
        }
    }

    fn offline(path: String, meta: &InodeMeta) -> Self {
        Self::new(path, meta.kind == EntryKind::Dir, meta.size, meta.mtime_ns / 1_000_000_000)
    }

    fn guest(e: &GuestFsEntry) -> Self {
        let is_dir = e.kind == "dir";
        Self {
            name: e.name.clone(),
            path: e.path.clone(),
            is_dir,
            size: if is_dir { 0 } else { e.bytes },
            modified_at: e.modified_at.unwrap_or(0),
        }
    }
}

/// A directory entry plus its children.
type Listing = (DavEntry, Vec<DavEntry>);
type Reply<T> = SyncSender<Result<T>>;

enum DavCmd {
    Stat(String, Reply<Option<DavEntry>>),
    ListDir(String, Reply<Option<Listing>>),
    Read(String, u64, u64, Reply<Option<Vec<u8>>>),
    Stop,
}

/// Handle to the single backend thread that owns the (non-`Sync`) filesystem backend.
#[derive(Clone)]
struct DavClient {
    tx: Sender<DavCmd>,
}

impl DavClient {
    fn ask<T>(&self, make: impl FnOnce(Reply<T>) -> DavCmd) -> Result<T> {
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        self.tx
            .send(make(reply_tx))
            .map_err(|_| anyhow!("WebDAV backend channel closed"))?;
        reply_rx
            .recv()
            .map_err(|_| anyhow!("WebDAV backend worker stopped"))?
    }

    /// Paths are already normalized by the caller.
    fn stat(&self, path: &str) -> Result<Option<DavEntry>> {
        if is_macos_synthetic_probe(path) || path.contains('\0') {
            return Ok(None);
        }
        let p = path.to_string();
        self.ask(|tx| DavCmd::Stat(p, tx))
    }

    fn list_dir(&self, path: &str) -> Result<Option<Listing>> {
        let p = path.to_string();
        self.ask(|tx| DavCmd::ListDir(p, tx))
    }

    fn read(&self, path: &str, start: u64, len: u64) -> Result<Option<Vec<u8>>> {
        let p = path.to_string();
        self.ask(|tx| DavCmd::Read(p, start, len, tx))
    }
}

/// Live guest filesystem reached over SSH, with a short-lived directory listing cache.
struct SshFs {
    disk: PathBuf,
    ip: String,
    cache: HashMap<String, (Instant, GuestDirListing)>,
}

impl SshFs {
    fn list(&mut self, dir: &str) -> Result<GuestDirListing> {
        if let Some((at, listing)) = self.cache.get(dir) {
            if at.elapsed() < ONLINE_CACHE_TTL {
                return Ok(listing.clone());
            }
        }
        let listing = backup::browse_guest_directory(&self.disk, Some(dir), true)?;
        self.cache.insert(dir.to_string(), (Instant::now(), listing.clone()));
        Ok(listing)
    }

    fn stat(&mut self, path: &str) -> Option<DavEntry> {
        if path == "/" {
            return Some(DavEntry::new("/".to_string(), true, 0, 0));
        }
        let name = base_name(path);
        let listing = self.list(&parent_guest_path(path)).ok()?;
        listing.entries.iter().find(|e| e.name == name).map(DavEntry::guest)
    }

    fn read(&self, path: &str, start: u64, len: u64) -> Result<Option<Vec<u8>>> {
        const SCRIPT: &str = "import sys\nf = open(sys.argv[1], 'rb')\nf.seek(int(sys.argv[2]))\nsys.stdout.buffer.write(f.read(int(sys.argv[3])))";
        let key = ssh::private_key(&self.disk).ok_or_else(|| anyhow!("SSH private key not found"))?;
        // ssh joins its arguments into one remote shell command line, so quote every word.
        let remote = format!("python3 -c {} {} {start} {len}", shell_quote(SCRIPT), shell_quote(path));
        let out = ssh::isolated_ssh_command(&key, ssh::ssh_port(), 10)
            .args(["-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3"])
            .args(["--", &ssh::target_user_host(&self.ip), &remote])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .output()?;
        Ok(out.status.success().then_some(out.stdout))
    }
}

enum DavBackend {
    Offline(OfflineFs),
    Online(SshFs),
}

impl DavBackend {
    fn open(disk: &Path) -> Result<Self> {
        if let Some(ip) = backup::live_ssh_ip(disk) {
            return Ok(Self::Online(SshFs {
                disk: disk.to_path_buf(),
                ip,
                cache: HashMap::new(),
            }));
        }
        let fs = OfflineFs::open(disk)
            .with_context(|| format!("failed to open offline VM disk '{}'", disk.display()))?;
        Ok(Self::Offline(fs))
    }

    fn stat(&mut self, path: &str) -> Option<DavEntry> {
        match self {
            Self::Offline(fs) => fs.stat(path).ok().map(|meta| DavEntry::offline(path.to_string(), &meta)),
            Self::Online(ssh) => ssh.stat(path),
        }
    }

    fn list_dir(&mut self, path: &str) -> Result<Option<Listing>> {
        match self {
            Self::Offline(fs) => {
                let Ok(dir) = fs.stat(path) else {
                    return Ok(None);
                };
                if dir.kind != EntryKind::Dir {
                    return Ok(None);
                }
                let children = fs
                    .read_dir(&dir)?
                    .into_iter()
                    .filter_map(|ch| {
                        let full = join_guest_path(path, &ch.name);
                        let lmeta = fs.read_inode(ch.ino).ok()?;
                        // Show symlinks as their target (e.g. a link to a directory is browsable).
                        let meta = if lmeta.kind == EntryKind::Symlink {
                            fs.stat(&full).unwrap_or(lmeta)
                        } else {
                            lmeta
                        };
                        Some(DavEntry::offline(full, &meta))
                    })
                    .collect();
                Ok(Some((DavEntry::offline(path.to_string(), &dir), children)))
            }
            Self::Online(ssh) => {
                let Ok(listing) = ssh.list(path) else {
                    return Ok(None);
                };
                let dir = DavEntry::new(path.to_string(), true, 0, 0);
                Ok(Some((dir, listing.entries.iter().map(DavEntry::guest).collect())))
            }
        }
    }

    fn read(&mut self, path: &str, start: u64, len: u64) -> Result<Option<Vec<u8>>> {
        match self {
            Self::Offline(fs) => {
                let Ok(meta) = fs.stat(path) else {
                    return Ok(None);
                };
                if meta.kind == EntryKind::Dir {
                    return Ok(None);
                }
                Ok(Some(fs.read_range(&meta, start, len)?))
            }
            Self::Online(ssh) => ssh.read(path, start, len),
        }
    }
}

/// Localhost WebDAV listener thread plus its backend thread.
struct DavServer {
    addr: SocketAddr,
    stop: Sender<()>,
    thread: JoinHandle<()>,
}

impl DavServer {
    fn spawn(mut backend: DavBackend) -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .context("failed to bind localhost WebDAV listener")?;
        let addr = listener.local_addr()?;
        let (stop, stop_rx) = mpsc::channel::<()>();

        let (cmd_tx, cmd_rx) = mpsc::channel::<DavCmd>();
        let backend_thread = thread::spawn(move || {
            while let Ok(cmd) = cmd_rx.recv() {
                match cmd {
                    DavCmd::Stat(path, tx) => {
                        let _ = tx.send(Ok(backend.stat(&path)));
                    }
                    DavCmd::ListDir(path, tx) => {
                        let _ = tx.send(backend.list_dir(&path));
                    }
                    DavCmd::Read(path, start, len, tx) => {
                        let _ = tx.send(backend.read(&path, start, len));
                    }
                    DavCmd::Stop => break,
                }
            }
        });

        let client = DavClient { tx: cmd_tx };
        let thread = thread::spawn(move || {
            for incoming in listener.incoming() {
                // A stop message (or a dropped `DavServer`) ends the accept loop; `stop()` then
                // connects once to wake the blocking `accept`.
                if !matches!(stop_rx.try_recv(), Err(TryRecvError::Empty)) {
                    break;
                }
                let Ok(stream) = incoming else {
                    continue;
                };
                let c = client.clone();
                // Connection threads exit on EOF, read timeout, or once the backend has stopped.
                thread::spawn(move || {
                    let _ = handle_connection(stream, &c);
                });
            }
            let _ = client.tx.send(DavCmd::Stop);
            let _ = backend_thread.join();
        });

        Ok(Self { addr, stop, thread })
    }

    fn stop(self) {
        let _ = self.stop.send(());
        let _ = TcpStream::connect_timeout(&self.addr, Duration::from_millis(200));
        let _ = self.thread.join();
    }
}

/// Active localhost WebDAV server + mounted macOS directory for `NSOpenPanel`.
pub struct GuestWebDavMount {
    pub mount_path: PathBuf,
    pub initial_path: PathBuf,
    pub online: bool,
    /// `None` once unmounted.
    server: Option<DavServer>,
}

impl GuestWebDavMount {
    /// Start an ephemeral read-only localhost WebDAV server for `disk` and mount it via
    /// `/sbin/mount_webdav -S -o rdonly,nobrowse` so macOS `NSOpenPanel` can browse it natively.
    pub fn mount(disk: &Path, volume_name: &str) -> Result<Self> {
        let backend = DavBackend::open(disk)?;
        let online = matches!(backend, DavBackend::Online(_));
        let server = DavServer::spawn(backend)?;

        let seq = MOUNT_SEQ.fetch_add(1, Ordering::Relaxed);
        let mount_path =
            std::env::temp_dir().join(format!("vmm-browse-{}-{seq}", std::process::id()));
        if let Err(err) = fs::create_dir_all(&mount_path) {
            server.stop();
            return Err(err)
                .with_context(|| format!("failed to create mountpoint '{}'", mount_path.display()));
        }

        let url = format!("http://127.0.0.1:{}/", server.addr.port());
        let out = Command::new("/sbin/mount_webdav")
            .args(["-S", "-v", &sanitize_volume_name(volume_name), "-o", "rdonly,nobrowse", &url])
            .arg(&mount_path)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .output();
        if !matches!(&out, Ok(o) if o.status.success()) {
            server.stop();
            let _ = fs::remove_dir(&mount_path);
            let out = out.context("failed to launch /sbin/mount_webdav")?;
            let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
            bail!(
                "mount_webdav failed (exit {}): {}",
                out.status.code().unwrap_or(-1),
                if stderr.is_empty() { "unknown error" } else { &stderr }
            );
        }

        let home_candidate = mount_path.join("home").join("debian");
        let initial_path = if home_candidate.is_dir() {
            home_candidate
        } else {
            mount_path.clone()
        };

        Ok(Self {
            mount_path,
            initial_path,
            online,
            server: Some(server),
        })
    }

    pub fn unmount(&mut self) {
        let Some(server) = self.server.take() else {
            return;
        };

        // Unmount the macOS WebDAV mount while the server is still alive to answer it.
        let status = Command::new("/sbin/umount")
            .arg(&self.mount_path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        if !matches!(status, Ok(s) if s.success()) {
            let _ = Command::new("/usr/sbin/diskutil")
                .args(["unmount", "force"])
                .arg(&self.mount_path)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }

        server.stop();
        let _ = fs::remove_dir(&self.mount_path);
    }
}

impl Drop for GuestWebDavMount {
    fn drop(&mut self) {
        self.unmount();
    }
}

/// Read one CRLF/LF-terminated line (without the terminator), bounded by `MAX_LINE_BYTES`.
/// `Ok(None)` means EOF.
fn read_http_line(reader: &mut BufReader<TcpStream>) -> Result<Option<String>> {
    let mut line = String::new();
    if reader.by_ref().take(MAX_LINE_BYTES).read_line(&mut line)? == 0 {
        return Ok(None);
    }
    if !line.ends_with('\n') && line.len() as u64 >= MAX_LINE_BYTES {
        bail!("HTTP line too long");
    }
    let trimmed = line.trim_end_matches(['\r', '\n']).len();
    line.truncate(trimmed);
    Ok(Some(line))
}

fn handle_connection(stream: TcpStream, backend: &DavClient) -> Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(15)))?;
    stream.set_write_timeout(Some(Duration::from_secs(15)))?;
    let _ = stream.set_nodelay(true);

    let mut out = stream.try_clone()?;
    let mut reader = BufReader::new(stream);

    while let Some(req_line) = read_http_line(&mut reader)? {
        if req_line.is_empty() {
            continue;
        }
        let mut parts = req_line.split_whitespace();
        let method = parts.next().unwrap_or("").to_ascii_uppercase();
        let raw_target = parts.next().unwrap_or("/");

        let mut headers: HashMap<String, String> = HashMap::new();
        while let Some(line) = read_http_line(&mut reader)? {
            if line.is_empty() {
                break;
            }
            if headers.len() >= MAX_HEADERS {
                bail!("too many HTTP headers");
            }
            if let Some((k, v)) = line.split_once(':') {
                headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
            }
        }

        // Drain any request body (e.g. a PROPFIND XML body) so keep-alive stays synchronized.
        let body_len = match headers.get("content-length").map(|v| v.parse::<u64>()) {
            None => 0,
            Some(Ok(n)) if n <= MAX_BODY_BYTES => n,
            Some(Ok(_)) => return write_simple(&mut out, "413 Payload Too Large", &[], b""),
            Some(Err(_)) => return write_simple(&mut out, "400 Bad Request", &[], b""),
        };
        if io::copy(&mut reader.by_ref().take(body_len), &mut io::sink())? < body_len {
            break;
        }

        // Chunked bodies are not parsed, so the connection cannot be reused after them.
        let close_conn = headers.contains_key("transfer-encoding")
            || headers
                .get("connection")
                .is_some_and(|v| v.eq_ignore_ascii_case("close"));

        let path_only = raw_target.split('?').next().unwrap_or("/");
        let guest_path = normalize_guest_path(&percent_decode(path_only));

        match method.as_str() {
            "OPTIONS" => write_simple(
                &mut out,
                "200 OK",
                &[
                    ("DAV", "1"),
                    ("Allow", "OPTIONS, GET, HEAD, PROPFIND"),
                    ("MS-Author-Via", "DAV"),
                ],
                b"",
            )?,
            "PROPFIND" => {
                let depth = headers.get("depth").map_or("1", String::as_str);
                handle_propfind(&mut out, backend, &guest_path, depth)?;
            }
            "HEAD" | "GET" => {
                let range = headers.get("range").map(String::as_str);
                handle_get_or_head(&mut out, backend, &guest_path, range, method == "HEAD")?;
            }
            "PROPPATCH" | "MKCOL" | "PUT" | "DELETE" | "COPY" | "MOVE" | "LOCK" | "UNLOCK" => {
                write_simple(&mut out, "403 Forbidden", &[], b"")?;
            }
            _ => write_simple(&mut out, "405 Method Not Allowed", &[], b"")?,
        }

        if close_conn {
            break;
        }
    }
    Ok(())
}

const XML_CONTENT_TYPE: (&str, &str) = ("Content-Type", "application/xml; charset=\"utf-8\"");

fn handle_propfind(out: &mut TcpStream, backend: &DavClient, guest_path: &str, depth: &str) -> Result<()> {
    let Some(entry) = backend.stat(guest_path)? else {
        return write_simple(out, "404 Not Found", &[], b"");
    };
    let xml = if depth == "0" || !entry.is_dir {
        render_multistatus(std::slice::from_ref(&entry))
    } else {
        let Some((dir, children)) = backend.list_dir(guest_path)? else {
            return write_simple(out, "404 Not Found", &[], b"");
        };
        let mut all = vec![dir];
        all.extend(children);
        render_multistatus(&all)
    };
    write_simple(out, "207 Multi-Status", &[XML_CONTENT_TYPE], xml.as_bytes())
}

fn handle_get_or_head(
    out: &mut TcpStream,
    backend: &DavClient,
    guest_path: &str,
    range: Option<&str>,
    head_only: bool,
) -> Result<()> {
    let Some(entry) = backend.stat(guest_path)? else {
        return write_simple(out, "404 Not Found", &[], b"");
    };
    if entry.is_dir {
        return write_simple(out, "200 OK", &[("Content-Type", "text/plain")], b"");
    }

    let total = entry.size;
    let (status, start, len, content_range) = match range.filter(|_| !head_only) {
        None => ("200 OK", 0, total, None),
        Some(spec) => {
            let Some((start, end)) = parse_byte_range(spec, total) else {
                let cr = format!("bytes */{total}");
                return write_simple(out, "416 Range Not Satisfiable", &[("Content-Range", &cr)], b"");
            };
            let cr = format!("bytes {start}-{end}/{total}");
            ("206 Partial Content", start, end - start + 1, Some(cr))
        }
    };

    let modified = format_http_date(entry.modified_at);
    let mut headers = vec![
        ("Content-Type", "application/octet-stream"),
        ("Accept-Ranges", "bytes"),
        ("Last-Modified", modified.as_str()),
    ];
    if let Some(cr) = &content_range {
        headers.push(("Content-Range", cr));
    }
    write_head(out, status, &headers, len)?;
    if head_only {
        return Ok(());
    }

    // Stream the body; `Content-Length` is already promised, so a file that shrinks mid-read
    // aborts the connection instead of sending a short or desynchronized response.
    let end = start + len;
    let mut pos = start;
    while pos < end {
        let want = (end - pos).min(CHUNK_BYTES);
        let mut chunk = backend
            .read(guest_path, pos, want)?
            .filter(|c| !c.is_empty())
            .ok_or_else(|| anyhow!("'{guest_path}' changed while it was being read"))?;
        chunk.truncate(want as usize);
        out.write_all(&chunk)?;
        pos += chunk.len() as u64;
    }
    Ok(())
}

fn write_head(out: &mut TcpStream, status: &str, headers: &[(&str, &str)], content_len: u64) -> Result<()> {
    let mut head = format!("HTTP/1.1 {status}\r\n");
    for (k, v) in headers {
        let _ = write!(head, "{k}: {v}\r\n");
    }
    let _ = write!(head, "Content-Length: {content_len}\r\n\r\n");
    out.write_all(head.as_bytes())?;
    Ok(())
}

fn write_simple(out: &mut TcpStream, status: &str, headers: &[(&str, &str)], body: &[u8]) -> Result<()> {
    write_head(out, status, headers, body.len() as u64)?;
    out.write_all(body)?;
    Ok(())
}

fn render_multistatus(entries: &[DavEntry]) -> String {
    let mut xml = String::with_capacity(entries.len() * 260 + 128);
    xml.push_str("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n");
    for e in entries {
        let mut href = percent_encode_path(&e.path);
        if e.is_dir && !href.ends_with('/') {
            href.push('/');
        }
        let display = if e.name.is_empty() { "/" } else { e.name.as_str() };
        let _ = write!(
            xml,
            "<D:response><D:href>{}</D:href><D:propstat><D:prop><D:displayname>{}</D:displayname>",
            xml_escape(&href),
            xml_escape(display)
        );
        if e.is_dir {
            xml.push_str("<D:resourcetype><D:collection/></D:resourcetype>");
        } else {
            let _ = write!(
                xml,
                "<D:resourcetype/><D:getcontentlength>{}</D:getcontentlength><D:getcontenttype>application/octet-stream</D:getcontenttype>",
                e.size
            );
        }
        let _ = write!(
            xml,
            "<D:getlastmodified>{}</D:getlastmodified><D:creationdate>{}</D:creationdate>",
            format_http_date(e.modified_at),
            format_iso_date(e.modified_at)
        );
        xml.push_str("</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>\n");
    }
    xml.push_str("</D:multistatus>\n");
    xml
}

fn base_name(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or("")
}

fn is_macos_synthetic_probe(norm_path: &str) -> bool {
    let base = base_name(norm_path);
    base.starts_with("._")
        || matches!(
            base,
            ".DS_Store"
                | ".localized"
                | ".Spotlight-V100"
                | ".Trashes"
                | ".fseventsd"
                | ".TemporaryItems"
                | ".VolumeIcon.icns"
                | "Icon\r"
        )
}

/// Collapse `.`, `..`, and empty segments into an absolute path that can never escape `/`.
fn normalize_guest_path(raw: &str) -> String {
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

fn parent_guest_path(norm: &str) -> String {
    match norm.rsplit_once('/') {
        Some((parent, _)) if !parent.is_empty() => parent.to_string(),
        _ => "/".to_string(),
    }
}

fn join_guest_path(dir: &str, name: &str) -> String {
    if dir == "/" {
        format!("/{name}")
    } else {
        format!("{dir}/{name}")
    }
}

fn sanitize_volume_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|c| !matches!(c, '/' | ':' | '\0' | '\r' | '\n'))
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        "Debian VM".to_string()
    } else {
        trimmed.to_string()
    }
}

fn percent_decode(input: &str) -> String {
    let mut out = Vec::with_capacity(input.len());
    let mut bytes = input.bytes();
    while let Some(b) = bytes.next() {
        if b == b'%' {
            let mut ahead = bytes.clone();
            if let (Some(hi), Some(lo)) = (
                ahead.next().and_then(hex_val),
                ahead.next().and_then(hex_val),
            ) {
                out.push((hi << 4) | lo);
                bytes = ahead;
                continue;
            }
        }
        out.push(b);
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn percent_encode_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len() + 8);
    for b in path.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~') {
            out.push(char::from(b));
        } else {
            let _ = write!(out, "%{b:02X}");
        }
    }
    out
}

fn xml_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            // Control characters (legal in Linux file names) would make the whole XML invalid.
            c if c.is_control() && !matches!(c, '\t' | '\n' | '\r') => out.push('\u{FFFD}'),
            _ => out.push(ch),
        }
    }
    out
}

fn parse_byte_range(header: &str, total: u64) -> Option<(u64, u64)> {
    if total == 0 {
        return None;
    }
    let spec = header.strip_prefix("bytes=")?.split(',').next()?.trim();
    let (a, b) = spec.split_once('-')?;
    if a.is_empty() {
        let suffix = b.parse::<u64>().ok()?;
        if suffix == 0 {
            return None;
        }
        let start = total.saturating_sub(suffix);
        Some((start, total - 1))
    } else {
        let start = a.parse::<u64>().ok()?;
        if start >= total {
            return None;
        }
        let end = if b.is_empty() {
            total - 1
        } else {
            b.parse::<u64>().ok()?.min(total - 1)
        };
        if start > end {
            return None;
        }
        Some((start, end))
    }
}

/// Howard Hinnant's civil-from-days algorithm: zero-dependency UTC date formatting.
fn civil_from_epoch(epoch_sec: i64) -> (i64, u32, u32, u32, u32, u32, usize) {
    let secs = epoch_sec.max(0);
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400) as u32;
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;
    let wday = ((days + 4).rem_euclid(7)) as usize; // 1970-01-01 was Thursday (4)

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = (if mp < 10 { mp + 3 } else { mp - 9 }) as u32;
    let year = y + if m <= 2 { 1 } else { 0 };
    (year, m, d, hour, min, sec, wday)
}

fn format_http_date(epoch_sec: i64) -> String {
    const WDAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    let (y, m, d, hh, mm, ss, wday) = civil_from_epoch(epoch_sec);
    let mon = MONTHS[(m.saturating_sub(1) as usize).min(11)];
    format!(
        "{}, {:02} {} {:04} {:02}:{:02}:{:02} GMT",
        WDAYS[wday], d, mon, y, hh, mm, ss
    )
}

fn format_iso_date(epoch_sec: i64) -> String {
    let (y, m, d, hh, mm, ss, _) = civil_from_epoch(epoch_sec);
    format!("{y:04}-{m:02}-{d:02}T{hh:02}:{mm:02}:{ss:02}Z")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn http_and_iso_dates_format_correctly() {
        assert_eq!(format_http_date(0), "Thu, 01 Jan 1970 00:00:00 GMT");
        assert_eq!(format_iso_date(0), "1970-01-01T00:00:00Z");
        assert_eq!(
            format_http_date(1_700_000_000),
            "Tue, 14 Nov 2023 22:13:20 GMT"
        );
    }

    #[test]
    fn percent_encoding_and_decoding_roundtrip() {
        let p = "/home/debian/My Folder/日本語 & notes.txt";
        let enc = percent_encode_path(p);
        assert!(enc.contains("%20"));
        assert!(!enc.contains(' '));
        assert_eq!(percent_decode(&enc), p);
    }

    #[test]
    fn synthetic_probes_are_fast_rejected() {
        assert!(is_macos_synthetic_probe("/home/debian/._collection.anki2"));
        assert!(is_macos_synthetic_probe("/home/debian/.DS_Store"));
        assert!(!is_macos_synthetic_probe("/home/debian/.local/share/Anki2"));
    }

    #[test]
    fn byte_ranges_parse_properly() {
        assert_eq!(parse_byte_range("bytes=0-99", 1000), Some((0, 99)));
        assert_eq!(parse_byte_range("bytes=500-", 1000), Some((500, 999)));
        assert_eq!(parse_byte_range("bytes=-100", 1000), Some((900, 999)));
        assert_eq!(parse_byte_range("bytes=1000-1005", 1000), None);
    }

    #[test]
    fn webdav_server_serves_options_propfind_and_get_from_offline_disk() -> Result<()> {
        let tmp = std::env::temp_dir().join(format!(
            "vmm-webdav-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp)?;
        let disk = tmp.join("disk.img");
        fs::write(&disk, crate::offline_fs::tests::build_synthetic_ext4())?;

        let backend = DavBackend::open(&disk)?;
        let server = DavServer::spawn(backend)?;
        let addr = server.addr;

        let send_raw = |req: &str| -> Result<String> {
            let mut s = TcpStream::connect(addr)?;
            s.write_all(req.as_bytes())?;
            s.flush()?;
            let mut buf = Vec::new();
            s.read_to_end(&mut buf)?;
            Ok(String::from_utf8_lossy(&buf).into_owned())
        };

        let opt = send_raw("OPTIONS / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")?;
        assert!(opt.starts_with("HTTP/1.1 200 OK"), "{opt}");
        assert!(opt.contains("DAV: 1"), "{opt}");

        let prop = send_raw(
            "PROPFIND /home/debian/ HTTP/1.1\r\nHost: 127.0.0.1\r\nDepth: 1\r\nConnection: close\r\n\r\n",
        )?;
        assert!(prop.starts_with("HTTP/1.1 207 Multi-Status"), "{prop}");
        assert!(prop.contains("<D:href>/home/debian/</D:href>"), "{prop}");
        assert!(prop.contains("<D:collection/>"), "{prop}");

        let ds = send_raw(
            "PROPFIND /home/debian/.DS_Store HTTP/1.1\r\nHost: 127.0.0.1\r\nDepth: 0\r\nConnection: close\r\n\r\n",
        )?;
        assert!(ds.starts_with("HTTP/1.1 404 Not Found"), "{ds}");

        let get = send_raw("GET /home/debian/latest.txt HTTP/1.1\r\nConnection: close\r\n\r\n")?;
        assert!(get.starts_with("HTTP/1.1 200 OK"), "{get}");
        assert!(get.ends_with("\r\n\r\nhello from offline ext4!"), "{get}");

        let part = send_raw(
            "GET /home/debian/notes.txt HTTP/1.1\r\nRange: bytes=6-9\r\nConnection: close\r\n\r\n",
        )?;
        assert!(part.starts_with("HTTP/1.1 206 Partial Content"), "{part}");
        assert!(part.contains("Content-Range: bytes 6-9/24"), "{part}");
        assert!(part.ends_with("\r\n\r\nfrom"), "{part}");

        let head = send_raw("HEAD /home/debian/notes.txt HTTP/1.1\r\nConnection: close\r\n\r\n")?;
        assert!(head.contains("Content-Length: 24\r\n\r\n") && head.ends_with("\r\n\r\n"), "{head}");

        server.stop();
        let _ = fs::remove_dir_all(&tmp);
        Ok(())
    }

    #[test]
    #[ignore = "mounts a real macOS webdavfs volume via /sbin/mount_webdav"]
    fn mount_webdav_exposes_offline_disk_to_macos_filesystem() -> Result<()> {
        let tmp = std::env::temp_dir().join(format!(
            "vmm-webdav-mount-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp)?;
        let disk = tmp.join("disk.img");
        fs::write(&disk, crate::offline_fs::tests::build_synthetic_ext4())?;

        let mut mount = GuestWebDavMount::mount(&disk, "Test Debian VM")?;
        assert!(mount.initial_path.is_dir(), "expected /home/debian dir at {:?}", mount.initial_path);

        let names: Vec<String> = fs::read_dir(&mount.initial_path)?
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(
            names.iter().any(|n| n == "notes.txt"),
            "expected notes.txt in mounted WebDAV dir, got: {names:?}"
        );

        let notes = fs::read_to_string(mount.initial_path.join("notes.txt"))?;
        assert!(!notes.is_empty(), "expected readable file content over webdavfs");

        let mount_path = mount.mount_path.clone();
        mount.unmount();
        assert!(!mount_path.exists(), "mountpoint should be cleaned up after unmount");

        let _ = fs::remove_dir_all(&tmp);
        Ok(())
    }
}
