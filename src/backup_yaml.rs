//! Minimal zero-crate YAML parser for in-VM `/etc/borgmatic/config.yaml`.

use crate::backup::{BackupConfig, SqliteDatabaseConfig, DEFAULT_GUEST_REPO, MAX_KEEP};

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
