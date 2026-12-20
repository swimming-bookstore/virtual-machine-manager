//! Per-VM maintenance memory (`vmm-memory`) stored beside `disk.img` at `machines/<VM>/memory/`.
//!
//! Combines human-editable Markdown (`MEMORY.md`, `SOUL.md`, `skills/*.md`, `daily/YYYY-MM-DD.md`)
//! with a local SQLite WAL + FTS5 BM25 index (`memory.sqlite`) — zero mutexes, zero subprocesses.

use std::collections::BTreeSet;
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};
use clap::{Parser, Subcommand};
use serde_json::{json, Value};

use crate::sqlite::Db;
use crate::{json_opt_str as opt_str, mcp, plugin, snapshot, write_atomic};

pub const MEMORY_BUDGET_CHARS: usize = 4_096;
pub const PLUGIN_ID: &str = "vmm-memory";
pub const TOOL_NAME: &str = "virtual_machine_memory";

pub struct VmVault {
    pub vm_name: String,
    pub vm_key: String,
    pub dir: PathBuf,
    db: Db,
}

impl VmVault {
    pub fn open_for_vm(vmm_dir: &Path, vm_query: &str) -> Result<Self> {
        let entry = snapshot::resolve_machine(vmm_dir, vm_query)?;
        let disk_path = Path::new(&entry.disk);
        if !plugin::is_enabled_or_default(vmm_dir, disk_path, PLUGIN_ID) {
            bail!("memory is turned off for virtual machine '{}'", entry.name);
        }
        let vm_dir = disk_path
            .parent()
            .ok_or_else(|| anyhow!("virtual machine '{}' has no directory", entry.name))?;
        Self::open_at(entry.name, entry.key, vm_dir.join("memory"))
    }

    fn open_at(vm_name: String, vm_key: String, dir: PathBuf) -> Result<Self> {
        fs::create_dir_all(dir.join("skills"))?;
        fs::create_dir_all(dir.join("daily"))?;
        let db = Db::open(&dir.join("memory.sqlite"))?;
        db.exec(
            "CREATE TABLE IF NOT EXISTS docs (
                path TEXT PRIMARY KEY,
                layer TEXT NOT NULL,
                title TEXT NOT NULL,
                mtime_ns INTEGER NOT NULL,
                byte_len INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS episodes (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                kind TEXT NOT NULL,
                summary TEXT NOT NULL,
                details TEXT NOT NULL,
                tags TEXT NOT NULL,
                consolidated INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL,
                day TEXT NOT NULL
            );
            CREATE VIRTUAL TABLE IF NOT EXISTS fts USING fts5(
                ref_id UNINDEXED,
                layer UNINDEXED,
                path UNINDEXED,
                title,
                body,
                tokenize = 'unicode61'
            );",
        )?;
        Ok(Self {
            vm_name,
            vm_key,
            dir,
            db,
        })
    }

    /// Re-index any manually edited, added, or removed Markdown files into SQLite FTS5.
    pub fn sync_files(&self) -> Result<()> {
        let mut seen = BTreeSet::new();
        for (rel, title) in [("SOUL.md", "SOUL.md"), ("MEMORY.md", "MEMORY.md")] {
            let full = self.dir.join(rel);
            if full.is_file() {
                self.sync_one("semantic", rel, title, &full, &mut seen)?;
            }
        }
        for fname in list_md_files(&self.dir.join("skills")) {
            let rel = format!("skills/{fname}");
            let title = fname.trim_end_matches(".md");
            self.sync_one("skills", &rel, title, &self.dir.join(&rel), &mut seen)?;
        }

        let mut existing = Vec::new();
        let mut stmt = self.db.prepare("SELECT path FROM docs")?;
        while stmt.step()? {
            existing.push(stmt.col_str(0));
        }
        drop(stmt);

        let to_remove: Vec<String> = existing
            .into_iter()
            .filter(|path| !seen.contains(path))
            .collect();
        if !to_remove.is_empty() {
            self.db.with_immediate_tx(|| {
                for path in &to_remove {
                    self.remove_doc(path)?;
                }
                Ok(())
            })?;
        }
        Ok(())
    }

    fn sync_one(
        &self,
        layer: &str,
        rel: &str,
        title: &str,
        full: &Path,
        seen: &mut BTreeSet<String>,
    ) -> Result<()> {
        seen.insert(rel.to_string());
        let meta = fs::metadata(full)?;
        let byte_len = i64::try_from(meta.len()).unwrap_or(0);
        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .and_then(|d| i64::try_from(d.as_nanos()).ok())
            .unwrap_or(0);

        let mut chk = self
            .db
            .prepare("SELECT mtime_ns, byte_len FROM docs WHERE path = ?1")?;
        chk.bind_str(1, rel)?;
        if chk.step()? && chk.col_i64(0) == mtime_ns && chk.col_i64(1) == byte_len {
            return Ok(());
        }
        drop(chk);

        let body = fs::read_to_string(full).unwrap_or_default();
        self.db.with_immediate_tx(|| {
            self.remove_doc(rel)?;

            let mut ins = self.db.prepare(
                "INSERT INTO docs (path, layer, title, mtime_ns, byte_len)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?;
            ins.bind_str(1, rel)?;
            ins.bind_str(2, layer)?;
            ins.bind_str(3, title)?;
            ins.bind_i64(4, mtime_ns)?;
            ins.bind_i64(5, byte_len)?;
            ins.run()?;

            if !body.trim().is_empty() {
                let ref_id = format!("doc:{rel}");
                let mut fts = self.db.prepare(
                    "INSERT INTO fts (ref_id, layer, path, title, body)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                )?;
                fts.bind_str(1, &ref_id)?;
                fts.bind_str(2, layer)?;
                fts.bind_str(3, rel)?;
                fts.bind_str(4, title)?;
                fts.bind_str(5, &body)?;
                fts.run()?;
            }
            Ok(())
        })
    }

    fn remove_doc(&self, rel: &str) -> Result<()> {
        let ref_id = format!("doc:{rel}");
        let mut d1 = self.db.prepare("DELETE FROM docs WHERE path = ?1")?;
        d1.bind_str(1, rel)?;
        d1.run()?;
        let mut d2 = self.db.prepare("DELETE FROM fts WHERE ref_id = ?1")?;
        d2.bind_str(1, &ref_id)?;
        d2.run()?;
        Ok(())
    }

    pub fn bootstrap(&self, max_chars: usize) -> Result<Value> {
        self.sync_files()?;
        let cap = if max_chars == 0 { 8_000 } else { max_chars };
        let soul = read_trimmed(&self.dir.join("SOUL.md"));
        let mem = read_trimmed(&self.dir.join("MEMORY.md"));
        let skills = list_skill_names(&self.dir);
        let recent = self.recent_episodes(5)?;

        let mut sections = Vec::new();
        if !soul.is_empty() {
            sections.push(format!("## SOUL.md (`{}`)\n{soul}", self.vm_name));
        }
        if !mem.is_empty() {
            sections.push(format!("## MEMORY.md (`{}`)\n{mem}", self.vm_name));
        }
        if !skills.is_empty() {
            sections.push(format!(
                "## skills/ (read via `get` with `path: \"skills/<name>.md\"`)\n- {}",
                skills.join(", ")
            ));
        }
        if !recent.is_empty() {
            let lines: Vec<String> = recent
                .iter()
                .map(|ep| {
                    format!(
                        "- [{}] ({}) {}",
                        ep["refId"].as_str().unwrap_or(""),
                        ep["kind"].as_str().unwrap_or(""),
                        ep["summary"].as_str().unwrap_or("")
                    )
                })
                .collect();
            sections.push(format!("## Recent Maintenance\n{}", lines.join("\n")));
        }

        let mut prompt = sections.join("\n\n");
        let truncated = prompt.chars().count() > cap;
        if truncated {
            prompt = prompt.chars().take(cap).collect::<String>() + "\n…[truncated]";
        }

        Ok(json!({
            "vm": self.vm_name,
            "vmKey": self.vm_key,
            "empty": prompt.is_empty(),
            "truncated": truncated,
            "skills": skills,
            "recentEpisodes": recent,
            "prompt": prompt,
        }))
    }

    pub fn search(&self, query: &str, layer: Option<&str>, limit: usize) -> Result<Vec<Value>> {
        self.sync_files()?;
        let fts_q = build_fts_query(query);
        if fts_q.is_empty() {
            bail!("search query must contain at least one word or number");
        }
        let lim = i64::try_from(limit.clamp(1, 50)).unwrap_or(10);
        let lf = layer.map(str::trim).filter(|l| !l.is_empty() && *l != "all");

        let mut sql = String::from(
            "SELECT ref_id, layer, path, title, snippet(fts, 4, '[', ']', '…', 18), bm25(fts)
             FROM fts WHERE fts MATCH ?1",
        );
        if lf.is_some() {
            sql.push_str(" AND layer = ?2");
        }
        sql.push_str(" ORDER BY bm25(fts) LIMIT ");
        sql.push_str(&lim.to_string());

        let mut stmt = self.db.prepare(&sql)?;
        stmt.bind_str(1, &fts_q)?;
        if let Some(layer_val) = lf {
            stmt.bind_str(2, layer_val)?;
        }

        let mut hits = Vec::new();
        while stmt.step()? {
            hits.push(json!({
                "vm": self.vm_name,
                "refId": stmt.col_str(0),
                "layer": stmt.col_str(1),
                "path": stmt.col_str(2),
                "title": stmt.col_str(3),
                "snippet": stmt.col_str(4),
            }));
        }
        Ok(hits)
    }

    pub fn get(&self, path: Option<&str>, id: Option<&str>) -> Result<Value> {
        if let Some(raw_id) = id.map(str::trim).filter(|s| !s.is_empty()) {
            if let Some(rel) = raw_id.strip_prefix("doc:") {
                return self.get_file(rel);
            }
            let num: i64 = raw_id
                .strip_prefix("ep:")
                .unwrap_or(raw_id)
                .parse()
                .map_err(|_| anyhow!("invalid episode id '{raw_id}'"))?;
            let mut stmt = self.db.prepare(
                "SELECT id, kind, summary, details, tags, consolidated, created_at, day
                 FROM episodes WHERE id = ?1",
            )?;
            stmt.bind_i64(1, num)?;
            if !stmt.step()? {
                bail!("episode '{raw_id}' not found");
            }
            return Ok(json!({
                "vm": self.vm_name,
                "id": stmt.col_i64(0),
                "refId": format!("ep:{}", stmt.col_i64(0)),
                "kind": stmt.col_str(1),
                "summary": stmt.col_str(2),
                "details": stmt.col_str(3),
                "tags": split_tags(&stmt.col_str(4)),
                "consolidated": stmt.col_i64(5) != 0,
                "createdAt": stmt.col_i64(6),
                "day": stmt.col_str(7),
            }));
        }

        let rel = path
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("MEMORY.md");
        self.get_file(rel)
    }

    fn get_file(&self, rel: &str) -> Result<Value> {
        validate_rel_path(rel)?;
        let full = self.dir.join(rel);
        if !full.is_file() {
            bail!("'{}' does not exist for '{}'", rel, self.vm_name);
        }
        let content = fs::read_to_string(&full)?;
        Ok(json!({
            "vm": self.vm_name,
            "path": rel,
            "chars": content.chars().count(),
            "content": content,
        }))
    }

    pub fn write(
        &self,
        target: &str,
        mode: Option<&str>,
        content: &str,
        name: Option<&str>,
    ) -> Result<Value> {
        let rel = match target.to_ascii_lowercase().as_str() {
            "soul" => "SOUL.md".to_string(),
            "memory" => "MEMORY.md".to_string(),
            "skill" => {
                let raw = name
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or_else(|| anyhow!("'name' is required when target is 'skill'"))?;
                let slug = slugify(raw.trim_end_matches(".md"));
                if slug.is_empty() {
                    bail!("invalid skill name '{raw}'");
                }
                format!("skills/{slug}.md")
            }
            "daily" => {
                let day = name
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| today_utc().0);
                let clean = day.trim_end_matches(".md");
                validate_day_slug(clean)?;
                format!("daily/{clean}.md")
            }
            other => bail!("unknown target '{other}' (expected memory, soul, skill, or daily)"),
        };

        let full = self.dir.join(&rel);
        if let Some(parent) = full.parent() {
            fs::create_dir_all(parent)?;
        }
        let append = mode.is_some_and(|m| m.eq_ignore_ascii_case("append"));
        let new_body = if append && full.is_file() {
            let mut cur = fs::read_to_string(&full)?;
            if !cur.is_empty() && !cur.ends_with('\n') {
                cur.push('\n');
            }
            cur.push_str(content.trim_end());
            cur.push('\n');
            cur
        } else {
            let mut s = content.trim_end().to_string();
            if !s.is_empty() {
                s.push('\n');
            }
            s
        };

        write_atomic(&full, new_body.as_bytes())?;
        self.sync_files()?;

        let chars = new_body.chars().count();
        let is_mem = rel == "MEMORY.md";
        let over = is_mem && chars > MEMORY_BUDGET_CHARS;
        let mut out = json!({
            "vm": self.vm_name,
            "path": rel,
            "mode": if append { "append" } else { "replace" },
            "chars": chars,
        });
        if is_mem {
            out["budgetChars"] = json!(MEMORY_BUDGET_CHARS);
            out["overBudget"] = json!(over);
        }
        Ok(out)
    }

    pub fn log_episode(
        &self,
        kind: Option<&str>,
        summary: &str,
        details: Option<&str>,
        tags: Option<&[String]>,
    ) -> Result<Value> {
        let summary = summary.trim();
        if summary.is_empty() {
            bail!("'summary' cannot be empty");
        }
        let kind = kind
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("observation");
        let details = details.map(str::trim).unwrap_or("");
        let tags_csv = tags
            .map(|t| {
                t.iter()
                    .map(|s| s.trim())
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
                    .join(",")
            })
            .unwrap_or_default();

        let (day, ts, hhmm) = today_utc();
        let daily_rel = format!("daily/{day}.md");
        let fts_body = if details.is_empty() {
            format!("{summary} {tags_csv}")
        } else {
            format!("{summary}\n{details}\n{tags_csv}")
        };
        let (id, ref_id) = self.db.with_immediate_tx(|| {
            let mut ins = self.db.prepare(
                "INSERT INTO episodes (kind, summary, details, tags, consolidated, created_at, day)
                 VALUES (?1, ?2, ?3, ?4, 0, ?5, ?6)",
            )?;
            ins.bind_str(1, kind)?;
            ins.bind_str(2, summary)?;
            ins.bind_str(3, details)?;
            ins.bind_str(4, &tags_csv)?;
            ins.bind_i64(5, ts)?;
            ins.bind_str(6, &day)?;
            ins.run()?;
            let id = self.db.last_insert_rowid();
            let ref_id = format!("ep:{id}");

            let mut fts = self.db.prepare(
                "INSERT INTO fts (ref_id, layer, path, title, body)
                 VALUES (?1, 'episodic', ?2, ?3, ?4)",
            )?;
            fts.bind_str(1, &ref_id)?;
            fts.bind_str(2, &daily_rel)?;
            fts.bind_str(3, summary)?;
            fts.bind_str(4, &fts_body)?;
            fts.run()?;
            Ok((id, ref_id))
        })?;

        let daily_path = self.dir.join(&daily_rel);
        let mut md = if daily_path.is_file() {
            fs::read_to_string(&daily_path)?
        } else {
            format!("# {day} — {}\n\n", self.vm_name)
        };
        md.push_str(&format!("- **{hhmm} UTC** `[{kind}]` (`{ref_id}`): {summary}\n"));
        if !details.is_empty() {
            for line in details.lines() {
                md.push_str(&format!("  {line}\n"));
            }
        }
        write_atomic(&daily_path, md.as_bytes())?;

        Ok(json!({
            "vm": self.vm_name,
            "id": id,
            "refId": ref_id,
            "day": day,
            "path": daily_rel,
        }))
    }

    pub fn forget(&self, id: Option<&str>, path: Option<&str>, query: Option<&str>) -> Result<Value> {
        if let Some(raw_id) = id.map(str::trim).filter(|s| !s.is_empty()) {
            let ep_id: i64 = raw_id
                .strip_prefix("ep:")
                .unwrap_or(raw_id)
                .parse()
                .map_err(|_| anyhow!("invalid episode id '{raw_id}'"))?;
            let ref_id = format!("ep:{ep_id}");
            let removed = self.db.with_immediate_tx(|| {
                let mut d1 = self.db.prepare("DELETE FROM episodes WHERE id = ?1")?;
                d1.bind_i64(1, ep_id)?;
                d1.run()?;
                let removed = self.db.changes();
                let mut d2 = self.db.prepare("DELETE FROM fts WHERE ref_id = ?1")?;
                d2.bind_str(1, &ref_id)?;
                d2.run()?;
                Ok(removed)
            })?;
            return Ok(json!({ "vm": self.vm_name, "forgottenEpisodes": removed, "refId": ref_id }));
        }

        if let Some(rel) = path.map(str::trim).filter(|s| !s.is_empty()) {
            validate_rel_path(rel)?;
            let full = self.dir.join(rel);
            let existed = full.is_file();
            if existed {
                fs::remove_file(&full)?;
            }
            self.sync_files()?;
            return Ok(json!({ "vm": self.vm_name, "deletedPath": rel, "existed": existed }));
        }

        if let Some(q) = query.map(str::trim).filter(|s| !s.is_empty()) {
            let fts_q = build_fts_query(q);
            if fts_q.is_empty() {
                bail!("invalid forget query");
            }
            let mut refs = Vec::new();
            let mut stmt = self
                .db
                .prepare("SELECT ref_id FROM fts WHERE fts MATCH ?1 AND layer = 'episodic'")?;
            stmt.bind_str(1, &fts_q)?;
            while stmt.step()? {
                refs.push(stmt.col_str(0));
            }
            drop(stmt);

            let removed = self.db.with_immediate_tx(|| {
                let mut removed = 0usize;
                for r in &refs {
                    if let Some(num) = r.strip_prefix("ep:").and_then(|s| s.parse::<i64>().ok()) {
                        let mut d1 = self.db.prepare("DELETE FROM episodes WHERE id = ?1")?;
                        d1.bind_i64(1, num)?;
                        d1.run()?;
                        removed += self.db.changes();
                        let mut d2 = self.db.prepare("DELETE FROM fts WHERE ref_id = ?1")?;
                        d2.bind_str(1, r)?;
                        d2.run()?;
                    }
                }
                Ok(removed)
            })?;
            return Ok(json!({ "vm": self.vm_name, "forgottenEpisodes": removed, "query": q }));
        }

        bail!("provide 'id', 'path', or 'query' to forget")
    }

    pub fn consolidate(&self, mark_up_to_id: Option<i64>) -> Result<Value> {
        self.sync_files()?;
        if let Some(max_id) = mark_up_to_id {
            let mut upd = self.db.prepare(
                "UPDATE episodes SET consolidated = 1 WHERE consolidated = 0 AND id <= ?1",
            )?;
            upd.bind_i64(1, max_id)?;
            upd.run()?;
            return Ok(json!({
                "vm": self.vm_name,
                "markedConsolidated": self.db.changes(),
                "upToId": max_id,
            }));
        }

        let mut stmt = self.db.prepare(
            "SELECT id, kind, summary, details, tags, day
             FROM episodes WHERE consolidated = 0 ORDER BY id ASC LIMIT 100",
        )?;
        let mut pending = Vec::new();
        let mut max_id = 0i64;
        while stmt.step()? {
            let id = stmt.col_i64(0);
            if id > max_id {
                max_id = id;
            }
            pending.push(json!({
                "id": id,
                "refId": format!("ep:{id}"),
                "kind": stmt.col_str(1),
                "summary": stmt.col_str(2),
                "details": stmt.col_str(3),
                "tags": split_tags(&stmt.col_str(4)),
                "day": stmt.col_str(5),
            }));
        }
        let cur = read_trimmed(&self.dir.join("MEMORY.md"));
        Ok(json!({
            "vm": self.vm_name,
            "pendingCount": pending.len(),
            "maxPendingId": if pending.is_empty() { Value::Null } else { json!(max_id) },
            "memoryChars": cur.chars().count(),
            "budgetChars": MEMORY_BUDGET_CHARS,
            "currentMemory": cur,
            "existingSkills": list_skill_names(&self.dir),
            "pendingEpisodes": pending,
        }))
    }

    pub fn files(&self) -> Value {
        let skills = list_md_files(&self.dir.join("skills"));
        let mut daily = list_md_files(&self.dir.join("daily"));
        daily.reverse();
        json!({
            "vm": self.vm_name,
            "dir": self.dir,
            "hasMemory": self.dir.join("MEMORY.md").is_file(),
            "hasSoul": self.dir.join("SOUL.md").is_file(),
            "skills": skills,
            "daily": daily,
        })
    }

    fn recent_episodes(&self, limit: usize) -> Result<Vec<Value>> {
        let mut stmt = self.db.prepare(
            "SELECT id, kind, summary, day FROM episodes ORDER BY id DESC LIMIT ?1",
        )?;
        stmt.bind_i64(1, i64::try_from(limit).unwrap_or(5))?;
        let mut out = Vec::new();
        while stmt.step()? {
            let id = stmt.col_i64(0);
            out.push(json!({
                "id": id,
                "refId": format!("ep:{id}"),
                "kind": stmt.col_str(1),
                "summary": stmt.col_str(2),
                "day": stmt.col_str(3),
            }));
        }
        out.reverse();
        Ok(out)
    }
}

pub fn clone_vm_memory(vmm_dir: &Path, from_vm: &str, to_vm: &str) -> Result<Value> {
    let src_entry = snapshot::resolve_machine(vmm_dir, from_vm)?;
    let dst_entry = snapshot::resolve_machine(vmm_dir, to_vm)?;
    let src_disk = Path::new(&src_entry.disk);
    if !plugin::is_enabled_for_machine(vmm_dir, src_disk, PLUGIN_ID) {
        return Ok(json!({ "cloned": false, "reason": "memory disabled on source VM" }));
    }
    let Some(src_vm_dir) = src_disk.parent() else {
        return Ok(json!({ "cloned": false }));
    };
    let src_mem = src_vm_dir.join("memory");
    if !src_mem.is_dir() {
        return Ok(json!({ "cloned": false, "reason": "source VM has no memory yet" }));
    }
    let dst_vm_dir = Path::new(&dst_entry.disk)
        .parent()
        .ok_or_else(|| anyhow!("destination VM has no directory"))?;
    let dst_mem = dst_vm_dir.join("memory");
    let stage_mem = crate::unique_partial_path(&dst_mem);
    let _ = fs::remove_dir_all(&stage_mem);
    let copy_res = copy_dir_clean(&src_mem, &stage_mem);
    if let Err(err) = copy_res {
        let _ = fs::remove_dir_all(&stage_mem);
        return Err(err);
    }
    if dst_mem.exists() {
        fs::remove_dir_all(&dst_mem)?;
    }
    if let Err(err) = fs::rename(&stage_mem, &dst_mem) {
        let _ = fs::remove_dir_all(&stage_mem);
        return Err(err.into());
    }
    Ok(json!({
        "cloned": true,
        "from": src_entry.name,
        "to": dst_entry.name,
    }))
}

pub fn search_vms(
    vmm_dir: &Path,
    query: &str,
    vm: Option<&str>,
    layer: Option<&str>,
    limit: usize,
) -> Result<Value> {
    let mut hits = Vec::new();
    if let Some(target) = vm.map(str::trim).filter(|s| !s.is_empty()) {
        let vault = VmVault::open_for_vm(vmm_dir, target)?;
        hits = vault.search(query, layer, limit)?;
    } else {
        for entry in snapshot::list_machines(vmm_dir) {
            let disk = Path::new(&entry.disk);
            if !plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID) {
                continue;
            }
            let Some(vm_dir) = disk.parent() else {
                continue;
            };
            if !vm_dir.join("memory").is_dir() {
                continue;
            }
            if let Ok(vault) = VmVault::open_at(entry.name, entry.key, vm_dir.join("memory")) {
                if let Ok(mut vm_hits) = vault.search(query, layer, limit) {
                    hits.append(&mut vm_hits);
                }
            }
            if hits.len() >= limit {
                hits.truncate(limit);
                break;
            }
        }
    }
    Ok(json!({
        "query": query,
        "count": hits.len(),
        "hits": hits,
    }))
}

pub fn list_vms(vmm_dir: &Path) -> Value {
    let mut items = Vec::new();
    for entry in snapshot::list_machines(vmm_dir) {
        let disk = Path::new(&entry.disk);
        let enabled = plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID);
        let mem_dir = disk.parent().map(|d| d.join("memory"));
        let (has_mem, has_soul, skills) = match &mem_dir {
            Some(d) if d.is_dir() => (
                d.join("MEMORY.md").is_file(),
                d.join("SOUL.md").is_file(),
                list_skill_names(d),
            ),
            _ => (false, false, Vec::new()),
        };
        items.push(json!({
            "vm": entry.name,
            "key": entry.key,
            "enabled": enabled,
            "hasMemory": has_mem,
            "hasSoul": has_soul,
            "skills": skills,
        }));
    }
    json!({ "machines": items })
}

// ---------------------------------------------------------------------------
// MCP Tool Definition, In-Process Dispatch & CLI Entry Point
// ---------------------------------------------------------------------------

pub fn tool_definition() -> Value {
    json!({
        "name": TOOL_NAME,
        "description": "Read and update persistent maintenance memory for a virtual machine (`machines/<VM>/memory/`): `MEMORY.md` (installed apps, services, paths, ports, backup config), `SOUL.md` (maintenance rules/guardrails), `skills/*.md` (verified upgrade/maintenance runbooks), and `daily/YYYY-MM-DD.md` logs indexed with SQLite FTS5. Call `bootstrap` before maintaining an existing VM where `memory.enabled` is true, and record package/config/service changes with `log` or `write`.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["bootstrap", "search", "get", "write", "log", "forget", "consolidate", "list", "enable_vm", "disable_vm"],
                    "description": "Operation: 'bootstrap' (load VM SOUL.md + MEMORY.md + skills list), 'search' (BM25 search in one VM or across all VMs when 'vm' is omitted), 'get' (read file or episode), 'write' (update memory/soul/skill/daily), 'log' (record maintenance change/fix), 'forget' (delete episode/file), 'consolidate' (review unconsolidated logs or mark consolidated), 'list' (list VMs and memory status), 'enable_vm' / 'disable_vm' (turn Maintenance Memory on/off for this VM)."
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

fn req_vm(args: &Value) -> Result<String> {
    opt_str(args, "vm").ok_or_else(|| anyhow!("'vm' (virtual machine name or key) is required"))
}

pub fn dispatch_tool(vmm_dir: &Path, args: &Value) -> Result<Value> {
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
            search_vms(vmm_dir, &query, vm.as_deref(), layer.as_deref(), limit)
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
        "list" => Ok(list_vms(vmm_dir)),
        "enable_vm" | "disable_vm" => {
            let vm = req_vm(args)?;
            let entry = snapshot::resolve_machine(vmm_dir, &vm)?;
            let disk = Path::new(&entry.disk);
            let turn_on = action == "enable_vm";
            plugin::set_machine_enabled(vmm_dir, disk, PLUGIN_ID, turn_on)?;
            let enabled = plugin::is_enabled_or_default(vmm_dir, disk, PLUGIN_ID);
            Ok(json!({
                "vm": entry.name,
                "key": entry.key,
                "enabled": enabled,
            }))
        }
        other => bail!(
            "unknown action '{other}' (expected bootstrap, search, get, write, log, forget, consolidate, list, enable_vm, or disable_vm)"
        ),
    }
}

#[derive(Parser)]
#[command(
    name = "vmm-memory",
    about = "Per-VM maintenance memory plugin for Virtual Machine Manager."
)]
struct Cli {
    #[arg(long, global = true, value_name = "PATH")]
    vmm_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    Mcp,
    VmmEvent,
    Bootstrap {
        #[arg(long)]
        vm: String,
        #[arg(long, default_value_t = 8000)]
        max_chars: usize,
    },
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
    Get {
        #[arg(long)]
        vm: String,
        #[arg(long)]
        path: Option<String>,
        #[arg(long)]
        id: Option<String>,
    },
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
    Consolidate {
        #[arg(long)]
        vm: String,
        #[arg(long)]
        mark_up_to: Option<i64>,
    },
    Files {
        #[arg(long)]
        vm: String,
    },
    List,
}

/// Execute `vmm-memory` CLI arguments in-process and return the JSON payload (or `Value::Null` for `mcp`/`vmm-event`).
pub fn invoke_cli(
    default_vmm_dir: &Path,
    args: &[String],
    stdin_body: Option<&str>,
) -> Result<Option<Value>> {
    let argv = std::iter::once("vmm-memory".to_string()).chain(args.iter().cloned());
    let cli = Cli::try_parse_from(argv).map_err(|e| anyhow!("{e}"))?;
    let vmm_dir = cli.vmm_dir.as_deref().unwrap_or(default_vmm_dir);
    match cli.command {
        Cmd::Mcp => {
            mcp::run_single_tool_stdio(PLUGIN_ID, tool_definition(), |tool, a| {
                if tool != TOOL_NAME {
                    bail!("unknown tool '{tool}'");
                }
                dispatch_tool(vmm_dir, a)
            })?;
            Ok(None)
        }
        Cmd::VmmEvent => {
            if let Some((src, dst)) = plugin::parse_clone_event_stdin(stdin_body)? {
                let _ = clone_vm_memory(vmm_dir, &src, &dst);
            }
            Ok(None)
        }
        Cmd::Bootstrap { vm, max_chars } => {
            Ok(Some(VmVault::open_for_vm(vmm_dir, &vm)?.bootstrap(max_chars)?))
        }
        Cmd::Search {
            query,
            vm,
            layer,
            limit,
        } => Ok(Some(search_vms(
            vmm_dir,
            &query,
            vm.as_deref(),
            layer.as_deref(),
            limit,
        )?)),
        Cmd::Get { vm, path, id } => Ok(Some(
            VmVault::open_for_vm(vmm_dir, &vm)?.get(path.as_deref(), id.as_deref())?,
        )),
        Cmd::Write {
            vm,
            target,
            mode,
            name,
            content,
        } => {
            let body = match content.or_else(|| stdin_body.map(str::to_string)) {
                Some(c) => c,
                None => {
                    let mut buf = String::new();
                    io::stdin().read_to_string(&mut buf)?;
                    buf
                }
            };
            Ok(Some(VmVault::open_for_vm(vmm_dir, &vm)?.write(
                &target,
                Some(&mode),
                &body,
                name.as_deref(),
            )?))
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
            Ok(Some(VmVault::open_for_vm(vmm_dir, &vm)?.log_episode(
                Some(&kind),
                &summary,
                details.as_deref(),
                tag_vec.as_deref(),
            )?))
        }
        Cmd::Forget {
            vm,
            id,
            path,
            query,
        } => Ok(Some(VmVault::open_for_vm(vmm_dir, &vm)?.forget(
            id.as_deref(),
            path.as_deref(),
            query.as_deref(),
        )?)),
        Cmd::Consolidate { vm, mark_up_to } => Ok(Some(
            VmVault::open_for_vm(vmm_dir, &vm)?.consolidate(mark_up_to)?,
        )),
        Cmd::Files { vm } => Ok(Some(VmVault::open_for_vm(vmm_dir, &vm)?.files())),
        Cmd::List => Ok(Some(list_vms(vmm_dir))),
    }
}

pub fn run_cli(args: &[String]) -> Result<()> {
    plugin::run_cli_json(args, invoke_cli)
}

fn copy_dir_clean(src: &Path, dst: &Path) -> Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let name = entry.file_name();
        let s = name.to_string_lossy();
        if s.ends_with("-wal")
            || s.ends_with("-shm")
            || s.ends_with(".partial")
            || s.contains(".partial.")
        {
            continue;
        }
        let ty = entry.file_type()?;
        let from = entry.path();
        let to = dst.join(&name);
        if ty.is_dir() {
            copy_dir_clean(&from, &to)?;
        } else if ty.is_file() {
            if s == "memory.sqlite" {
                let cloned_via_vacuum = Db::open(&from)
                    .and_then(|db| {
                        let _ = db.checkpoint_truncate();
                        db.vacuum_into(&to)
                    })
                    .is_ok();
                if !cloned_via_vacuum {
                    fs::copy(&from, &to)?;
                }
            } else {
                fs::copy(&from, &to)?;
            }
        }
    }
    Ok(())
}

fn slugify(raw: &str) -> String {
    let mut out = String::new();
    let mut dash = false;
    for ch in raw.trim().chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            dash = false;
        } else if (ch == '-' || ch == '_' || ch == ' ' || ch == '.') && !out.is_empty() && !dash {
            out.push('-');
            dash = true;
        }
    }
    while out.ends_with('-') {
        out.pop();
    }
    out
}

fn build_fts_query(raw: &str) -> String {
    let mut terms = Vec::new();
    let mut cur = String::new();
    for ch in raw.chars() {
        if ch.is_alphanumeric() || ch == '_' {
            cur.push(ch);
        } else if !cur.is_empty() {
            terms.push(std::mem::take(&mut cur));
        }
    }
    if !cur.is_empty() {
        terms.push(cur);
    }
    terms
        .into_iter()
        .take(16)
        .map(|t| format!("\"{t}\"*"))
        .collect::<Vec<_>>()
        .join(" ")
}

fn validate_rel_path(rel: &str) -> Result<()> {
    if rel.is_empty()
        || rel.starts_with('/')
        || rel.contains("..")
        || rel.contains('\\')
        || !rel.ends_with(".md")
    {
        bail!("invalid relative Markdown path '{rel}'");
    }
    Ok(())
}

fn validate_day_slug(s: &str) -> Result<()> {
    if s.is_empty()
        || !s
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        bail!("invalid daily note name '{s}'");
    }
    Ok(())
}

fn read_trimmed(path: &Path) -> String {
    fs::read_to_string(path)
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

pub(crate) fn list_skill_names(dir: &Path) -> Vec<String> {
    list_md_files(&dir.join("skills"))
        .into_iter()
        .map(|f| f.trim_end_matches(".md").to_string())
        .collect()
}

fn list_md_files(dir: &Path) -> Vec<String> {
    let Ok(entries) = fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut names: Vec<String> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.extension().and_then(|x| x.to_str()) == Some("md") && p.is_file())
        .filter_map(|p| p.file_name().and_then(|n| n.to_str()).map(str::to_string))
        .collect();
    names.sort();
    names
}

fn split_tags(csv: &str) -> Vec<String> {
    csv.split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn today_utc() -> (String, i64, String) {
    let secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|d| i64::try_from(d.as_secs()).ok())
        .unwrap_or(0);
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hh = rem / 3_600;
    let mm = (rem % 3_600) / 60;
    let (year, m, d) = crate::civil_from_days(days);
    (
        format!("{year:04}-{m:02}-{d:02}"),
        secs,
        format!("{hh:02}:{mm:02}"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn seed_vm(vmm_dir: &Path, name: &str, key: &str) -> PathBuf {
        let dir = vmm_dir.join("machines").join(name);
        fs::create_dir_all(&dir).unwrap();
        let disk = dir.join("disk.img");
        fs::write(&disk, b"disk").unwrap();
        fs::write(dir.join("id"), format!("{key}\n")).unwrap();
        disk
    }

    #[test]
    fn per_vm_memory_lives_beside_disk_clones_cleanly_and_honors_vm_toggle() -> Result<()> {
        let tmp = std::env::temp_dir().join(format!("vmm-vm-mem-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);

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
        fs::write(
            vault.dir.join("MEMORY.md"),
            "- Kaishi 1.5k Japanese deck active.\n",
        )?;
        let hits = search_vms(&tmp, "Kaishi", Some("My Debian Anki"), None, 5)?;
        assert_eq!(hits["count"], 1);

        // `forget` and `get_file` reject non-Markdown paths so `memory.sqlite` cannot be unlinked.
        assert!(vault.forget(None, Some("memory.sqlite"), None).is_err());
        assert!(vault.forget(None, Some("memory.sqlite-wal"), None).is_err());
        assert!(vault.dir.join("memory.sqlite").is_file());

        // Cloning VM memory checkpoints/vacuums SQLite WAL and copies into destination VM's `memory/`.
        let cloned = clone_vm_memory(&tmp, "My Debian Anki", "My Debian Anki Fork")?;
        assert_eq!(cloned["cloned"], true);
        assert!(clone_disk.parent().unwrap().join("memory/MEMORY.md").is_file());
        let fork_vault = VmVault::open_for_vm(&tmp, "My Debian Anki Fork")?;
        let fork_boot = fork_vault.bootstrap(8000)?;
        assert!(fork_boot["prompt"].as_str().unwrap().contains("Kaishi"));
        let fork_ep_hits = search_vms(&tmp, "libxcb-cursor0", Some("My Debian Anki Fork"), None, 5)?;
        assert_eq!(fork_ep_hits["count"], 1);

        // Toggling Memory off on `Disposable` blocks reads/writes for `Disposable` only.
        plugin::set_machine_enabled(&tmp, &disp_disk, PLUGIN_ID, false)?;
        assert!(VmVault::open_for_vm(&tmp, "Disposable").is_err());
        assert!(VmVault::open_for_vm(&tmp, &anki_disk.display().to_string()).is_ok());

        let _ = fs::remove_dir_all(&tmp);
        Ok(())
    }
}
