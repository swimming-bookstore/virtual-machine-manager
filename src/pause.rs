//! Pause files beside a guest disk. Swift writes the Virtualization save;
//! this records that it is there and removes it on Stop.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, Result};

pub const MARKER: &str = "paused";
pub const STATE: &str = "paused.vzvmsave";
pub const PREVIEW: &str = "paused.png";

pub fn marker(disk: &Path) -> PathBuf {
    beside(disk).join(MARKER)
}

pub fn state(disk: &Path) -> PathBuf {
    beside(disk).join(STATE)
}

pub fn preview(disk: &Path) -> PathBuf {
    beside(disk).join(PREVIEW)
}

/// Both files. A marker alone is not a paused machine.
pub fn is_paused(disk: &Path) -> bool {
    marker(disk).is_file() && state(disk).is_file()
}

/// Preview image path beside `disk`, returned only while `disk` has a valid pause save.
pub fn preview_path(disk: &Path) -> Option<String> {
    if !is_paused(disk) {
        return None;
    }
    let path = preview(disk);
    path.is_file().then(|| path.display().to_string())
}

/// Record that Swift has written the save. Missing state is not paused.
pub fn mark(disk: &Path) -> Result<()> {
    if !disk.is_file() {
        bail!("guest disk is missing");
    }
    let state = state(disk);
    if !state.is_file() {
        bail!("pause state file is missing");
    }
    let dest = marker(disk);
    crate::write_atomic(&dest, b"paused\n")?;
    if !is_paused(disk) {
        bail!("pause files are missing");
    }
    crate::ssh::clear_beside(disk);
    Ok(())
}

pub fn clear(disk: &Path) -> Result<()> {
    for path in [marker(disk), state(disk), preview(disk)] {
        if path.exists() {
            fs::remove_file(&path)
                .map_err(|err| anyhow!("cannot remove {}: {err}", path.display()))?;
        }
    }
    crate::ssh::clear_beside(disk);
    Ok(())
}

fn beside(disk: &Path) -> PathBuf {
    disk.parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mark_needs_the_save_file_and_clear_removes_both() -> Result<()> {
        let dir = std::env::temp_dir().join(format!("vmm-pause-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir)?;
        let disk = dir.join("disk.img");
        fs::write(&disk, b"disk")?;
        assert!(!is_paused(&disk));
        let Err(err) = mark(&disk) else {
            bail!("expected missing pause state error");
        };
        assert!(err.to_string().contains("pause state"));
        fs::write(state(&disk), b"vz-state")?;
        mark(&disk)?;
        assert!(is_paused(&disk));
        assert!(fs::read_to_string(marker(&disk))?.starts_with("paused"));
        fs::write(preview(&disk), b"png")?;
        clear(&disk)?;
        assert!(!is_paused(&disk));
        assert!(!marker(&disk).exists());
        assert!(!state(&disk).exists());
        assert!(!preview(&disk).exists());
        clear(&disk)?;
        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}
