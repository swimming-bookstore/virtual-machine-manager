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
                let lower = cmd.to_ascii_lowercase();
                let destructive = [
                    "rm -rf",
                    "rm -fr",
                    "git reset --hard",
                    "git clean -f",
                    "mkfs.",
                    "dd if=",
                ]
                .iter()
                .any(|pat| lower.contains(pat));
                if destructive {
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
