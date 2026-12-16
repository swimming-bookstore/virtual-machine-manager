//! Per-VM maintenance memory stored beside `disk.img` at `machines/<VM>/memory/`.
//!
//! Combines human-editable Markdown (`MEMORY.md`, `SOUL.md`, `skills/*.md`, `daily/YYYY-MM-DD.md`)
//! with a local SQLite WAL + FTS5 BM25 index (`memory.sqlite`) — zero mutexes.

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, Result};
use serde_json::{json, Value};
use virtual_machine_worker::{plugin, snapshot};

use crate::sqlite::Db;

pub const MEMORY_BUDGET_CHARS: usize = 4_096;
const PLUGIN_ID: &str = "vmm-memory";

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
            bail!(
                "memory is turned off for virtual machine '{}'",
                entry.name
            );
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

        for path in existing {
            if !seen.contains(&path) {
                self.remove_doc(&path)?;
            }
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

        atomic_write_str(&full, &new_body)?;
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

        let fts_body = if details.is_empty() {
            format!("{summary} {tags_csv}")
        } else {
            format!("{summary}\n{details}\n{tags_csv}")
        };
        let daily_rel = format!("daily/{day}.md");
        let mut fts = self.db.prepare(
            "INSERT INTO fts (ref_id, layer, path, title, body)
             VALUES (?1, 'episodic', ?2, ?3, ?4)",
        )?;
        fts.bind_str(1, &ref_id)?;
        fts.bind_str(2, &daily_rel)?;
        fts.bind_str(3, summary)?;
        fts.bind_str(4, &fts_body)?;
        fts.run()?;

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
        atomic_write_str(&daily_path, &md)?;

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
            let mut d1 = self.db.prepare("DELETE FROM episodes WHERE id = ?1")?;
            d1.bind_i64(1, ep_id)?;
            d1.run()?;
            let removed = self.db.changes();
            let mut d2 = self.db.prepare("DELETE FROM fts WHERE ref_id = ?1")?;
            d2.bind_str(1, &ref_id)?;
            d2.run()?;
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
    // Checkpoint WAL so `memory.sqlite` is self-contained before copying.
    if src_mem.join("memory.sqlite").is_file() {
        if let Ok(db) = Db::open(&src_mem.join("memory.sqlite")) {
            let _ = db.checkpoint_truncate();
        }
    }
    let dst_vm_dir = Path::new(&dst_entry.disk)
        .parent()
        .ok_or_else(|| anyhow!("destination VM has no directory"))?;
    let dst_mem = dst_vm_dir.join("memory");
    if dst_mem.exists() {
        fs::remove_dir_all(&dst_mem)?;
    }
    copy_dir_clean(&src_mem, &dst_mem)?;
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
            let Some(vm_dir) = disk.parent() else { continue };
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

fn copy_dir_clean(src: &Path, dst: &Path) -> Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let name = entry.file_name();
        let s = name.to_string_lossy();
        if s.ends_with("-wal") || s.ends_with("-shm") || s.ends_with(".partial") {
            continue;
        }
        let ty = entry.file_type()?;
        let from = entry.path();
        let to = dst.join(&name);
        if ty.is_dir() {
            copy_dir_clean(&from, &to)?;
        } else if ty.is_file() {
            fs::copy(&from, &to)?;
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
    if rel.is_empty() || rel.starts_with('/') || rel.contains("..") || rel.contains('\\') {
        bail!("invalid relative path '{rel}'");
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

fn list_skill_names(dir: &Path) -> Vec<String> {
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

fn atomic_write_str(dest: &Path, text: &str) -> Result<()> {
    let mut tmp = dest.as_os_str().to_os_string();
    tmp.push(".partial");
    let tmp_path = PathBuf::from(tmp);
    fs::write(&tmp_path, text.as_bytes())?;
    fs::rename(&tmp_path, dest)?;
    Ok(())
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

    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };

    (
        format!("{year:04}-{m:02}-{d:02}"),
        secs,
        format!("{hh:02}:{mm:02}"),
    )
}
