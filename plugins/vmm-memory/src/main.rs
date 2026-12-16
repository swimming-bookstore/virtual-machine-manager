//! Official Virtual Machine Manager plugin: `vmm-memory`.
//!
//! Stores per-VM maintenance memory (`MEMORY.md`, `SOUL.md`, `skills/*.md`, `daily/YYYY-MM-DD.md`,
//! and SQLite WAL + FTS5 BM25 search) directly inside `machines/<VM>/memory/` beside `disk.img`.

mod sqlite;
mod vault;

use std::env;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Result};
use clap::{Parser, Subcommand};
use serde_json::{json, Value};

use crate::vault::VmVault;

const DEFAULT_PROTOCOL_VERSION: &str = "2024-11-05";
const SUPPORTED_VERSIONS: &[&str] = &["2025-06-18", "2025-03-26", "2024-11-05"];
const MAX_FRAME_BYTES: u64 = 16 * 1024 * 1024;

#[derive(Parser)]
#[command(
    name = "vmm-memory",
    about = "Per-VM maintenance memory plugin for Virtual Machine Manager."
)]
struct Cli {
    /// Override VMM support directory (defaults to `$VMM_DIR` or Application Support).
    #[arg(long, global = true, value_name = "PATH")]
    vmm_dir: Option<PathBuf>,

    #[command(subcommand)]
    command: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Run the MCP stdio server exposing `virtual_machine_memory`.
    Mcp,
    /// Handle VMM `clone` lifecycle event JSON on stdin.
    VmmEvent,
    /// Load startup maintenance context (`SOUL.md`, `MEMORY.md`, `skills/`, recent activity) for a VM.
    Bootstrap {
        #[arg(long)]
        vm: String,
        #[arg(long, default_value_t = 8000)]
        max_chars: usize,
    },
    /// Search maintenance docs, skills, and episodic logs for one VM (or all VMs if `--vm` omitted).
    Search {
        #[arg(allow_hyphen_values = true)]
        query: String,
        #[arg(long)]
        vm: Option<String>,
        #[arg(long)]
        layer: Option<String>,
        #[arg(long, default_value_t = 10)]
        limit: usize,
    },
    /// Read `MEMORY.md`, `SOUL.md`, `skills/<name>.md`, `daily/<date>.md`, or an episode by ID.
    Get {
        #[arg(long)]
        vm: String,
        #[arg(long)]
        path: Option<String>,
        #[arg(long)]
        id: Option<String>,
    },
    /// Write or append `MEMORY.md`, `SOUL.md`, `skills/<name>.md`, or `daily/<date>.md` for a VM.
    Write {
        #[arg(long)]
        vm: String,
        #[arg(long)]
        target: String,
        #[arg(long, default_value = "replace")]
        mode: String,
        #[arg(long)]
        name: Option<String>,
        #[arg(long, allow_hyphen_values = true)]
        content: Option<String>,
    },
    /// Record a maintenance observation, decision, or fix for a VM.
    Log {
        #[arg(long)]
        vm: String,
        #[arg(long, allow_hyphen_values = true)]
        summary: String,
        #[arg(long, default_value = "observation")]
        kind: String,
        #[arg(long, allow_hyphen_values = true)]
        details: Option<String>,
        #[arg(long)]
        tags: Option<String>,
    },
    /// Delete an episode, skill/daily file, or matching episodic records from a VM's memory.
    Forget {
        #[arg(long)]
        vm: String,
        #[arg(long)]
        id: Option<String>,
        #[arg(long)]
        path: Option<String>,
        #[arg(long, allow_hyphen_values = true)]
        query: Option<String>,
    },
    /// List unconsolidated maintenance episodes for a VM, or mark episodes consolidated.
    Consolidate {
        #[arg(long)]
        vm: String,
        #[arg(long)]
        mark_up_to: Option<i64>,
    },
    /// List `MEMORY.md`, `SOUL.md`, `skills/*.md`, and `daily/*.md` files for a VM.
    Files {
        #[arg(long)]
        vm: String,
    },
    /// List all VMs and their memory status.
    List,
}

fn resolve_vmm_dir(cli_vmm: Option<PathBuf>) -> PathBuf {
    cli_vmm
        .or_else(|| {
            env::var("VMM_DIR")
                .ok()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
        })
        .unwrap_or_else(virtual_machine_worker::support_dir)
}

fn main() {
    let cli = Cli::parse();
    let vmm_dir = resolve_vmm_dir(cli.vmm_dir);
    if let Err(err) = run(cli.command, &vmm_dir) {
        let _ = writeln!(io::stderr().lock(), "error: {err}");
        std::process::exit(1);
    }
}

fn run(cmd: Cmd, vmm_dir: &Path) -> Result<()> {
    match cmd {
        Cmd::Mcp => run_mcp(vmm_dir),
        Cmd::VmmEvent => {
            let mut raw = String::new();
            io::stdin().read_to_string(&mut raw)?;
            if let Ok(val) = serde_json::from_str::<Value>(raw.trim()) {
                if val.get("event").and_then(Value::as_str) == Some("clone") {
                    let from = val
                        .get("fromKey")
                        .and_then(Value::as_str)
                        .or_else(|| val.get("fromName").and_then(Value::as_str));
                    let to = val
                        .get("toKey")
                        .and_then(Value::as_str)
                        .or_else(|| val.get("toName").and_then(Value::as_str));
                    if let (Some(src), Some(dst)) = (from, to) {
                        let _ = vault::clone_vm_memory(vmm_dir, src, dst);
                    }
                }
            }
            Ok(())
        }
        Cmd::Bootstrap { vm, max_chars } => {
            let out = VmVault::open_for_vm(vmm_dir, &vm)?.bootstrap(max_chars)?;
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::Search {
            query,
            vm,
            layer,
            limit,
        } => {
            let out = vault::search_vms(vmm_dir, &query, vm.as_deref(), layer.as_deref(), limit)?;
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::Get { vm, path, id } => {
            let out =
                VmVault::open_for_vm(vmm_dir, &vm)?.get(path.as_deref(), id.as_deref())?;
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::Write {
            vm,
            target,
            mode,
            name,
            content,
        } => {
            let body = match content {
                Some(c) => c,
                None => {
                    let mut buf = String::new();
                    io::stdin().read_to_string(&mut buf)?;
                    buf
                }
            };
            let out = VmVault::open_for_vm(vmm_dir, &vm)?.write(
                &target,
                Some(&mode),
                &body,
                name.as_deref(),
            )?;
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::Log {
            vm,
            summary,
            kind,
            details,
            tags,
        } => {
            let tag_vec: Option<Vec<String>> = tags.map(|s| {
                s.split(',')
                    .map(|t| t.trim().to_string())
                    .filter(|t| !t.is_empty())
                    .collect()
            });
            let out = VmVault::open_for_vm(vmm_dir, &vm)?.log_episode(
                Some(&kind),
                &summary,
                details.as_deref(),
                tag_vec.as_deref(),
            )?;
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::Forget { vm, id, path, query } => {
            let out = VmVault::open_for_vm(vmm_dir, &vm)?.forget(
                id.as_deref(),
                path.as_deref(),
                query.as_deref(),
            )?;
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::Consolidate { vm, mark_up_to } => {
            let out = VmVault::open_for_vm(vmm_dir, &vm)?.consolidate(mark_up_to)?;
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::Files { vm } => {
            let out = VmVault::open_for_vm(vmm_dir, &vm)?.files();
            println!("{}", serde_json::to_string_pretty(&out)?);
            Ok(())
        }
        Cmd::List => {
            println!("{}", serde_json::to_string_pretty(&vault::list_vms(vmm_dir))?);
            Ok(())
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Framing {
    Line,
    ContentLength,
}

fn run_mcp(vmm_dir: &Path) -> Result<()> {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = BufReader::new(stdin.lock());
    let mut writer = stdout.lock();
    while let Some((framing, parsed)) = read_frame(&mut reader)? {
        let resp = match parsed {
            Ok(msg) => handle_rpc(vmm_dir, &msg),
            Err(err) => Some(json!({
                "jsonrpc": "2.0",
                "id": Value::Null,
                "error": { "code": -32700, "message": format!("Parse error: {err}") }
            })),
        };
        if let Some(reply) = resp {
            write_frame(&mut writer, framing, &reply)?;
        }
    }
    Ok(())
}

fn handle_rpc(vmm_dir: &Path, msg: &Value) -> Option<Value> {
    let method = msg.get("method").and_then(Value::as_str)?;
    let id = msg.get("id").cloned()?;
    let params = msg.get("params").cloned().unwrap_or_else(|| json!({}));

    match method {
        "initialize" => {
            let req_ver = params
                .get("protocolVersion")
                .and_then(Value::as_str)
                .unwrap_or(DEFAULT_PROTOCOL_VERSION);
            let ver = if SUPPORTED_VERSIONS.contains(&req_ver) {
                req_ver
            } else {
                DEFAULT_PROTOCOL_VERSION
            };
            Some(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": ver,
                    "capabilities": { "tools": {} },
                    "serverInfo": {
                        "name": "vmm-memory",
                        "version": env!("CARGO_PKG_VERSION")
                    }
                }
            }))
        }
        "ping" => Some(json!({ "jsonrpc": "2.0", "id": id, "result": {} })),
        "tools/list" => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": { "tools": [memory_tool_definition()] }
        })),
        "tools/call" => {
            let Some(name) = params.get("name").and_then(Value::as_str) else {
                return Some(json!({
                    "jsonrpc": "2.0",
                    "id": id,
                    "error": { "code": -32602, "message": "Missing tool name" }
                }));
            };
            let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));
            let outcome = match dispatch_tool(vmm_dir, name, &args) {
                Ok(val) => {
                    let text = serde_json::to_string_pretty(&val).unwrap_or_else(|_| "{}".into());
                    json!({
                        "content": [{ "type": "text", "text": text }],
                        "isError": false
                    })
                }
                Err(err) => json!({
                    "content": [{ "type": "text", "text": format!("Error: {err}") }],
                    "isError": true
                }),
            };
            Some(json!({ "jsonrpc": "2.0", "id": id, "result": outcome }))
        }
        _ => Some(json!({
            "jsonrpc": "2.0",
            "id": id,
            "error": { "code": -32601, "message": format!("Method not found: {method}") }
        })),
    }
}

fn opt_str(v: &Value, key: &str) -> Option<String> {
    v.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn req_vm(args: &Value) -> Result<String> {
    opt_str(args, "vm").ok_or_else(|| anyhow!("'vm' (virtual machine name or key) is required"))
}

fn dispatch_tool(vmm_dir: &Path, name: &str, args: &Value) -> Result<Value> {
    if name != "virtual_machine_memory" {
        bail!("unknown tool '{name}'");
    }
    let action = opt_str(args, "action")
        .ok_or_else(|| anyhow!("'action' is required"))?
        .to_ascii_lowercase();

    match action.as_str() {
        "bootstrap" => {
            let vm = req_vm(args)?;
            let max_chars = args
                .get("maxChars")
                .and_then(Value::as_u64)
                .and_then(|n| usize::try_from(n).ok())
                .unwrap_or(8_000);
            VmVault::open_for_vm(vmm_dir, &vm)?.bootstrap(max_chars)
        }
        "search" => {
            let query = opt_str(args, "query")
                .ok_or_else(|| anyhow!("'query' is required for action 'search'"))?;
            let vm = opt_str(args, "vm");
            let layer = opt_str(args, "layer");
            let limit = args
                .get("limit")
                .and_then(Value::as_u64)
                .and_then(|n| usize::try_from(n).ok())
                .unwrap_or(10);
            vault::search_vms(vmm_dir, &query, vm.as_deref(), layer.as_deref(), limit)
        }
        "get" => {
            let vm = req_vm(args)?;
            let path = opt_str(args, "path");
            let id = opt_str(args, "id").or_else(|| opt_str(args, "refId"));
            VmVault::open_for_vm(vmm_dir, &vm)?.get(path.as_deref(), id.as_deref())
        }
        "write" => {
            let vm = req_vm(args)?;
            let target = opt_str(args, "target")
                .ok_or_else(|| anyhow!("'target' is required for action 'write'"))?;
            let content = args
                .get("content")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("'content' is required for action 'write'"))?;
            let mode = opt_str(args, "mode");
            let skill_or_day = opt_str(args, "name");
            VmVault::open_for_vm(vmm_dir, &vm)?.write(
                &target,
                mode.as_deref(),
                content,
                skill_or_day.as_deref(),
            )
        }
        "log" => {
            let vm = req_vm(args)?;
            let summary = opt_str(args, "summary")
                .ok_or_else(|| anyhow!("'summary' is required for action 'log'"))?;
            let kind = opt_str(args, "kind");
            let details = opt_str(args, "details");
            let tags: Option<Vec<String>> = args.get("tags").and_then(|v| {
                v.as_array().map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .collect()
                })
            });
            VmVault::open_for_vm(vmm_dir, &vm)?.log_episode(
                kind.as_deref(),
                &summary,
                details.as_deref(),
                tags.as_deref(),
            )
        }
        "forget" => {
            let vm = req_vm(args)?;
            let id = opt_str(args, "id").or_else(|| opt_str(args, "refId"));
            let path = opt_str(args, "path");
            let query = opt_str(args, "query");
            VmVault::open_for_vm(vmm_dir, &vm)?.forget(
                id.as_deref(),
                path.as_deref(),
                query.as_deref(),
            )
        }
        "consolidate" => {
            let vm = req_vm(args)?;
            let mark_up_to = args.get("markUpToId").and_then(Value::as_i64);
            VmVault::open_for_vm(vmm_dir, &vm)?.consolidate(mark_up_to)
        }
        "list" => Ok(vault::list_vms(vmm_dir)),
        other => bail!(
            "unknown action '{other}' (expected bootstrap, search, get, write, log, forget, consolidate, or list)"
        ),
    }
}

fn memory_tool_definition() -> Value {
    json!({
        "name": "virtual_machine_memory",
        "description": "Read and update persistent maintenance memory for a virtual machine (`machines/<VM>/memory/`): `MEMORY.md` (installed apps, services, paths, ports, backup config), `SOUL.md` (maintenance rules/guardrails), `skills/*.md` (verified upgrade/maintenance runbooks), and `daily/YYYY-MM-DD.md` logs indexed with SQLite FTS5. Call `bootstrap` before maintaining an existing VM where `memory.enabled` is true, and record package/config/service changes with `log` or `write`.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["bootstrap", "search", "get", "write", "log", "forget", "consolidate", "list"],
                    "description": "Operation: 'bootstrap' (load VM SOUL.md + MEMORY.md + skills list), 'search' (BM25 search in one VM or across all VMs when 'vm' is omitted), 'get' (read file or episode), 'write' (update memory/soul/skill/daily), 'log' (record maintenance change/fix), 'forget' (delete episode/file), 'consolidate' (review unconsolidated logs or mark consolidated), 'list' (list VMs and memory status)."
                },
                "vm": {
                    "type": "string",
                    "description": "Target virtual machine name or key (required for all actions except 'list' and cross-VM 'search')."
                },
                "maxChars": {
                    "type": "integer",
                    "description": "For 'bootstrap': maximum prompt characters returned (default: 8000)."
                },
                "query": {
                    "type": "string",
                    "description": "Search query for 'search' or episodic match query for 'forget'."
                },
                "layer": {
                    "type": "string",
                    "enum": ["all", "semantic", "episodic", "skills"],
                    "description": "For 'search': filter by memory tier (default: 'all')."
                },
                "limit": {
                    "type": "integer",
                    "description": "For 'search': max results (1..50, default: 10)."
                },
                "path": {
                    "type": "string",
                    "description": "Relative Markdown path for 'get' or 'forget' (e.g. 'MEMORY.md', 'SOUL.md', 'skills/upgrade-anki.md', 'daily/2026-12-16.md')."
                },
                "id": {
                    "type": "string",
                    "description": "Reference ID from 'search' or 'log' for 'get' or 'forget' (e.g. 'ep:2' or 'doc:MEMORY.md')."
                },
                "target": {
                    "type": "string",
                    "enum": ["memory", "soul", "skill", "daily"],
                    "description": "For 'write': which Markdown document to update."
                },
                "mode": {
                    "type": "string",
                    "enum": ["replace", "append"],
                    "description": "For 'write': replace entire file or append (default: 'replace')."
                },
                "name": {
                    "type": "string",
                    "description": "For 'write' when target='skill' (skill slug, e.g. 'upgrade-anki') or target='daily' (YYYY-MM-DD)."
                },
                "content": {
                    "type": "string",
                    "description": "Markdown text for 'write'."
                },
                "kind": {
                    "type": "string",
                    "enum": ["observation", "decision", "fix"],
                    "description": "For 'log': maintenance event category (default: 'observation')."
                },
                "summary": {
                    "type": "string",
                    "description": "For 'log': concise 1-line summary of what was installed, configured, or fixed on this VM."
                },
                "details": {
                    "type": "string",
                    "description": "For 'log': optional commands, paths, or root cause."
                },
                "tags": {
                    "type": "array",
                    "items": { "type": "string" },
                    "description": "For 'log': optional keyword tags."
                },
                "markUpToId": {
                    "type": "integer",
                    "description": "For 'consolidate': mark unconsolidated episodes with id <= markUpToId as consolidated."
                }
            },
            "required": ["action"]
        }
    })
}

fn read_frame<R: BufRead>(reader: &mut R) -> Result<Option<(Framing, Result<Value>)>> {
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line)?;
        if n == 0 {
            return Ok(None);
        }
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.starts_with('{') {
            return Ok(Some((
                Framing::Line,
                serde_json::from_str(trimmed).map_err(Into::into),
            )));
        }
        let mut content_len: Option<u64> = None;
        let mut cur = trimmed.to_string();
        loop {
            if let Some((k, v)) = cur.split_once(':') {
                if k.trim().eq_ignore_ascii_case("content-length") {
                    content_len = Some(
                        v.trim()
                            .parse::<u64>()
                            .map_err(|_| anyhow!("invalid Content-Length"))?,
                    );
                }
            }
            let mut next = String::new();
            let read = reader.read_line(&mut next)?;
            if read == 0 {
                bail!("unexpected EOF in MCP headers");
            }
            if next.trim().is_empty() {
                break;
            }
            cur = next.trim().to_string();
        }
        let len = content_len.ok_or_else(|| anyhow!("missing Content-Length header"))?;
        if len > MAX_FRAME_BYTES {
            bail!("MCP frame exceeds maximum size");
        }
        let mut buf = vec![0u8; usize::try_from(len)?];
        reader.read_exact(&mut buf)?;
        return Ok(Some((
            Framing::ContentLength,
            serde_json::from_slice(&buf).map_err(Into::into),
        )));
    }
}

fn write_frame<W: Write>(writer: &mut W, framing: Framing, val: &Value) -> Result<()> {
    let bytes = serde_json::to_vec(val)?;
    match framing {
        Framing::Line => {
            writer.write_all(&bytes)?;
            writer.write_all(b"\n")?;
        }
        Framing::ContentLength => {
            write!(writer, "Content-Length: {}\r\n\r\n", bytes.len())?;
            writer.write_all(&bytes)?;
        }
    }
    writer.flush()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seed_vm(vmm_dir: &Path, name: &str, key: &str) -> PathBuf {
        let dir = vmm_dir.join("machines").join(name);
        std::fs::create_dir_all(&dir).unwrap();
        let disk = dir.join("disk.img");
        std::fs::write(&disk, b"disk").unwrap();
        std::fs::write(dir.join("id"), format!("{key}\n")).unwrap();
        disk
    }

    #[test]
    fn per_vm_memory_lives_beside_disk_clones_cleanly_and_honors_vm_toggle() -> Result<()> {
        let tmp = env::temp_dir().join(format!("vmm-vm-mem-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let pdir = tmp.join("plugins/vmm-memory");
        std::fs::create_dir_all(&pdir)?;
        std::fs::write(
            pdir.join("vmm-plugin.json"),
            r#"{"id":"vmm-memory","name":"Memory","binary":"vmm-memory","mcp":true,"events":["clone"]}"#,
        )?;

        let anki_disk = seed_vm(&tmp, "My Debian Anki", "k-anki");
        let clone_disk = seed_vm(&tmp, "My Debian Anki Fork", "k-fork");
        let disp_disk = seed_vm(&tmp, "Disposable", "k-disp");

        let vault = VmVault::open_for_vm(&tmp, "My Debian Anki")?;
        assert_eq!(vault.dir, tmp.join("machines/My Debian Anki/memory"));

        vault.write(
            "soul",
            Some("replace"),
            "- Run Borg backup before upgrading Anki.",
            None,
        )?;
        vault.write(
            "memory",
            Some("replace"),
            "- Official arm64 Anki installed at /usr/local/share/anki.\n- Live DB on native ext4.",
            None,
        )?;
        vault.write(
            "skill",
            Some("replace"),
            "1. virtual_machine_backup create\n2. sudo ./install.sh",
            Some("upgrade-anki"),
        )?;
        vault.log_episode(
            Some("fix"),
            "Installed libxcb-cursor0 for Qt6 XFCE launch",
            None,
            Some(&["qt6".into(), "xfce".into()]),
        )?;

        // Manual edit to MEMORY.md beside disk.img re-syncs into FTS5 automatically.
        std::fs::write(
            vault.dir.join("MEMORY.md"),
            "- Kaishi 1.5k Japanese deck active.\n",
        )?;
        let hits = vault::search_vms(&tmp, "Kaishi", Some("My Debian Anki"), None, 5)?;
        assert_eq!(hits["count"], 1);

        // Cloning VM memory checkpoints SQLite WAL and copies into destination VM's `memory/`.
        let cloned = vault::clone_vm_memory(&tmp, "My Debian Anki", "My Debian Anki Fork")?;
        assert_eq!(cloned["cloned"], true);
        assert!(clone_disk.parent().unwrap().join("memory/MEMORY.md").is_file());
        let fork_boot = VmVault::open_for_vm(&tmp, "My Debian Anki Fork")?.bootstrap(8000)?;
        assert!(fork_boot["prompt"].as_str().unwrap().contains("Kaishi"));

        // Toggling Memory off on `Disposable` blocks reads/writes for `Disposable` only.
        virtual_machine_worker::plugin::set_machine_enabled(&tmp, &disp_disk, "vmm-memory", false)?;
        assert!(VmVault::open_for_vm(&tmp, "Disposable").is_err());
        assert!(VmVault::open_for_vm(&tmp, &anki_disk.display().to_string()).is_ok());

        let _ = std::fs::remove_dir_all(&tmp);
        Ok(())
    }
}
