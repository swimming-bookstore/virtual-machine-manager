//! Loopback TCP control server (`control.json`) allowing MCP and CLI clients to query and
//! drive the live macOS `LibraryModel` while keeping socket I/O, auth, cloning, offline VM
//! configuration, and JSON serialization inside Rust — coordinated purely via `mpsc` channels
//! (zero mutexes).

use std::collections::BTreeMap;
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, Sender, SyncSender, TryRecvError};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};

use crate::ffi::VmmNotifyFn;
use crate::snapshot::{self, LiveMachineState};
use crate::{
    json_opt_str as opt_trimmed_str, json_opt_u32 as opt_u32, json_opt_u64 as opt_u64,
    json_parse_shares as parse_shares,
};

const CONTROL_FILE: &str = "control.json";
const CONTROL_PARTIAL: &str = ".control.json.partial";
const MAX_LINE_BYTES: usize = 1_048_576;

enum BridgeCmd {
    Ask {
        json: String,
        reply_tx: SyncSender<Value>,
    },
    Reply {
        req_id: u64,
        json: String,
    },
    Stop,
}

struct Inner {
    support: PathBuf,
    token: String,
    cmd_tx: Sender<BridgeCmd>,
}

pub struct ControlServer {
    inner: Arc<Inner>,
    port: u16,
    req_rx: Receiver<(u64, String)>,
    stop_tx: Sender<()>,
}

impl ControlServer {
    pub fn info_path(support: &Path) -> PathBuf {
        support.join(CONTROL_FILE)
    }

    pub fn start(support: PathBuf, notify: VmmNotifyFn, ctx: u64) -> Result<Self> {
        let listener =
            TcpListener::bind("127.0.0.1:0").context("failed to bind loopback control socket")?;
        let port = listener
            .local_addr()
            .context("failed to read control socket port")?
            .port();
        let token = snapshot::random_token_hex();
        write_control_file(&support, port, &token)?;

        let (cmd_tx, req_rx) = spawn_bridge_router(notify, ctx);
        let inner = Arc::new(Inner {
            support,
            token,
            cmd_tx,
        });

        let (stop_tx, stop_rx) = mpsc::channel();
        let accept_inner = Arc::clone(&inner);
        thread::spawn(move || accept_loop(listener, accept_inner, stop_rx));

        Ok(Self {
            inner,
            port,
            req_rx,
            stop_tx,
        })
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn next_request(&self) -> Option<(u64, String)> {
        self.req_rx.try_recv().ok()
    }

    pub fn reply(&self, req_id: u64, reply_json: &str) {
        let _ = self.inner.cmd_tx.send(BridgeCmd::Reply {
            req_id,
            json: reply_json.to_string(),
        });
    }
}

/// If a live `ControlServer` (`control.json`) is reachable in `support`, send `req` and return its reply.
pub fn try_send_control(support: &Path, req: Value, timeout: Duration) -> Option<Result<Value>> {
    let text = fs::read_to_string(ControlServer::info_path(support)).ok()?;
    let info: Value = serde_json::from_str(&text).ok()?;
    let port = u16::try_from(info.get("port")?.as_u64()?).ok()?;
    let token = info.get("token")?.as_str()?.to_string();
    if port == 0 || token.is_empty() {
        return None;
    }
    let ping = send_raw(port, &token, json!({"op": "ping"}), Duration::from_millis(800)).ok()?;
    if ping.get("ok").and_then(Value::as_bool) != Some(true) {
        return None;
    }
    Some(send_raw(port, &token, req, timeout))
}

fn send_raw(port: u16, token: &str, mut req: Value, timeout: Duration) -> Result<Value> {
    req["token"] = json!(token);
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|err| anyhow!("cannot connect to control port: {err}"))?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
    let mut bytes = serde_json::to_vec(&req)?;
    bytes.push(b'\n');
    stream.write_all(&bytes)?;
    stream.flush()?;
    let line = read_line(&mut stream, MAX_LINE_BYTES)
        .ok_or_else(|| anyhow!("empty reply from Virtual Machine Manager"))?;
    Ok(serde_json::from_slice(&line)?)
}

impl Drop for ControlServer {
    fn drop(&mut self) {
        let _ = self.stop_tx.send(());
        let _ = self.inner.cmd_tx.send(BridgeCmd::Stop);
        remove_control_file_if_owned(&self.inner.support);
        // Wake the blocking `accept()` so the loop observes the stop signal.
        let addr = SocketAddr::from(([127, 0, 0, 1], self.port));
        if let Ok(stream) = TcpStream::connect_timeout(&addr, Duration::from_millis(100)) {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }
}

fn spawn_bridge_router(
    notify: VmmNotifyFn,
    ctx: u64,
) -> (Sender<BridgeCmd>, Receiver<(u64, String)>) {
    let (cmd_tx, cmd_rx) = mpsc::channel::<BridgeCmd>();
    let (req_tx, req_rx) = mpsc::channel::<(u64, String)>();
    thread::spawn(move || {
        let mut next_id: u64 = 1;
        let mut waiters: BTreeMap<u64, SyncSender<Value>> = BTreeMap::new();
        while let Ok(cmd) = cmd_rx.recv() {
            match cmd {
                BridgeCmd::Ask { json, reply_tx } => {
                    let req_id = next_id;
                    next_id += 1;
                    if req_tx.send((req_id, json)).is_err() {
                        break;
                    }
                    waiters.insert(req_id, reply_tx);
                    notify(ctx);
                }
                BridgeCmd::Reply { req_id, json } => {
                    if let Some(tx) = waiters.remove(&req_id) {
                        let value = serde_json::from_str::<Value>(&json).unwrap_or_else(
                            |e| json!({"ok": false, "error": format!("Invalid host reply: {e}")}),
                        );
                        let _ = tx.send(value);
                    }
                }
                BridgeCmd::Stop => break,
            }
        }
    });
    (cmd_tx, req_rx)
}

fn write_control_file(support: &Path, port: u16, token: &str) -> Result<()> {
    fs::create_dir_all(support)?;
    let payload = json!({
        "port": port,
        "pid": std::process::id(),
        "token": token,
    });
    let bytes = serde_json::to_vec(&payload)?;
    let tmp = support.join(CONTROL_PARTIAL);
    let dest = ControlServer::info_path(support);
    let _ = fs::remove_file(&tmp);
    {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
    }
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))?;
    if let Err(err) = fs::rename(&tmp, &dest) {
        let _ = fs::remove_file(&tmp);
        return Err(err.into());
    }
    fs::set_permissions(&dest, fs::Permissions::from_mode(0o600))?;
    Ok(())
}

fn remove_control_file_if_owned(support: &Path) {
    let dest = ControlServer::info_path(support);
    let Ok(text) = fs::read_to_string(&dest) else {
        return;
    };
    let Ok(val) = serde_json::from_str::<Value>(&text) else {
        return;
    };
    if val.get("pid").and_then(Value::as_u64) == Some(u64::from(std::process::id())) {
        let _ = fs::remove_file(&dest);
    }
}

fn accept_loop(listener: TcpListener, inner: Arc<Inner>, stop_rx: Receiver<()>) {
    for incoming in listener.incoming() {
        if !matches!(stop_rx.try_recv(), Err(TryRecvError::Empty)) {
            break;
        }
        match incoming {
            Ok(stream) => {
                let client_inner = Arc::clone(&inner);
                thread::spawn(move || handle_client(stream, &client_inner));
            }
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => {}
            // Back off on persistent errors (e.g. fd exhaustion) instead of spinning.
            Err(_) => thread::sleep(Duration::from_millis(50)),
        }
    }
}

fn handle_client(mut stream: TcpStream, inner: &Inner) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(10)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
    let reply = match read_line(&mut stream, MAX_LINE_BYTES)
        .and_then(|line| serde_json::from_slice::<Value>(&line).ok())
    {
        Some(Value::Object(map)) => dispatch_request(inner, &Value::Object(map)),
        _ => json!({"ok": false, "error": "Invalid control request."}),
    };
    if let Ok(mut out) = serde_json::to_vec(&reply) {
        out.push(b'\n');
        let _ = stream.write_all(&out);
        let _ = stream.flush();
    }
    let _ = stream.shutdown(Shutdown::Both);
}

fn read_line(stream: &mut TcpStream, max_bytes: usize) -> Option<Vec<u8>> {
    let mut acc = Vec::new();
    let mut chunk = [0u8; 4096];
    while acc.len() < max_bytes {
        match stream.read(&mut chunk) {
            Ok(0) => return if acc.is_empty() { None } else { Some(acc) },
            Ok(n) => {
                if let Some(pos) = chunk[..n].iter().position(|&b| b == b'\n') {
                    acc.extend_from_slice(&chunk[..pos]);
                    return Some(acc);
                }
                acc.extend_from_slice(&chunk[..n]);
            }
            Err(err) if err.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => return None,
        }
    }
    None
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.len() != bb.len() || ab.is_empty() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn ask_host(inner: &Inner, req: Value) -> Result<Value> {
    let (reply_tx, reply_rx) = mpsc::sync_channel(1);
    inner
        .cmd_tx
        .send(BridgeCmd::Ask {
            json: req.to_string(),
            reply_tx,
        })
        .map_err(|_| anyhow!("Control server stopped."))?;
    match reply_rx.recv_timeout(Duration::from_secs(60)) {
        Ok(val) => Ok(val),
        Err(mpsc::RecvTimeoutError::Disconnected) => Err(anyhow!("Control server stopped.")),
        Err(mpsc::RecvTimeoutError::Timeout) => {
            Err(anyhow!("Timed out waiting for Virtual Machine Manager."))
        }
    }
}

fn dispatch_request(inner: &Inner, req: &Value) -> Value {
    let Some(provided) = req.get("token").and_then(Value::as_str) else {
        return json!({"ok": false, "error": "Unauthorized control token."});
    };
    if !constant_time_eq(provided, &inner.token) {
        return json!({"ok": false, "error": "Unauthorized control token."});
    }

    let op = req.get("op").and_then(Value::as_str).unwrap_or("");
    if op == "ping" {
        return json!({"ok": true, "pid": std::process::id()});
    }

    let outcome = match op {
        "list" => handle_list(inner),
        "create" => handle_create(inner, req),
        "control" => handle_control(inner, req),
        "sync-shares" => handle_sync_shares(inner, req),
        "sync-ports" => handle_sync_ports(inner, req),
        "checkpoint" => handle_checkpoint(inner, req),
        "memory-changed" => handle_memory_changed(inner, req),
        _ => Ok(json!({"ok": false, "error": format!("Unknown operation '{op}'.")})),
    };
    outcome.unwrap_or_else(|err| json!({"ok": false, "error": err.to_string()}))
}

fn handle_list(inner: &Inner) -> Result<Value> {
    let host = ask_host(inner, json!({"op": "list"}))?;
    if !host_ok(&host) {
        return Ok(host);
    }
    let snapshot_ready = host
        .get("snapshotReady")
        .and_then(Value::as_bool)
        .unwrap_or_else(|| snapshot::golden_ready(&inner.support));
    let max_cpu = opt_u32(&host, "maxCPU");
    let max_mem = opt_u32(&host, "maxMemoryGB");
    let live_map = host.get("live").and_then(Value::as_object);

    let machines: Vec<Value> = snapshot::list_machines(&inner.support)
        .into_iter()
        .map(|entry| {
            let live = parse_live_state(
                live_map.and_then(|m| m.get(&entry.key).or_else(|| m.get(&entry.disk))),
                entry.paused,
                max_cpu,
                max_mem,
            );
            snapshot::describe_machine(&inner.support, &entry, Some(&live))
        })
        .collect();

    Ok(json!({
        "ok": true,
        "snapshotReady": snapshot_ready,
        "machines": machines,
    }))
}

fn handle_create(inner: &Inner, req: &Value) -> Result<Value> {
    let name = opt_trimmed_str(req, "name");
    let from = opt_trimmed_str(req, "from")
        .or_else(|| opt_trimmed_str(req, "cloneFrom"))
        .or_else(|| opt_trimmed_str(req, "clone_from"));
    let cpu = opt_u32(req, "cpu");
    let memory_gb = opt_u32(req, "memoryGB").or_else(|| opt_u32(req, "memory_gb"));
    let disk_gb = opt_u64(req, "diskGB").or_else(|| opt_u64(req, "disk_gb"));
    let shares = match parse_shares(req) {
        Ok(s) => s,
        Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
    };
    let should_start = req.get("start").and_then(Value::as_bool).unwrap_or(true);

    let pre = ask_host(
        inner,
        json!({
            "op": "pre-create",
            "from": from,
        }),
    )?;
    if !host_ok(&pre) {
        return Ok(pre);
    }

    let clamped_cpu = clamp_opt(cpu, opt_u32(&pre, "minCPU"), opt_u32(&pre, "maxCPU"));
    let clamped_mem = clamp_opt(
        memory_gb,
        opt_u32(&pre, "minMemoryGB"),
        opt_u32(&pre, "maxMemoryGB"),
    );

    let saved = match snapshot::clone_machine_from(&inner.support, name.as_deref(), from.as_deref())
    {
        Ok(saved) => saved,
        Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
    };

    if let Err(err) = snapshot::configure_offline_machine(
        &saved.disk,
        clamped_cpu,
        clamped_mem,
        disk_gb,
        shares.as_deref(),
    ) {
        let _ = snapshot::delete_machine(&inner.support, &saved.disk);
        return Ok(json!({"ok": false, "error": err.to_string()}));
    }

    if req
        .get("deleteProtected")
        .or_else(|| req.get("delete_protected"))
        .and_then(Value::as_bool)
        .unwrap_or(false)
    {
        let _ = snapshot::set_delete_protected(&saved.disk, true);
    }

    let disk_str = saved.disk.display().to_string();
    let post = ask_host(
        inner,
        json!({
            "op": "post-create",
            "disk": disk_str,
            "start": should_start,
        }),
    )?;
    if !host_ok(&post) {
        return Ok(post);
    }
    Ok(attach_machine_to_reply(&inner.support, &disk_str, &post))
}

fn handle_control(inner: &Inner, req: &Value) -> Result<Value> {
    let Some(query) = opt_trimmed_str(req, "vm") else {
        return Ok(json!({"ok": false, "error": "Parameter 'vm' is required."}));
    };
    let Ok(entry) = snapshot::resolve_machine(&inner.support, &query) else {
        return Ok(json!({"ok": false, "error": format!("Virtual machine '{query}' not found.")}));
    };
    let action = req
        .get("action")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();

    match action.as_str() {
        "configure" => {
            let cpu = opt_u32(req, "cpu");
            let memory_gb = opt_u32(req, "memoryGB").or_else(|| opt_u32(req, "memory_gb"));
            let disk_gb = opt_u64(req, "diskGB").or_else(|| opt_u64(req, "disk_gb"));
            let memory_balloon = req
                .get("memoryBalloon")
                .or_else(|| req.get("memory_balloon"))
                .and_then(Value::as_bool);
            let shares = match parse_shares(req) {
                Ok(s) => s,
                Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
            };
            let offline_hw = cpu.is_some() || memory_gb.is_some() || disk_gb.is_some();

            if !offline_hw && (shares.is_some() || memory_balloon.is_some()) {
                if shares.is_none() {
                    if let Some(enabled) = memory_balloon {
                        if let Err(err) =
                            snapshot::set_memory_balloon_enabled(Path::new(&entry.disk), enabled)
                        {
                            return Ok(json!({"ok": false, "error": err.to_string()}));
                        }
                    }
                    let post = ask_host(
                        inner,
                        json!({
                            "op": "reload-balloon",
                            "disk": entry.disk,
                        }),
                    )?;
                    if !host_ok(&post) {
                        return Ok(post);
                    }
                    return Ok(attach_machine_to_reply(&inner.support, &entry.disk, &post));
                }
                if crate::share::has_mux_marker(Path::new(&entry.disk)) {
                    if let Some(enabled) = memory_balloon {
                        if let Err(err) =
                            snapshot::set_memory_balloon_enabled(Path::new(&entry.disk), enabled)
                        {
                            return Ok(json!({"ok": false, "error": err.to_string()}));
                        }
                        let _ = ask_host(
                            inner,
                            json!({
                                "op": "reload-balloon",
                                "disk": entry.disk,
                            }),
                        );
                    }
                    if let Some(items) = shares.as_deref() {
                        if let Err(err) = crate::share::save(Path::new(&entry.disk), items) {
                            return Ok(json!({"ok": false, "error": err.to_string()}));
                        }
                    }
                    return sync_shares_with_host(inner, &entry.disk);
                }
            }

            let pre = ask_host(
                inner,
                json!({
                    "op": "pre-configure",
                    "disk": entry.disk,
                    "name": entry.name,
                }),
            )?;
            if !host_ok(&pre) {
                return Ok(pre);
            }
            let clamped_cpu = clamp_opt(cpu, opt_u32(&pre, "minCPU"), opt_u32(&pre, "maxCPU"));
            let clamped_mem = clamp_opt(
                memory_gb,
                opt_u32(&pre, "minMemoryGB"),
                opt_u32(&pre, "maxMemoryGB"),
            );
            if let Err(err) = snapshot::configure_offline_machine(
                Path::new(&entry.disk),
                clamped_cpu,
                clamped_mem,
                disk_gb,
                shares.as_deref(),
            ) {
                return Ok(json!({"ok": false, "error": err.to_string()}));
            }
            if let Some(enabled) = memory_balloon {
                if let Err(err) =
                    snapshot::set_memory_balloon_enabled(Path::new(&entry.disk), enabled)
                {
                    return Ok(json!({"ok": false, "error": err.to_string()}));
                }
            }
            let post = ask_host(
                inner,
                json!({
                    "op": if memory_balloon.is_some() { "reload-balloon" } else { "refresh" },
                    "disk": entry.disk,
                }),
            )?;
            if !host_ok(&post) {
                return Ok(post);
            }
            Ok(attach_machine_to_reply(&inner.support, &entry.disk, &post))
        }
        "rename" => {
            let Some(new_name) = opt_trimmed_str(req, "name") else {
                return Ok(
                    json!({"ok": false, "error": "Parameter 'name' is required for rename."}),
                );
            };
            let post = ask_host(
                inner,
                json!({
                    "op": "vm-action",
                    "action": "rename",
                    "disk": entry.disk,
                    "key": entry.key,
                    "name": new_name,
                }),
            )?;
            if !host_ok(&post) {
                return Ok(post);
            }
            let target_disk = post
                .get("disk")
                .and_then(Value::as_str)
                .unwrap_or(&entry.disk);
            Ok(attach_machine_to_reply(&inner.support, target_disk, &post))
        }
        "delete" => {
            if snapshot::is_delete_protected(Path::new(&entry.disk)) {
                return Ok(json!({
                    "ok": false,
                    "error": format!(
                        "Virtual machine '{}' is delete-protected. Unlock delete protection first.",
                        entry.name
                    )
                }));
            }
            let post = ask_host(
                inner,
                json!({
                    "op": "vm-action",
                    "action": "delete",
                    "disk": entry.disk,
                    "key": entry.key,
                    "name": entry.name,
                }),
            )?;
            Ok(post)
        }
        "protect" | "unprotect" => {
            let protect = action == "protect";
            if let Err(err) = snapshot::set_delete_protected(Path::new(&entry.disk), protect) {
                return Ok(json!({"ok": false, "error": err.to_string()}));
            }
            let post = ask_host(
                inner,
                json!({
                    "op": "refresh",
                    "disk": entry.disk,
                }),
            )?;
            if !host_ok(&post) {
                return Ok(post);
            }
            Ok(attach_machine_to_reply(&inner.support, &entry.disk, &post))
        }
        "start" | "resume" | "pause" | "stop" => {
            let post = ask_host(
                inner,
                json!({
                    "op": "vm-action",
                    "action": action,
                    "disk": entry.disk,
                    "key": entry.key,
                    "name": entry.name,
                }),
            )?;
            if !host_ok(&post) {
                return Ok(post);
            }
            let target_disk = post
                .get("disk")
                .and_then(Value::as_str)
                .unwrap_or(&entry.disk);
            Ok(attach_machine_to_reply(&inner.support, target_disk, &post))
        }
        _ => Ok(json!({"ok": false, "error": format!("Unsupported control action '{action}'.")})),
    }
}

fn handle_sync_shares(inner: &Inner, req: &Value) -> Result<Value> {
    let Some(vm) = opt_trimmed_str(req, "vm") else {
        return Ok(json!({"ok": false, "error": "Parameter 'vm' is required."}));
    };
    let entry = match snapshot::resolve_machine(&inner.support, &vm) {
        Ok(e) => e,
        Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
    };
    sync_shares_with_host(inner, &entry.disk)
}

fn sync_shares_with_host(inner: &Inner, disk: &str) -> Result<Value> {
    let post = ask_host(
        inner,
        json!({
            "op": "reload-shares",
            "disk": disk,
        }),
    )?;
    if !host_ok(&post) {
        return Ok(post);
    }
    let live_obj = post.get("live");
    let state = live_obj
        .and_then(|l| l.get("state"))
        .and_then(Value::as_str)
        .unwrap_or("stopped");
    let ip = live_obj
        .and_then(|l| l.get("ip"))
        .and_then(Value::as_str);
    if state == "running" {
        if let Err(err) = crate::share::sync_live_guest_mounts(Path::new(disk), ip) {
            return Ok(json!({"ok": false, "error": err.to_string()}));
        }
    }
    Ok(attach_machine_to_reply(&inner.support, disk, &post))
}

fn handle_sync_ports(inner: &Inner, req: &Value) -> Result<Value> {
    let Some(vm) = opt_trimmed_str(req, "vm") else {
        return Ok(json!({"ok": false, "error": "Parameter 'vm' is required."}));
    };
    let entry = match snapshot::resolve_machine(&inner.support, &vm) {
        Ok(e) => e,
        Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
    };
    let post = ask_host(
        inner,
        json!({
            "op": "reload-ports",
            "disk": entry.disk,
        }),
    )?;
    if !host_ok(&post) {
        return Ok(post);
    }
    Ok(attach_machine_to_reply(&inner.support, &entry.disk, &post))
}

fn handle_memory_changed(inner: &Inner, req: &Value) -> Result<Value> {
    let disk = if let Some(d) = opt_trimmed_str(req, "disk") {
        d
    } else if let Some(vm) = opt_trimmed_str(req, "vm") {
        match snapshot::resolve_machine(&inner.support, &vm) {
            Ok(e) => e.disk,
            Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
        }
    } else {
        return Ok(json!({"ok": false, "error": "Parameter 'disk' or 'vm' is required."}));
    };
    ask_host(
        inner,
        json!({
            "op": "memory-changed",
            "disk": disk,
        }),
    )
}

fn handle_checkpoint(inner: &Inner, req: &Value) -> Result<Value> {
    let Some(vm) = opt_trimmed_str(req, "vm") else {
        return Ok(json!({"ok": false, "error": "Parameter 'vm' is required."}));
    };
    let action = opt_trimmed_str(req, "action").unwrap_or_default();
    let entry = match snapshot::resolve_machine(&inner.support, &vm) {
        Ok(e) => e,
        Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
    };
    let disk_path = Path::new(&entry.disk);

    let status = ask_host(
        inner,
        json!({
            "op": "checkpoint-status",
            "action": action,
            "disk": entry.disk,
            "name": entry.name,
        }),
    )?;
    if !host_ok(&status) {
        return Ok(status);
    }
    let state = status
        .get("state")
        .and_then(Value::as_str)
        .unwrap_or("stopped");
    let live_ip = opt_trimmed_str(&status, "ip");

    match action.as_str() {
        "create" => {
            let label = opt_trimmed_str(req, "name");
            if state == "running" {
                crate::checkpoint::quiesce_live_guest(disk_path, live_ip.as_deref());
                let (stage_state, stage_preview) =
                    crate::checkpoint::prepare_live_stage_paths(disk_path)?;
                let frozen = ask_host(
                    inner,
                    json!({
                        "op": "live-checkpoint-freeze",
                        "disk": entry.disk,
                        "statePath": stage_state.display().to_string(),
                        "previewPath": stage_preview.display().to_string(),
                    }),
                )?;
                if !host_ok(&frozen) {
                    crate::checkpoint::cleanup_live_stage_paths(disk_path);
                    return Ok(frozen);
                }
                let saved_state = frozen
                    .get("savedState")
                    .and_then(Value::as_bool)
                    .unwrap_or(false)
                    && stage_state.is_file();
                let created = crate::checkpoint::create_from_live_stage(
                    disk_path,
                    label.as_deref(),
                    saved_state.then_some(stage_state.as_path()),
                    Some(stage_preview.as_path()),
                );
                crate::checkpoint::cleanup_live_stage_paths(disk_path);
                let thawed = ask_host(
                    inner,
                    json!({
                        "op": "live-checkpoint-thaw",
                        "disk": entry.disk,
                    }),
                )?;
                let cp = match created {
                    Ok(cp) => cp,
                    Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
                };
                if !host_ok(&thawed) {
                    return Ok(thawed);
                }
                return Ok(json!({
                    "ok": true,
                    "checkpoint": cp,
                    "checkpoints": crate::checkpoint::list(disk_path),
                }));
            }

            match crate::checkpoint::create(disk_path, label.as_deref()) {
                Ok(cp) => {
                    let _ = ask_host(
                        inner,
                        json!({
                            "op": "checkpoint-changed",
                            "disk": entry.disk,
                        }),
                    );
                    Ok(json!({
                        "ok": true,
                        "checkpoint": cp,
                        "checkpoints": crate::checkpoint::list(disk_path),
                    }))
                }
                Err(err) => Ok(json!({"ok": false, "error": err.to_string()})),
            }
        }
        "restore" => {
            let Some(id) = opt_trimmed_str(req, "id") else {
                return Ok(json!({"ok": false, "error": "Parameter 'id' is required for restore."}));
            };
            let was_running = state == "running";
            let pre = ask_host(
                inner,
                json!({
                    "op": "pre-checkpoint-restore",
                    "disk": entry.disk,
                }),
            )?;
            if !host_ok(&pre) {
                return Ok(pre);
            }
            let restored = match crate::checkpoint::restore(disk_path, &id) {
                Ok(cp) => cp,
                Err(err) => return Ok(json!({"ok": false, "error": err.to_string()})),
            };
            let post = ask_host(
                inner,
                json!({
                    "op": "post-checkpoint-restore",
                    "disk": entry.disk,
                    "resume": was_running,
                }),
            )?;
            if !host_ok(&post) {
                return Ok(post);
            }
            Ok(json!({
                "ok": true,
                "restored": restored,
                "checkpoints": crate::checkpoint::list(disk_path),
            }))
        }
        other => Ok(json!({"ok": false, "error": format!("Unsupported checkpoint action '{other}'.")})),
    }
}

fn host_ok(reply: &Value) -> bool {
    reply.get("ok").and_then(Value::as_bool) == Some(true)
}

fn attach_machine_to_reply(support: &Path, disk_or_key: &str, host_reply: &Value) -> Value {
    let max_cpu = opt_u32(host_reply, "maxCPU");
    let max_mem = opt_u32(host_reply, "maxMemoryGB");
    if let Ok(entry) = snapshot::resolve_machine(support, disk_or_key) {
        let live = parse_live_state(host_reply.get("live"), entry.paused, max_cpu, max_mem);
        let machine = snapshot::describe_machine(support, &entry, Some(&live));
        json!({"ok": true, "machine": machine})
    } else {
        json!({"ok": true, "disk": disk_or_key})
    }
}

fn parse_live_state(
    live_obj: Option<&Value>,
    fallback_paused: bool,
    max_cpu: Option<u32>,
    max_memory_gb: Option<u32>,
) -> LiveMachineState {
    let default_state = if fallback_paused { "paused" } else { "stopped" };
    let state = live_obj
        .and_then(|v| v.get("state"))
        .and_then(Value::as_str)
        .unwrap_or(default_state)
        .to_string();
    let ip = live_obj
        .and_then(|v| v.get("ip"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string);
    let ssh_ready = live_obj
        .and_then(|v| v.get("sshReady"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let error = live_obj
        .and_then(|v| v.get("error"))
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .map(str::to_string);
    LiveMachineState {
        state,
        ip,
        ssh_ready,
        error,
        max_cpu,
        max_memory_gb,
    }
}

fn clamp_opt(val: Option<u32>, min_v: Option<u32>, max_v: Option<u32>) -> Option<u32> {
    val.map(|v| {
        let lo = min_v.unwrap_or(1).max(1);
        let hi = max_v.unwrap_or(u32::MAX).max(lo);
        v.clamp(lo, hi)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Seek, SeekFrom};

    extern "C" fn noop_notify(_ctx: u64) {}

    fn spawn_mock_host(
        support: PathBuf,
        cmd_tx: Sender<BridgeCmd>,
        req_rx: Receiver<(u64, String)>,
    ) {
        thread::spawn(move || {
            while let Ok((req_id, raw)) = req_rx.recv() {
                let req: Value = serde_json::from_str(&raw).unwrap();
                let op = req.get("op").and_then(Value::as_str).unwrap_or("");
                let reply = match op {
                    "list" => json!({
                        "ok": true,
                        "snapshotReady": true,
                        "minCPU": 1,
                        "maxCPU": 8,
                        "minMemoryGB": 1,
                        "maxMemoryGB": 16,
                        "live": {}
                    }),
                    "pre-create" | "pre-configure" | "pre-checkpoint-restore" | "live-checkpoint-thaw" | "checkpoint-changed" | "memory-changed" => json!({
                        "ok": true,
                        "minCPU": 1,
                        "maxCPU": 4,
                        "minMemoryGB": 1,
                        "maxMemoryGB": 8,
                    }),
                    "checkpoint-status" => json!({
                        "ok": true,
                        "state": "running",
                    }),
                    "live-checkpoint-freeze" => {
                        if let Some(p) = req.get("statePath").and_then(Value::as_str) {
                            let _ = fs::write(p, b"mock-live-vzvmsave");
                        }
                        if let Some(p) = req.get("previewPath").and_then(Value::as_str) {
                            let _ = fs::write(p, b"mock-live-png");
                        }
                        json!({
                            "ok": true,
                            "savedState": true,
                        })
                    }
                    "post-create" | "refresh" | "reload-shares" | "reload-ports" | "post-checkpoint-restore" => json!({
                        "ok": true,
                        "disk": req.get("disk").cloned().unwrap_or(Value::Null),
                        "minCPU": 1,
                        "maxCPU": 4,
                        "minMemoryGB": 1,
                        "maxMemoryGB": 8,
                        "live": { "state": "stopped", "sshReady": false }
                    }),
                    "vm-action" => {
                        let action = req.get("action").and_then(Value::as_str).unwrap_or("");
                        let disk =
                            PathBuf::from(req.get("disk").and_then(Value::as_str).unwrap_or(""));
                        match action {
                            "rename" => {
                                let name = req.get("name").and_then(Value::as_str).unwrap_or("");
                                match snapshot::rename_machine(&support, &disk, name) {
                                    Ok(saved) => json!({
                                        "ok": true,
                                        "disk": saved.disk.display().to_string(),
                                        "maxCPU": 4,
                                        "maxMemoryGB": 8,
                                        "live": { "state": "stopped", "sshReady": false }
                                    }),
                                    Err(err) => json!({"ok": false, "error": err.to_string()}),
                                }
                            }
                            "delete" => {
                                let key = req.get("key").and_then(Value::as_str).unwrap_or("");
                                let name = req.get("name").and_then(Value::as_str).unwrap_or("");
                                match snapshot::delete_machine(&support, &disk) {
                                    Ok(_) => json!({"ok": true, "deleted": name, "key": key}),
                                    Err(err) => json!({"ok": false, "error": err.to_string()}),
                                }
                            }
                            _ => json!({"ok": true, "disk": disk.display().to_string()}),
                        }
                    }
                    _ => json!({"ok": false, "error": "unexpected host op"}),
                };
                let _ = cmd_tx.send(BridgeCmd::Reply {
                    req_id,
                    json: reply.to_string(),
                });
            }
        });
    }

    fn seed_golden_snapshot(support: &Path) -> Result<()> {
        let snap = support.join("snapshots/debian");
        fs::create_dir_all(&snap)?;
        let disk = snap.join("disk.img");
        let mut f = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(&disk)?;
        f.set_len(8 * 1024 * 1024 * 1024)?;
        f.seek(SeekFrom::Start(510))?;
        f.write_all(&[0x55, 0xaa])?;
        f.sync_all()?;
        fs::write(snap.join("nvram.bin"), b"nvram")?;
        let ssh_dir = support.join("ssh");
        fs::create_dir_all(&ssh_dir)?;
        fs::write(ssh_dir.join("ssh-ok"), b"debian ok\n")?;
        fs::write(ssh_dir.join("authorized_keys"), b"ssh-ed25519 AAAATEST\n")?;
        snapshot::save(support)?;
        Ok(())
    }

    #[test]
    fn control_file_permissions_auth_and_offline_create_fork_configure_flow() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-ctrl-unit-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        seed_golden_snapshot(&dir)?;
        let shared_host = dir.join("shared-work");
        fs::create_dir_all(&shared_host)?;

        let token = snapshot::random_token_hex();
        assert_eq!(token.len(), 64);
        write_control_file(&dir, 42424, &token)?;
        let info_path = ControlServer::info_path(&dir);
        let mode = fs::metadata(&info_path)?.permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);

        // Foreign PID control.json must not be deleted by `remove_control_file_if_owned`.
        fs::write(
            &info_path,
            json!({"port": 1, "pid": u64::from(std::process::id()) + 999_999, "token": "x"})
                .to_string(),
        )?;
        remove_control_file_if_owned(&dir);
        assert!(info_path.exists());
        write_control_file(&dir, 42424, &token)?;
        remove_control_file_if_owned(&dir);
        assert!(!info_path.exists());

        let (cmd_tx, req_rx) = spawn_bridge_router(noop_notify, 0);
        spawn_mock_host(dir.clone(), cmd_tx.clone(), req_rx);
        let inner = Inner {
            support: dir.clone(),
            token: token.clone(),
            cmd_tx,
        };

        // 1. Auth rejection & ping
        assert!(!constant_time_eq("", ""));
        assert!(!constant_time_eq("abc", "abd"));
        assert!(constant_time_eq(&token, &token));
        let unauth = dispatch_request(&inner, &json!({"token": "bad", "op": "ping"}));
        assert_eq!(unauth["ok"], false);
        let ping = dispatch_request(&inner, &json!({"token": token, "op": "ping"}));
        assert_eq!(ping["ok"], true);
        assert_eq!(ping["pid"], std::process::id());

        // 2. Create with clamped CPU (requested 99 -> clamped to maxCPU=4) & VirtioFS share
        let created = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "create",
                "name": "Base VM",
                "start": false,
                "cpu": 99,
                "memoryGB": 2,
                "shares": [
                    {"hostPath": shared_host.display().to_string(), "guestPath": "/mnt/work", "readOnly": true}
                ]
            }),
        );
        assert_eq!(created["ok"], true, "create failed: {created}");
        assert_eq!(created["machine"]["cpu"], 4);
        assert_eq!(
            created["machine"]["sharedFolders"]
                .as_array()
                .unwrap()
                .len(),
            1
        );

        // Invalid share path during create rolls back the cloned VM directory cleanly.
        let bad_create = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "create",
                "name": "Rolled Back VM",
                "start": false,
                "shares": [
                    {"hostPath": "/nonexistent/vmm/path/xyz", "guestPath": "/mnt/bad"}
                ]
            }),
        );
        assert_eq!(bad_create["ok"], false);
        assert!(!dir.join("machines/Rolled Back VM").exists());

        // 3. Fork from Base VM inherits shares and gets a distinct key
        let forked = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "create",
                "name": "Fork VM",
                "from": "Base VM",
                "start": false,
            }),
        );
        assert_eq!(forked["ok"], true, "fork failed: {forked}");
        assert_ne!(forked["machine"]["key"], created["machine"]["key"]);
        assert_eq!(
            forked["machine"]["sharedFolders"].as_array().unwrap().len(),
            1
        );

        // 4. Configure, list, rename, and delete
        let configured = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "control",
                "vm": "Fork VM",
                "action": "configure",
                "cpu": 3,
                "diskGB": 10,
            }),
        );
        assert_eq!(configured["ok"], true, "configure failed: {configured}");
        assert_eq!(configured["machine"]["cpu"], 3);
        assert_eq!(configured["machine"]["diskGB"], 10);

        let listed = dispatch_request(&inner, &json!({"token": token, "op": "list"}));
        assert_eq!(listed["ok"], true);
        assert_eq!(listed["machines"].as_array().unwrap().len(), 2);

        let renamed = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "control",
                "vm": "Fork VM",
                "action": "rename",
                "name": "Fork VM 2",
            }),
        );
        assert_eq!(renamed["ok"], true);
        assert_eq!(renamed["machine"]["name"], "Fork VM 2");

        let deleted = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "control",
                "vm": "Fork VM 2",
                "action": "delete",
            }),
        );
        assert_eq!(deleted["ok"], true);
        assert_eq!(snapshot::list_machines(&dir).len(), 1);

        // 5. Live-running checkpoint (freeze -> APFS clone + RAM state -> thaw) & live restore
        let live_cp = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "checkpoint",
                "vm": "Base VM",
                "action": "create",
                "name": "While running",
            }),
        );
        assert_eq!(live_cp["ok"], true, "live checkpoint failed: {live_cp}");
        assert_eq!(live_cp["checkpoint"]["paused"], true);
        let cp_id = live_cp["checkpoint"]["id"].as_str().unwrap().to_string();

        let live_restored = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "checkpoint",
                "vm": "Base VM",
                "action": "restore",
                "id": cp_id,
            }),
        );
        assert_eq!(live_restored["ok"], true, "live restore failed: {live_restored}");
        assert_eq!(live_restored["restored"]["id"], cp_id);

        let mem_changed = dispatch_request(
            &inner,
            &json!({
                "token": token,
                "op": "memory-changed",
                "vm": "Base VM",
            }),
        );
        assert_eq!(mem_changed["ok"], true, "memory-changed failed: {mem_changed}");

        let _ = inner.cmd_tx.send(BridgeCmd::Stop);
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
