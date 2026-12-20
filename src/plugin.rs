//! Minimal plugin architecture for Virtual Machine Manager.
//!
//! A VMM plugin is a directory containing `vmm-plugin.json` and an executable binary.
//! Enabled plugins can:
//! 1. Expose standard MCP tools over stdio (`<binary> mcp`), aggregated automatically by
//!    `virtual-machine-worker mcp`.
//! 2. Subscribe to VM lifecycle notifications (`clone`, `rename`, `delete`), invoked via
//!    `<binary> vmm-event` with a single JSON payload on `stdin`.
//! 3. Be managed and executed via `virtual-machine-worker plugin <subcommand>`.

use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

use anyhow::{anyhow, bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub const MANIFEST_FILE: &str = "vmm-plugin.json";
pub const MACHINE_FILE: &str = "plugins.json";
const STATE_FILE: &str = "plugins.json";

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct PluginManifest {
    pub id: String,
    pub name: String,
    #[serde(default = "default_version")]
    pub version: String,
    #[serde(default)]
    pub description: String,
    pub binary: String,
    #[serde(default)]
    pub mcp: bool,
    #[serde(default)]
    pub events: Vec<String>,
    #[serde(default)]
    pub disabled: bool,
}

fn default_version() -> String {
    "0.1.0".to_string()
}

#[derive(Debug, Clone, Serialize)]
pub struct PluginInfo {
    pub id: String,
    pub name: String,
    pub version: String,
    pub description: String,
    pub enabled: bool,
    #[serde(rename = "globalEnabled")]
    pub global_enabled: bool,
    #[serde(rename = "machineEnabled")]
    pub machine_enabled: bool,
    pub source: &'static str,
    pub mcp: bool,
    pub events: Vec<String>,
    pub dir: PathBuf,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub binary: Option<PathBuf>,
    #[serde(rename = "dataDir")]
    pub data_dir: PathBuf,
}

#[derive(Debug, Default, Deserialize, Serialize)]
struct PluginState {
    #[serde(default)]
    enabled: BTreeMap<String, bool>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(tag = "event", rename_all = "lowercase")]
pub enum LifecycleEvent {
    Clone {
        #[serde(rename = "fromKey", skip_serializing_if = "Option::is_none")]
        from_key: Option<String>,
        #[serde(rename = "fromName", skip_serializing_if = "Option::is_none")]
        from_name: Option<String>,
        #[serde(rename = "toKey")]
        to_key: String,
        #[serde(rename = "toName")]
        to_name: String,
    },
    Rename {
        key: String,
        #[serde(rename = "fromName")]
        from_name: String,
        #[serde(rename = "toName")]
        to_name: String,
    },
    Delete {
        key: String,
        name: String,
    },
}

impl LifecycleEvent {
    pub fn kind(&self) -> &'static str {
        match self {
            Self::Clone { .. } => "clone",
            Self::Rename { .. } => "rename",
            Self::Delete { .. } => "delete",
        }
    }
}

fn load_state(support: &Path) -> PluginState {
    load_state_file(&support.join(STATE_FILE))
}

fn load_state_file(path: &Path) -> PluginState {
    fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn save_state(support: &Path, state: &PluginState) -> Result<()> {
    fs::create_dir_all(support)?;
    save_state_file(&support.join(STATE_FILE), state)
}

fn save_state_file(path: &Path, state: &PluginState) -> Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let bytes = serde_json::to_vec_pretty(state)?;
    crate::write_atomic(path, &bytes)
}

fn machine_state_path(disk: &Path) -> Option<PathBuf> {
    if disk.as_os_str().is_empty() {
        return None;
    }
    disk.parent().map(|d| d.join(MACHINE_FILE))
}

fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
}

fn bundled_roots() -> Vec<PathBuf> {
    if let Ok(custom) = env::var("VMM_PLUGINS_DIR") {
        let trimmed = custom.trim();
        if trimmed.is_empty() {
            return Vec::new();
        }
        return vec![PathBuf::from(trimmed)];
    }
    let mut roots = Vec::new();
    if let Ok(exe) = env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            // 1. Inside `virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker`
            //    or `Contents/Resources/antigravity/virtual-machine-manager/bin/virtual-machine-worker`
            for rel in [
                "../Resources/plugins",
                "../../../plugins",
                "../../plugins",
            ] {
                let candidate = exe_dir.join(rel);
                if candidate.is_dir() && !roots.contains(&candidate) {
                    roots.push(candidate);
                }
            }
        }
    }
    let installed_app = PathBuf::from("/Applications/virtual-machine-manager.app/Contents/Resources/plugins");
    if installed_app.is_dir() && !roots.contains(&installed_app) {
        roots.push(installed_app);
    }
    roots
}

struct BuiltinPluginSpec {
    id: &'static str,
    name: &'static str,
    description: &'static str,
    events: &'static [&'static str],
}

const BUILTIN_SPECS: &[BuiltinPluginSpec] = &[
    BuiltinPluginSpec {
        id: crate::memory::PLUGIN_ID,
        name: "Memory",
        description: "Persistent per-VM maintenance memory (MEMORY.md, SOUL.md, skills/, daily/, SQLite FTS5).",
        events: &["clone"],
    },
    BuiltinPluginSpec {
        id: crate::share::PLUGIN_ID,
        name: "Shared Folders",
        description: "Live VirtioFS shared folders backed by VZMultipleDirectoryShare.",
        events: &["clone"],
    },
    BuiltinPluginSpec {
        id: crate::ports::PLUGIN_ID,
        name: "Port Forwards",
        description: "Persisted localhost SSH port forwards supervised live by Virtual Machine Manager.",
        events: &["clone"],
    },
    BuiltinPluginSpec {
        id: crate::checkpoint::PLUGIN_ID,
        name: "Checkpoints",
        description: "Instant APFS copy-on-write full-VM disk and live RAM checkpoints.",
        events: &[],
    },
];

pub fn is_builtin_plugin_id(id: &str) -> bool {
    BUILTIN_SPECS.iter().any(|s| s.id == id)
}

pub fn invoke_builtin_cli(
    support: &Path,
    id: &str,
    args: &[String],
    stdin_body: Option<&str>,
) -> Result<Option<Value>> {
    match id {
        crate::memory::PLUGIN_ID => crate::memory::invoke_cli(support, args, stdin_body),
        crate::share::PLUGIN_ID => crate::share::invoke_cli(support, args, stdin_body),
        crate::ports::PLUGIN_ID => crate::ports::invoke_cli(support, args, stdin_body),
        crate::checkpoint::PLUGIN_ID => crate::checkpoint::invoke_cli(support, args, stdin_body),
        _ => bail!("unknown built-in plugin '{id}'"),
    }
}

pub fn run_builtin_cli(id: &str, args: &[String]) -> Result<()> {
    let support = env::var("VMM_DIR")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(crate::support_dir);
    if let Some(val) = invoke_builtin_cli(&support, id, args, None)? {
        println!("{}", serde_json::to_string_pretty(&val)?);
    }
    Ok(())
}

fn builtin_tool_for(id: &str) -> Option<(&'static str, Value)> {
    match id {
        crate::memory::PLUGIN_ID => {
            Some((crate::memory::TOOL_NAME, crate::memory::tool_definition()))
        }
        crate::share::PLUGIN_ID => Some((crate::share::TOOL_NAME, crate::share::tool_definition())),
        crate::ports::PLUGIN_ID => Some((crate::ports::TOOL_NAME, crate::ports::tool_definition())),
        crate::checkpoint::PLUGIN_ID => Some((
            crate::checkpoint::TOOL_NAME,
            crate::checkpoint::tool_definition(),
        )),
        _ => None,
    }
}

fn dispatch_builtin_tool(support: &Path, id: &str, args: &Value) -> Result<Value> {
    match id {
        crate::memory::PLUGIN_ID => crate::memory::dispatch_tool(support, args),
        crate::share::PLUGIN_ID => crate::share::dispatch_tool(support, args),
        crate::ports::PLUGIN_ID => crate::ports::dispatch_tool(support, args),
        crate::checkpoint::PLUGIN_ID => crate::checkpoint::dispatch_tool(support, args),
        _ => bail!("unknown built-in plugin '{id}'"),
    }
}

/// True when `plugin_id` is enabled globally and for `disk` (defaults to `true` when `disk`
/// is outside a managed support directory, such as isolated unit tests).
pub fn is_enabled_for_disk(disk: &Path, plugin_id: &str) -> bool {
    let Some(support) = crate::ssh::support_dir_for_disk(disk) else {
        return true;
    };
    is_enabled_or_default(&support, disk, plugin_id)
}

/// Copy a per-VM sidecar JSON file (`shares.json`, `ports.json`) from `from_vm` to `to_vm` on fork.
pub fn clone_sidecar_file(vmm_dir: &Path, file_name: &str, from_vm: &str, to_vm: &str) {
    if let (Ok(src_m), Ok(dst_m)) = (
        crate::snapshot::resolve_machine(vmm_dir, from_vm),
        crate::snapshot::resolve_machine(vmm_dir, to_vm),
    ) {
        let src_file = Path::new(&src_m.disk)
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join(file_name);
        let dst_file = Path::new(&dst_m.disk)
            .parent()
            .unwrap_or_else(|| Path::new("."))
            .join(file_name);
        if src_file.is_file() && !dst_file.exists() {
            let _ = fs::copy(src_file, dst_file);
        }
    }
}

/// Parse a `vmm-event` JSON payload from `stdin_body` (or `io::stdin()`) and return `(from, to)`
/// when the event is `"clone"`.
pub fn parse_clone_event_stdin(stdin_body: Option<&str>) -> Result<Option<(String, String)>> {
    let raw = match stdin_body {
        Some(s) => s.to_string(),
        None => {
            let mut buf = String::new();
            io::stdin().read_to_string(&mut buf)?;
            buf
        }
    };
    let Ok(val) = serde_json::from_str::<Value>(raw.trim()) else {
        return Ok(None);
    };
    if val.get("event").and_then(Value::as_str) != Some("clone") {
        return Ok(None);
    }
    let from = val
        .get("fromKey")
        .and_then(Value::as_str)
        .or_else(|| val.get("fromName").and_then(Value::as_str));
    let to = val
        .get("toKey")
        .and_then(Value::as_str)
        .or_else(|| val.get("toName").and_then(Value::as_str));
    Ok(match (from, to) {
        (Some(src), Some(dst)) => Some((src.to_string(), dst.to_string())),
        _ => None,
    })
}

/// Send a live host control sync (`"sync-ports"`, `"sync-shares"`) when the macOS app is running.
pub fn sync_live_control(
    vmm_dir: &Path,
    op: &str,
    key: &str,
    default_err: &str,
) -> Result<bool> {
    let Some(res) = crate::control::try_send_control(
        vmm_dir,
        json!({"op": op, "vm": key}),
        std::time::Duration::from_secs(30),
    ) else {
        return Ok(false);
    };
    let reply = res?;
    if reply.get("ok").and_then(Value::as_bool) != Some(true) {
        let msg = reply
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or(default_err);
        bail!("{msg}");
    }
    Ok(true)
}

/// Shared CLI runner for built-in plugins (`vmm-memory`, `vmm-share`, `vmm-ports`, `vmm-checkpoints`).
pub fn run_cli_json(
    args: &[String],
    invoke: fn(&Path, &[String], Option<&str>) -> Result<Option<Value>>,
) -> Result<()> {
    let default_dir = crate::support_dir();
    if let Some(val) = invoke(&default_dir, args, None)? {
        println!("{}", serde_json::to_string_pretty(&val)?);
    }
    Ok(())
}

fn dispatch_builtin_event(support: &Path, id: &str, event: &LifecycleEvent) {
    if let LifecycleEvent::Clone {
        from_key,
        from_name,
        to_key,
        to_name,
    } = event
    {
        let from = from_key.as_deref().or(from_name.as_deref());
        let to = if !to_key.is_empty() {
            Some(to_key.as_str())
        } else if !to_name.is_empty() {
            Some(to_name.as_str())
        } else {
            None
        };
        if let (Some(src), Some(dst)) = (from, to) {
            match id {
                crate::memory::PLUGIN_ID => {
                    let _ = crate::memory::clone_vm_memory(support, src, dst);
                }
                crate::share::PLUGIN_ID => crate::share::clone_vm_shares(support, src, dst),
                crate::ports::PLUGIN_ID => crate::ports::clone_vm_ports(support, src, dst),
                _ => {}
            }
        }
    }
}

fn resolve_binary(plugin_dir: &Path, bin_name: &str) -> Option<PathBuf> {
    if bin_name.is_empty() || bin_name.contains('/') || bin_name.contains("..") {
        return None;
    }
    let mut candidates = vec![
        plugin_dir.join("bin").join(format!("{bin_name}-bin")),
        plugin_dir.join(bin_name),
    ];
    if let Ok(exe) = env::current_exe() {
        if let Some(exe_dir) = exe.parent() {
            candidates.push(exe_dir.join(bin_name));
            // When unit/integration tests run from `target/<profile>/deps/`, sibling binaries live one level up.
            if exe_dir.file_name().and_then(|n| n.to_str()) == Some("deps") {
                if let Some(profile_dir) = exe_dir.parent() {
                    candidates.push(profile_dir.join(bin_name));
                }
            }
        }
    }
    candidates.push(plugin_dir.join("bin").join(bin_name));
    candidates.into_iter().find(|p| is_executable(p))
}

fn is_executable(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::metadata(path)
            .map(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
            .unwrap_or(false)
    }
    #[cfg(not(unix))]
    {
        path.is_file()
    }
}

fn read_manifest(dir: &Path) -> Result<PluginManifest> {
    let path = dir.join(MANIFEST_FILE);
    let raw = fs::read_to_string(&path)
        .with_context(|| format!("cannot read {}", path.display()))?;
    let manifest: PluginManifest = serde_json::from_str(&raw)
        .with_context(|| format!("invalid {}", path.display()))?;
    if !valid_id(&manifest.id) {
        bail!(
            "invalid plugin id '{}' in {} (use lowercase letters, digits, '-' or '_')",
            manifest.id,
            path.display()
        );
    }
    Ok(manifest)
}

fn scan_root(
    root: &Path,
    source: &'static str,
    support: &Path,
    global_state: &PluginState,
    machine_state: Option<&PluginState>,
    seen: &mut BTreeSet<String>,
    out: &mut Vec<PluginInfo>,
) {
    let Ok(entries) = fs::read_dir(root) else {
        return;
    };
    let mut dirs: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.join(MANIFEST_FILE).is_file())
        .collect();
    dirs.sort();
    for dir in dirs {
        let Ok(manifest) = read_manifest(&dir) else {
            continue;
        };
        if !seen.insert(manifest.id.clone()) {
            continue;
        }
        let global_enabled = global_state
            .enabled
            .get(&manifest.id)
            .copied()
            .unwrap_or(!manifest.disabled);
        let machine_enabled = machine_state
            .and_then(|ms| ms.enabled.get(&manifest.id).copied())
            .unwrap_or(true);
        let enabled = global_enabled && machine_enabled;
        let binary = resolve_binary(&dir, &manifest.binary);
        let data_dir = support.join("plugin-data").join(&manifest.id);
        out.push(PluginInfo {
            id: manifest.id,
            name: manifest.name,
            version: manifest.version,
            description: manifest.description,
            enabled,
            global_enabled,
            machine_enabled,
            source,
            mcp: manifest.mcp,
            events: manifest.events,
            dir,
            binary,
            data_dir,
        });
    }
}

/// Discover all user (`<support>/plugins/*`) and bundled official plugins globally.
pub fn discover(support: &Path) -> Vec<PluginInfo> {
    discover_for(support, None)
}

/// Discover all plugins with optional per-VM enable/disable state resolved from `disk.parent()/plugins.json`.
pub fn discover_for(support: &Path, disk: Option<&Path>) -> Vec<PluginInfo> {
    let global_state = load_state(support);
    let machine_state = disk
        .and_then(machine_state_path)
        .map(|p| load_state_file(&p));
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    scan_root(
        &support.join("plugins"),
        "user",
        support,
        &global_state,
        machine_state.as_ref(),
        &mut seen,
        &mut out,
    );
    for root in bundled_roots() {
        scan_root(
            &root,
            "bundled",
            support,
            &global_state,
            machine_state.as_ref(),
            &mut seen,
            &mut out,
        );
    }
    // Synthesize built-in Rust plugins even when `virtual-machine-worker` runs from a standalone
    // location (e.g. `~/.gemini/config/plugins/virtual-machine-manager/bin/virtual-machine-worker`),
    // unless `VMM_PLUGINS_DIR` was explicitly set to empty.
    let suppress_builtins = env::var("VMM_PLUGINS_DIR")
        .ok()
        .is_some_and(|v| v.trim().is_empty());
    if !suppress_builtins {
        let exe_bin = env::current_exe().ok();
        for spec in BUILTIN_SPECS {
            if !seen.insert(spec.id.to_string()) {
                continue;
            }
            let global_enabled = global_state.enabled.get(spec.id).copied().unwrap_or(true);
            let machine_enabled = machine_state
                .as_ref()
                .and_then(|ms| ms.enabled.get(spec.id).copied())
                .unwrap_or(true);
            out.push(PluginInfo {
                id: spec.id.to_string(),
                name: spec.name.to_string(),
                version: env!("CARGO_PKG_VERSION").to_string(),
                description: spec.description.to_string(),
                enabled: global_enabled && machine_enabled,
                global_enabled,
                machine_enabled,
                source: "bundled",
                mcp: true,
                events: spec.events.iter().map(|s| (*s).to_string()).collect(),
                dir: support.join("plugin-data").join(spec.id),
                binary: exe_bin.clone(),
                data_dir: support.join("plugin-data").join(spec.id),
            });
        }
    }
    out.sort_by(|a, b| a.id.cmp(&b.id));
    out
}

/// Returns `true` when plugin `id` is discovered, enabled globally, and enabled for `disk`.
pub fn is_enabled_for_machine(support: &Path, disk: &Path, id: &str) -> bool {
    discover_for(support, Some(disk))
        .into_iter()
        .find(|p| p.id == id)
        .is_some_and(|p| p.enabled)
}

/// Returns effective global + per-VM enablement for `id`, defaulting to `true` when bundled
/// discovery is absent (e.g. inside standalone library unit tests) while still honoring
/// `<support>/plugins.json` and `<vm>/plugins.json`.
pub fn is_enabled_or_default(support: &Path, disk: &Path, id: &str) -> bool {
    if let Some(p) = discover_for(support, Some(disk))
        .into_iter()
        .find(|p| p.id == id)
    {
        return p.enabled;
    }
    let global_ok = load_state(support)
        .enabled
        .get(id)
        .copied()
        .unwrap_or(true);
    let machine_ok = machine_state_path(disk)
        .map(|p| load_state_file(&p))
        .and_then(|s| s.enabled.get(id).copied())
        .unwrap_or(true);
    global_ok && machine_ok
}

pub fn has_machine_override(disk: &Path, id: &str) -> bool {
    machine_state_path(disk)
        .map(|p| load_state_file(&p))
        .is_some_and(|s| s.enabled.contains_key(id))
}

pub fn enabled_ids_for_machine(support: &Path, disk: &Path) -> BTreeSet<String> {
    discover_for(support, Some(disk))
        .into_iter()
        .filter(|p| p.enabled)
        .map(|p| p.id)
        .collect()
}

pub fn set_machine_enabled(
    support: &Path,
    disk: &Path,
    id: &str,
    enabled: bool,
) -> Result<PluginInfo> {
    let plugins = discover(support);
    if !plugins.iter().any(|p| p.id == id) {
        bail!("plugin '{id}' not found");
    }
    let state_path = machine_state_path(disk)
        .ok_or_else(|| anyhow!("virtual machine disk path is required"))?;
    let mut state = load_state_file(&state_path);
    state.enabled.insert(id.to_string(), enabled);
    save_state_file(&state_path, &state)?;
    discover_for(support, Some(disk))
        .into_iter()
        .find(|p| p.id == id)
        .ok_or_else(|| anyhow!("plugin '{id}' disappeared"))
}

pub fn set_enabled(support: &Path, id: &str, enabled: bool) -> Result<PluginInfo> {
    let plugins = discover(support);
    if !plugins.iter().any(|p| p.id == id) {
        bail!("plugin '{id}' not found");
    }
    let mut state = load_state(support);
    state.enabled.insert(id.to_string(), enabled);
    save_state(support, &state)?;
    discover(support)
        .into_iter()
        .find(|p| p.id == id)
        .ok_or_else(|| anyhow!("plugin '{id}' disappeared"))
}

pub fn install(support: &Path, src_dir: &Path) -> Result<PluginInfo> {
    let manifest = read_manifest(src_dir)?;
    let dest_root = support.join("plugins");
    fs::create_dir_all(&dest_root)?;
    let dest = dest_root.join(&manifest.id);
    let stage = dest_root.join(format!(".{}.partial", manifest.id));
    let _ = fs::remove_dir_all(&stage);
    copy_dir_recursive(src_dir, &stage)?;
    if dest.exists() {
        fs::remove_dir_all(&dest)?;
    }
    fs::rename(&stage, &dest)?;
    discover(support)
        .into_iter()
        .find(|p| p.id == manifest.id)
        .ok_or_else(|| anyhow!("installed plugin '{}' could not be loaded", manifest.id))
}

pub fn uninstall(support: &Path, id: &str) -> Result<()> {
    let plugins = discover(support);
    let Some(info) = plugins.into_iter().find(|p| p.id == id) else {
        bail!("plugin '{id}' not found");
    };
    if info.source == "bundled" {
        bail!("'{id}' is a bundled official plugin; disable it with `plugin disable {id}` instead");
    }
    fs::remove_dir_all(&info.dir)?;
    let mut state = load_state(support);
    if state.enabled.remove(id).is_some() {
        let _ = save_state(support, &state);
    }
    Ok(())
}

pub fn run_cli(support: &Path, id: &str, args: &[String]) -> Result<i32> {
    let info = discover(support)
        .into_iter()
        .find(|p| p.id == id)
        .ok_or_else(|| anyhow!("plugin '{id}' not found"))?;
    if info.source == "bundled" && is_builtin_plugin_id(&info.id) {
        if let Some(val) = invoke_builtin_cli(support, &info.id, args, None)? {
            println!("{}", serde_json::to_string_pretty(&val)?);
        }
        return Ok(0);
    }
    let bin = info
        .binary
        .as_ref()
        .ok_or_else(|| anyhow!("plugin '{id}' binary is missing"))?;
    fs::create_dir_all(&info.data_dir)?;
    let status = Command::new(bin)
        .args(args)
        .env("VMM_DIR", support)
        .env("VMM_PLUGIN_DATA", &info.data_dir)
        .env("VMM_PLUGIN_ROOT", &info.dir)
        .status()
        .with_context(|| format!("failed to execute {}", bin.display()))?;
    Ok(status.code().unwrap_or(1))
}

/// Run a plugin CLI command and parse its stdout as JSON (used by the native macOS UI via FFI).
pub fn invoke_json(
    support: &Path,
    id: &str,
    args: &[String],
    stdin_body: Option<&str>,
) -> Result<Value> {
    let info = discover(support)
        .into_iter()
        .find(|p| p.id == id)
        .ok_or_else(|| anyhow!("plugin '{id}' not found"))?;
    if !info.global_enabled {
        bail!("plugin '{id}' is disabled");
    }
    if info.source == "bundled" && is_builtin_plugin_id(&info.id) {
        return Ok(invoke_builtin_cli(support, &info.id, args, stdin_body)?
            .unwrap_or_else(|| json!({})));
    }
    let bin = info
        .binary
        .as_ref()
        .ok_or_else(|| anyhow!("plugin '{id}' binary is missing"))?;
    fs::create_dir_all(&info.data_dir)?;
    let mut child = Command::new(bin)
        .args(args)
        .env("VMM_DIR", support)
        .env("VMM_PLUGIN_DATA", &info.data_dir)
        .env("VMM_PLUGIN_ROOT", &info.dir)
        .stdin(if stdin_body.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .with_context(|| format!("failed to execute {}", bin.display()))?;
    if let (Some(body), Some(mut stdin)) = (stdin_body, child.stdin.take()) {
        let _ = stdin.write_all(body.as_bytes());
    }
    let out = child.wait_with_output()?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr);
        let msg = err.trim().strip_prefix("error: ").unwrap_or(err.trim());
        bail!(
            "{}",
            if msg.is_empty() {
                "plugin command failed"
            } else {
                msg
            }
        );
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Ok(json!({}));
    }
    serde_json::from_str(trimmed).context("plugin returned invalid JSON")
}

/// Unified Rust handler for native UI `vmm_call({"cmd":"plugins", ...})` requests.
#[allow(clippy::too_many_arguments)]
pub fn handle_ui_op(
    support: &Path,
    op: &str,
    disk: Option<&Path>,
    id: Option<&str>,
    enabled: Option<bool>,
    install_path: Option<&Path>,
    args: &[String],
    stdin_body: Option<&str>,
) -> Result<Value> {
    let clean_disk = disk.filter(|d| !d.as_os_str().is_empty());
    match op {
        "list" => Ok(json!({
            "event": "plugins",
            "plugins": discover_for(support, clean_disk),
        })),
        "toggle" => {
            let pid = id.ok_or_else(|| anyhow!("plugin 'id' is required"))?;
            let on = enabled.ok_or_else(|| anyhow!("'enabled' boolean is required"))?;
            let updated = if let Some(d) = clean_disk {
                set_machine_enabled(support, d, pid, on)?
            } else {
                set_enabled(support, pid, on)?
            };
            Ok(json!({
                "event": "plugins",
                "plugin": updated,
                "plugins": discover_for(support, clean_disk),
            }))
        }
        "install" => {
            let src = install_path.ok_or_else(|| anyhow!("'path' is required for install"))?;
            let info = install(support, src)?;
            Ok(json!({
                "event": "plugins",
                "plugin": info,
                "plugins": discover_for(support, clean_disk),
            }))
        }
        "uninstall" => {
            let pid = id.ok_or_else(|| anyhow!("plugin 'id' is required"))?;
            uninstall(support, pid)?;
            Ok(json!({
                "event": "plugins",
                "plugins": discover_for(support, clean_disk),
            }))
        }
        "invoke" => {
            let pid = id.ok_or_else(|| anyhow!("plugin 'id' is required"))?;
            if let Some(d) = clean_disk {
                if !is_enabled_for_machine(support, d, pid) {
                    bail!("plugin '{pid}' is disabled for this virtual machine");
                }
            }
            let data = invoke_json(support, pid, args, stdin_body)?;
            Ok(json!({
                "event": "plugins",
                "data": data,
            }))
        }
        other => bail!("unknown plugin operation '{other}'"),
    }
}

/// Notify all globally enabled plugins subscribed to `event.kind()`.
pub fn notify(support: &Path, event: &LifecycleEvent) {
    notify_for_machine(support, None, event);
}

/// Notify plugins subscribed to `event.kind()` that are enabled both globally and for `disk`.
pub fn notify_for_machine(support: &Path, disk: Option<&Path>, event: &LifecycleEvent) {
    let list = discover_for(support, disk);
    dispatch_to_plugins(support, list.into_iter().filter(|p| p.enabled), event);
}

/// Notify a pre-computed set of enabled plugin IDs (used when deleting a VM directory).
pub fn notify_selected(support: &Path, enabled_ids: &BTreeSet<String>, event: &LifecycleEvent) {
    let list = discover(support);
    dispatch_to_plugins(
        support,
        list.into_iter()
            .filter(|p| p.enabled && enabled_ids.contains(&p.id)),
        event,
    );
}

fn dispatch_to_plugins<I: Iterator<Item = PluginInfo>>(
    support: &Path,
    plugins: I,
    event: &LifecycleEvent,
) {
    let kind = event.kind();
    let Ok(payload) = serde_json::to_vec(event) else {
        return;
    };
    for info in plugins {
        if !info.events.iter().any(|e| e == kind) {
            continue;
        }
        if info.source == "bundled" && is_builtin_plugin_id(&info.id) {
            dispatch_builtin_event(support, &info.id, event);
            continue;
        }
        let Some(bin) = &info.binary else {
            continue;
        };
        if fs::create_dir_all(&info.data_dir).is_err() {
            continue;
        }
        let Ok(mut child) = Command::new(bin)
            .arg("vmm-event")
            .env("VMM_DIR", support)
            .env("VMM_PLUGIN_DATA", &info.data_dir)
            .env("VMM_PLUGIN_ROOT", &info.dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        else {
            continue;
        };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(&payload);
            let _ = stdin.write_all(b"\n");
        }
        let _ = child.wait();
    }
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        let from = entry.path();
        let to = dst.join(entry.file_name());
        if ty.is_dir() {
            copy_dir_recursive(&from, &to)?;
        } else if ty.is_file() {
            fs::copy(&from, &to)?;
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// MCP Stdio Plugin Host (lazy persistent child sessions per enabled MCP plugin)
// ---------------------------------------------------------------------------

struct McpSession {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    next_id: u64,
    tools: Vec<Value>,
}

impl McpSession {
    fn spawn(support: &Path, info: &PluginInfo) -> Result<Self> {
        let bin = info
            .binary
            .as_ref()
            .ok_or_else(|| anyhow!("plugin '{}' has no binary", info.id))?;
        fs::create_dir_all(&info.data_dir)?;
        let mut child = Command::new(bin)
            .arg("mcp")
            .env("VMM_DIR", support)
            .env("VMM_PLUGIN_DATA", &info.data_dir)
            .env("VMM_PLUGIN_ROOT", &info.dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .with_context(|| format!("failed to spawn MCP plugin {}", bin.display()))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| anyhow!("missing plugin stdin"))?;
        let stdout = BufReader::new(
            child
                .stdout
                .take()
                .ok_or_else(|| anyhow!("missing plugin stdout"))?,
        );
        let mut session = Self {
            child,
            stdin,
            stdout,
            next_id: 1,
            tools: Vec::new(),
        };
        session.request(
            "initialize",
            json!({
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": {
                    "name": "virtual-machine-manager",
                    "version": env!("CARGO_PKG_VERSION")
                }
            }),
        )?;
        session.notify("notifications/initialized", json!({}))?;
        let list = session.request("tools/list", json!({}))?;
        if let Some(arr) = list.get("tools").and_then(Value::as_array) {
            session.tools = arr.clone();
        }
        Ok(session)
    }

    fn notify(&mut self, method: &str, params: Value) -> Result<()> {
        let msg = json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params
        });
        let line = serde_json::to_vec(&msg)?;
        self.stdin.write_all(&line)?;
        self.stdin.write_all(b"\n")?;
        self.stdin.flush()?;
        Ok(())
    }

    fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        let id = self.next_id;
        self.next_id += 1;
        let msg = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params
        });
        let line = serde_json::to_vec(&msg)?;
        self.stdin.write_all(&line)?;
        self.stdin.write_all(b"\n")?;
        self.stdin.flush()?;

        let mut buf = String::new();
        loop {
            buf.clear();
            let n = self.stdout.read_line(&mut buf)?;
            if n == 0 {
                bail!("plugin MCP stream closed unexpectedly");
            }
            let trimmed = buf.trim();
            if trimmed.is_empty() {
                continue;
            }
            let resp: Value = serde_json::from_str(trimmed)?;
            if resp.get("id").and_then(Value::as_u64) != Some(id) {
                continue;
            }
            if let Some(err) = resp.get("error") {
                let msg = err
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("plugin RPC error");
                bail!("{msg}");
            }
            return Ok(resp.get("result").cloned().unwrap_or_else(|| json!({})));
        }
    }
}

impl Drop for McpSession {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[derive(Default)]
pub struct PluginHost {
    sessions: BTreeMap<String, McpSession>,
    builtin_tools: BTreeMap<String, (String, Value)>,
    tool_owners: BTreeMap<String, String>,
}

impl PluginHost {
    pub fn list_tools(&mut self, support: &Path, reserved: &BTreeSet<String>) -> Vec<Value> {
        self.refresh(support, reserved);
        let mut out = Vec::new();
        for (name, (_, def)) in &self.builtin_tools {
            if !reserved.contains(name) {
                out.push(def.clone());
            }
        }
        for session in self.sessions.values() {
            for tool in &session.tools {
                let Some(name) = tool.get("name").and_then(Value::as_str) else {
                    continue;
                };
                if !reserved.contains(name) && !self.builtin_tools.contains_key(name) {
                    out.push(tool.clone());
                }
            }
        }
        out
    }

    pub fn call_tool(
        &mut self,
        support: &Path,
        reserved: &BTreeSet<String>,
        tool_name: &str,
        args: &Value,
    ) -> Option<Result<Vec<Value>>> {
        if !self.tool_owners.contains_key(tool_name) && !self.builtin_tools.contains_key(tool_name) {
            self.refresh(support, reserved);
        }
        if let Some((plugin_id, _)) = self.builtin_tools.get(tool_name) {
            let pid = plugin_id.clone();
            let res = dispatch_builtin_tool(support, &pid, args).map(|val| {
                let text = serde_json::to_string_pretty(&val).unwrap_or_else(|_| "{}".into());
                vec![json!({ "type": "text", "text": text })]
            });
            return Some(res);
        }
        let plugin_id = self.tool_owners.get(tool_name)?.clone();
        let rpc = (|| -> Result<Value> {
            let session = self
                .sessions
                .get_mut(&plugin_id)
                .ok_or_else(|| anyhow!("plugin '{plugin_id}' session unavailable"))?;
            session.request(
                "tools/call",
                json!({
                    "name": tool_name,
                    "arguments": args
                }),
            )
        })();
        let result = match rpc {
            Ok(v) => v,
            Err(err) => {
                // Drop broken session so the next call respawns cleanly if the binary crashed.
                self.sessions.remove(&plugin_id);
                self.tool_owners.retain(|_, owner| owner != &plugin_id);
                return Some(Err(err));
            }
        };
        let is_err = result
            .get("isError")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let content = result
            .get("content")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if is_err {
            let msg = content
                .first()
                .and_then(|c| c.get("text"))
                .and_then(Value::as_str)
                .unwrap_or("plugin tool error");
            return Some(Err(anyhow!(
                "{}",
                msg.strip_prefix("Error: ").unwrap_or(msg)
            )));
        }
        Some(Ok(content))
    }

    fn refresh(&mut self, support: &Path, reserved: &BTreeSet<String>) {
        self.builtin_tools.clear();
        let mut active_external: BTreeMap<String, PluginInfo> = BTreeMap::new();
        for p in discover(support) {
            if !p.enabled || !p.mcp {
                continue;
            }
            if p.source == "bundled" && is_builtin_plugin_id(&p.id) {
                if let Some((tool_name, def)) = builtin_tool_for(&p.id) {
                    if !reserved.contains(tool_name) {
                        self.builtin_tools
                            .insert(tool_name.to_string(), (p.id, def));
                    }
                }
            } else if p.binary.is_some() {
                active_external.insert(p.id.clone(), p);
            }
        }

        self.sessions.retain(|id, _| active_external.contains_key(id));
        for (id, info) in &active_external {
            if !self.sessions.contains_key(id) {
                if let Ok(session) = McpSession::spawn(support, info) {
                    self.sessions.insert(id.clone(), session);
                }
            }
        }

        self.tool_owners.clear();
        for (id, session) in &self.sessions {
            for tool in &session.tools {
                let Some(name) = tool.get("name").and_then(Value::as_str) else {
                    continue;
                };
                if !reserved.contains(name)
                    && !self.builtin_tools.contains_key(name)
                    && !self.tool_owners.contains_key(name)
                {
                    self.tool_owners.insert(name.to_string(), id.clone());
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plugin_lifecycle_mcp_aggregation_and_vm_fork_hook_round_trip() -> Result<()> {
        let dir = env::temp_dir().join(format!("vmm-plugin-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;

        // Install a minimal mock MCP + event-recording plugin into `<temp_support>/plugins/`.
        let src = dir.join("stage-echo");
        fs::create_dir_all(src.join("bin"))?;
        fs::write(
            src.join(MANIFEST_FILE),
            r#"{
              "id": "echo-plugin",
              "name": "Echo Plugin",
              "version": "0.1.0",
              "description": "Test plugin",
              "binary": "echo-plugin",
              "mcp": true,
              "events": ["clone", "rename", "delete"]
            }"#,
        )?;
        let script = src.join("bin").join("echo-plugin");
        fs::write(
            &script,
            r#"#!/bin/sh
set -eu
if [ "${1:-}" = "vmm-event" ]; then
  cat >> "$VMM_PLUGIN_DATA/events.jsonl"
  exit 0
fi
if [ "${1:-}" = "mcp" ]; then
  while IFS= read -r line; do
    case "$line" in
      *'"method":"initialize"'*)
        id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"echo","version":"0.1.0"}}}\n' "$id"
        ;;
      *'"method":"tools/list"'*)
        id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo_ping","description":"Echo test","inputSchema":{"type":"object"}}]}}\n' "$id"
        ;;
      *'"method":"tools/call"'*)
        id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"ok-pong"}],"isError":false}}\n' "$id"
        ;;
    esac
  done
fi
"#,
        )?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&script, fs::Permissions::from_mode(0o755))?;
        }

        let installed = install(&dir, &src)?;
        assert_eq!(installed.id, "echo-plugin");
        assert!(installed.enabled);

        // Verify `McpServer` aggregates the 10 core tools + `echo_ping` (11 total) and routes `tools/call`.
        {
            let mut server = crate::mcp::McpServer::new(dir.clone());
            let list = server
                .handle_message(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" }))
                .unwrap();
            let tools = list["result"]["tools"].as_array().unwrap();
            assert!(tools.iter().any(|t| t["name"] == "echo_ping"));

            let call = server
                .handle_message(&json!({
                    "jsonrpc": "2.0",
                    "id": 2,
                    "method": "tools/call",
                    "params": { "name": "echo_ping", "arguments": {} }
                }))
                .unwrap();
            assert_eq!(call["result"]["isError"], false);
            assert_eq!(call["result"]["content"][0]["text"], "ok-pong");
        }

        // Verify VM lifecycle event dispatch writes to `$VMM_PLUGIN_DATA/events.jsonl`.
        notify(
            &dir,
            &LifecycleEvent::Clone {
                from_key: Some("k1".into()),
                from_name: Some("Alpha".into()),
                to_key: "k2".into(),
                to_name: "Beta".into(),
            },
        );
        let events = fs::read_to_string(dir.join("plugin-data/echo-plugin/events.jsonl"))?;
        assert!(events.contains("\"event\":\"clone\""));
        assert!(events.contains("\"toName\":\"Beta\""));

        // Disable hides plugin tools; uninstall removes user plugin cleanly.
        let disabled = set_enabled(&dir, "echo-plugin", false)?;
        assert!(!disabled.enabled);
        {
            let mut server = crate::mcp::McpServer::new(dir.clone());
            let list = server
                .handle_message(&json!({ "jsonrpc": "2.0", "id": 3, "method": "tools/list" }))
                .unwrap();
            let tools = list["result"]["tools"].as_array().unwrap();
            assert!(!tools.iter().any(|t| t["name"] == "echo_ping"));
        }
        uninstall(&dir, "echo-plugin")?;
        assert!(!discover(&dir).iter().any(|p| p.id == "echo-plugin"));

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
