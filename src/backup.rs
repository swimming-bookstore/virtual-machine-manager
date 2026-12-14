//! Borg + borgmatic backups stored inside the Linux guest VM (`/var/backups/vmm/borg` by default).
//!
//! - Uses Python PyPI `borgbackup` + `borgmatic` in isolated venvs (`/opt/vmm-tools/`) inside
//!   the Debian guest (auto-installed on first use, never relying on outdated Debian apt packages).
//! - Encrypted at rest with Borg `repokey` using an auto-generated `.backup-passphrase` (`0600`)
//!   stored beside `disk.img` so backups, restores, and deletes remain seamless one-click.
//! - Keeps a lightweight `backup-snapshots.json` metadata cache beside `disk.img` so listing
//!   backups and reading repository disk usage remain instant even when the VM is stopped.

use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::preseed::USER;
use crate::ssh::{self, shell_quote};

pub const GUEST_BORGMATIC_CONFIG: &str = "/etc/borgmatic/config.yaml";
pub const SNAPSHOTS_CACHE_FILE: &str = "backup-snapshots.json";
pub const TOOL_VERSIONS_FILE: &str = ".backup-tool-versions.json";
pub const PYPI_CACHE_FILE: &str = ".pypi-latest.json";
pub const PASSPHRASE_FILE: &str = ".backup-passphrase";
pub const DEFAULT_GUEST_REPO: &str = "/var/backups/vmm/borg";
pub const FORMAT_BORG_V1: &str = "borg-v1";
pub const DEFAULT_KEEP: usize = 10;
pub const MAX_KEEP: usize = 100;
pub const MAX_PATHS: usize = 64;

const SQLITE_MAGIC: &[u8; 16] = b"SQLite format 3\0";

fn default_keep() -> usize {
    DEFAULT_KEEP
}

fn is_false(v: &bool) -> bool {
    !*v
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct SqliteDatabaseConfig {
    pub name: String,
    pub path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, rename = "restore_path", alias = "restorePath", skip_serializing_if = "Option::is_none")]
    pub restore_path: Option<String>,
    #[serde(default, rename = "sqlite_command", alias = "sqliteCommand", skip_serializing_if = "Option::is_none")]
    pub sqlite_command: Option<String>,
    #[serde(default, rename = "sqlite_restore_command", alias = "sqliteRestoreCommand", skip_serializing_if = "Option::is_none")]
    pub sqlite_restore_command: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
pub struct BackupConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(default, alias = "source_directories")]
    pub paths: Vec<String>,
    #[serde(default = "default_keep")]
    pub keep: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub patterns: Vec<String>,
    #[serde(
        default,
        rename = "exclude_patterns",
        alias = "excludePatterns",
        skip_serializing_if = "Vec::is_empty"
    )]
    pub exclude_patterns: Vec<String>,
    #[serde(
        default,
        rename = "exclude_caches",
        alias = "excludeCaches",
        skip_serializing_if = "is_false"
    )]
    pub exclude_caches: bool,
    #[serde(
        default,
        rename = "exclude_if_present",
        alias = "excludeIfPresent",
        skip_serializing_if = "Vec::is_empty"
    )]
    pub exclude_if_present: Vec<String>,
    #[serde(
        default,
        rename = "keep_exclude_tags",
        alias = "keepExcludeTags",
        skip_serializing_if = "is_false"
    )]
    pub keep_exclude_tags: bool,
    #[serde(
        default,
        rename = "sqlite_databases",
        alias = "sqliteDatabases",
        skip_serializing_if = "Vec::is_empty"
    )]
    pub sqlite_databases: Vec<SqliteDatabaseConfig>,
    #[serde(default, rename = "configExists")]
    pub config_exists: bool,
    #[serde(default, rename = "configSource")]
    pub config_source: String,
}

impl Default for BackupConfig {
    fn default() -> Self {
        Self {
            app: None,
            paths: Vec::new(),
            keep: DEFAULT_KEEP,
            destination: None,
            patterns: Vec::new(),
            exclude_patterns: Vec::new(),
            exclude_caches: false,
            exclude_if_present: Vec::new(),
            keep_exclude_tags: false,
            sqlite_databases: Vec::new(),
            config_exists: false,
            config_source: "uninitialized".to_string(),
        }
    }
}

/// Optional borgmatic rule/data-source updates for `update_guest_borgmatic_config`.
#[derive(Debug, Clone, Default)]
pub struct BackupRuleUpdates {
    pub patterns: Option<Vec<String>>,
    pub exclude_patterns: Option<Vec<String>>,
    pub exclude_caches: Option<bool>,
    pub exclude_if_present: Option<Vec<String>>,
    pub keep_exclude_tags: Option<bool>,
    pub sqlite_databases: Option<Vec<SqliteDatabaseConfig>>,
    pub extra_config: Option<serde_json::Map<String, Value>>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct BackupManifest {
    pub id: String,
    pub vm: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(rename = "createdAtEpochSec")]
    pub created_at_epoch_sec: u64,
    pub paths: Vec<String>,
    pub archive: String,
    pub bytes: u64,
    pub sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, rename = "fileCount", skip_serializing_if = "Option::is_none")]
    pub file_count: Option<usize>,
    #[serde(
        default,
        rename = "sqliteCount",
        skip_serializing_if = "Option::is_none"
    )]
    pub sqlite_count: Option<usize>,
    #[serde(
        default,
        rename = "durationMs",
        skip_serializing_if = "Option::is_none"
    )]
    pub duration_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format: Option<String>,
    #[serde(
        default,
        rename = "logicalBytes",
        skip_serializing_if = "Option::is_none"
    )]
    pub logical_bytes: Option<u64>,
    #[serde(
        default,
        rename = "addedBytes",
        skip_serializing_if = "Option::is_none"
    )]
    pub added_bytes: Option<u64>,
    #[serde(
        default,
        rename = "reusedFiles",
        skip_serializing_if = "Option::is_none"
    )]
    pub reused_files: Option<usize>,
    #[serde(
        default,
        rename = "changedFiles",
        skip_serializing_if = "Option::is_none"
    )]
    pub changed_files: Option<usize>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct GuestFsEntry {
    pub name: String,
    pub path: String,
    pub kind: String,
    pub bytes: u64,
    #[serde(rename = "isSqlite")]
    pub is_sqlite: bool,
    #[serde(rename = "modifiedAt", skip_serializing_if = "Option::is_none")]
    pub modified_at: Option<i64>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct GuestDirListing {
    #[serde(rename = "currentPath")]
    pub current_path: String,
    #[serde(rename = "parentPath", skip_serializing_if = "Option::is_none")]
    pub parent_path: Option<String>,
    pub entries: Vec<GuestFsEntry>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize, Serialize)]
pub struct BackupToolVersions {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub borg: Option<String>,
    #[serde(default, rename = "borgLatest", skip_serializing_if = "Option::is_none")]
    pub borg_latest: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub borgmatic: Option<String>,
    #[serde(default, rename = "borgmaticLatest", skip_serializing_if = "Option::is_none")]
    pub borgmatic_latest: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
struct PypiLatestCache {
    #[serde(default, rename = "fetchedAtEpochSec")]
    fetched_at_epoch_sec: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    borg_latest: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    borgmatic_latest: Option<String>,
}

fn parse_stable_semver(v: &str) -> Option<(u64, u64, u64)> {
    let parts: Vec<&str> = v.trim().split('.').collect();
    if parts.is_empty() || parts.len() > 3 {
        return None;
    }
    let mut nums = [0u64; 3];
    for (i, part) in parts.iter().enumerate() {
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        nums[i] = part.parse().ok()?;
    }
    Some((nums[0], nums[1], nums[2]))
}

fn latest_stable_lt_major(releases: &serde_json::Map<String, Value>, max_major: u64) -> Option<String> {
    let mut best: Option<((u64, u64, u64), String)> = None;
    for (ver, files) in releases {
        let Some(parsed) = parse_stable_semver(ver) else {
            continue;
        };
        if parsed.0 >= max_major {
            continue;
        }
        if let Some(arr) = files.as_array() {
            let has_non_yanked = arr.iter().any(|f| {
                f.get("yanked").and_then(Value::as_bool) != Some(true)
            });
            if !has_non_yanked {
                continue;
            }
        }
        if best.as_ref().is_none_or(|(b, _)| parsed > *b) {
            best = Some((parsed, ver.clone()));
        }
    }
    best.map(|(_, s)| s)
}

const INSTALL_BORG_SH: &str = r#"set -eu
export DEBIAN_FRONTEND=noninteractive
sudo -n apt-get update -qq
sudo -n apt-get install -y -qq sqlite3 python3-venv python3-dev build-essential pkg-config libssl-dev liblz4-dev libzstd-dev libxxhash-dev libacl1-dev
sudo -n mkdir -p /opt/vmm-tools
if [ ! -x /opt/vmm-tools/borg/bin/pip ]; then sudo -n python3 -m venv /opt/vmm-tools/borg; fi
sudo -n /opt/vmm-tools/borg/bin/pip install --upgrade --quiet pip wheel
sudo -n /opt/vmm-tools/borg/bin/pip install --upgrade --quiet 'borgbackup<2'
sudo -n ln -sf /opt/vmm-tools/borg/bin/borg /usr/local/bin/borg
"#;

const INSTALL_BORGMATIC_SH: &str = r#"set -eu
export DEBIAN_FRONTEND=noninteractive
if ! python3 -m venv --help >/dev/null 2>&1; then sudo -n apt-get update -qq && sudo -n apt-get install -y -qq python3-venv; fi
sudo -n mkdir -p /opt/vmm-tools
if [ ! -x /opt/vmm-tools/borgmatic/bin/pip ]; then sudo -n python3 -m venv /opt/vmm-tools/borgmatic; fi
sudo -n /opt/vmm-tools/borgmatic/bin/pip install --upgrade --quiet pip
sudo -n /opt/vmm-tools/borgmatic/bin/pip install --upgrade --quiet borgmatic
sudo -n ln -sf /opt/vmm-tools/borgmatic/bin/borgmatic /usr/local/bin/borgmatic
"#;

fn fetch_pypi_latest_versions(cache_dir: &Path, allow_network: bool) -> (Option<String>, Option<String>) {
    let cache_path = cache_dir.join(PYPI_CACHE_FILE);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let cached = fs::read_to_string(&cache_path)
        .ok()
        .and_then(|t| serde_json::from_str::<PypiLatestCache>(&t).ok());
    if !allow_network {
        return (
            cached.as_ref().and_then(|c| c.borg_latest.clone()),
            cached.as_ref().and_then(|c| c.borgmatic_latest.clone()),
        );
    }
    if let Some(ref c) = cached {
        if now.saturating_sub(c.fetched_at_epoch_sec) < 3600
            && (c.borg_latest.is_some() || c.borgmatic_latest.is_some())
        {
            return (c.borg_latest.clone(), c.borgmatic_latest.clone());
        }
    }

    let agent = ureq::AgentBuilder::new()
        .timeout_connect(std::time::Duration::from_secs(3))
        .timeout_read(std::time::Duration::from_secs(3))
        .build();

    let borg_latest = agent
        .get("https://pypi.org/pypi/borgbackup/json")
        .call()
        .ok()
        .and_then(|r| r.into_string().ok())
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| {
            v.get("releases")
                .and_then(Value::as_object)
                .and_then(|rel| latest_stable_lt_major(rel, 2))
        })
        .or_else(|| cached.as_ref().and_then(|c| c.borg_latest.clone()));

    let borgmatic_latest = agent
        .get("https://pypi.org/pypi/borgmatic/json")
        .call()
        .ok()
        .and_then(|r| r.into_string().ok())
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| {
            v.get("info")
                .and_then(|i| i.get("version"))
                .and_then(Value::as_str)
                .map(str::to_string)
        })
        .or_else(|| cached.as_ref().and_then(|c| c.borgmatic_latest.clone()));

    if borg_latest.is_some() || borgmatic_latest.is_some() {
        let entry = PypiLatestCache {
            fetched_at_epoch_sec: now,
            borg_latest: borg_latest.clone(),
            borgmatic_latest: borgmatic_latest.clone(),
        };
        if let Ok(bytes) = serde_json::to_vec(&entry) {
            let _ = fs::create_dir_all(cache_dir);
            let _ = crate::write_atomic(&cache_path, &bytes);
        }
    }

    (borg_latest, borgmatic_latest)
}

fn parse_tool_version_line(raw: &str, prefix: &str) -> Option<String> {
    let line = raw.lines().map(str::trim).find(|l| !l.is_empty())?;
    let stripped = line
        .strip_prefix(prefix)
        .map(str::trim)
        .unwrap_or(line);
    let token = stripped.split_whitespace().next().unwrap_or(stripped).trim();
    if token.is_empty() || !token.chars().any(|c| c.is_ascii_digit()) {
        return None;
    }
    Some(token.to_string())
}

/// Probe `borg` and `borgmatic` versions inside the guest (live over SSH when running,
/// falling back to the cached `.backup-tool-versions.json` when stopped/paused) along with the
/// latest PyPI versions (`borgbackup<2` and `borgmatic`).
pub fn tool_versions_for(disk: &Path) -> BackupToolVersions {
    let vm_dir = vm_dir_for(disk);
    let cache_path = vm_dir.join(TOOL_VERSIONS_FILE);
    let pypi_cache_dir = ssh::support_dir_for_disk(disk).unwrap_or_else(|| vm_dir.to_path_buf());
    let live_ip = live_ssh_ip(disk);
    let (borg_latest, borgmatic_latest) =
        fetch_pypi_latest_versions(&pypi_cache_dir, live_ip.is_some());

    let mut installed = BackupToolVersions::default();
    let mut probed_live = false;

    if let (Some(ip), Some(key)) = (live_ip, ssh::private_key(disk)) {
        let target = ssh::target_user_host(&ip);
        let mut cmd = ssh::isolated_ssh_command(&key, ssh::ssh_port(), 3);
        cmd.args([
            "--",
            &target,
            "(/usr/local/bin/borg --version 2>/dev/null || borg --version 2>/dev/null || true); printf '\\n---VMM---\\n'; (/usr/local/bin/borgmatic --version 2>/dev/null || borgmatic --version 2>/dev/null || true)",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
        if let Ok(out) = cmd.output() {
            if out.status.success() {
                probed_live = true;
                let text = String::from_utf8_lossy(&out.stdout);
                let (borg_part, bm_part) = text.split_once("---VMM---").unwrap_or((&text, ""));
                installed.borg = parse_tool_version_line(borg_part, "borg");
                installed.borgmatic = parse_tool_version_line(bm_part, "borgmatic");
                if installed.borg.is_some() || installed.borgmatic.is_some() {
                    if let Ok(bytes) = serde_json::to_vec(&installed) {
                        let _ = fs::create_dir_all(vm_dir);
                        let _ = crate::write_atomic(&cache_path, &bytes);
                    }
                }
            }
        }
    }

    if !probed_live {
        if let Ok(text) = fs::read_to_string(&cache_path) {
            if let Ok(cached) = serde_json::from_str::<BackupToolVersions>(&text) {
                installed.borg = cached.borg;
                installed.borgmatic = cached.borgmatic;
            }
        }
    }

    BackupToolVersions {
        borg: installed.borg,
        borg_latest,
        borgmatic: installed.borgmatic,
        borgmatic_latest,
    }
}

/// Install or upgrade `borg` (latest 1.4.x compatible release), `borgmatic` (latest PyPI release),
/// or both (`"all"`) inside the running Debian VM using isolated venvs under `/opt/vmm-tools/`
/// symlinked into `/usr/local/bin/`, then return the refreshed tool versions.
pub fn update_tool(vm_name: &str, disk: &Path, tool: &str) -> Result<BackupToolVersions> {
    let normalized = tool.trim().to_ascii_lowercase();
    let (script, display_tool) = match normalized.as_str() {
        "all" | "both" => (
            format!(
                "{INSTALL_BORG_SH}\n{INSTALL_BORGMATIC_SH}/usr/local/bin/borg --version\n/usr/local/bin/borgmatic --version\n"
            ),
            "borg and borgmatic",
        ),
        "borg" => (
            format!("{INSTALL_BORG_SH}/usr/local/bin/borg --version\n"),
            "borg",
        ),
        "borgmatic" => (
            format!("{INSTALL_BORGMATIC_SH}/usr/local/bin/borgmatic --version\n"),
            "borgmatic",
        ),
        _ => bail!("unsupported backup tool '{tool}' (expected 'all', 'borg', or 'borgmatic')"),
    };
    let ip = require_vm_online(vm_name, disk)?;
    let key = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
    let target = ssh::target_user_host(&ip);

    let mut cmd = ssh::isolated_ssh_command(&key, ssh::ssh_port(), 10);
    cmd.args(["--", &target, &format!("sh -c {}", shell_quote(&script))])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let out = cmd
        .output()
        .map_err(|err| anyhow!("failed to start SSH update for {display_tool}: {err}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
        let detail = if !stderr.is_empty() { stderr } else { stdout };
        bail!(
            "failed to update {display_tool}{}",
            if detail.is_empty() {
                String::new()
            } else {
                format!(": {detail}")
            }
        );
    }

    Ok(tool_versions_for(disk))
}

fn probe_path_kinds_online(disk: &Path, paths: &[String]) -> Option<HashMap<String, String>> {
    let ip = live_ssh_ip(disk)?;
    let key = ssh::private_key(disk)?;
    let target = ssh::target_user_host(&ip);
    let script = concat!(
        "import os, sys\n",
        "SQLITE = b'SQLite format 3\\x00'\n",
        "for p in sys.argv[1:]:\n",
        "    if os.path.isdir(p):\n",
        "        print('dir')\n",
        "    elif os.path.isfile(p):\n",
        "        kind = 'file'\n",
        "        try:\n",
        "            with open(p, 'rb') as fh:\n",
        "                if fh.read(16) == SQLITE:\n",
        "                    kind = 'sqlite'\n",
        "        except OSError:\n",
        "            pass\n",
        "        print(kind)\n",
        "    elif os.path.lexists(p):\n",
        "        print('file')\n",
        "    else:\n",
        "        print('missing')\n"
    );
    let mut remote_cmd = format!("sudo -n python3 -c {}", shell_quote(script));
    for p in paths {
        remote_cmd.push(' ');
        remote_cmd.push_str(&shell_quote(p));
    }
    let mut cmd = ssh::isolated_ssh_command(&key, ssh::ssh_port(), 3);
    cmd.args(["--", &target, &remote_cmd])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let out = cmd.output().ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let mut map = HashMap::with_capacity(paths.len());
    for (p, line) in paths.iter().zip(text.lines()) {
        let kind = line.trim();
        if matches!(kind, "dir" | "file" | "sqlite" | "missing") {
            map.insert(p.clone(), kind.to_string());
        }
    }
    (map.len() == paths.len()).then_some(map)
}

fn probe_path_kinds_offline(disk: &Path, paths: &[String]) -> HashMap<String, String> {
    let Ok(fs) = crate::offline_fs::OfflineFs::open(disk) else {
        return HashMap::new();
    };
    let mut map = HashMap::with_capacity(paths.len());
    for p in paths {
        let norm = normalize_guest_abs(p);
        let kind = match fs.stat(&norm).or_else(|_| fs.lstat(&norm)) {
            Ok(meta) => match meta.kind {
                crate::offline_fs::EntryKind::Dir => "dir",
                crate::offline_fs::EntryKind::File => {
                    if offline_is_sqlite(&fs, &meta) {
                        "sqlite"
                    } else {
                        "file"
                    }
                }
                crate::offline_fs::EntryKind::Symlink | crate::offline_fs::EntryKind::Other => {
                    "file"
                }
            },
            Err(_) => "missing",
        };
        map.insert(p.clone(), kind.to_string());
    }
    map
}

/// Resolve the actual guest filesystem kind (`"dir"`, `"file"`, `"sqlite"`, or `"missing"`)
/// for every configured backup path and `R <root>` pattern, via live SSH when running or
/// directly from `disk.img` via `OfflineFs` when stopped/paused.
pub fn probe_path_kinds(disk: &Path, cfg: &BackupConfig) -> HashMap<String, String> {
    let mut seen = HashSet::new();
    let mut paths = Vec::new();
    for p in &cfg.paths {
        if let Ok(clean) = clean_backup_guest_path(p) {
            if seen.insert(clean.clone()) {
                paths.push(clean);
            }
        }
    }
    let mut style = crate::backup_schema::PatternStyle::Shell;
    for raw in &cfg.patterns {
        match crate::backup_schema::parse_pattern_directive(raw, style) {
            Ok(crate::backup_schema::PatternDirective::Root(r)) => {
                if seen.insert(r.clone()) {
                    paths.push(r);
                }
            }
            Ok(crate::backup_schema::PatternDirective::Style(s)) => {
                style = s;
            }
            _ => {}
        }
    }
    for db in &cfg.sqlite_databases {
        if let Ok(clean) = clean_backup_guest_path(&db.path) {
            if seen.insert(clean.clone()) {
                paths.push(clean);
            }
        }
    }
    if paths.is_empty() {
        return HashMap::new();
    }
    if let Some(online) = probe_path_kinds_online(disk, &paths) {
        return online;
    }
    probe_path_kinds_offline(disk, &paths)
}

pub fn vm_dir_for(disk: &Path) -> &Path {
    disk.parent().unwrap_or_else(|| Path::new("."))
}

fn strip_yaml_comment(line: &str) -> &str {
    let bytes = line.as_bytes();
    let mut in_single = false;
    let mut in_double = false;
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if in_single {
            if b == b'\'' {
                if i + 1 < bytes.len() && bytes[i + 1] == b'\'' {
                    i += 2;
                    continue;
                }
                in_single = false;
            }
        } else if in_double {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == b'"' {
                in_double = false;
            }
        } else {
            match b {
                b'\'' => in_single = true,
                b'"' => in_double = true,
                b'#' if i == 0 || bytes[i - 1].is_ascii_whitespace() => {
                    return &line[..i];
                }
                _ => {}
            }
        }
        i += 1;
    }
    line
}

fn unquote_yaml_scalar(raw: &str) -> String {
    let t = raw.trim();
    if t.len() >= 2 && t.starts_with('"') && t.ends_with('"') {
        if let Ok(s) = serde_json::from_str::<String>(t) {
            return s;
        }
        return t[1..t.len() - 1].to_string();
    }
    if t.len() >= 2 && t.starts_with('\'') && t.ends_with('\'') {
        return t[1..t.len() - 1].replace("''", "'");
    }
    t.to_string()
}

fn parse_yaml_bool(raw: &str) -> Option<bool> {
    match unquote_yaml_scalar(raw).to_ascii_lowercase().as_str() {
        "true" | "yes" | "on" => Some(true),
        "false" | "no" | "off" => Some(false),
        _ => None,
    }
}

fn parse_inline_yaml_string_list(raw: &str) -> Option<Vec<String>> {
    let t = raw.trim();
    if !t.starts_with('[') || !t.ends_with(']') {
        return None;
    }
    let inner = t[1..t.len() - 1].trim();
    if inner.is_empty() {
        return Some(Vec::new());
    }
    let mut items = Vec::new();
    let mut cur = String::new();
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    for ch in inner.chars() {
        if escaped {
            cur.push(ch);
            escaped = false;
            continue;
        }
        if in_double && ch == '\\' {
            cur.push(ch);
            escaped = true;
            continue;
        }
        if !in_double && ch == '\'' {
            in_single = !in_single;
            cur.push(ch);
            continue;
        }
        if !in_single && ch == '"' {
            in_double = !in_double;
            cur.push(ch);
            continue;
        }
        if !in_single && !in_double && ch == ',' {
            let s = unquote_yaml_scalar(&cur);
            if !s.is_empty() {
                items.push(s);
            }
            cur.clear();
            continue;
        }
        cur.push(ch);
    }
    let s = unquote_yaml_scalar(&cur);
    if !s.is_empty() {
        items.push(s);
    }
    Some(items)
}

/// Parse the structured fields used by the UI and MCP from a borgmatic YAML file
/// (`/etc/borgmatic/config.yaml` generated inside the VM).
pub fn parse_borgmatic_yaml(yaml: &str) -> BackupConfig {
    let mut cfg = BackupConfig {
        config_exists: true,
        ..BackupConfig::default()
    };

    #[derive(Clone, Copy, PartialEq, Eq)]
    enum Section {
        None,
        SourceDirectories,
        Patterns,
        ExcludePatterns,
        ExcludeIfPresent,
        Repositories,
        SqliteDatabases,
        Other,
    }

    let mut section = Section::None;
    let mut current_sqlite: Option<SqliteDatabaseConfig> = None;
    let mut repo_found = false;

    let flush_sqlite = |cur: &mut Option<SqliteDatabaseConfig>, out: &mut Vec<SqliteDatabaseConfig>| {
        if let Some(db) = cur.take() {
            if !db.name.trim().is_empty() && !db.path.trim().is_empty() {
                out.push(db);
            }
        }
    };

    for raw_line in yaml.lines() {
        let stripped = strip_yaml_comment(raw_line);
        if stripped.trim().is_empty() {
            continue;
        }
        let indent = stripped.bytes().take_while(|b| *b == b' ').count();
        let trimmed = stripped.trim();

        if indent == 0 {
            flush_sqlite(&mut current_sqlite, &mut cfg.sqlite_databases);
            section = Section::None;
            if let Some((key_raw, val_raw)) = trimmed.split_once(':') {
                let key = key_raw.trim();
                let val = val_raw.trim();
                match key {
                    "source_directories" => {
                        if let Some(inline) = parse_inline_yaml_string_list(val) {
                            cfg.paths = inline;
                        } else {
                            section = Section::SourceDirectories;
                        }
                    }
                    "patterns" => {
                        if let Some(inline) = parse_inline_yaml_string_list(val) {
                            cfg.patterns = inline;
                        } else {
                            section = Section::Patterns;
                        }
                    }
                    "exclude_patterns" => {
                        if let Some(inline) = parse_inline_yaml_string_list(val) {
                            cfg.exclude_patterns = inline;
                        } else {
                            section = Section::ExcludePatterns;
                        }
                    }
                    "exclude_if_present" => {
                        if let Some(inline) = parse_inline_yaml_string_list(val) {
                            cfg.exclude_if_present = inline;
                        } else {
                            section = Section::ExcludeIfPresent;
                        }
                    }
                    "exclude_caches" => {
                        if let Some(b) = parse_yaml_bool(val) {
                            cfg.exclude_caches = b;
                        }
                    }
                    "keep_exclude_tags" => {
                        if let Some(b) = parse_yaml_bool(val) {
                            cfg.keep_exclude_tags = b;
                        }
                    }
                    "keep_secondly" => {
                        if let Ok(n) = unquote_yaml_scalar(val).parse::<usize>() {
                            cfg.keep = n.clamp(1, MAX_KEEP);
                        }
                    }
                    "repositories" => {
                        section = Section::Repositories;
                    }
                    "sqlite_databases" => {
                        section = Section::SqliteDatabases;
                    }
                    _ => {
                        section = Section::Other;
                    }
                }
            }
            continue;
        }

        match section {
            Section::SourceDirectories => {
                if let Some(item) = trimmed.strip_prefix('-') {
                    let s = unquote_yaml_scalar(item);
                    if !s.is_empty() {
                        cfg.paths.push(s);
                    }
                }
            }
            Section::Patterns => {
                if let Some(item) = trimmed.strip_prefix('-') {
                    let s = unquote_yaml_scalar(item);
                    if !s.is_empty() {
                        cfg.patterns.push(s);
                    }
                }
            }
            Section::ExcludePatterns => {
                if let Some(item) = trimmed.strip_prefix('-') {
                    let s = unquote_yaml_scalar(item);
                    if !s.is_empty() {
                        cfg.exclude_patterns.push(s);
                    }
                }
            }
            Section::ExcludeIfPresent => {
                if let Some(item) = trimmed.strip_prefix('-') {
                    let s = unquote_yaml_scalar(item);
                    if !s.is_empty() {
                        cfg.exclude_if_present.push(s);
                    }
                }
            }
            Section::Repositories => {
                if !repo_found {
                    if let Some(item) = trimmed.strip_prefix('-') {
                        let rest = item.trim();
                        if let Some((k, v)) = rest.split_once(':') {
                            if k.trim() == "path" {
                                let p = unquote_yaml_scalar(v);
                                if !p.is_empty() {
                                    if p != DEFAULT_GUEST_REPO {
                                        cfg.destination = Some(p);
                                    }
                                    repo_found = true;
                                }
                            }
                        } else if !rest.is_empty() {
                            let p = unquote_yaml_scalar(rest);
                            if p != DEFAULT_GUEST_REPO {
                                cfg.destination = Some(p);
                            }
                            repo_found = true;
                        }
                    } else if let Some((k, v)) = trimmed.split_once(':') {
                        if k.trim() == "path" {
                            let p = unquote_yaml_scalar(v);
                            if !p.is_empty() {
                                if p != DEFAULT_GUEST_REPO {
                                    cfg.destination = Some(p);
                                }
                                repo_found = true;
                            }
                        }
                    }
                }
            }
            Section::SqliteDatabases => {
                let is_new_item = trimmed.starts_with("- ") || trimmed == "-";
                let kv_part = if is_new_item {
                    flush_sqlite(&mut current_sqlite, &mut cfg.sqlite_databases);
                    current_sqlite = Some(SqliteDatabaseConfig {
                        name: String::new(),
                        path: String::new(),
                        label: None,
                        restore_path: None,
                        sqlite_command: None,
                        sqlite_restore_command: None,
                    });
                    trimmed.strip_prefix('-').unwrap_or("").trim()
                } else {
                    trimmed
                };
                if let (Some(db), Some((k, v))) = (current_sqlite.as_mut(), kv_part.split_once(':')) {
                    let val = unquote_yaml_scalar(v);
                    if !val.is_empty() {
                        match k.trim() {
                            "name" => db.name = val,
                            "path" => db.path = val,
                            "label" => db.label = Some(val),
                            "restore_path" => db.restore_path = Some(val),
                            "sqlite_command" => db.sqlite_command = Some(val),
                            "sqlite_restore_command" => db.sqlite_restore_command = Some(val),
                            _ => {}
                        }
                    }
                }
            }
            Section::None | Section::Other => {}
        }
    }

    flush_sqlite(&mut current_sqlite, &mut cfg.sqlite_databases);
    cfg.keep = cfg.keep.clamp(1, MAX_KEEP);
    cfg
}

/// Read `/etc/borgmatic/config.yaml` directly from the VM (via SSH when online, or read-only
/// from `disk.img` via `OfflineFs` when stopped/paused).
/// Returns `(exists, yaml_text, source)` where `source` is `"vm-online"`, `"vm-offline"`, or `"uninitialized"`.
pub fn read_guest_borgmatic_yaml(disk: &Path) -> Result<(bool, String, String)> {
    if let (Some(ip), Some(key)) = (live_ssh_ip(disk), ssh::private_key(disk)) {
        let target = ssh::target_user_host(&ip);
        let remote_cmd = format!(
            "if sudo -n test -f {0}; then sudo -n cat {0}; else exit 44; fi",
            shell_quote(GUEST_BORGMATIC_CONFIG)
        );
        let mut cmd = ssh::isolated_ssh_command(&key, ssh::ssh_port(), 5);
        cmd.args(["--", &target, &remote_cmd])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        if let Ok(out) = cmd.output() {
            if out.status.success() {
                let text = String::from_utf8_lossy(&out.stdout).to_string();
                return Ok((true, text, "vm-online".to_string()));
            }
            if out.status.code() == Some(44) {
                return Ok((false, String::new(), "uninitialized".to_string()));
            }
        }
    }

    if let Ok(fs) = crate::offline_fs::OfflineFs::open(disk) {
        if let Ok(meta) = fs.stat(GUEST_BORGMATIC_CONFIG) {
            if let Ok(bytes) = fs.read_all(&meta) {
                let text = String::from_utf8_lossy(&bytes).to_string();
                return Ok((true, text, "vm-offline".to_string()));
            }
        }
    }

    Ok((false, String::new(), "uninitialized".to_string()))
}

/// Load the VM's borgmatic configuration directly from `/etc/borgmatic/config.yaml` inside the VM
/// (online via SSH when running, or read-only from `disk.img` when stopped/paused).
pub fn load_config(disk: &Path) -> BackupConfig {
    match read_guest_borgmatic_yaml(disk) {
        Ok((true, yaml, source)) => {
            let mut cfg = parse_borgmatic_yaml(&yaml);
            cfg.config_exists = true;
            cfg.config_source = source;
            cfg
        }
        _ => BackupConfig::default(),
    }
}

/// Generate `/etc/borgmatic/config.yaml` inside the running VM using `borgmatic config generate`.
pub fn generate_guest_borgmatic_config(
    vm_name: &str,
    disk: &Path,
    overwrite: bool,
) -> Result<(String, BackupConfig)> {
    let ip = require_vm_online(vm_name, disk)?;
    let payload = json!({
        "op": "generate-config",
        "configPath": GUEST_BORGMATIC_CONFIG,
        "repoPath": DEFAULT_GUEST_REPO,
        "overwrite": overwrite,
    });
    let raw = run_guest_borg_python(disk, &ip, GUEST_BORGMATIC_DRIVER, payload)?;
    let yaml = raw
        .get("yaml")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let mut cfg = parse_borgmatic_yaml(&yaml);
    cfg.config_exists = true;
    cfg.config_source = "vm-online".to_string();
    Ok((yaml, cfg))
}

/// Validate raw borgmatic YAML inside the running VM using `borgmatic config validate`.
pub fn validate_guest_borgmatic_yaml(
    vm_name: &str,
    disk: &Path,
    yaml: &str,
) -> Result<(bool, String)> {
    let ip = require_vm_online(vm_name, disk)?;
    let payload = json!({
        "op": "validate-yaml",
        "configPath": GUEST_BORGMATIC_CONFIG,
        "yaml": yaml,
    });
    let raw = run_guest_borg_python(disk, &ip, GUEST_BORGMATIC_DRIVER, payload)?;
    let valid = raw.get("valid").and_then(Value::as_bool).unwrap_or(false);
    let output = raw
        .get("output")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    Ok((valid, output))
}

/// Validate and save raw borgmatic YAML directly to `/etc/borgmatic/config.yaml` inside the running VM.
pub fn save_guest_borgmatic_yaml(
    vm_name: &str,
    disk: &Path,
    yaml: &str,
) -> Result<(String, BackupConfig)> {
    let ip = require_vm_online(vm_name, disk)?;
    let payload = json!({
        "op": "save-yaml",
        "configPath": GUEST_BORGMATIC_CONFIG,
        "yaml": yaml,
    });
    let raw = run_guest_borg_python(disk, &ip, GUEST_BORGMATIC_DRIVER, payload)?;
    let saved_yaml = raw
        .get("yaml")
        .and_then(Value::as_str)
        .unwrap_or(yaml)
        .to_string();
    let mut cfg = parse_borgmatic_yaml(&saved_yaml);
    cfg.config_exists = true;
    cfg.config_source = "vm-online".to_string();
    Ok((saved_yaml, cfg))
}

/// Update structured borgmatic configuration fields inside `/etc/borgmatic/config.yaml` in the
/// running VM (auto-generating the file with `borgmatic config generate` first if needed).
/// Preserves all comments and untouched borgmatic options via `ruamel.yaml`.
pub fn update_guest_borgmatic_config(
    vm_name: &str,
    disk: &Path,
    paths: Option<&[String]>,
    keep: Option<usize>,
    destination: Option<Option<&str>>,
    rules: BackupRuleUpdates,
) -> Result<BackupConfig> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    let ip = require_vm_online(vm_name, disk)?;

    let mut patch = serde_json::Map::new();

    if let Some(raw_paths) = paths {
        if raw_paths.len() > MAX_PATHS {
            bail!("at most {MAX_PATHS} backup source paths are supported");
        }
        let mut seen = HashSet::new();
        let mut cleaned = Vec::with_capacity(raw_paths.len());
        for item in raw_paths {
            let p = clean_backup_guest_path(item)?;
            if seen.insert(p.clone()) {
                cleaned.push(p);
            }
        }
        patch.insert("paths".to_string(), json!(cleaned));
    }

    if let Some(k) = keep {
        if !(1..=MAX_KEEP).contains(&k) {
            bail!("keep must be between 1 and {MAX_KEEP}");
        }
        patch.insert("keep".to_string(), json!(k));
    }

    if let Some(dest_opt) = destination {
        let cleaned_dest = match dest_opt.map(str::trim).filter(|s| !s.is_empty()) {
            Some(raw) => clean_backup_guest_path(raw)?,
            None => DEFAULT_GUEST_REPO.to_string(),
        };
        patch.insert("destination".to_string(), json!(cleaned_dest));
    }

    if let Some(raw_patterns) = rules.patterns {
        let cleaned: Vec<String> = raw_patterns
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .map(|s| expand_guest_tilde_in_pattern(&s))
            .collect();
        let mut style = crate::backup_schema::PatternStyle::Shell;
        for pat in &cleaned {
            if let crate::backup_schema::PatternDirective::Style(s) =
                crate::backup_schema::parse_pattern_directive(pat, style)?
            {
                style = s;
            }
        }
        patch.insert("patterns".to_string(), json!(cleaned));
    }

    if let Some(raw_excludes) = rules.exclude_patterns {
        let cleaned: Vec<String> = raw_excludes
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .map(|s| expand_guest_tilde_in_pattern(&s))
            .collect();
        for ex in &cleaned {
            crate::backup_schema::parse_exclude_pattern(ex)?;
        }
        patch.insert("exclude_patterns".to_string(), json!(cleaned));
    }

    if let Some(v) = rules.exclude_caches {
        patch.insert("exclude_caches".to_string(), json!(v));
    }

    if let Some(raw_eip) = rules.exclude_if_present {
        let mut seen = HashSet::new();
        let mut cleaned = Vec::new();
        for item in raw_eip {
            let valid = crate::backup_schema::validate_exclude_if_present_name(&item)?;
            if seen.insert(valid.clone()) {
                cleaned.push(valid);
            }
        }
        patch.insert("exclude_if_present".to_string(), json!(cleaned));
    }

    if let Some(v) = rules.keep_exclude_tags {
        patch.insert("keep_exclude_tags".to_string(), json!(v));
    }

    if let Some(raw_dbs) = rules.sqlite_databases {
        if raw_dbs.len() > crate::backup_schema::MAX_SQLITE_DATABASES {
            bail!(
                "at most {} SQLite databases are supported",
                crate::backup_schema::MAX_SQLITE_DATABASES
            );
        }
        let mut seen_names = HashSet::new();
        let mut cleaned = Vec::with_capacity(raw_dbs.len());
        for mut db in raw_dbs {
            db.name = db.name.trim().to_string();
            if db.name.is_empty() || db.name.contains('/') || db.name.contains('\n') || db.name.contains('\r') {
                bail!("invalid SQLite database name '{}'", db.name);
            }
            if !seen_names.insert(db.name.clone()) {
                bail!("duplicate SQLite database name '{}'", db.name);
            }
            db.path = clean_backup_guest_path(&db.path)?;
            if let Some(rp) = db.restore_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                db.restore_path = Some(clean_backup_guest_path(rp)?);
            } else {
                db.restore_path = None;
            }
            db.label = db.label.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
            db.sqlite_command = db.sqlite_command.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
            db.sqlite_restore_command = db.sqlite_restore_command.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
            cleaned.push(db);
        }
        patch.insert("sqlite_databases".to_string(), serde_json::to_value(&cleaned)?);
    }

    if let Some(extra) = rules.extra_config {
        patch.insert("extra_config".to_string(), Value::Object(extra));
    }

    let payload = json!({
        "op": "update-config",
        "configPath": GUEST_BORGMATIC_CONFIG,
        "repoPath": DEFAULT_GUEST_REPO,
        "patch": patch,
    });
    let raw = run_guest_borg_python(disk, &ip, GUEST_BORGMATIC_DRIVER, payload)?;
    let yaml = raw
        .get("yaml")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let mut cfg = parse_borgmatic_yaml(&yaml);
    cfg.config_exists = true;
    cfg.config_source = "vm-online".to_string();
    Ok(cfg)
}

/// Append one or more validated guest paths to `source_directories` in `/etc/borgmatic/config.yaml`.
pub fn add_paths_in_vm(vm_name: &str, disk: &Path, new_paths: &[String]) -> Result<BackupConfig> {
    let cfg = load_config(disk);
    let mut merged = cfg.paths;
    for raw in new_paths {
        let cleaned = clean_backup_guest_path(raw)?;
        if !merged.contains(&cleaned) {
            merged.push(cleaned);
        }
    }
    update_guest_borgmatic_config(
        vm_name,
        disk,
        Some(&merged),
        None,
        None,
        BackupRuleUpdates::default(),
    )
}

/// Remove a guest path from `source_directories` in `/etc/borgmatic/config.yaml`.
pub fn remove_path_in_vm(vm_name: &str, disk: &Path, raw_path: &str) -> Result<BackupConfig> {
    let target = clean_backup_guest_path(raw_path).unwrap_or_else(|_| raw_path.trim().to_string());
    let cfg = load_config(disk);
    let filtered: Vec<String> = cfg
        .paths
        .into_iter()
        .filter(|p| p != &target && p != raw_path.trim())
        .collect();
    update_guest_borgmatic_config(
        vm_name,
        disk,
        Some(&filtered),
        None,
        None,
        BackupRuleUpdates::default(),
    )
}

/// Guest path inside the Linux VM where the Borg repository is stored.
/// Defaults to `/var/backups/vmm/borg`.
pub fn guest_repo_path(cfg: &BackupConfig) -> Result<String> {
    if let Some(custom) = cfg
        .destination
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return clean_backup_guest_path(custom);
    }
    Ok(DEFAULT_GUEST_REPO.to_string())
}

/// Ensure a 64-char hex Borg `repokey` passphrase exists beside `disk.img` (mode `0600`).
pub fn ensure_passphrase(disk: &Path) -> Result<String> {
    let vm_dir = vm_dir_for(disk);
    fs::create_dir_all(vm_dir)
        .map_err(|err| anyhow!("cannot create VM directory {}: {err}", vm_dir.display()))?;
    let path = vm_dir.join(PASSPHRASE_FILE);
    // Never replace a passphrase we merely failed to read: it may already encrypt the repository.
    match fs::read_to_string(&path) {
        Ok(existing) if !existing.trim().is_empty() => return Ok(existing.trim().to_string()),
        Ok(_) => fs::remove_file(&path)?,
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => bail!("cannot read Borg repository passphrase at {}: {err}", path.display()),
    }
    let passphrase = crate::snapshot::random_token_hex();
    let tmp = vm_dir.join(format!(".backup-passphrase.{}.partial", std::process::id()));
    let _ = fs::remove_file(&tmp);
    let published = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)
        .and_then(|mut f| {
            f.write_all(format!("{passphrase}\n").as_bytes())?;
            f.sync_all()
        })
        // `hard_link` (unlike `rename`) refuses to clobber a passphrase published concurrently.
        .and_then(|()| fs::hard_link(&tmp, &path));
    let _ = fs::remove_file(&tmp);
    match published {
        Ok(()) => Ok(passphrase),
        Err(err) if err.kind() == io::ErrorKind::AlreadyExists => read_passphrase(disk),
        Err(err) => Err(err.into()),
    }
}

fn read_passphrase(disk: &Path) -> Result<String> {
    let path = vm_dir_for(disk).join(PASSPHRASE_FILE);
    let text = fs::read_to_string(&path)
        .map_err(|err| anyhow!("Borg repository passphrase missing at {}: {err}", path.display()))?;
    let trimmed = text.trim();
    if trimmed.is_empty() {
        bail!("Borg repository passphrase at {} is empty", path.display());
    }
    Ok(trimmed.to_string())
}

fn expand_guest_tilde_in_pattern(raw: &str) -> String {
    let home = format!("/home/{USER}");
    let trimmed = raw.trim();
    if let Some(first) = trimmed.chars().next() {
        if matches!(first, 'R' | '+' | '-' | '!') {
            let rest = &trimmed[first.len_utf8()..];
            if let Some(after_ws) = rest.strip_prefix(' ') {
                let body = after_ws.trim();
                let expanded_body = expand_style_and_tilde(body, &home);
                return format!("{first} {expanded_body}");
            }
        }
    }
    expand_style_and_tilde(trimmed, &home)
}

fn expand_style_and_tilde(body: &str, home: &str) -> String {
    if let Some((prefix, rest)) = body.split_once(':') {
        if matches!(prefix, "sh" | "fm" | "pp" | "pf") {
            let expanded = if rest == "~" {
                home.to_string()
            } else if let Some(sub) = rest.strip_prefix("~/") {
                format!("{home}/{sub}")
            } else {
                rest.to_string()
            };
            return format!("{prefix}:{expanded}");
        }
        if prefix == "re" {
            return body.to_string();
        }
    }
    if body == "~" {
        home.to_string()
    } else if let Some(sub) = body.strip_prefix("~/") {
        format!("{home}/{sub}")
    } else {
        body.to_string()
    }
}

#[derive(Debug, Clone, Default, Deserialize, Serialize)]
struct SnapshotsCache {
    #[serde(default, rename = "repoBytes")]
    repo_bytes: u64,
    #[serde(default)]
    snapshots: Vec<BackupManifest>,
}

fn snapshots_cache_path(disk: &Path) -> PathBuf {
    vm_dir_for(disk).join(SNAPSHOTS_CACHE_FILE)
}

fn read_snapshots_cache(disk: &Path) -> SnapshotsCache {
    let cache = snapshots_cache_path(disk);
    let Ok(text) = fs::read_to_string(&cache) else {
        return SnapshotsCache::default();
    };
    if let Ok(mut parsed) = serde_json::from_str::<SnapshotsCache>(&text) {
        parsed.snapshots.sort_by(|a, b| {
            b.created_at_epoch_sec
                .cmp(&a.created_at_epoch_sec)
                .then_with(|| b.id.cmp(&a.id))
        });
        return parsed;
    }
    if let Ok(mut items) = serde_json::from_str::<Vec<BackupManifest>>(&text) {
        items.sort_by(|a, b| {
            b.created_at_epoch_sec
                .cmp(&a.created_at_epoch_sec)
                .then_with(|| b.id.cmp(&a.id))
        });
        return SnapshotsCache {
            repo_bytes: 0,
            snapshots: items,
        };
    }
    SnapshotsCache::default()
}

fn write_snapshots_cache(disk: &Path, items: &[BackupManifest], repo_bytes: u64) -> Result<()> {
    let mut sorted = items.to_vec();
    sorted.sort_by(|a, b| {
        b.created_at_epoch_sec
            .cmp(&a.created_at_epoch_sec)
            .then_with(|| b.id.cmp(&a.id))
    });
    let cache = SnapshotsCache {
        repo_bytes,
        snapshots: sorted,
    };
    crate::write_atomic(
        &snapshots_cache_path(disk),
        &serde_json::to_vec_pretty(&cache)?,
    )
}

/// List snapshots for `disk` (reads `backup-snapshots.json` cache beside `disk.img` without booting the VM).
pub fn list_snapshots_for(disk: &Path) -> Vec<BackupManifest> {
    read_snapshots_cache(disk).snapshots
}

/// Return the cached disk usage (in bytes) of the guest Borg repository.
pub fn repo_disk_bytes_for(disk: &Path) -> u64 {
    read_snapshots_cache(disk).repo_bytes
}

pub(crate) fn live_ssh_ip(disk: &Path) -> Option<String> {
    if crate::pause::is_paused(disk) {
        return None;
    }
    let addr = ssh::discover_ip(disk)?;
    addr.ready.then_some(addr.ip)
}

/// Require the VM to be running and reachable over SSH for Borg + borgmatic operations.
fn require_vm_online(vm_name: &str, disk: &Path) -> Result<String> {
    if let Some(ip) = live_ssh_ip(disk) {
        return Ok(ip);
    }
    if crate::pause::is_paused(disk) {
        bail!("Virtual machine '{vm_name}' is paused. Resume the VM first to run Borg backup operations.");
    }
    bail!("Virtual machine '{vm_name}' is stopped. Start the VM first to run Borg backup operations.")
}

// MARK: - Guest Borg + Borgmatic Execution

fn run_guest_borg_python(disk: &Path, ip: &str, script: &str, mut payload: Value) -> Result<Value> {
    let key = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
    let target = ssh::target_user_host(ip);
    if let Some(obj) = payload.as_object_mut() {
        obj.insert("installBorgSh".to_string(), json!(INSTALL_BORG_SH));
        obj.insert("installBorgmaticSh".to_string(), json!(INSTALL_BORGMATIC_SH));
    }
    let stdin_bytes = serde_json::to_vec(&payload)?;

    let mut cmd = ssh::isolated_ssh_command(&key, ssh::ssh_port(), 10);
    cmd.args(["--", &target, &python_invocation(script)])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .map_err(|err| anyhow!("failed to start SSH borgmatic session: {err}"))?;

    // Always reap the child, even if it exited before consuming stdin; report its error first.
    let written = child
        .stdin
        .take()
        .map_or(Ok(()), |mut stdin| stdin.write_all(&stdin_bytes));
    let out = child.wait_with_output()?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        let stdout = String::from_utf8_lossy(&out.stdout).trim().to_string();
        let detail = if !stderr.is_empty() { stderr } else { stdout };
        bail!(
            "borgmatic failed{}",
            if detail.is_empty() {
                String::new()
            } else {
                format!(": {detail}")
            }
        );
    }
    written?;

    serde_json::from_slice(&out.stdout)
        .map_err(|err| anyhow!("invalid JSON from guest borgmatic runner: {err}"))
}

#[derive(Debug, Deserialize)]
struct BorgCreateOutcome {
    #[serde(rename = "archiveName")]
    archive_name: String,
    #[serde(default, rename = "archiveId")]
    archive_id: String,
    #[serde(default, rename = "fileCount")]
    file_count: usize,
    #[serde(default, rename = "sqliteCount")]
    sqlite_count: usize,
    #[serde(default, rename = "originalSize")]
    original_size: u64,
    #[serde(default, rename = "deduplicatedSize")]
    deduplicated_size: u64,
    #[serde(default, rename = "durationMs")]
    duration_ms: u64,
    #[serde(default, rename = "repoBytes")]
    repo_bytes: u64,
    #[serde(default)]
    archives: Vec<BorgArchiveSummary>,
}

#[derive(Debug, Deserialize)]
struct BorgArchiveSummary {
    name: String,
    #[serde(default)]
    id: String,
    #[serde(default, rename = "createdAtEpochSec")]
    created_at_epoch_sec: u64,
}

fn sync_snapshots_with_borg_list(
    disk: &Path,
    vm_name: &str,
    cfg: &BackupConfig,
    guest_repo: &str,
    known: Vec<BackupManifest>,
    borg_archives: &[BorgArchiveSummary],
    repo_bytes: u64,
) -> Result<()> {
    let mut by_id: HashMap<String, BackupManifest> =
        known.into_iter().map(|m| (m.id.clone(), m)).collect();

    let synced: Vec<BackupManifest> = if borg_archives.is_empty() {
        by_id.into_values().collect()
    } else {
        borg_archives
            .iter()
            .map(|a| {
                if let Some(existing) = by_id.remove(&a.name) {
                    existing
                } else {
                    BackupManifest {
                        id: a.name.clone(),
                        vm: vm_name.to_string(),
                        app: cfg.app.clone(),
                        created_at_epoch_sec: a.created_at_epoch_sec,
                        paths: cfg.paths.clone(),
                        archive: format!("{guest_repo}::{}", a.name),
                        bytes: 0,
                        sha256: a.id.clone(),
                        note: None,
                        file_count: None,
                        sqlite_count: None,
                        duration_ms: None,
                        format: Some(FORMAT_BORG_V1.to_string()),
                        logical_bytes: None,
                        added_bytes: None,
                        reused_files: None,
                        changed_files: None,
                    }
                }
            })
            .collect()
    };

    write_snapshots_cache(disk, &synced, repo_bytes)
}

/// Create an encrypted, deduplicated Borg backup via `borgmatic` inside the running Debian guest
/// using the VM's `/etc/borgmatic/config.yaml`.
pub fn create_snapshot(vm_name: &str, disk: &Path, note: Option<&str>) -> Result<BackupManifest> {
    let started = Instant::now();
    let ip = require_vm_online(vm_name, disk)?;
    let cfg = load_config(disk);
    if !cfg.config_exists {
        bail!("borgmatic config not found at {GUEST_BORGMATIC_CONFIG} in '{vm_name}'; configure sources or SQLite databases first");
    }
    let roots = crate::backup_schema::collect_roots(&cfg)?;
    if roots.is_empty() && cfg.sqlite_databases.is_empty() {
        bail!("no backup sources or SQLite databases configured for '{vm_name}'; add at least one source directory, 'R <path>' pattern, or SQLite database first");
    }

    let passphrase = ensure_passphrase(disk)?;

    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let guest_repo = guest_repo_path(&cfg)?;

    let payload = json!({
        "op": "create",
        "passphrase": passphrase,
        "configPath": GUEST_BORGMATIC_CONFIG,
        "repoPath": guest_repo,
        "roots": roots,
        "sqliteCount": cfg.sqlite_databases.len(),
    });
    let raw = run_guest_borg_python(disk, &ip, GUEST_BORGMATIC_DRIVER, payload)?;
    let outcome: BorgCreateOutcome = serde_json::from_value(raw)
        .map_err(|err| anyhow!("invalid borgmatic create output: {err}"))?;

    let duration_ms = if outcome.duration_ms > 0 {
        outcome.duration_ms
    } else {
        u64::try_from(started.elapsed().as_millis()).unwrap_or(u64::MAX)
    };

    let manifest = BackupManifest {
        id: outcome.archive_name.clone(),
        vm: vm_name.to_string(),
        app: cfg.app.clone(),
        created_at_epoch_sec: now_secs,
        paths: cfg.paths.clone(),
        archive: format!("{guest_repo}::{}", outcome.archive_name),
        bytes: outcome.deduplicated_size,
        sha256: outcome.archive_id,
        note: note
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string),
        file_count: Some(outcome.file_count),
        sqlite_count: Some(outcome.sqlite_count),
        duration_ms: Some(duration_ms),
        format: Some(FORMAT_BORG_V1.to_string()),
        logical_bytes: Some(outcome.original_size),
        added_bytes: Some(outcome.deduplicated_size),
        reused_files: None,
        changed_files: None,
    };

    let mut known = list_snapshots_for(disk);
    known.push(manifest.clone());
    sync_snapshots_with_borg_list(
        disk,
        vm_name,
        &cfg,
        &guest_repo,
        known,
        &outcome.archives,
        outcome.repo_bytes,
    )?;

    Ok(manifest)
}

/// Restore a Borg backup archive stored inside the target VM using `/etc/borgmatic/config.yaml`.
pub fn restore_snapshot(
    vm_name: &str,
    disk: &Path,
    backup_id: Option<&str>,
    pre_backup: bool,
) -> Result<Value> {
    let ip = require_vm_online(vm_name, disk)?;
    let cfg = load_config(disk);
    let guest_repo = guest_repo_path(&cfg)?;
    let snapshots = list_snapshots_for(disk);
    let chosen_id = match backup_id
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != "latest")
    {
        Some(want) => snapshots
            .iter()
            .find(|m| m.id == want || m.archive == want)
            .map(|m| m.id.clone())
            .unwrap_or_else(|| want.to_string()),
        None => snapshots
            .first()
            .map(|m| m.id.clone())
            .ok_or_else(|| anyhow!("no backups found for '{vm_name}' in {guest_repo}"))?,
    };
    let chosen_meta = snapshots.iter().find(|m| m.id == chosen_id).cloned();
    validate_archive_name(&chosen_id)?;

    let passphrase = read_passphrase(disk)?;

    // The safety snapshot is the only undo for an overwriting restore: never proceed without it.
    let safety_id = if pre_backup {
        let saved = create_snapshot(vm_name, disk, Some("pre-restore"))
            .map_err(|err| anyhow!("pre-restore safety backup failed, restore aborted: {err}"))?;
        Some(saved.id)
    } else {
        None
    };

    let payload = json!({
        "op": "restore",
        "passphrase": passphrase,
        "configPath": GUEST_BORGMATIC_CONFIG,
        "repoPath": guest_repo,
        "archiveName": chosen_id,
        "hasSources": !cfg.paths.is_empty() || !cfg.patterns.is_empty(),
        "hasSqlite": !cfg.sqlite_databases.is_empty(),
    });
    run_guest_borg_python(disk, &ip, GUEST_BORGMATIC_DRIVER, payload)?;

    let paths = chosen_meta.as_ref().map(|m| m.paths.clone()).unwrap_or_default();
    let archive_desc = format!("{guest_repo}::{chosen_id}");
    Ok(json!({
        "restored": true,
        "vm": vm_name,
        "backupId": chosen_id,
        "paths": paths,
        "archive": archive_desc,
        "preRestoreBackupId": safety_id,
    }))
}

/// Delete a Borg archive from the in-VM repository (`borg delete` + `borg compact`) and update `backup-snapshots.json`.
pub fn delete_snapshot(vm_name: &str, disk: &Path, backup_id: &str) -> Result<bool> {
    let id = backup_id.trim();
    validate_archive_name(id)?;
    let cfg = load_config(disk);
    let guest_repo = guest_repo_path(&cfg)?;
    let passphrase = read_passphrase(disk)?;

    let ip = require_vm_online(vm_name, disk)?;
    let payload = json!({
        "op": "delete",
        "passphrase": passphrase,
        "repoPath": guest_repo,
        "archiveName": id,
    });
    let raw = run_guest_borg_python(disk, &ip, GUEST_BORGMATIC_DRIVER, payload)?;

    let archives: Vec<BorgArchiveSummary> = raw
        .get("archives")
        .cloned()
        .and_then(|v| serde_json::from_value(v).ok())
        .unwrap_or_default();
    let repo_bytes = raw.get("repoBytes").and_then(Value::as_u64).unwrap_or(0);

    let remaining: Vec<BackupManifest> = list_snapshots_for(disk)
        .into_iter()
        .filter(|m| m.id != id)
        .collect();
    sync_snapshots_with_borg_list(disk, vm_name, &cfg, &guest_repo, remaining, &archives, repo_bytes)?;

    Ok(raw.get("deleted").and_then(Value::as_bool).unwrap_or(true))
}

/// Archive names travel to `borg` as `<repo>::<name>`; an empty name would address the whole
/// repository (`borg delete <repo>` deletes everything), so reject anything that is not a plain name.
fn validate_archive_name(id: &str) -> Result<()> {
    if id.is_empty()
        || id.starts_with('-')
        || id.contains("::")
        || id.contains("..")
        || id.chars().any(|c| c == '/' || c == '\\' || c.is_control())
    {
        bail!("invalid backupId '{id}'");
    }
    Ok(())
}

// MARK: - Guest Directory Browsing (Online SSH + Offline ext4)

fn normalize_guest_abs(raw: &str) -> String {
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
    if parts.is_empty() {
        "/".to_string()
    } else {
        format!("/{}", parts.join("/"))
    }
}

fn guest_join(dir: &str, name: &str) -> String {
    if dir == "/" {
        format!("/{name}")
    } else {
        format!("{dir}/{name}")
    }
}

fn offline_is_sqlite(
    fs: &crate::offline_fs::OfflineFs,
    meta: &crate::offline_fs::InodeMeta,
) -> bool {
    if meta.kind != crate::offline_fs::EntryKind::File || meta.size < SQLITE_MAGIC.len() as u64 {
        return false;
    }
    fs.read_prefix(meta, SQLITE_MAGIC.len())
        .map(|head| head.as_slice() == SQLITE_MAGIC)
        .unwrap_or(false)
}

fn browse_guest_directory_offline(
    disk: &Path,
    expanded: &str,
    show_hidden: bool,
) -> Result<GuestDirListing> {
    let fs = crate::offline_fs::OfflineFs::open(disk)?;
    let target = normalize_guest_abs(expanded);
    let dir_meta = fs
        .stat(&target)
        .map_err(|err| anyhow!("cannot list guest directory '{target}': {err}"))?;
    if dir_meta.kind != crate::offline_fs::EntryKind::Dir {
        bail!("cannot list guest directory '{target}': Not a directory: {target}");
    }

    let mut items: Vec<(u8, String, GuestFsEntry)> = Vec::new();
    for ch in fs.read_dir(&dir_meta)? {
        if !show_hidden && ch.name.starts_with('.') {
            continue;
        }
        let full = guest_join(&target, &ch.name);
        let Ok(lmeta) = fs.read_inode(ch.ino) else {
            continue;
        };
        let is_link = lmeta.kind == crate::offline_fs::EntryKind::Symlink;
        let mut is_dir = lmeta.kind == crate::offline_fs::EntryKind::Dir;
        if is_link {
            if let Ok(tmeta) = fs.stat(&full) {
                if tmeta.kind == crate::offline_fs::EntryKind::Dir {
                    is_dir = true;
                }
            }
        }
        let kind = if is_dir {
            "dir"
        } else if is_link {
            "symlink"
        } else {
            "file"
        };
        let size = if is_dir { 0 } else { lmeta.size };
        let is_sqlite = kind == "file" && offline_is_sqlite(&fs, &lmeta);
        let modified_at = if lmeta.mtime_ns > 0 {
            Some(lmeta.mtime_ns / 1_000_000_000)
        } else {
            None
        };
        items.push((
            if is_dir { 0 } else { 1 },
            ch.name.to_ascii_lowercase(),
            GuestFsEntry {
                name: ch.name,
                path: full,
                kind: kind.to_string(),
                bytes: size,
                is_sqlite,
                modified_at,
            },
        ));
    }
    items.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    let parent_path = if target == "/" {
        None
    } else {
        let p = Path::new(&target)
            .parent()
            .and_then(|p| p.to_str())
            .unwrap_or("/");
        Some(if p.is_empty() {
            "/".to_string()
        } else {
            p.to_string()
        })
    };
    Ok(GuestDirListing {
        current_path: target,
        parent_path,
        entries: items.into_iter().take(2000).map(|(_, _, e)| e).collect(),
    })
}

/// Browse a directory inside the VM (via live SSH if running, or read-only `disk.img` if stopped/paused).
pub fn browse_guest_directory(
    disk: &Path,
    guest_path: Option<&str>,
    show_hidden: bool,
) -> Result<GuestDirListing> {
    let raw = guest_path
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("~");
    let expanded = if raw == "~" {
        format!("/home/{USER}")
    } else if let Some(rest) = raw.strip_prefix("~/") {
        format!("/home/{USER}/{rest}")
    } else if raw.starts_with('/') {
        raw.to_string()
    } else {
        format!("/home/{USER}/{raw}")
    };
    if expanded.contains('\0') || expanded.contains('\n') || expanded.contains('\r') {
        bail!("guest directory path contains invalid control characters");
    }

    let Some(ip) = live_ssh_ip(disk) else {
        return browse_guest_directory_offline(disk, &expanded, show_hidden);
    };
    let key = ssh::private_key(disk)
        .ok_or_else(|| anyhow!("SSH private key not found beside support directory"))?;
    let target = ssh::target_user_host(&ip);
    let script = build_guest_browse_script(&expanded, show_hidden);

    let mut cmd = ssh::isolated_ssh_command(&key, ssh::ssh_port(), 10);
    cmd.args(["--", &target, &python_invocation(&script)])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let out = cmd
        .output()
        .map_err(|err| anyhow!("failed to browse guest filesystem: {err}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        bail!(
            "cannot list guest directory '{}': {}",
            expanded,
            if stderr.is_empty() {
                "unknown error"
            } else {
                &stderr
            }
        );
    }
    serde_json::from_slice(&out.stdout)
        .map_err(|err| anyhow!("invalid directory listing from guest: {err}"))
}

fn build_guest_browse_script(path: &str, show_hidden: bool) -> String {
    let path_lit = serde_json::to_string(path).unwrap_or_else(|_| "\"/home/debian\"".to_string());
    let hidden_lit = if show_hidden { "True" } else { "False" };
    format!(
        r#"import json, os, stat, sys

SQLITE_MAGIC = b"SQLite format 3\x00"
target = os.path.normpath({path_lit})
show_hidden = {hidden_lit}

if not os.path.isdir(target):
    sys.stderr.write("Not a directory: " + target + "\n")
    sys.exit(2)

entries = []
try:
    names = os.listdir(target)
except OSError as e:
    sys.stderr.write(str(e) + "\n")
    sys.exit(1)

for name in names:
    if not show_hidden and name.startswith("."):
        continue
    full = os.path.join(target, name)
    try:
        st = os.lstat(full)
    except OSError:
        continue
    is_link = stat.S_ISLNK(st.st_mode)
    is_dir = stat.S_ISDIR(st.st_mode)
    if is_link:
        try:
            is_dir = os.path.isdir(full)
        except OSError:
            pass
    kind = "dir" if is_dir else ("symlink" if is_link else "file")
    size = 0 if is_dir else int(st.st_size)
    is_sq = False
    if kind == "file" and size >= 100:
        try:
            with open(full, "rb") as fh:
                is_sq = fh.read(16) == SQLITE_MAGIC
        except OSError:
            pass
    entries.append({{
        "name": name,
        "path": full,
        "kind": kind,
        "bytes": size,
        "isSqlite": is_sq,
        "modifiedAt": int(st.st_mtime) if st.st_mtime else None,
    }})

entries.sort(key=lambda e: (0 if e["kind"] == "dir" else 1, e["name"].lower()))
parent = os.path.dirname(target) if target != "/" else None
print(json.dumps({{
    "currentPath": target,
    "parentPath": parent,
    "entries": entries[:2000],
}}))
"#
    )
}

// MARK: - Guest Python Borg & Borgmatic Driver

const GUEST_BORGMATIC_DRIVER: &str = r#"import datetime, glob, json, os, shutil, sqlite3, subprocess, sys, tempfile

SQLITE_MAGIC = b"SQLite format 3\x00"
PRESERVE_ENV = "--preserve-env=BORG_PASSPHRASE,BORG_RELOCATED_REPO_ACCESS_IS_OK,BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK"

req = json.loads(sys.stdin.read())
op = req["op"]
passphrase = req.get("passphrase", "")
repo_path = req.get("repoPath", "/var/backups/vmm/borg")
config_path = req.get("configPath", "/etc/borgmatic/config.yaml")

env = os.environ.copy()
if passphrase:
    env["BORG_PASSPHRASE"] = passphrase
env["BORG_RELOCATED_REPO_ACCESS_IS_OK"] = "yes"
env["BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK"] = "yes"

def fail(msg, code=1):
    sys.stderr.write(msg.strip() + "\n")
    sys.exit(code)

def run_sudo(args, check=True, cwd=None, stdin_text=None):
    cmd = ["sudo", "-n", PRESERVE_ENV] + args
    res = subprocess.run(cmd, env=env, cwd=cwd, input=stdin_text, capture_output=True, text=True)
    if check and res.returncode != 0:
        parts = [p.strip() for p in (res.stderr or "", res.stdout or "") if p and p.strip()]
        detail = "\n".join(parts) or f"command failed: {' '.join(args)}"
        fail(detail, res.returncode or 1)
    return res

def ensure_borg_and_borgmatic():
    if not (shutil.which("borg") or os.path.exists("/opt/vmm-tools/borg/bin/borg")):
        r = subprocess.run(["sh", "-c", req["installBorgSh"]], capture_output=True, text=True)
        if r.returncode != 0:
            fail("Failed to install borgbackup: " + ((r.stderr or r.stdout).strip()))
    if not (shutil.which("borgmatic") or os.path.exists("/opt/vmm-tools/borgmatic/bin/borgmatic")):
        r = subprocess.run(["sh", "-c", req["installBorgmaticSh"]], capture_output=True, text=True)
        if r.returncode != 0:
            fail("Failed to install borgmatic: " + ((r.stderr or r.stdout).strip()))

def borgmatic_python():
    venv_py = "/opt/vmm-tools/borgmatic/bin/python"
    return venv_py if os.path.exists(venv_py) else sys.executable

def read_guest_config():
    res = run_sudo(["cat", config_path], check=False)
    if res.returncode != 0:
        return None
    return res.stdout

def install_guest_config(yaml_text):
    parent = os.path.dirname(config_path) or "/etc/borgmatic"
    run_sudo(["mkdir", "-p", parent])
    tmp_path = write_temp_yaml(yaml_text)
    staged = config_path + ".vmm-new"
    try:
        # Stage beside the target, then rename, so a failure never leaves a truncated config.
        run_sudo(["install", "-m", "600", tmp_path, staged])
        run_sudo(["mv", "-f", staged, config_path])
    finally:
        run_sudo(["rm", "-f", staged], check=False)
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

RUAMEL_PATCHER = r'''
import json, sys
from ruamel.yaml import YAML

payload = json.loads(sys.stdin.read())
yaml_text = payload["yaml"]
mode = payload["mode"]
repo_path = payload.get("repoPath", "/var/backups/vmm/borg")
patch = payload.get("patch") or {}

y = YAML()
y.preserve_quotes = True
y.indent(mapping=2, sequence=4, offset=2)
data = y.load(yaml_text)
if data is None or not isinstance(data, dict):
    data = {}

if mode == "init":
    # Clean example entries produced by `borgmatic config generate` and apply VMM defaults.
    for key in (
        "source_directories",
        "patterns",
        "exclude_patterns",
        "exclude_if_present",
        "sqlite_databases",
        "keep_daily",
        "keep_weekly",
        "keep_monthly",
        "keep_yearly",
    ):
        data.pop(key, None)
    data["repositories"] = [{"path": repo_path, "label": "vmm"}]
    data["archive_name_format"] = "vmm-{now:%Y-%m-%dT%H-%M-%S}"
    data["compression"] = "auto,zstd"
    data["relocated_repo_access_is_ok"] = True
    data["keep_secondly"] = 10

elif mode == "patch":
    if "paths" in patch:
        paths = patch["paths"]
        if paths:
            data["source_directories"] = list(paths)
            data.pop("patterns", None)
        else:
            data.pop("source_directories", None)

    if "patterns" in patch:
        pats = patch["patterns"]
        if pats:
            data["patterns"] = list(pats)
            data.pop("source_directories", None)
        else:
            data.pop("patterns", None)

    if "exclude_patterns" in patch:
        ex = patch["exclude_patterns"]
        if ex:
            data["exclude_patterns"] = list(ex)
        else:
            data.pop("exclude_patterns", None)

    if "exclude_caches" in patch:
        if patch["exclude_caches"]:
            data["exclude_caches"] = True
        else:
            data.pop("exclude_caches", None)

    if "exclude_if_present" in patch:
        eip = patch["exclude_if_present"]
        if eip:
            data["exclude_if_present"] = list(eip)
        else:
            data.pop("exclude_if_present", None)

    if "keep_exclude_tags" in patch:
        if patch["keep_exclude_tags"]:
            data["keep_exclude_tags"] = True
        else:
            data.pop("keep_exclude_tags", None)

    if "sqlite_databases" in patch:
        dbs = patch["sqlite_databases"]
        if dbs:
            cleaned_dbs = []
            for db in dbs:
                entry = {"name": db["name"], "path": db["path"]}
                for opt in ("label", "restore_path", "sqlite_command", "sqlite_restore_command"):
                    if db.get(opt):
                        entry[opt] = db[opt]
                cleaned_dbs.append(entry)
            data["sqlite_databases"] = cleaned_dbs
        else:
            data.pop("sqlite_databases", None)

    if "destination" in patch:
        dest = patch["destination"]
        data["repositories"] = [{"path": dest, "label": "vmm"}]

    if "keep" in patch:
        data["keep_secondly"] = int(patch["keep"])

    extra = patch.get("extra_config")
    if isinstance(extra, dict):
        for k, v in extra.items():
            if v is None:
                data.pop(k, None)
            else:
                data[k] = v

    if "repositories" not in data or not data["repositories"]:
        data["repositories"] = [{"path": repo_path, "label": "vmm"}]

from io import StringIO
buf = StringIO()
y.dump(data, buf)
sys.stdout.write(buf.getvalue())
'''

def run_ruamel_patch(yaml_text, mode, patch=None):
    py = borgmatic_python()
    inp = json.dumps({
        "yaml": yaml_text,
        "mode": mode,
        "repoPath": repo_path,
        "patch": patch or {},
    })
    res = subprocess.run([py, "-c", RUAMEL_PATCHER], input=inp, capture_output=True, text=True)
    if res.returncode != 0:
        detail = (res.stderr or res.stdout or "").strip()
        fail("Failed to update borgmatic YAML: " + detail, res.returncode or 1)
    return res.stdout

def ensure_generated_config(overwrite=False):
    existing = read_guest_config()
    if existing is not None and not overwrite:
        return existing
    parent = os.path.dirname(config_path) or "/etc/borgmatic"
    run_sudo(["mkdir", "-p", parent])
    args = ["borgmatic", "config", "generate", "--destination", config_path]
    if overwrite:
        args.append("--overwrite")
    run_sudo(args)
    raw = read_guest_config() or ""
    patched = run_ruamel_patch(raw, "init")
    install_guest_config(patched)
    return patched

def validate_yaml_text(yaml_text):
    tmp_path = write_temp_yaml(yaml_text)
    try:
        res = run_sudo(["borgmatic", "config", "validate", "-c", tmp_path], check=False)
        out = "\n".join(p.strip() for p in (res.stdout or "", res.stderr or "") if p and p.strip())
        return (res.returncode == 0, out or ("All configuration files are valid." if res.returncode == 0 else "Validation failed"))
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass

def ensure_repo_parent():
    parent = os.path.dirname(repo_path)
    if parent:
        run_sudo(["mkdir", "-p", parent])

def repo_disk_bytes():
    res = subprocess.run(
        ["sudo", "-n", "du", "-sb", repo_path],
        capture_output=True, text=True,
    )
    if res.returncode == 0:
        tok = (res.stdout or "").strip().split()
        if tok:
            try:
                return int(tok[0])
            except ValueError:
                pass
    total = 0
    for dp, _dns, fns in os.walk(repo_path):
        for fn in fns:
            try:
                total += os.lstat(os.path.join(dp, fn)).st_size
            except OSError:
                pass
    return total

def list_repo_archives():
    res = run_sudo(["borg", "list", "--json", repo_path], check=False)
    if res.returncode != 0:
        return []
    try:
        data = json.loads(res.stdout)
    except Exception:
        return []
    out = []
    for item in data.get("archives", []):
        name = item.get("name") or item.get("archive") or ""
        if not name:
            continue
        epoch = 0
        ts = item.get("start") or item.get("time") or ""
        if ts:
            try:
                dt = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))
                if dt.tzinfo is None:
                    dt = dt.replace(tzinfo=datetime.timezone.utc)
                epoch = int(dt.timestamp())
            except Exception:
                epoch = 0
        out.append({
            "name": name,
            "id": item.get("id") or "",
            "createdAtEpochSec": epoch,
        })
    return out

def write_temp_yaml(content):
    fd, path = tempfile.mkstemp(prefix="vmm-borgmatic-", suffix=".yaml")
    os.chmod(path, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(content)
    return path

def init_repo_if_needed(yaml_path):
    cfg_file = os.path.join(repo_path, "config")
    chk = subprocess.run(["sudo", "-n", "test", "-f", cfg_file])
    if chk.returncode == 0:
        return
    # borgmatic 2.0 uses `repo-create`, borgmatic 1.x uses `init`
    r = run_sudo(["borgmatic", "-c", yaml_path, "repo-create", "--encryption", "repokey"], check=False)
    if r.returncode == 0:
        return
    r2 = run_sudo(["borgmatic", "-c", yaml_path, "init", "--encryption", "repokey"], check=False)
    if r2.returncode == 0:
        return
    parts = [p.strip() for p in (r2.stderr or "", r2.stdout or "", r.stderr or "", r.stdout or "") if p and p.strip()]
    detail = "\n".join(dict.fromkeys(parts))
    fail("Failed to initialize Borg repository: " + detail)

def parse_borgmatic_create_json(stdout_text):
    text = stdout_text.strip()
    if not text:
        return {}
    try:
        parsed = json.loads(text)
    except Exception:
        idx = min([i for i in (text.find("["), text.find("{")) if i >= 0], default=-1)
        if idx < 0:
            return {}
        parsed = json.loads(text[idx:])
    if isinstance(parsed, list):
        return parsed[0] if parsed else {}
    return parsed if isinstance(parsed, dict) else {}

ensure_borg_and_borgmatic()

if op == "generate-config":
    yaml_text = ensure_generated_config(overwrite=bool(req.get("overwrite", False)))
    print(json.dumps({"exists": True, "yaml": yaml_text}))

elif op == "update-config":
    current = ensure_generated_config(overwrite=False)
    patch = req.get("patch") or {}
    updated = run_ruamel_patch(current, "patch", patch)
    if patch.get("extra_config"):
        ok, out = validate_yaml_text(updated)
        if not ok:
            fail("borgmatic config validate failed:\n" + out)
    install_guest_config(updated)
    print(json.dumps({"exists": True, "yaml": updated}))

elif op == "validate-yaml":
    ok, out = validate_yaml_text(req.get("yaml", ""))
    print(json.dumps({"valid": ok, "output": out}))

elif op == "save-yaml":
    yaml_text = req.get("yaml", "")
    ok, out = validate_yaml_text(yaml_text)
    if not ok:
        fail(out)
    install_guest_config(yaml_text)
    print(json.dumps({"saved": True, "yaml": yaml_text}))

elif op == "create":
    ensure_repo_parent()
    if read_guest_config() is None:
        fail(f"borgmatic config missing at {config_path}")
    init_repo_if_needed(config_path)
    create_res = run_sudo(["borgmatic", "-c", config_path, "create", "--stats", "--json"])
    payload = parse_borgmatic_create_json(create_res.stdout)
    archive = payload.get("archive", {}) if isinstance(payload, dict) else {}
    stats = archive.get("stats", {}) if isinstance(archive, dict) else {}

    run_sudo(["borgmatic", "-c", config_path, "prune"], check=False)
    run_sudo(["borgmatic", "-c", config_path, "compact"], check=False)

    archives = list_repo_archives()
    archive_name = archive.get("name") or (archives[-1]["name"] if archives else "")
    archive_id = archive.get("id") or (archives[-1]["id"] if archives else "")
    if not archive_name:
        fail("borgmatic create succeeded but no archive name was returned")

    print(json.dumps({
        "archiveName": archive_name,
        "archiveId": archive_id,
        "fileCount": int(stats.get("nfiles") or 0),
        "sqliteCount": int(req.get("sqliteCount") or 0),
        "originalSize": int(stats.get("original_size") or 0),
        "deduplicatedSize": int(stats.get("deduplicated_size") or 0),
        "durationMs": int(float(archive.get("duration") or 0.0) * 1000.0),
        "repoBytes": repo_disk_bytes(),
        "archives": archives,
    }))

elif op == "restore":
    archive_name = req["archiveName"]
    has_sources = bool(req.get("hasSources", True))
    has_sqlite = bool(req.get("hasSqlite", False))
    if has_sources:
        r = run_sudo(
            ["borgmatic", "-c", config_path, "extract", "--archive", archive_name, "--destination", "/"],
            check=False,
        )
        if r.returncode != 0:
            run_sudo(["borg", "extract", repo_path + "::" + archive_name], cwd="/")
    if has_sqlite:
        run_sudo(["borgmatic", "-c", config_path, "restore", "--archive", archive_name])
    print(json.dumps({"restored": True, "archiveName": archive_name}))

elif op == "delete":
    archive_name = req["archiveName"]
    run_sudo(["borg", "delete", repo_path + "::" + archive_name])
    run_sudo(["borg", "compact", repo_path], check=False)
    archives = list_repo_archives()
    print(json.dumps({
        "deleted": True,
        "archiveName": archive_name,
        "repoBytes": repo_disk_bytes(),
        "archives": archives,
    }))

else:
    fail("unsupported borgmatic driver op: " + op)
"#;

fn python_invocation(script: &str) -> String {
    format!("python3 -c {}", shell_quote(script))
}

fn clean_backup_guest_path(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("backup path cannot be empty");
    }
    if trimmed.contains('\0') || trimmed.contains('\n') || trimmed.contains('\r') {
        bail!("backup path contains invalid control characters");
    }
    let expanded = if trimmed == "~" {
        format!("/home/{USER}")
    } else if let Some(rest) = trimmed.strip_prefix("~/") {
        format!("/home/{USER}/{rest}")
    } else if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        format!("/home/{USER}/{trimmed}")
    };
    let mut parts: Vec<&str> = Vec::new();
    for seg in expanded.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            bail!("backup path cannot contain '..': {trimmed}");
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        bail!("backup path cannot be '/'");
    }
    Ok(format!("/{}", parts.join("/")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn parses_in_vm_borgmatic_yaml_with_patterns_excludes_and_sqlite() -> Result<()> {
        let yaml = r#"
# Generated by borgmatic config generate
source_directories:
  - /home/debian/.local/share/Anki2
  - "/home/debian/Documents" # inline comment

repositories:
  - path: /var/backups/custom-borg
    label: vmm

exclude_patterns:
  - '*.pyc'
  - "fm:/home/*/.cache"

exclude_caches: true
exclude_if_present:
  - .nobackup
keep_exclude_tags: true
keep_secondly: 15

sqlite_databases:
  - name: anki
    path: /home/debian/.local/share/Anki2/User 1/collection.anki2
    restore_path: /home/debian/.local/share/Anki2/User 1/restored.anki2
  - name: notes
    path: '/home/debian/notes.db'
    sqlite_command: sqlite3
"#;

        let cfg = parse_borgmatic_yaml(yaml);
        assert!(cfg.config_exists);
        assert_eq!(
            cfg.paths,
            vec!["/home/debian/.local/share/Anki2", "/home/debian/Documents"]
        );
        assert_eq!(cfg.destination.as_deref(), Some("/var/backups/custom-borg"));
        assert_eq!(guest_repo_path(&cfg)?, "/var/backups/custom-borg");
        assert_eq!(cfg.exclude_patterns, vec!["*.pyc", "fm:/home/*/.cache"]);
        assert!(cfg.exclude_caches);
        assert_eq!(cfg.exclude_if_present, vec![".nobackup"]);
        assert!(cfg.keep_exclude_tags);
        assert_eq!(cfg.keep, 15);
        assert_eq!(cfg.sqlite_databases.len(), 2);
        assert_eq!(cfg.sqlite_databases[0].name, "anki");
        assert_eq!(
            cfg.sqlite_databases[0].path,
            "/home/debian/.local/share/Anki2/User 1/collection.anki2"
        );
        assert_eq!(
            cfg.sqlite_databases[0].restore_path.as_deref(),
            Some("/home/debian/.local/share/Anki2/User 1/restored.anki2")
        );
        assert_eq!(cfg.sqlite_databases[1].name, "notes");
        assert_eq!(cfg.sqlite_databases[1].path, "/home/debian/notes.db");
        assert_eq!(cfg.sqlite_databases[1].sqlite_command.as_deref(), Some("sqlite3"));

        let patterns_yaml = r#"
patterns:
  - R /home/debian
  - '- /home/debian/.cache'
repositories:
  - path: /var/backups/vmm/borg
    label: vmm
"#;
        let pcfg = parse_borgmatic_yaml(patterns_yaml);
        assert!(pcfg.paths.is_empty());
        assert_eq!(pcfg.patterns, vec!["R /home/debian", "- /home/debian/.cache"]);
        assert_eq!(pcfg.destination, None);
        assert_eq!(guest_repo_path(&pcfg)?, DEFAULT_GUEST_REPO);

        assert!(clean_backup_guest_path("/").is_err());
        assert!(clean_backup_guest_path("../etc").is_err());
        assert_eq!(clean_backup_guest_path("~/Documents/")?, "/home/debian/Documents");
        Ok(())
    }

    #[test]
    fn generates_0600_passphrase() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-borg-yaml-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let vm_dir = dir.join("machines").join("My Debian Anki");
        fs::create_dir_all(&vm_dir)?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"stub")?;

        let pass1 = ensure_passphrase(&disk)?;
        assert_eq!(pass1.len(), 64);
        let mode = fs::metadata(vm_dir.join(PASSPHRASE_FILE))?.permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let pass2 = ensure_passphrase(&disk)?;
        assert_eq!(pass1, pass2);

        // An unreadable (non-UTF-8) passphrase must be reported, never silently replaced.
        fs::write(vm_dir.join(PASSPHRASE_FILE), [0xff, 0xfe])?;
        assert!(ensure_passphrase(&disk).is_err());
        assert_eq!(fs::read(vm_dir.join(PASSPHRASE_FILE))?, [0xff, 0xfe]);

        // An empty file is treated as missing.
        fs::write(vm_dir.join(PASSPHRASE_FILE), b"\n")?;
        assert_eq!(ensure_passphrase(&disk)?.len(), 64);

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn snapshots_cache_and_repo_disk_bytes_work_offline() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-borg-cache-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let vm_dir = dir.join("machines").join("TestVM");
        fs::create_dir_all(&vm_dir)?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, b"stub")?;
        let _ = ensure_passphrase(&disk)?;

        let cfg = BackupConfig {
            app: Some("Notes".to_string()),
            paths: vec!["/home/debian/notes".to_string()],
            ..BackupConfig::default()
        };
        let m1 = BackupManifest {
            id: "vmm-2026-12-09T10-00-00".to_string(),
            vm: "TestVM".to_string(),
            app: Some("Notes".to_string()),
            created_at_epoch_sec: 1000,
            paths: cfg.paths.clone(),
            archive: format!("{DEFAULT_GUEST_REPO}::vmm-2026-12-09T10-00-00"),
            bytes: 1200,
            sha256: "a".repeat(64),
            note: None,
            file_count: Some(5),
            sqlite_count: Some(1),
            duration_ms: Some(450),
            format: Some(FORMAT_BORG_V1.to_string()),
            logical_bytes: Some(8192),
            added_bytes: Some(1200),
            reused_files: None,
            changed_files: None,
        };
        sync_snapshots_with_borg_list(
            &disk,
            "TestVM",
            &cfg,
            DEFAULT_GUEST_REPO,
            vec![m1],
            &[BorgArchiveSummary {
                name: "vmm-2026-12-09T10-00-00".to_string(),
                id: "a".repeat(64),
                created_at_epoch_sec: 1000,
            }],
            4096,
        )?;

        let listed = list_snapshots_for(&disk);
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].id, "vmm-2026-12-09T10-00-00");
        assert_eq!(listed[0].format.as_deref(), Some(FORMAT_BORG_V1));
        assert_eq!(repo_disk_bytes_for(&disk), 4096);

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn offline_browse_still_works_on_stopped_and_paused_disk() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-bkp-browse-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let vm_dir = dir.join("machines").join("offline-vm");
        fs::create_dir_all(&vm_dir)?;
        let disk = vm_dir.join("disk.img");
        fs::write(&disk, crate::offline_fs::tests::build_synthetic_ext4())?;

        fs::write(vm_dir.join(crate::pause::STATE), b"vz-state")?;
        crate::pause::mark(&disk)?;
        assert!(crate::pause::is_paused(&disk));

        let listing = browse_guest_directory(&disk, Some("~"), true)?;
        assert_eq!(listing.current_path, "/home/debian");
        assert!(listing
            .entries
            .iter()
            .any(|e| e.name == "notes.txt" && e.kind == "file"));
        assert!(listing
            .entries
            .iter()
            .any(|e| e.name == "latest.txt" && e.kind == "symlink"));

        let cfg = BackupConfig {
            paths: vec![
                "/home/debian".to_string(),
                "/home/debian/notes.txt".to_string(),
                "/home/debian/latest.txt".to_string(),
                "/home/debian/missing_file".to_string(),
            ],
            patterns: vec!["R ~/notes.txt".to_string()],
            ..Default::default()
        };
        let kinds = probe_path_kinds(&disk, &cfg);
        assert_eq!(kinds.get("/home/debian").map(String::as_str), Some("dir"));
        assert_eq!(
            kinds.get("/home/debian/notes.txt").map(String::as_str),
            Some("file")
        );
        assert_eq!(
            kinds.get("/home/debian/latest.txt").map(String::as_str),
            Some("file")
        );
        assert_eq!(
            kinds.get("/home/debian/missing_file").map(String::as_str),
            Some("missing")
        );

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn parses_borg_and_borgmatic_version_lines() {
        assert_eq!(parse_tool_version_line("borg 1.4.0\n", "borg").as_deref(), Some("1.4.0"));
        assert_eq!(parse_tool_version_line("1.9.14\n", "borgmatic").as_deref(), Some("1.9.14"));
        assert_eq!(parse_tool_version_line("borgmatic 2.0.1\n", "borgmatic").as_deref(), Some("2.0.1"));
        assert_eq!(parse_tool_version_line("", "borg"), None);
        assert_eq!(parse_tool_version_line("command not found", "borg"), None);

        let releases = json!({
            "1.4.0": [{"yanked": false}],
            "1.4.5": [{"yanked": false}],
            "1.4.6": [{"yanked": true}],
            "1.4.7b1": [{"yanked": false}],
            "2.0.0": [{"yanked": false}]
        });
        assert_eq!(
            latest_stable_lt_major(releases.as_object().unwrap(), 2).as_deref(),
            Some("1.4.5")
        );
    }

    #[test]
    fn archive_names_cannot_address_whole_repo_or_inject_options() {
        assert!(validate_archive_name("vmm-2026-12-09T10-00-00").is_ok());
        for bad in ["", "-a", "x::y", "a/b", "a\\b", "..", "a\nb"] {
            assert!(validate_archive_name(bad).is_err(), "{bad:?}");
        }
    }
}
