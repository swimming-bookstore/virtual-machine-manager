//! Minimal, zero-crate safe RAII wrapper over macOS's built-in `libsqlite3` (with WAL & FTS5).

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::path::Path;
use std::ptr;

use anyhow::{anyhow, bail, Result};

#[repr(C)]
struct sqlite3 {
    _private: [u8; 0],
}

#[repr(C)]
struct sqlite3_stmt {
    _private: [u8; 0],
}

const SQLITE_OK: c_int = 0;
const SQLITE_ROW: c_int = 100;
const SQLITE_DONE: c_int = 101;
const SQLITE_OPEN_READWRITE: c_int = 0x0000_0002;
const SQLITE_OPEN_CREATE: c_int = 0x0000_0004;
const SQLITE_OPEN_NOMUTEX: c_int = 0x0000_8000;

type Destructor = Option<unsafe extern "C" fn(*mut c_void)>;

#[link(name = "sqlite3")]
extern "C" {
    fn sqlite3_open_v2(
        filename: *const c_char,
        pp_db: *mut *mut sqlite3,
        flags: c_int,
        z_vfs: *const c_char,
    ) -> c_int;
    fn sqlite3_close_v2(db: *mut sqlite3) -> c_int;
    fn sqlite3_busy_timeout(db: *mut sqlite3, ms: c_int) -> c_int;
    fn sqlite3_exec(
        db: *mut sqlite3,
        sql: *const c_char,
        callback: Option<
            unsafe extern "C" fn(*mut c_void, c_int, *mut *mut c_char, *mut *mut c_char) -> c_int,
        >,
        arg: *mut c_void,
        errmsg: *mut *mut c_char,
    ) -> c_int;
    fn sqlite3_free(ptr: *mut c_void);
    fn sqlite3_errmsg(db: *mut sqlite3) -> *const c_char;
    fn sqlite3_prepare_v2(
        db: *mut sqlite3,
        z_sql: *const c_char,
        n_byte: c_int,
        pp_stmt: *mut *mut sqlite3_stmt,
        pz_tail: *mut *const c_char,
    ) -> c_int;
    fn sqlite3_bind_text(
        stmt: *mut sqlite3_stmt,
        idx: c_int,
        val: *const c_char,
        n_byte: c_int,
        destructor: Destructor,
    ) -> c_int;
    fn sqlite3_bind_int64(stmt: *mut sqlite3_stmt, idx: c_int, val: i64) -> c_int;
    fn sqlite3_step(stmt: *mut sqlite3_stmt) -> c_int;
    fn sqlite3_column_text(stmt: *mut sqlite3_stmt, col: c_int) -> *const u8;
    fn sqlite3_column_bytes(stmt: *mut sqlite3_stmt, col: c_int) -> c_int;
    fn sqlite3_column_int64(stmt: *mut sqlite3_stmt, col: c_int) -> i64;
    fn sqlite3_finalize(stmt: *mut sqlite3_stmt) -> c_int;
    fn sqlite3_last_insert_rowid(db: *mut sqlite3) -> i64;
    fn sqlite3_changes(db: *mut sqlite3) -> c_int;
}

pub struct Db {
    raw: *mut sqlite3,
}

impl Db {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let c_path = CString::new(
            path.to_str()
                .ok_or_else(|| anyhow!("non-UTF-8 SQLite path: {}", path.display()))?,
        )?;
        let mut raw: *mut sqlite3 = ptr::null_mut();
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX;
        // SAFETY: `c_path` is NUL-terminated and `raw` receives the handle even on failure.
        let rc = unsafe { sqlite3_open_v2(c_path.as_ptr(), &mut raw, flags, ptr::null()) };
        if rc != SQLITE_OK {
            let err = if raw.is_null() {
                format!("sqlite3_open_v2 error {rc}")
            } else {
                let msg = unsafe { db_err(raw) };
                unsafe { sqlite3_close_v2(raw) };
                msg
            };
            bail!("failed to open {}: {err}", path.display());
        }
        unsafe { sqlite3_busy_timeout(raw, 5_000) };
        let db = Self { raw };
        db.exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")?;
        Ok(db)
    }

    pub fn exec(&self, sql: &str) -> Result<()> {
        let c_sql = CString::new(sql)?;
        let mut errmsg: *mut c_char = ptr::null_mut();
        // SAFETY: `self.raw` is valid and any allocated `errmsg` is freed via `sqlite3_free`.
        let rc =
            unsafe { sqlite3_exec(self.raw, c_sql.as_ptr(), None, ptr::null_mut(), &mut errmsg) };
        if rc != SQLITE_OK {
            let text = if !errmsg.is_null() {
                let s = unsafe { CStr::from_ptr(errmsg) }
                    .to_string_lossy()
                    .into_owned();
                unsafe { sqlite3_free(errmsg.cast()) };
                s
            } else {
                unsafe { db_err(self.raw) }
            };
            bail!("sqlite exec error: {text}");
        }
        Ok(())
    }

    pub fn prepare(&self, sql: &str) -> Result<Stmt<'_>> {
        let mut raw: *mut sqlite3_stmt = ptr::null_mut();
        let len = c_int::try_from(sql.len()).map_err(|_| anyhow!("SQL statement too large"))?;
        // SAFETY: Passing explicit byte length allows `sqlite3_prepare_v2` to read `sql` safely.
        let rc = unsafe {
            sqlite3_prepare_v2(
                self.raw,
                sql.as_ptr().cast::<c_char>(),
                len,
                &mut raw,
                ptr::null_mut(),
            )
        };
        if rc != SQLITE_OK || raw.is_null() {
            bail!("sqlite prepare error: {}", unsafe { db_err(self.raw) });
        }
        Ok(Stmt {
            db: self,
            raw,
            pinned: Vec::new(),
        })
    }

    pub fn last_insert_rowid(&self) -> i64 {
        unsafe { sqlite3_last_insert_rowid(self.raw) }
    }

    pub fn changes(&self) -> usize {
        let n = unsafe { sqlite3_changes(self.raw) };
        usize::try_from(n).unwrap_or(0)
    }

    pub fn checkpoint_truncate(&self) -> Result<()> {
        self.exec("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    pub fn with_immediate_tx<T>(&self, f: impl FnOnce() -> Result<T>) -> Result<T> {
        self.exec("BEGIN IMMEDIATE;")?;
        match f() {
            Ok(val) => {
                self.exec("COMMIT;")?;
                Ok(val)
            }
            Err(err) => {
                let _ = self.exec("ROLLBACK;");
                Err(err)
            }
        }
    }

    pub fn vacuum_into(&self, dest: &Path) -> Result<()> {
        let dest_str = dest
            .to_str()
            .ok_or_else(|| anyhow!("non-UTF-8 SQLite destination path: {}", dest.display()))?;
        let mut stmt = self.prepare("VACUUM INTO ?1;")?;
        stmt.bind_str(1, dest_str)?;
        stmt.run()
    }
}

impl Drop for Db {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { sqlite3_close_v2(self.raw) };
            self.raw = ptr::null_mut();
        }
    }
}

pub struct Stmt<'a> {
    db: &'a Db,
    raw: *mut sqlite3_stmt,
    /// Keeps bound byte buffers alive at stable heap addresses until `sqlite3_finalize`.
    pinned: Vec<Box<[u8]>>,
}

impl<'a> Stmt<'a> {
    pub fn bind_str(&mut self, idx: i32, val: &str) -> Result<()> {
        let len = c_int::try_from(val.len()).map_err(|_| anyhow!("bound string too large"))?;
        let boxed: Box<[u8]> = val.as_bytes().into();
        let ptr = if boxed.is_empty() {
            c"".as_ptr()
        } else {
            boxed.as_ptr().cast::<c_char>()
        };
        self.pinned.push(boxed);
        // SAFETY: `boxed` remains at a stable heap address in `self.pinned` until `Stmt` drops.
        let rc = unsafe { sqlite3_bind_text(self.raw, idx, ptr, len, None) };
        if rc != SQLITE_OK {
            bail!("sqlite bind_text error: {}", unsafe { db_err(self.db.raw) });
        }
        Ok(())
    }

    pub fn bind_i64(&mut self, idx: i32, val: i64) -> Result<()> {
        let rc = unsafe { sqlite3_bind_int64(self.raw, idx, val) };
        if rc != SQLITE_OK {
            bail!(
                "sqlite bind_int64 error: {}",
                unsafe { db_err(self.db.raw) }
            );
        }
        Ok(())
    }

    /// Advance one row. Returns `Ok(true)` when a row is ready, `Ok(false)` when done.
    pub fn step(&mut self) -> Result<bool> {
        let rc = unsafe { sqlite3_step(self.raw) };
        match rc {
            SQLITE_ROW => Ok(true),
            SQLITE_DONE => Ok(false),
            _ => bail!("sqlite step error: {}", unsafe { db_err(self.db.raw) }),
        }
    }

    pub fn run(mut self) -> Result<()> {
        while self.step()? {}
        Ok(())
    }

    pub fn col_str(&self, col: i32) -> String {
        unsafe {
            let ptr = sqlite3_column_text(self.raw, col);
            if ptr.is_null() {
                return String::new();
            }
            let len = usize::try_from(sqlite3_column_bytes(self.raw, col)).unwrap_or(0);
            let slice = std::slice::from_raw_parts(ptr, len);
            String::from_utf8_lossy(slice).into_owned()
        }
    }

    pub fn col_i64(&self, col: i32) -> i64 {
        unsafe { sqlite3_column_int64(self.raw, col) }
    }
}

impl Drop for Stmt<'_> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { sqlite3_finalize(self.raw) };
            self.raw = ptr::null_mut();
        }
    }
}

unsafe fn db_err(db: *mut sqlite3) -> String {
    let ptr = unsafe { sqlite3_errmsg(db) };
    if ptr.is_null() {
        "unknown sqlite error".to_string()
    } else {
        unsafe { CStr::from_ptr(ptr) }
            .to_string_lossy()
            .into_owned()
    }
}
