//! Antigravity `hooks.json` `PreToolUse` safety gate evaluated in pure Rust.

use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};

use anyhow::Result;
use serde_json::{json, Value};

use crate::support_dir;

/// Evaluates an Antigravity `hooks.json` lifecycle event (`PreToolUse`) in pure Rust.
/// - `PreToolUse`: zero-token safety gate enforcing `"decision": "force_ask"` before destructive
///   VM deletions, checkpoint rollbacks/deletions, or destructive guest shell commands (`rm -rf`,
///   `git reset --hard`, etc.). Discovery runs on-demand via `virtual_machine_list` rather than
///   injecting startup messages on `SessionStart`.
pub fn evaluate_antigravity_hook_json(_support: &Path, input: &Value) -> Value {
    let event = input
        .get("hookEventName")
        .and_then(Value::as_str)
        .unwrap_or("");

    match event {
        "PreToolUse" => {
            let Some(tc) = input.get("toolCall") else {
                return json!({});
            };
            let raw_name = tc.get("name").and_then(Value::as_str).unwrap_or("");
            let raw_args = tc.get("args").unwrap_or(&Value::Null);

            // Handle both eager tool names (`...virtual_machine_control`) and lazy `call_mcp_tool`.
            let (effective_tool, effective_args) = if raw_name == "call_mcp_tool" {
                let t = raw_args
                    .get("ToolName")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let a = raw_args.get("Arguments").unwrap_or(&Value::Null);
                (t, a)
            } else {
                (raw_name, raw_args)
            };

            if effective_tool.ends_with("virtual_machine_control") {
                let act = effective_args
                    .get("action")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if matches!(act.as_str(), "delete" | "unprotect") {
                    let vm = effective_args
                        .get("vm")
                        .and_then(Value::as_str)
                        .unwrap_or("VM");
                    return json!({
                        "decision": "force_ask",
                        "reason": format!("Confirm before running '{act}' on virtual machine '{vm}' (protects in-VM source code and checkpoints).")
                    });
                }
            } else if effective_tool.ends_with("virtual_machine_checkpoint") {
                let act = effective_args
                    .get("action")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_ascii_lowercase();
                if matches!(act.as_str(), "restore" | "delete") {
                    return json!({
                        "decision": "force_ask",
                        "reason": format!("Confirm before checkpoint '{act}' (modifies VM disk snapshot history).")
                    });
                }
            } else if effective_tool.ends_with("virtual_machine_exec") {
                let cmd = effective_args
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if is_destructive_guest_command(cmd) {
                    return json!({
                        "decision": "force_ask",
                        "reason": "Confirm before executing potentially destructive cleanup/deletion command inside the VM."
                    });
                }
            }
            json!({})
        }
        _ => json!({}),
    }
}

/// Returns `true` when `cmd` invokes a destructive operation inside the VM (`rm -r`/`-rf` on
/// non-ephemeral paths, `git reset --hard`, `git clean -f`, `mkfs.*`, or `dd if=`), while
/// exempting safe temp/cache directory cleanups (`/tmp/<subpath>`, `~/.cache/<subpath>`,
/// `~/.config/chromium-headless/<subpath>`, `target/debug/incremental`, etc.) and non-command
/// quoted strings (such as `git commit -m "..."` or `grep "rm -rf"`).
pub fn is_destructive_guest_command(cmd: &str) -> bool {
    is_destructive_guest_command_depth(cmd, 0)
}

fn is_destructive_guest_command_depth(cmd: &str, depth: usize) -> bool {
    if depth > 4 {
        return true;
    }
    match extract_active_substitutions(cmd) {
        Ok(subs) => {
            for sub in subs {
                if is_destructive_guest_command_depth(&sub, depth + 1) {
                    return true;
                }
            }
        }
        Err(()) => return true,
    }
    for stmt in split_unquoted_shell_statements(cmd) {
        let tokens = tokenize_shell_words(&stmt);
        if tokens.is_empty() {
            continue;
        }
        if statement_tokens_are_destructive(&tokens, depth) {
            return true;
        }
    }
    false
}

fn statement_tokens_are_destructive(tokens: &[String], depth: usize) -> bool {
    let mut i = 0;
    let mut via_xargs = false;
    while i < tokens.len() {
        let t = tokens[i].as_str();
        // Skip leading VAR=val assignments.
        if !t.starts_with('-')
            && t.find('=')
                .is_some_and(|eq| eq > 0 && t[..eq].chars().all(|c| c.is_ascii_alphanumeric() || c == '_'))
        {
            i += 1;
            continue;
        }
        let base = t.rsplit('/').next().unwrap_or(t);
        match base {
            "sudo" | "command" | "builtin" | "nohup" | "time" => {
                i += 1;
                while i < tokens.len() && tokens[i].starts_with('-') {
                    // Handle common 1-arg sudo flags (-u user, -g group, -C fd, -D dir, -h host, -p prompt, -R root, -T timeout, -U user)
                    let f = tokens[i].as_str();
                    i += 1;
                    if base == "sudo"
                        && matches!(f, "-u" | "-g" | "-C" | "-D" | "-h" | "-p" | "-R" | "-T" | "-U")
                        && i < tokens.len()
                    {
                        i += 1;
                    }
                }
                continue;
            }
            "env" | "nice" => {
                i += 1;
                while i < tokens.len()
                    && (tokens[i].starts_with('-') || tokens[i].contains('='))
                {
                    let f = tokens[i].as_str();
                    i += 1;
                    if matches!(f, "-u" | "-C" | "-S" | "-n") && i < tokens.len() {
                        i += 1;
                    }
                }
                continue;
            }
            "timeout" => {
                i += 1;
                while i < tokens.len() && tokens[i].starts_with('-') {
                    let f = tokens[i].as_str();
                    i += 1;
                    if matches!(f, "-k" | "-s") && i < tokens.len() {
                        i += 1;
                    }
                }
                if i < tokens.len() {
                    i += 1; // duration argument
                }
                continue;
            }
            "xargs" => {
                via_xargs = true;
                i += 1;
                while i < tokens.len() && tokens[i].starts_with('-') {
                    let f = tokens[i].as_str();
                    i += 1;
                    if f == "--" {
                        break;
                    }
                    if matches!(
                        f,
                        "-a"
                            | "-d"
                            | "-E"
                            | "-e"
                            | "-I"
                            | "-i"
                            | "-L"
                            | "-l"
                            | "-n"
                            | "-P"
                            | "-s"
                            | "-J"
                            | "-R"
                            | "-S"
                            | "--arg-file"
                            | "--delimiter"
                            | "--eof"
                            | "--replace"
                            | "--max-lines"
                            | "--max-args"
                            | "--max-procs"
                            | "--max-chars"
                    ) && i < tokens.len()
                    {
                        i += 1;
                    }
                }
                continue;
            }
            _ => break,
        }
    }

    if i >= tokens.len() {
        return false;
    }

    let prog = tokens[i].rsplit('/').next().unwrap_or(tokens[i].as_str());
    let args = &tokens[i + 1..];

    if prog == "eval" {
        let eval_args = if args.first().map(String::as_str) == Some("--") {
            &args[1..]
        } else {
            args
        };
        if eval_args.is_empty() {
            return false;
        }
        return is_destructive_guest_command_depth(&eval_args.join(" "), depth + 1);
    }

    // Recurse into `sh -c "..."` / `bash -c "..."` / `zsh -c "..."`.
    if matches!(prog, "sh" | "bash" | "dash" | "zsh") {
        let mut j = 0;
        while j < args.len() {
            let a = args[j].as_str();
            if a == "-c" || (a.starts_with('-') && !a.starts_with("--") && a.ends_with('c')) {
                if let Some(script) = args.get(j + 1) {
                    return is_destructive_guest_command_depth(script, depth + 1);
                }
            }
            j += 1;
        }
        return false;
    }

    if prog == "mkfs" || prog.starts_with("mkfs.") || prog == "wipefs" {
        return true;
    }

    if prog == "dd" {
        let has_if = args.iter().any(|a| a.starts_with("if="));
        let safe_of = args.iter().any(|a| {
            a.strip_prefix("of=").is_some_and(|p| {
                p == "/dev/null" || p.starts_with("/tmp/") || p.starts_with("/var/tmp/")
            })
        });
        return has_if && !safe_of;
    }

    if prog == "git" {
        // Skip global git options like `-C <dir>` or `--git-dir=...`
        let mut j = 0;
        while j < args.len() && args[j].starts_with('-') {
            let f = args[j].as_str();
            j += 1;
            if matches!(f, "-C" | "-c" | "--git-dir" | "--work-tree") && j < args.len() {
                j += 1;
            }
        }
        let Some(sub) = args.get(j).map(String::as_str) else {
            return false;
        };
        let sub_args = &args[j + 1..];
        if sub == "reset" && sub_args.iter().any(|a| a == "--hard") {
            return true;
        }
        if sub == "clean"
            && sub_args.iter().any(|a| {
                a == "--force"
                    || (a.starts_with('-') && !a.starts_with("--") && a.contains('f'))
            })
        {
            return true;
        }
        return false;
    }

    if prog == "find" {
        let mut j = 0;
        while j < args.len() {
            let a = args[j].as_str();
            if matches!(a, "-H" | "-L" | "-P") || a.starts_with("-O") {
                j += 1;
            } else if a == "-D" && j + 1 < args.len() {
                j += 2;
            } else {
                break;
            }
        }
        let mut roots: Vec<&str> = Vec::new();
        while j < args.len() {
            let a = args[j].as_str();
            if a.starts_with('-') || matches!(a, "(" | ")" | "!" | ",") {
                break;
            }
            roots.push(a);
            j += 1;
        }
        let roots_all_safe =
            !roots.is_empty() && roots.iter().all(|p| is_safe_ephemeral_rm_target(p));
        let mut k = j;
        while k < args.len() {
            let a = args[k].as_str();
            if a == "-delete" && !roots_all_safe {
                return true;
            }
            if matches!(a, "-exec" | "-execdir" | "-ok" | "-okdir") {
                k += 1;
                let start = k;
                while k < args.len() && !matches!(args[k].as_str(), ";" | "+") {
                    k += 1;
                }
                let exec_slice = &args[start..k];
                if !exec_slice.is_empty() {
                    let mapped: Vec<String> = exec_slice
                        .iter()
                        .map(|tok| {
                            if roots_all_safe && tok == "{}" {
                                roots[0].to_string()
                            } else {
                                tok.clone()
                            }
                        })
                        .collect();
                    if statement_tokens_are_destructive(&mapped, depth + 1) {
                        return true;
                    }
                }
            }
            k += 1;
        }
        return false;
    }

    if prog == "rm" {
        let mut recursive = false;
        let mut end_of_flags = false;
        let mut targets: Vec<&str> = Vec::new();
        for a in args {
            if !end_of_flags && a == "--" {
                end_of_flags = true;
                continue;
            }
            if !end_of_flags && a.starts_with('-') && a.len() > 1 {
                if a == "--recursive"
                    || (!a.starts_with("--") && (a.contains('r') || a.contains('R')))
                {
                    recursive = true;
                }
                continue;
            }
            targets.push(a.as_str());
        }
        if !recursive {
            return false;
        }
        if targets.is_empty() {
            return via_xargs;
        }
        return !targets.iter().all(|p| is_safe_ephemeral_rm_target(p));
    }

    false
}

fn is_safe_ephemeral_rm_target(raw: &str) -> bool {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.contains('`')
        || trimmed.contains('{')
        || trimmed.contains('}')
    {
        return false;
    }

    // Normalize `~/`, `$HOME/`, and `${HOME}/` to `/home/debian/` for prefix checking;
    // reject any other unexpanded shell variables (`$VAR`) so dynamic targets still ask.
    let normalized = if let Some(rest) = trimmed.strip_prefix("~/") {
        format!("/home/debian/{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("$HOME/") {
        format!("/home/debian/{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("${HOME}/") {
        format!("/home/debian/{rest}")
    } else {
        trimmed.to_string()
    };

    if normalized.contains('$') {
        return false;
    }

    // Reject any `..` traversal segment.
    if normalized.split('/').any(|seg| seg == "..") {
        return false;
    }

    let has_nonempty_subpath = |rest: &str| -> bool {
        let clean = rest.trim_matches('/');
        !clean.is_empty() && clean != "." && clean != "*"
    };

    // 1. Standard ephemeral temp directories (`/tmp/<subpath>`, `/var/tmp/<subpath>`, `/var/cache/apt/archives/<subpath>`)
    for prefix in ["/tmp/", "/var/tmp/", "/var/cache/apt/archives/"] {
        if let Some(rest) = normalized.strip_prefix(prefix) {
            return has_nonempty_subpath(rest);
        }
    }

    // 2. Per-user cache & headless browser temp directories under `/home/<user>/...`
    if let Some(after_home) = normalized.strip_prefix("/home/") {
        if let Some((user, user_rel)) = after_home.split_once('/') {
            if !user.is_empty() && user != "." {
                for safe_rel_prefix in [
                    ".cache/",
                    ".config/chromium-headless/",
                    ".cargo/registry/cache/",
                ] {
                    if let Some(rest) = user_rel.strip_prefix(safe_rel_prefix) {
                        let clean = rest.trim_matches('/');
                        return !clean.is_empty() && clean != ".";
                    }
                }

                // Project build-cache subdirectories (`/home/<user>/<project>/target/debug/incremental`, etc.)
                if let Some((project, proj_rel)) = user_rel.split_once('/') {
                    if !project.is_empty() && !project.starts_with('.') {
                        let clean_rel = proj_rel.trim_end_matches('/');
                        for cache_dir in [
                            "target/debug/incremental",
                            "target/release/incremental",
                            "node_modules/.cache",
                            ".pytest_cache",
                            "__pycache__",
                        ] {
                            if clean_rel == cache_dir
                                || clean_rel
                                    .strip_prefix(cache_dir)
                                    .is_some_and(|s| s.starts_with('/'))
                            {
                                return true;
                            }
                        }
                    }
                }
            }
        }
    }

    false
}

/// Extracts active shell command substitutions (`$(...)` and `` `...` ``) that are not inside
/// single quotes (`'...'`) or comments, including substitutions inside double-quoted strings.
/// Returns `Err(())` when an active substitution is left unclosed so the caller fails closed.
fn extract_active_substitutions(cmd: &str) -> std::result::Result<Vec<String>, ()> {
    let mut subs = Vec::new();
    let mut chars = cmd.chars().peekable();
    let mut in_single = false;
    let mut in_double = false;
    let mut at_word_boundary = true;

    while let Some(c) = chars.next() {
        if in_single {
            if c == '\'' {
                in_single = false;
            }
            at_word_boundary = false;
            continue;
        }

        if !in_double && c == '#' && at_word_boundary {
            for nxt in chars.by_ref() {
                if nxt == '\n' {
                    break;
                }
            }
            at_word_boundary = true;
            continue;
        }

        if c == '\\' {
            if in_double {
                if let Some(&nxt) = chars.peek() {
                    if matches!(nxt, '"' | '\\' | '$' | '`') {
                        let _ = chars.next();
                    }
                }
            } else {
                let _ = chars.next();
            }
            at_word_boundary = false;
            continue;
        }

        if !in_double && c == '\'' {
            in_single = true;
            at_word_boundary = false;
            continue;
        }

        if c == '"' {
            in_double = !in_double;
            at_word_boundary = false;
            continue;
        }

        if c == '`' {
            let mut body = String::new();
            let mut closed = false;
            while let Some(bc) = chars.next() {
                if bc == '\\' {
                    if let Some(&nxt) = chars.peek() {
                        if matches!(nxt, '`' | '$' | '\\') {
                            body.push(chars.next().unwrap());
                            continue;
                        }
                    }
                    body.push(bc);
                    continue;
                }
                if bc == '`' {
                    closed = true;
                    break;
                }
                body.push(bc);
            }
            if !closed {
                return Err(());
            }
            subs.push(body);
            at_word_boundary = false;
            continue;
        }

        if c == '$' && chars.peek() == Some(&'(') {
            let _ = chars.next(); // consume '('
            let mut body = String::new();
            let mut paren_depth = 1usize;
            let mut sub_single = false;
            let mut sub_double = false;
            while let Some(sc) = chars.next() {
                if sub_single {
                    if sc == '\'' {
                        sub_single = false;
                    }
                    body.push(sc);
                    continue;
                }
                if sc == '\\' {
                    body.push(sc);
                    if let Some(nxt) = chars.next() {
                        body.push(nxt);
                    }
                    continue;
                }
                if !sub_double && sc == '\'' {
                    sub_single = true;
                    body.push(sc);
                    continue;
                }
                if sc == '"' {
                    sub_double = !sub_double;
                    body.push(sc);
                    continue;
                }
                if !sub_double && sc == '(' {
                    paren_depth += 1;
                    body.push(sc);
                    continue;
                }
                if !sub_double && sc == ')' {
                    paren_depth -= 1;
                    if paren_depth == 0 {
                        break;
                    }
                    body.push(sc);
                    continue;
                }
                body.push(sc);
            }
            if paren_depth != 0 {
                return Err(());
            }
            subs.push(body);
            at_word_boundary = false;
            continue;
        }

        at_word_boundary = c.is_ascii_whitespace() || matches!(c, ';' | '&' | '|' | '(' | ')');
    }

    Ok(subs)
}

fn split_unquoted_shell_statements(cmd: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut chars = cmd.chars().peekable();
    let mut in_single = false;
    let mut in_double = false;

    while let Some(c) = chars.next() {
        if in_single {
            if c == '\'' {
                in_single = false;
            }
            cur.push(c);
            continue;
        }
        if in_double {
            if c == '\\' {
                cur.push(c);
                if let Some(nxt) = chars.next() {
                    cur.push(nxt);
                }
                continue;
            }
            if c == '"' {
                in_double = false;
            }
            cur.push(c);
            continue;
        }

        match c {
            '\\' => {
                if let Some(nxt) = chars.next() {
                    if nxt != '\n' {
                        cur.push(c);
                        cur.push(nxt);
                    }
                }
            }
            '\'' => {
                in_single = true;
                cur.push(c);
            }
            '"' => {
                in_double = true;
                cur.push(c);
            }
            '#' if cur.trim().is_empty() || cur.ends_with(char::is_whitespace) => {
                // Comment to end of line
                for nxt in chars.by_ref() {
                    if nxt == '\n' {
                        break;
                    }
                }
                if !cur.trim().is_empty() {
                    out.push(std::mem::take(&mut cur));
                }
            }
            ';' | '\n' | '(' | ')' => {
                if !cur.trim().is_empty() {
                    out.push(std::mem::take(&mut cur));
                }
            }
            '&' => {
                if chars.peek() == Some(&'&') {
                    let _ = chars.next();
                }
                if !cur.trim().is_empty() {
                    out.push(std::mem::take(&mut cur));
                }
            }
            '|' => {
                if chars.peek() == Some(&'|') {
                    let _ = chars.next();
                }
                if !cur.trim().is_empty() {
                    out.push(std::mem::take(&mut cur));
                }
            }
            _ => cur.push(c),
        }
    }
    if !cur.trim().is_empty() {
        out.push(cur);
    }
    out
}

fn tokenize_shell_words(stmt: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut cur = String::new();
    let mut has_token = false;
    let mut chars = stmt.chars().peekable();
    let mut in_single = false;
    let mut in_double = false;

    while let Some(c) = chars.next() {
        if in_single {
            if c == '\'' {
                in_single = false;
            } else {
                cur.push(c);
            }
            has_token = true;
            continue;
        }
        if in_double {
            if c == '\\' {
                if let Some(&nxt) = chars.peek() {
                    if matches!(nxt, '"' | '\\' | '$' | '`') {
                        cur.push(chars.next().unwrap());
                        has_token = true;
                        continue;
                    }
                }
                cur.push(c);
                has_token = true;
                continue;
            }
            if c == '"' {
                in_double = false;
            } else {
                cur.push(c);
            }
            has_token = true;
            continue;
        }

        if c.is_ascii_whitespace() {
            if has_token {
                words.push(std::mem::take(&mut cur));
                has_token = false;
            }
            continue;
        }
        match c {
            '\'' => {
                in_single = true;
                has_token = true;
            }
            '"' => {
                in_double = true;
                has_token = true;
            }
            '\\' => {
                if let Some(nxt) = chars.next() {
                    cur.push(nxt);
                    has_token = true;
                }
            }
            _ => {
                cur.push(c);
                has_token = true;
            }
        }
    }
    if has_token {
        words.push(cur);
    }
    words
}

/// CLI entrypoint for `virtual-machine-worker antigravity-hook` (`PreToolUse` safety gate).
pub fn run_antigravity_hook(dir: Option<PathBuf>) -> Result<()> {
    let support = dir.unwrap_or_else(support_dir);
    let mut raw = String::new();
    io::stdin().read_to_string(&mut raw)?;
    let out = match serde_json::from_str::<Value>(raw.trim()) {
        Ok(val) => evaluate_antigravity_hook_json(&support, &val),
        Err(_) => json!({}),
    };
    let mut stdout = io::stdout().lock();
    serde_json::to_writer(&mut stdout, &out)?;
    stdout.write_all(b"\n")?;
    stdout.flush()?;
    Ok(())
}
