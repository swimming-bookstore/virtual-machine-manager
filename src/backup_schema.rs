//! Borgmatic-compatible backup patterns, excludes, and JSON Schema validator.
//!
//! Implements the configuration model and validation rules inspired by:
//! - https://torsion.org/borgmatic/reference/configuration/patterns-and-excludes/
//! - https://github.com/borgmatic-collective/borgmatic/blob/main/borgmatic/config/schema.yaml
//!
//! Supported options:
//! - `patterns`: Borg-style ordered rules (`R <root>`, `P <style>`, `+ <pat>`, `- <pat>`, `! <pat>`)
//! - `exclude_patterns`: Glob/style-prefixed exclude patterns (`sh:`, `fm:`, `pp:`, `pf:`, `re:`)
//! - `exclude_caches`: Skip directories containing a valid `CACHEDIR.TAG` file
//! - `exclude_if_present`: Skip directories containing any listed sentinel filename (e.g. `.nobackup`)
//! - `keep_exclude_tags`: Retain the tag file itself when skipping a tagged directory

use std::collections::HashSet;

use anyhow::{bail, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::backup::{BackupConfig, MAX_KEEP, MAX_PATHS};

pub const MAX_PATTERNS: usize = 256;
pub const MAX_EXCLUDE_IF_PRESENT: usize = 64;
pub const MAX_SQLITE_DATABASES: usize = 64;

const GUEST_HOME: &str = "/home/debian";

/// Structured schema validation error (mirrors borgmatic's `schema.yaml` validation output).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SchemaViolation {
    pub field: String,
    pub message: String,
}

impl std::fmt::Display for SchemaViolation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.field.is_empty() {
            write!(f, "{}", self.message)
        } else {
            write!(f, "{}: {}", self.field, self.message)
        }
    }
}

/// Canonical JSON Schema (Draft 2020-12) for `backup.json`, modeled after borgmatic's `schema.yaml`.
pub fn backup_config_schema() -> Value {
    json!({
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "title": "Virtual Machine Manager Backup Configuration",
        "type": "object",
        "additionalProperties": false,
        "properties": {
            "app": {
                "type": ["string", "null"],
                "maxLength": 120,
                "description": "Optional application name (e.g. Anki, Obsidian)."
            },
            "paths": {
                "type": "array",
                "maxItems": MAX_PATHS,
                "items": { "type": "string", "minLength": 1 },
                "description": "Guest files or directories to back up (equivalent to borgmatic source_directories)."
            },
            "keep": {
                "type": "integer",
                "minimum": 1,
                "maximum": MAX_KEEP,
                "default": 10,
                "description": "Maximum number of backup snapshots to retain."
            },
            "destination": {
                "type": ["string", "null"],
                "description": "Optional guest directory path inside the VM for the Borg repository (defaults to /var/backups/vmm/borg)."
            },
            "patterns": {
                "type": "array",
                "maxItems": MAX_PATTERNS,
                "items": { "type": "string", "minLength": 2 },
                "description": "Borg-style ordered patterns: 'R <root>', 'P <style>', '+ <pattern>', '- <pattern>', '! <pattern>'."
            },
            "exclude_patterns": {
                "type": "array",
                "maxItems": MAX_PATTERNS,
                "items": { "type": "string", "minLength": 1 },
                "description": "List of patterns to exclude (supports sh:, fm:, pp:, pf:, re: prefixes and ~ expansion)."
            },
            "exclude_caches": {
                "type": "boolean",
                "default": false,
                "description": "Exclude directories containing a valid CACHEDIR.TAG file."
            },
            "exclude_if_present": {
                "type": "array",
                "maxItems": MAX_EXCLUDE_IF_PRESENT,
                "items": { "type": "string", "minLength": 1 },
                "description": "Exclude directories containing any of these sentinel filenames (e.g. .nobackup)."
            },
            "keep_exclude_tags": {
                "type": "boolean",
                "default": false,
                "description": "When excluding a directory via exclude_caches or exclude_if_present, keep the tag file itself."
            },
            "sqlite_databases": {
                "type": "array",
                "maxItems": MAX_SQLITE_DATABASES,
                "items": {
                    "type": "object",
                    "required": ["name", "path"],
                    "additionalProperties": false,
                    "properties": {
                        "name": { "type": "string", "minLength": 1, "description": "Unique name to tag the SQLite dump." },
                        "path": { "type": "string", "minLength": 1, "description": "Path to the SQLite database file inside the VM." },
                        "label": { "type": ["string", "null"], "description": "Optional label for the database dump." },
                        "restore_path": { "type": ["string", "null"], "description": "Optional restore destination path (defaults to path)." },
                        "sqlite_command": { "type": ["string", "null"], "description": "Optional custom sqlite3 command for dumping." },
                        "sqlite_restore_command": { "type": ["string", "null"], "description": "Optional custom sqlite3 command for restoring." }
                    }
                },
                "description": "SQLite databases to dump and stream via borgmatic's sqlite_databases data source."
            }
        }
    })
}

/// Validate a raw JSON configuration object against the borgmatic-inspired schema.
///
/// Checks unknown properties, field types, numeric bounds, path safety, pattern directive
/// syntax (`R`, `P`, `+`, `-`, `!`), style prefixes (`sh:`, `fm:`, `pp:`, `pf:`, `re:`),
/// and sentinel filename validity.
pub fn validate_config_json(raw: &Value) -> Vec<SchemaViolation> {
    let mut errors = Vec::new();
    let Some(obj) = raw.as_object() else {
        errors.push(SchemaViolation {
            field: "$".to_string(),
            message: "backup config must be a JSON object".to_string(),
        });
        return errors;
    };

    const ALLOWED_KEYS: &[&str] = &[
        "app",
        "paths",
        "source_directories",
        "keep",
        "destination",
        "patterns",
        "exclude_patterns",
        "excludePatterns",
        "exclude_caches",
        "excludeCaches",
        "exclude_if_present",
        "excludeIfPresent",
        "keep_exclude_tags",
        "keepExcludeTags",
        "sqlite_databases",
        "sqliteDatabases",
        "config_exists",
        "configExists",
        "config_source",
        "configSource",
    ];
    for key in obj.keys() {
        if !ALLOWED_KEYS.contains(&key.as_str()) {
            errors.push(SchemaViolation {
                field: key.clone(),
                message: format!("unknown configuration option '{key}'"),
            });
        }
    }

    if let Some(app) = obj.get("app") {
        if !app.is_null() {
            match app.as_str() {
                Some(s) if s.len() > 120 => errors.push(SchemaViolation {
                    field: "app".to_string(),
                    message: "must be at most 120 characters".to_string(),
                }),
                Some(_) => {}
                None => errors.push(SchemaViolation {
                    field: "app".to_string(),
                    message: "must be a string or null".to_string(),
                }),
            }
        }
    }

    if let Some(keep) = obj.get("keep") {
        if !keep.as_u64().is_some_and(|k| (1..=MAX_KEEP as u64).contains(&k)) {
            errors.push(SchemaViolation {
                field: "keep".to_string(),
                message: format!("must be an integer between 1 and {MAX_KEEP}"),
            });
        }
    }

    if let Some(dest) = obj.get("destination") {
        if !dest.is_null() {
            match dest.as_str() {
                Some(s) => {
                    let t = s.trim();
                    if !t.is_empty()
                        && !t.starts_with('/')
                        && t != "~"
                        && !t.starts_with("~/")
                    {
                        errors.push(SchemaViolation {
                            field: "destination".to_string(),
                            message: "must be an absolute host path or start with ~".to_string(),
                        });
                    }
                }
                None => errors.push(SchemaViolation {
                    field: "destination".to_string(),
                    message: "must be a string or null".to_string(),
                }),
            }
        }
    }

    for paths_key in ["paths", "source_directories"] {
        if let Some(val) = obj.get(paths_key) {
            validate_string_array(val, paths_key, MAX_PATHS, &mut errors, |idx, item, errs| {
                if let Err(err) = validate_guest_source_path(item) {
                    errs.push(SchemaViolation {
                        field: format!("{paths_key}[{idx}]"),
                        message: err.to_string(),
                    });
                }
            });
        }
    }

    if let Some(val) = obj.get("patterns") {
        let mut current_style = PatternStyle::Shell;
        validate_string_array(val, "patterns", MAX_PATTERNS, &mut errors, |idx, item, errs| {
            match parse_pattern_directive(item, current_style) {
                Ok(PatternDirective::Style(s)) => {
                    current_style = s;
                }
                Ok(_) => {}
                Err(err) => {
                    errs.push(SchemaViolation {
                        field: format!("patterns[{idx}]"),
                        message: err.to_string(),
                    });
                }
            }
        });
    }

    for ex_key in ["exclude_patterns", "excludePatterns"] {
        if let Some(val) = obj.get(ex_key) {
            validate_string_array(val, ex_key, MAX_PATTERNS, &mut errors, |idx, item, errs| {
                if let Err(err) = parse_exclude_pattern(item) {
                    errs.push(SchemaViolation {
                        field: format!("{ex_key}[{idx}]"),
                        message: err.to_string(),
                    });
                }
            });
        }
    }

    for bool_key in [
        "exclude_caches",
        "excludeCaches",
        "keep_exclude_tags",
        "keepExcludeTags",
    ] {
        if let Some(val) = obj.get(bool_key) {
            if !val.is_boolean() {
                errors.push(SchemaViolation {
                    field: bool_key.to_string(),
                    message: "must be a boolean (true or false)".to_string(),
                });
            }
        }
    }

    for eip_key in ["exclude_if_present", "excludeIfPresent"] {
        if let Some(val) = obj.get(eip_key) {
            validate_string_array(
                val,
                eip_key,
                MAX_EXCLUDE_IF_PRESENT,
                &mut errors,
                |idx, item, errs| {
                    if let Err(err) = validate_exclude_if_present_name(item) {
                        errs.push(SchemaViolation {
                            field: format!("{eip_key}[{idx}]"),
                            message: err.to_string(),
                        });
                    }
                },
            );
        }
    }

    let has_paths = obj
        .get("paths")
        .or_else(|| obj.get("source_directories"))
        .and_then(Value::as_array)
        .is_some_and(|a| !a.is_empty());
    let has_patterns = obj
        .get("patterns")
        .and_then(Value::as_array)
        .is_some_and(|a| !a.is_empty());
    if has_paths && has_patterns {
        errors.push(SchemaViolation {
            field: "patterns".to_string(),
            message: "source_directories (paths) and patterns are mutually exclusive; configure one or the other".to_string(),
        });
    }

    for sq_key in ["sqlite_databases", "sqliteDatabases"] {
        if let Some(val) = obj.get(sq_key) {
            validate_sqlite_databases_array(val, sq_key, &mut errors);
        }
    }

    errors
}

fn validate_sqlite_databases_array(
    val: &Value,
    field: &str,
    errors: &mut Vec<SchemaViolation>,
) {
    let Some(arr) = val.as_array() else {
        errors.push(SchemaViolation {
            field: field.to_string(),
            message: "must be an array of SQLite database objects".to_string(),
        });
        return;
    };
    if arr.len() > MAX_SQLITE_DATABASES {
        errors.push(SchemaViolation {
            field: field.to_string(),
            message: format!("at most {MAX_SQLITE_DATABASES} SQLite databases are allowed"),
        });
    }
    let mut seen_names = HashSet::new();
    for (idx, item) in arr.iter().enumerate() {
        let Some(map) = item.as_object() else {
            errors.push(SchemaViolation {
                field: format!("{field}[{idx}]"),
                message: "must be an object with 'name' and 'path'".to_string(),
            });
            continue;
        };
        match map.get("name").and_then(Value::as_str).map(str::trim) {
            Some(name) if !name.is_empty() => {
                if name.contains('\0') || name.contains('\n') || name.contains('\r') || name.contains('/') {
                    errors.push(SchemaViolation {
                        field: format!("{field}[{idx}].name"),
                        message: "name must not contain '/' or control characters".to_string(),
                    });
                } else if !seen_names.insert(name.to_string()) {
                    errors.push(SchemaViolation {
                        field: format!("{field}[{idx}].name"),
                        message: format!("duplicate SQLite database name '{name}'"),
                    });
                }
            }
            _ => errors.push(SchemaViolation {
                field: format!("{field}[{idx}].name"),
                message: "must be a non-empty string".to_string(),
            }),
        }
        match map.get("path").and_then(Value::as_str) {
            Some(path) => {
                if let Err(err) = validate_guest_source_path(path) {
                    errors.push(SchemaViolation {
                        field: format!("{field}[{idx}].path"),
                        message: err.to_string(),
                    });
                }
            }
            None => errors.push(SchemaViolation {
                field: format!("{field}[{idx}].path"),
                message: "must be a non-empty guest path string".to_string(),
            }),
        }
        if let Some(rp) = map.get("restore_path").and_then(Value::as_str) {
            if !rp.trim().is_empty() {
                if let Err(err) = validate_guest_source_path(rp) {
                    errors.push(SchemaViolation {
                        field: format!("{field}[{idx}].restore_path"),
                        message: err.to_string(),
                    });
                }
            }
        }
        for opt_key in ["label", "sqlite_command", "sqlite_restore_command"] {
            if let Some(v) = map.get(opt_key) {
                if !v.is_null() {
                    match v.as_str() {
                        Some(s) if s.contains('\0') || s.contains('\n') || s.contains('\r') => {
                            errors.push(SchemaViolation {
                                field: format!("{field}[{idx}].{opt_key}"),
                                message: "contains invalid control characters".to_string(),
                            });
                        }
                        Some(_) => {}
                        None => errors.push(SchemaViolation {
                            field: format!("{field}[{idx}].{opt_key}"),
                            message: "must be a string or null".to_string(),
                        }),
                    }
                }
            }
        }
    }
}

/// Validate a typed `BackupConfig` against all schema rules.
pub fn validate_backup_config(cfg: &BackupConfig) -> Result<()> {
    let val = serde_json::to_value(cfg)?;
    let violations = validate_config_json(&val);
    if violations.is_empty() {
        Ok(())
    } else {
        let joined = violations
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("; ");
        bail!("backup config schema validation failed: {joined}");
    }
}

fn validate_string_array<F>(
    val: &Value,
    field: &str,
    max_items: usize,
    errors: &mut Vec<SchemaViolation>,
    mut check_item: F,
) where
    F: FnMut(usize, &str, &mut Vec<SchemaViolation>),
{
    let Some(arr) = val.as_array() else {
        errors.push(SchemaViolation {
            field: field.to_string(),
            message: "must be an array of strings".to_string(),
        });
        return;
    };
    if arr.len() > max_items {
        errors.push(SchemaViolation {
            field: field.to_string(),
            message: format!("at most {max_items} entries are allowed"),
        });
    }
    for (idx, item) in arr.iter().enumerate() {
        match item.as_str() {
            Some(s) => check_item(idx, s, errors),
            None => errors.push(SchemaViolation {
                field: format!("{field}[{idx}]"),
                message: "must be a string".to_string(),
            }),
        }
    }
}

pub fn validate_guest_source_path(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("path cannot be empty");
    }
    if trimmed.contains('\0') || trimmed.contains('\n') || trimmed.contains('\r') {
        bail!("path contains invalid control characters");
    }
    let expanded = expand_guest_tilde(trimmed);
    if !expanded.starts_with('/') {
        bail!("path '{trimmed}' must be absolute or start with '~'");
    }
    if expanded.split('/').any(|seg| seg == "..") {
        bail!("path '{trimmed}' must not contain '..'");
    }
    let normalized = normalize_slashes(&expanded);
    if normalized == "/" {
        bail!("refusing to back up entire root '/' — select specific app or home paths");
    }
    Ok(normalized)
}

pub fn validate_exclude_if_present_name(raw: &str) -> Result<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("filename cannot be empty");
    }
    if trimmed.contains('/') || trimmed.contains('\0') || trimmed.contains('\n') || trimmed.contains('\r') {
        bail!("'{trimmed}' must be a single filename without '/'");
    }
    if trimmed == "." || trimmed == ".." {
        bail!("'{trimmed}' is not a valid sentinel filename");
    }
    Ok(trimmed.to_string())
}

// MARK: - Borg Pattern Syntax & Compiler

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PatternStyle {
    /// `sh:` — shell-style glob (`*` does not cross `/`, `**` crosses `/`)
    Shell,
    /// `fm:` — fnmatch-style glob (`*` matches across `/`)
    Fnmatch,
    /// `pp:` — path prefix match (exact path or descendant)
    PathPrefix,
    /// `pf:` — path full exact match
    PathFull,
    /// `re:` — regular expression
    Regex,
}

impl PatternStyle {
    pub fn parse_code(code: &str) -> Option<Self> {
        match code.trim().to_ascii_lowercase().as_str() {
            "sh" => Some(Self::Shell),
            "fm" => Some(Self::Fnmatch),
            "pp" => Some(Self::PathPrefix),
            "pf" => Some(Self::PathFull),
            "re" => Some(Self::Regex),
            _ => None,
        }
    }

    pub fn code(self) -> &'static str {
        match self {
            Self::Shell => "sh",
            Self::Fnmatch => "fm",
            Self::PathPrefix => "pp",
            Self::PathFull => "pf",
            Self::Regex => "re",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PatternDirective {
    Comment,
    Root(String),
    Style(PatternStyle),
    Rule,
}

/// Extract deduplicated backup source roots (`paths` + `R <root>` pattern directives) after validating rules.
pub fn collect_roots(cfg: &BackupConfig) -> Result<Vec<String>> {
    let mut roots = Vec::new();
    let mut seen_roots = HashSet::new();
    for p in &cfg.paths {
        let clean = validate_guest_source_path(p)?;
        if seen_roots.insert(clean.clone()) {
            roots.push(clean);
        }
    }
    let mut current_style = PatternStyle::Shell;
    for raw in &cfg.patterns {
        match parse_pattern_directive(raw, current_style)? {
            PatternDirective::Root(r) => {
                if seen_roots.insert(r.clone()) {
                    roots.push(r);
                }
            }
            PatternDirective::Style(s) => current_style = s,
            PatternDirective::Comment | PatternDirective::Rule => {}
        }
    }
    for raw in &cfg.exclude_patterns {
        parse_exclude_pattern(raw)?;
    }
    for name in &cfg.exclude_if_present {
        validate_exclude_if_present_name(name)?;
    }
    Ok(roots)
}

pub fn parse_pattern_directive(raw: &str, default_style: PatternStyle) -> Result<PatternDirective> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("pattern directive cannot be empty");
    }
    if trimmed.contains('\0') || trimmed.contains('\n') || trimmed.contains('\r') {
        bail!("pattern directive contains invalid control characters");
    }
    if trimmed.starts_with('#') {
        return Ok(PatternDirective::Comment);
    }

    let mut chars = trimmed.chars();
    let prefix = chars.next().unwrap_or(' ');
    let rest = chars.as_str();
    if !rest.starts_with(char::is_whitespace) {
        bail!(
            "pattern '{trimmed}' must start with 'R ', 'P ', '+ ', '- ', '! ', or '#' followed by a value"
        );
    }
    let body = rest.trim();
    if body.is_empty() {
        bail!("pattern directive '{prefix}' is missing its value");
    }

    match prefix {
        'R' => Ok(PatternDirective::Root(validate_guest_source_path(body)?)),
        'P' => {
            let style = PatternStyle::parse_code(body).ok_or_else(|| {
                anyhow::anyhow!(
                    "invalid pattern style '{body}' (expected one of: sh, fm, pp, pf, re)"
                )
            })?;
            Ok(PatternDirective::Style(style))
        }
        '+' | '-' | '!' => {
            let _ = split_style_prefix(body, default_style)?;
            Ok(PatternDirective::Rule)
        }
        other => bail!(
            "unknown pattern prefix '{other}' (expected one of: R, P, +, -, !, #)"
        ),
    }
}

/// Borg `--exclude` / borgmatic `exclude_patterns` default to `fm:` (fnmatch).
pub fn parse_exclude_pattern(raw: &str) -> Result<(PatternStyle, String)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        bail!("exclude pattern cannot be empty");
    }
    if trimmed.contains('\0') || trimmed.contains('\n') || trimmed.contains('\r') {
        bail!("exclude pattern contains invalid control characters");
    }
    split_style_prefix(trimmed, PatternStyle::Fnmatch)
}

fn split_style_prefix(body: &str, default_style: PatternStyle) -> Result<(PatternStyle, String)> {
    let (style, raw_pat) = if let Some((prefix, rest)) = body.split_once(':') {
        if let Some(parsed) = PatternStyle::parse_code(prefix) {
            (parsed, rest)
        } else if prefix.len() <= 3 && prefix.chars().all(|c| c.is_ascii_alphabetic()) {
            bail!(
                "unknown pattern style prefix '{prefix}:' (expected one of: sh:, fm:, pp:, pf:, re:)"
            );
        } else {
            (default_style, body)
        }
    } else {
        (default_style, body)
    };

    let pat = raw_pat.trim();
    if pat.is_empty() {
        bail!("pattern body after '{}:' cannot be empty", style.code());
    }
    let expanded = if style == PatternStyle::Regex {
        validate_simple_regex(pat)?;
        pat.to_string()
    } else {
        expand_guest_tilde(pat)
    };
    Ok((style, expanded))
}

fn expand_guest_tilde(s: &str) -> String {
    if s == "~" {
        GUEST_HOME.to_string()
    } else if let Some(rest) = s.strip_prefix("~/") {
        format!("{GUEST_HOME}/{rest}")
    } else {
        s.to_string()
    }
}

fn normalize_slashes(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    let mut prev_slash = false;
    for ch in path.chars() {
        if ch == '/' {
            if !prev_slash {
                out.push('/');
            }
            prev_slash = true;
        } else {
            out.push(ch);
            prev_slash = false;
        }
    }
    while out.len() > 1 && out.ends_with('/') {
        out.pop();
    }
    out
}

fn validate_simple_regex(pat: &str) -> Result<()> {
    let chars: Vec<char> = pat.chars().collect();
    let mut i = 0;
    let mut parens = 0i32;
    let mut in_class = false;
    while i < chars.len() {
        let c = chars[i];
        if c == '\\' {
            if i + 1 >= chars.len() {
                bail!("invalid regex '{pat}': trailing backslash");
            }
            i += 2;
            continue;
        }
        if in_class {
            if c == ']' {
                in_class = false;
            }
            i += 1;
            continue;
        }
        match c {
            '[' => in_class = true,
            '(' => parens += 1,
            ')' => {
                parens -= 1;
                if parens < 0 {
                    bail!("invalid regex '{pat}': unmatched ')'");
                }
            }
            _ => {}
        }
        i += 1;
    }
    if in_class {
        bail!("invalid regex '{pat}': unclosed '['");
    }
    if parens != 0 {
        bail!("invalid regex '{pat}': unclosed '('");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn schema_validates_valid_and_rejects_invalid_configs() -> Result<()> {
        let ok_patterns = json!({
            "app": "Anki",
            "keep": 10,
            "patterns": [
                "# comment",
                "R /home/debian/.local/share/Anki2",
                "R ~/Documents",
                "P sh",
                "- **/*.tmp",
                "+ pp:/home/debian/.local/share/Anki2/User 1"
            ],
            "exclude_patterns": ["*.pyc", "fm:/home/*/.cache", "re:\\.log$"],
            "exclude_caches": true,
            "exclude_if_present": [".nobackup"],
            "keep_exclude_tags": true,
            "sqlite_databases": [
                {
                    "name": "anki",
                    "path": "~/.local/share/Anki2/User 1/collection.anki2"
                }
            ]
        });
        assert!(validate_config_json(&ok_patterns).is_empty());

        let cfg: BackupConfig = serde_json::from_value(ok_patterns)?;
        assert_eq!(
            collect_roots(&cfg)?,
            vec!["/home/debian/.local/share/Anki2", "/home/debian/Documents"]
        );

        let both = json!({
            "paths": ["~/Documents"],
            "patterns": ["R ~/Notes"]
        });
        assert!(validate_config_json(&both).iter().any(|e| e.field == "patterns"));

        let bad = json!({
            "unknown_option": 123,
            "keep": 0,
            "exclude_caches": "yes",
            "exclude_if_present": ["sub/file"],
            "patterns": ["X /bad", "P bogus", "- re:[unclosed"]
        });
        let errs = validate_config_json(&bad);
        assert!(errs.iter().any(|e| e.field == "unknown_option"));
        assert!(errs.iter().any(|e| e.field == "keep"));
        assert!(errs.iter().any(|e| e.field == "exclude_caches"));
        assert!(errs.iter().any(|e| e.field == "exclude_if_present[0]"));
        assert!(errs.iter().any(|e| e.field == "patterns[0]"));
        assert!(errs.iter().any(|e| e.field == "patterns[1]"));
        assert!(errs.iter().any(|e| e.field == "patterns[2]"));

        let bad_stateful = json!({ "patterns": ["P re", "- [unclosed"] });
        assert!(validate_config_json(&bad_stateful)
            .iter()
            .any(|e| e.field == "patterns[1]"));
        Ok(())
    }
}
