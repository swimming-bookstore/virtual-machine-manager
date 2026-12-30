//! Pure-Rust UI logic for Wizard steps, byte formatting, storage scale layout, side panel bounds,
//! and Settings window tab persistence (`settings-ui.json`).

use std::fs;
use std::path::Path;

use anyhow::Result;
use serde::{Deserialize, Serialize};

pub const SETTINGS_UI_FILE: &str = "settings-ui.json";
pub const DEFAULT_SETTINGS_TAB: &str = "ports";

#[derive(Debug, Deserialize, Serialize)]
struct SettingsUiState {
    #[serde(rename = "selectedTab")]
    selected_tab: String,
}

fn normalize_settings_tab(raw: &str) -> &'static str {
    match raw.trim() {
        "plugins" => "plugins",
        _ => DEFAULT_SETTINGS_TAB,
    }
}

pub fn load_settings_tab(dir: &Path) -> &'static str {
    let path = dir.join(SETTINGS_UI_FILE);
    let Ok(text) = fs::read_to_string(&path) else {
        return DEFAULT_SETTINGS_TAB;
    };
    let Ok(state) = serde_json::from_str::<SettingsUiState>(&text) else {
        return DEFAULT_SETTINGS_TAB;
    };
    normalize_settings_tab(&state.selected_tab)
}

pub fn save_settings_tab(dir: &Path, tab: &str) -> Result<()> {
    let normalized = normalize_settings_tab(tab);
    fs::create_dir_all(dir)?;
    let path = dir.join(SETTINGS_UI_FILE);
    let body = serde_json::to_vec(&SettingsUiState {
        selected_tab: normalized.to_string(),
    })?;
    crate::write_atomic(&path, &body)?;
    Ok(())
}

pub const SHOWN_STEPS: [&str; 3] = ["download", "partition", "snapshot"];

pub const INITIAL_STEPS: [(&str, &str); 13] = [
    ("key", "Download OpenPGP keyring"),
    ("sums", "Download checksums file"),
    ("sign", "Download signature file"),
    ("check", "Verify signature"),
    ("download", "Download ISO"),
    ("verify", "Verify checksum"),
    ("sshkey", "Prepare the host key"),
    ("preseed", "Prepare preseed disk"),
    ("disk", "Prepare the guest disk"),
    ("patch", "Prepare installer"),
    ("partition", "Install guest"),
    ("ssh", "Verify with host key"),
    ("snapshot", "Create snapshot"),
];

pub fn step_face(id: &str) -> &'static str {
    match id {
        "sshkey" | "preseed" | "disk" | "patch" | "partition" | "ssh" => "partition",
        "snapshot" => "snapshot",
        _ => "download",
    }
}

pub fn step_status(id: &str, state: &str) -> &'static str {
    match (id, state) {
        ("download", "now") => "Downloading",
        ("download", "done") => "Downloaded",
        ("download", "fail") => "Failed",
        ("partition", "now") => "Installing",
        ("partition", "done") => "Installed",
        ("partition", "fail") => "Failed",
        ("snapshot", "now") => "Saving",
        ("snapshot", "done") => "Saved",
        ("snapshot", "fail") => "Failed",
        _ => "Waiting",
    }
}

pub fn display_step_state(face_id: &str, steps: &[(&str, &str)], cancelled: bool) -> &'static str {
    let mut any = false;
    let mut all_done = true;
    let mut any_done = false;
    let mut any_now = false;
    for &(id, state) in steps {
        if step_face(id) != face_id {
            continue;
        }
        any = true;
        if state == "fail" {
            return "fail";
        }
        if state == "now" {
            any_now = true;
        }
        if state == "done" {
            any_done = true;
        } else {
            all_done = false;
        }
    }
    if any_now {
        "now"
    } else if any && all_done {
        "done"
    } else if !cancelled && any_done {
        "now"
    } else {
        "wait"
    }
}

pub fn format_byte_count(n: f64) -> String {
    let mb = 1024.0 * 1024.0;
    let gb = mb * 1024.0;
    if n >= gb {
        format!("{:.1} GB", n / gb)
    } else if n >= mb {
        format!("{:.0} MB", n / mb)
    } else {
        format!("{:.0} KB", (n / 1024.0).max(0.0))
    }
}

pub fn storage_minimum_center_x(
    width: f64,
    minimum: i64,
    maximum: i64,
    min_width: f64,
    max_width: f64,
    knob_inset: f64,
    min_gap: f64,
) -> f64 {
    let fraction = if maximum > 0 {
        (minimum as f64 / maximum as f64).clamp(0.0, 1.0)
    } else {
        0.0
    };
    let track_width = (width - 2.0 * knob_inset).max(0.0);
    let ideal_center = knob_inset + fraction * track_width;
    let min_center = min_width / 2.0;
    let max_center = width - max_width - min_gap - min_width / 2.0;
    if min_center <= max_center {
        ideal_center.clamp(min_center, max_center)
    } else {
        width / 2.0
    }
}

pub fn clamped_side_panel_width(
    width: f64,
    container_width: f64,
    min_width: f64,
    max_width: f64,
    min_main_width: f64,
) -> f64 {
    if container_width <= 0.0 {
        return width;
    }
    let max_allowed = (container_width - min_main_width).max(0.0);
    if max_allowed < min_width {
        return max_allowed;
    }
    width.max(min_width).min(max_width.min(max_allowed))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn step_states_and_layout_math_match_ui_contracts() {
        assert_eq!(step_status("download", "now"), "Downloading");
        assert_eq!(step_status("partition", "done"), "Installed");
        assert_eq!(step_status("snapshot", "fail"), "Failed");
        assert_eq!(
            display_step_state("partition", &[("sshkey", "done"), ("patch", "wait")], false),
            "now"
        );
        assert_eq!(
            display_step_state("partition", &[("sshkey", "done"), ("patch", "wait")], true),
            "wait"
        );
        assert_eq!(format_byte_count(52_428_800.0), "50 MB");
        assert_eq!(
            clamped_side_panel_width(480.0, 1200.0, 320.0, 820.0, 320.0),
            480.0
        );
        assert_eq!(
            clamped_side_panel_width(480.0, 660.0, 320.0, 820.0, 320.0),
            340.0
        );
    }

    #[test]
    fn settings_tab_persistence_round_trips_and_defaults_safely() {
        let dir = std::env::temp_dir().join(format!("vmm-ui-settings-tab-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(load_settings_tab(&dir), "ports");
        save_settings_tab(&dir, "plugins").unwrap();
        assert_eq!(load_settings_tab(&dir), "plugins");
        save_settings_tab(&dir, "ports").unwrap();
        assert_eq!(load_settings_tab(&dir), "ports");
        save_settings_tab(&dir, "unknown-tab").unwrap();
        assert_eq!(load_settings_tab(&dir), "ports");
        let _ = fs::remove_dir_all(&dir);
    }
}
