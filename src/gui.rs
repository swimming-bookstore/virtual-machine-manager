//! General-purpose GUI automation ("Computer Use" / browser-tool-style semantic control)
//! for running Debian VMs over SSH + X11 + AT-SPI2:
//! - `snapshot`: live PNG screenshot + structured interactive accessibility tree + open windows
//! - `elements`: query interactive UI elements (buttons, links, inputs, tabs, menus) across Firefox & native apps
//! - `click_element`: find any element by label/role, auto-scroll it into view via AT-SPI2 `scrollTo`, and click its exact center
//! - `wait_for`: condition-based wait for a UI element, window title, or completed file in `~/Downloads`
//! - `batch`: run a multi-step sequence (`click_element`, `wait_ms`, `type`, `key`, `screenshot`, etc.) in a single tool call
//! - Plus low-level `screenshot`, `click`, `double_click`, `move`, `scroll`, `type`, `key`, `windows`, `focus`, `close`, `open_url`.

use std::fs;
use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use serde_json::{json, Value};

use crate::remote;
use crate::ssh::shell_quote;

#[derive(Debug)]
pub struct GuiOutcome {
    pub data: Value,
    pub png_bytes: Option<Vec<u8>>,
}

/// Embedded AT-SPI2 helper executed inside Debian to inspect interactive UI elements and
/// semantically scroll-to + click elements across both Firefox web pages and native Linux apps.
const ATSPI_HELPER_PY: &str = r#"
import json, os, subprocess, sys, time
import pyatspi

MODE = sys.argv[1]
PARAMS = json.loads(sys.argv[2])

INTERACTIVE_ROLES = {
    "button", "push button", "toggle button", "link", "entry", "password text", "text",
    "menu item", "check box", "radio button", "page tab", "combo box",
    "list item", "heading", "spin button", "menu"
}

ROLE_ALIASES = {
    "button": {"button", "push button", "toggle button"},
    "link": {"link"},
    "input": {"entry", "password text", "text", "spin button"},
    "textbox": {"entry", "password text", "text"},
    "tab": {"page tab"},
    "menu": {"menu item", "menu"},
    "checkbox": {"check box"},
    "radio": {"radio button"},
    "heading": {"heading"},
}

def role_matches(actual, wanted):
    if not wanted:
        return True
    w = wanted.strip().lower()
    a = actual.strip().lower()
    if a == w or w in a:
        return True
    return a in ROLE_ALIASES.get(w, set())

def screen_geometry():
    try:
        out = subprocess.check_output(["xdotool", "getdisplaygeometry"], text=True, timeout=2).split()
        if len(out) >= 2:
            w, h = int(out[0]), int(out[1])
            if w > 0 and h > 0:
                return w, h
    except Exception:
        pass
    return 1280, 800

SCREEN_W, SCREEN_H = screen_geometry()

def collect_elements(app_filter=None, role_filter=None, query=None, limit=150):
    desktop = pyatspi.Registry.getDesktop(0)
    results = []
    app_f = (app_filter or "").strip().lower()
    q = (query or "").strip().lower()

    for app in desktop:
        if not app:
            continue
        aname = (app.name or "").strip()
        if not aname or aname in ("xfce4-session", "xfwm4", "xfsettingsd", "spice-vdagent", "light-locker", "nm-applet", "xfce4-notifyd", "xfce4-power-manager", "wrapper-2.0"):
            continue
        if app_f and app_f not in aname.lower():
            continue

        def walk(node, depth=0):
            if depth > 24 or len(results) >= limit * 3:
                return
            try:
                role = node.getRoleName()
                name = (node.name or "").strip()
                if role in INTERACTIVE_ROLES and name:
                    if role_matches(role, role_filter) and (not q or q in name.lower()):
                        ext = node.queryComponent().getExtents(pyatspi.DESKTOP_COORDS)
                        if ext.width > 0 and ext.height > 0 and ext.x > -10000 and ext.y > -10000:
                            visible = (0 <= ext.x < SCREEN_W and 0 <= ext.y < SCREEN_H and ext.x + ext.width > 0 and ext.y + ext.height > 0)
                            results.append({
                                "app": aname,
                                "role": role,
                                "name": name[:160],
                                "x": int(ext.x),
                                "y": int(ext.y),
                                "width": int(ext.width),
                                "height": int(ext.height),
                                "centerX": int(ext.x + ext.width // 2),
                                "centerY": int(ext.y + ext.height // 2),
                                "visible": visible,
                                "_node": node,
                            })
                cc = node.childCount
                for i in range(min(cc, 120)):
                    walk(node.getChildAtIndex(i), depth + 1)
            except Exception:
                pass

        walk(app)

    # Sort visible elements first, then by vertical/horizontal order
    results.sort(key=lambda e: (not e["visible"], e["y"], e["x"]))
    return results

if MODE == "elements":
    items = collect_elements(
        app_filter=PARAMS.get("app"),
        role_filter=PARAMS.get("role"),
        query=PARAMS.get("query"),
        limit=int(PARAMS.get("limit", 120)),
    )
    out = []
    for idx, item in enumerate(items[:int(PARAMS.get("limit", 120))]):
        clean = {k: v for k, v in item.items() if k != "_node"}
        clean["index"] = idx
        out.append(clean)
    print(json.dumps({"elements": out}))
    sys.exit(0)

if MODE == "click_element":
    want_name = (PARAMS.get("name") or "").strip()
    if not want_name:
        print(json.dumps({"error": "'name' is required"}))
        sys.exit(2)
    items = collect_elements(
        app_filter=PARAMS.get("app"),
        role_filter=PARAMS.get("role"),
        query=want_name,
        limit=200,
    )
    if not items:
        print(json.dumps({"error": f"No element found matching name={want_name!r} role={PARAMS.get('role')!r} app={PARAMS.get('app')!r}"}))
        sys.exit(1)

    wl = want_name.lower()
    # Prefer exact name match, then visible, then order
    items.sort(key=lambda e: (e["name"].lower() != wl, not e["visible"], e["y"], e["x"]))
    nth = max(0, min(int(PARAMS.get("nth", 0)), len(items) - 1))
    chosen = items[nth]
    node = chosen["_node"]
    scrolled = False

    if not chosen["visible"]:
        try:
            comp = node.queryComponent()
            if hasattr(comp, "scrollTo"):
                comp.scrollTo(pyatspi.SCROLL_ANYWHERE)
                scrolled = True
                time.sleep(0.35)
                ext = comp.getExtents(pyatspi.DESKTOP_COORDS)
                chosen["x"] = int(ext.x)
                chosen["y"] = int(ext.y)
                chosen["width"] = int(ext.width)
                chosen["height"] = int(ext.height)
                chosen["centerX"] = int(ext.x + ext.width // 2)
                chosen["centerY"] = int(ext.y + ext.height // 2)
                chosen["visible"] = (0 <= ext.x < SCREEN_W and 0 <= ext.y < SCREEN_H)
        except Exception:
            pass

    cx, cy = chosen["centerX"], chosen["centerY"]
    clicked_via = "xdotool"
    if 0 <= cx < SCREEN_W and 0 <= cy < SCREEN_H:
        btn = str(int(PARAMS.get("button", 1)))
        cnt = str(int(PARAMS.get("count", 1)))
        subprocess.run(
            ["xdotool", "mousemove", "--sync", str(cx), str(cy), "click", "--repeat", cnt, "--delay", "60", btn],
            check=True,
        )
    else:
        try:
            node.queryAction().doAction(0)
            clicked_via = "atspi_action"
        except Exception as exc:
            print(json.dumps({"error": f"Element matched ({chosen['name']!r}) at ({cx},{cy}) is off-screen and doAction failed: {exc}"}))
            sys.exit(1)

    clean = {k: v for k, v in chosen.items() if k != "_node"}
    clean["scrolled"] = scrolled
    clean["clickedVia"] = clicked_via
    print(json.dumps(clean))
    sys.exit(0)

print(json.dumps({"error": f"unknown mode {MODE}"}))
sys.exit(2)
"#;

const MAX_BATCH_STEPS: usize = 30;

/// Execute a `virtual_machine_gui` action against a running Debian VM.
pub fn execute(disk: &Path, args: &Value) -> Result<GuiOutcome> {
    let action = args
        .get("action")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("'action' is required"))?;

    let screenshot_after = args
        .get("screenshotAfter")
        .or_else(|| args.get("screenshot_after"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let save_path = args
        .get("savePath")
        .or_else(|| args.get("save_path"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    remote::wait_for_ssh(disk, Duration::from_secs(30))?;
    ensure_gui_tools(disk)?;

    if action == "batch" {
        return execute_batch(disk, args, save_path, screenshot_after);
    }

    let mut desktop_ready = false;
    let outcome = execute_single_step(disk, &action, args, save_path, &mut desktop_ready)?;
    if matches!(action.as_str(), "screenshot" | "snapshot") || !screenshot_after {
        return Ok(outcome);
    }
    screenshot_after_action(disk, outcome.data, save_path, args)
}

fn ensure_desktop_once(disk: &Path, desktop_ready: &mut bool) -> Result<()> {
    if !*desktop_ready {
        ensure_desktop_session(disk)?;
        *desktop_ready = true;
    }
    Ok(())
}

fn execute_single_step(
    disk: &Path,
    action: &str,
    args: &Value,
    save_path: Option<&str>,
    desktop_ready: &mut bool,
) -> Result<GuiOutcome> {
    let data = match action {
        "screenshot" => return capture_screenshot(disk, save_path, false, args),
        "snapshot" => return capture_screenshot(disk, save_path, true, args),
        "elements" => {
            ensure_desktop_once(disk, desktop_ready)?;
            return Ok(GuiOutcome {
                data: query_elements(disk, args)?,
                png_bytes: None,
            });
        }
        "windows" => {
            return Ok(GuiOutcome {
                data: json!({ "windows": list_windows(disk)? }),
                png_bytes: None,
            });
        }
        "wait_ms" | "wait" | "sleep" => {
            let ms = args
                .get("ms")
                .or_else(|| args.get("waitMs"))
                .or_else(|| args.get("wait_ms"))
                .and_then(Value::as_u64)
                .unwrap_or(300)
                .clamp(10, 30_000);
            std::thread::sleep(Duration::from_millis(ms));
            json!({ "action": "wait_ms", "ms": ms })
        }
        "click_element" => {
            ensure_desktop_once(disk, desktop_ready)?;
            click_element(disk, args)?
        }
        "wait_for" => wait_for_condition(disk, args)?,
        "click" => {
            let (x, y) = req_coords(args)?;
            let button = args.get("button").and_then(Value::as_u64).unwrap_or(1);
            if !(1..=3).contains(&button) {
                bail!("'button' must be 1 (left), 2 (middle), or 3 (right)");
            }
            let count = args.get("count").and_then(Value::as_u64).unwrap_or(1).clamp(1, 3);
            let cmd = x11_run(&format!(
                "xdotool mousemove --sync {} {} click --repeat {} --delay 60 {}",
                x, y, count, button
            ));
            run_checked(disk, &cmd, 15_000)?;
            json!({ "action": "click", "x": x, "y": y, "button": button, "count": count })
        }
        "double_click" => {
            let (x, y) = req_coords(args)?;
            let cmd = x11_run(&format!(
                "xdotool mousemove --sync {} {} click --repeat 2 --delay 60 1",
                x, y
            ));
            run_checked(disk, &cmd, 15_000)?;
            json!({ "action": "double_click", "x": x, "y": y })
        }
        "move" => {
            let (x, y) = req_coords(args)?;
            let cmd = x11_run(&format!("xdotool mousemove --sync {} {}", x, y));
            run_checked(disk, &cmd, 15_000)?;
            json!({ "action": "move", "x": x, "y": y })
        }
        "scroll" => {
            let (x, y) = req_coords(args)?;
            let dir = args
                .get("direction")
                .and_then(Value::as_str)
                .map(|s| s.trim().to_ascii_lowercase())
                .unwrap_or_else(|| "down".to_string());
            let btn = match dir.as_str() {
                "down" => 5,
                "up" => 4,
                other => bail!("'direction' must be 'down' or 'up' (got '{other}')"),
            };
            let clicks = args
                .get("clicks")
                .and_then(Value::as_u64)
                .unwrap_or(5)
                .clamp(1, 50);
            let cmd = x11_run(&format!(
                "xdotool mousemove --sync {} {} click --repeat {} --delay 45 {}",
                x, y, clicks, btn
            ));
            run_checked(disk, &cmd, 20_000)?;
            json!({ "action": "scroll", "x": x, "y": y, "direction": dir, "clicks": clicks })
        }
        "type" => {
            let text = args
                .get("text")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("'text' is required for type"))?;
            if text.len() > 4096 {
                bail!("'text' must be at most 4096 bytes");
            }
            let delay_ms = args
                .get("delayMs")
                .or_else(|| args.get("delay_ms"))
                .and_then(Value::as_u64)
                .unwrap_or(30)
                .clamp(5, 250);
            let cmd = x11_run(&format!(
                "xdotool type --clearmodifiers --delay {} -- {}",
                delay_ms,
                shell_quote(text)
            ));
            run_checked(disk, &cmd, 30_000)?;
            json!({ "action": "type", "length": text.chars().count() })
        }
        "key" => {
            let key = args
                .get("key")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("'key' is required for key action"))?;
            validate_key_spec(key)?;
            let cmd = x11_run(&format!(
                "xdotool key --clearmodifiers -- {}",
                shell_quote(key)
            ));
            run_checked(disk, &cmd, 15_000)?;
            json!({ "action": "key", "key": key })
        }
        "focus" => {
            let target = resolve_window_id(disk, args)?;
            let maximize = args.get("maximize").and_then(Value::as_bool).unwrap_or(false);
            let max_cmd = if maximize {
                format!(
                    "; {}",
                    x11_run(&format!(
                        "wmctrl -i -r {} -b add,maximized_vert,maximized_horz",
                        shell_quote(&target)
                    ))
                )
            } else {
                String::new()
            };
            let cmd = format!(
                "({} || {}){}",
                x11_run(&format!("wmctrl -i -a {}", shell_quote(&target))),
                x11_run(&format!("xdotool windowactivate --sync {}", shell_quote(&target))),
                max_cmd
            );
            run_checked(disk, &cmd, 15_000)?;
            json!({ "action": "focus", "windowId": target, "maximize": maximize })
        }
        "close" => {
            let target = resolve_window_id(disk, args)?;
            let cmd = format!(
                "{} || {}",
                x11_run(&format!("wmctrl -i -c {}", shell_quote(&target))),
                x11_run(&format!("xdotool windowclose {}", shell_quote(&target)))
            );
            run_checked(disk, &cmd, 15_000)?;
            json!({ "action": "close", "windowId": target })
        }
        "open_url" => {
            let url = args
                .get("url")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| s.starts_with("http://") || s.starts_with("https://"))
                .ok_or_else(|| anyhow!("'url' (http:// or https://) is required for open_url"))?;
            ensure_desktop_once(disk, desktop_ready)?;
            let cmd = format!(
                "nohup env DISPLAY=:0 XAUTHORITY=/home/debian/.Xauthority GNOME_ACCESSIBILITY=1 ACCESSIBILITY_ENABLED=1 firefox-esr {} >/dev/null 2>&1 </dev/null &",
                shell_quote(url)
            );
            run_checked(disk, &cmd, 15_000)?;
            let has_wait = args
                .get("title")
                .or_else(|| args.get("name"))
                .and_then(Value::as_str)
                .map(str::trim)
                .is_some_and(|s| !s.is_empty());
            if has_wait {
                let mut waited = wait_for_condition(disk, args)?;
                if let Some(obj) = waited.as_object_mut() {
                    obj.insert("action".into(), json!("open_url"));
                    obj.insert("url".into(), json!(url));
                }
                waited
            } else {
                json!({ "action": "open_url", "url": url })
            }
        }
        other => bail!(
            "unknown gui action '{other}' (expected snapshot, screenshot, elements, click_element, wait_for, wait_ms, batch, click, double_click, move, scroll, type, key, windows, focus, close, or open_url)"
        ),
    };
    Ok(GuiOutcome {
        data,
        png_bytes: None,
    })
}

/// Normalize one step in `batch.steps`, accepting either the canonical `{ "action": "...", ... }`
/// object or a single-key shorthand like `{ "wait_ms": 300 }`, `{ "click_element": { "name": "OK" } }`,
/// or `{ "screenshot": true }`.
fn normalize_batch_step(step: &Value, index: usize) -> Result<(String, Value)> {
    let Some(obj) = step.as_object() else {
        bail!("batch step {index} must be a JSON object");
    };
    if let Some(raw_action) = obj.get("action").and_then(Value::as_str) {
        let act = raw_action.trim().to_ascii_lowercase();
        if act.is_empty() {
            bail!("batch step {index} has empty 'action'");
        }
        if act == "batch" {
            bail!("batch step {index} cannot nest 'batch'");
        }
        return Ok((act, step.clone()));
    }
    if obj.len() == 1 {
        if let Some((k, v)) = obj.iter().next() {
            let act = match k.trim().to_ascii_lowercase().as_str() {
                "waitms" => "wait_ms".to_string(),
                other => other.to_string(),
            };
            if act == "batch" {
                bail!("batch step {index} cannot nest 'batch'");
            }
            let step_args = match v {
                Value::Object(_) => v.clone(),
                Value::Number(_) if matches!(act.as_str(), "wait_ms" | "wait" | "sleep") => {
                    json!({ "ms": v })
                }
                Value::String(s) if act == "click_element" => json!({ "name": s }),
                Value::String(s) if act == "type" => json!({ "text": s }),
                Value::String(s) if act == "key" => json!({ "key": s }),
                Value::String(s) if act == "open_url" => json!({ "url": s }),
                Value::Bool(true) | Value::Null => json!({}),
                _ => bail!("batch step {index} has invalid shorthand value for '{k}'"),
            };
            return Ok((act, step_args));
        }
    }
    bail!("batch step {index} requires an 'action' string")
}

fn parse_batch_steps(args: &Value) -> Result<Vec<(String, Value)>> {
    let arr = args
        .get("steps")
        .and_then(Value::as_array)
        .filter(|a| !a.is_empty())
        .ok_or_else(|| anyhow!("non-empty 'steps' array is required for 'batch'"))?;
    if arr.len() > MAX_BATCH_STEPS {
        bail!("'steps' cannot exceed {MAX_BATCH_STEPS} steps per batch call");
    }
    arr.iter()
        .enumerate()
        .map(|(i, s)| normalize_batch_step(s, i))
        .collect()
}

fn execute_batch(
    disk: &Path,
    args: &Value,
    top_save_path: Option<&str>,
    screenshot_after: bool,
) -> Result<GuiOutcome> {
    let steps = parse_batch_steps(args)?;
    let stop_on_error = args
        .get("stopOnError")
        .or_else(|| args.get("stop_on_error"))
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let step_delay_ms = args
        .get("stepDelayMs")
        .or_else(|| args.get("step_delay_ms"))
        .and_then(Value::as_u64)
        .unwrap_or(150)
        .min(5_000);
    let top_return_image = args
        .get("returnImage")
        .or_else(|| args.get("return_image"))
        .and_then(Value::as_bool);

    let total_steps = steps.len();
    let mut desktop_ready = false;
    let mut results = Vec::with_capacity(total_steps);
    let mut last_png: Option<Vec<u8>> = None;
    let mut last_step_was_shot = false;
    let mut prev_was_wait = false;
    let mut failed_step: Option<usize> = None;
    let mut first_error: Option<String> = None;

    for (idx, (step_action, mut step_args)) in steps.into_iter().enumerate() {
        let is_wait = matches!(step_action.as_str(), "wait_ms" | "wait" | "sleep" | "wait_for");
        if idx > 0 && step_delay_ms > 0 && !is_wait && !prev_was_wait {
            std::thread::sleep(Duration::from_millis(step_delay_ms));
        }

        let is_shot = matches!(step_action.as_str(), "screenshot" | "snapshot");
        if is_shot {
            if let Some(obj) = step_args.as_object_mut() {
                if !obj.contains_key("returnImage") && !obj.contains_key("return_image") {
                    if let Some(ret) = top_return_image {
                        obj.insert("returnImage".to_string(), json!(ret));
                    }
                }
            }
        }
        let step_save = step_args
            .get("savePath")
            .or_else(|| step_args.get("save_path"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                if is_shot && idx + 1 == total_steps {
                    top_save_path
                } else {
                    None
                }
            });

        match execute_single_step(disk, &step_action, &step_args, step_save, &mut desktop_ready) {
            Ok(outcome) => {
                if outcome.png_bytes.is_some() {
                    last_png = outcome.png_bytes;
                }
                results.push(json!({
                    "index": idx,
                    "action": step_action,
                    "ok": true,
                    "result": outcome.data,
                }));
                last_step_was_shot = is_shot;
                prev_was_wait = is_wait;
            }
            Err(err) => {
                let msg = err.to_string();
                results.push(json!({
                    "index": idx,
                    "action": step_action,
                    "ok": false,
                    "error": msg,
                }));
                if failed_step.is_none() {
                    failed_step = Some(idx);
                    first_error = Some(msg);
                }
                last_step_was_shot = false;
                prev_was_wait = false;
                if stop_on_error {
                    break;
                }
            }
        }
    }

    let completed = results
        .iter()
        .filter(|r| r.get("ok").and_then(Value::as_bool) == Some(true))
        .count();
    let mut data = json!({
        "action": "batch",
        "ok": failed_step.is_none(),
        "completedSteps": completed,
        "totalSteps": total_steps,
        "steps": results,
    });
    if let Some(idx) = failed_step {
        data["failedStep"] = json!(idx);
    }
    if let Some(err) = first_error {
        data["error"] = json!(err);
    }

    if screenshot_after && !last_step_was_shot {
        let shot = screenshot_after_action(disk, data, top_save_path, args)?;
        return Ok(GuiOutcome {
            data: shot.data,
            png_bytes: shot.png_bytes.or(last_png),
        });
    }

    Ok(GuiOutcome {
        data,
        png_bytes: last_png,
    })
}

/// Wraps an X11 command so it runs with the right `XAUTHORITY` (XFCE user session vs LightDM).
fn x11_run(inner: &str) -> String {
    format!(
        "if pgrep -u debian -x xfce4-session >/dev/null 2>&1; then env DISPLAY=:0 XAUTHORITY=/home/debian/.Xauthority DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus {inner}; else sudo env DISPLAY=:0 XAUTHORITY=/var/run/lightdm/root/:0 {inner}; fi"
    )
}

/// Ensures the `debian` user has an active XFCE X11 session (`/home/debian/.Xauthority`) before
/// launching desktop apps (`open_url`) or querying user-session AT-SPI2 trees. Freshly cloned
/// headless VMs boot to the LightDM greeter first; configuring LightDM autologin transitions
/// cleanly into XFCE without requiring manual credential typing.
fn ensure_desktop_session(disk: &Path) -> Result<()> {
    let check = remote::exec_command(
        disk,
        "pgrep -u debian -x xfce4-session >/dev/null 2>&1 && test -r /home/debian/.Xauthority",
        None,
        None,
        None,
        Some(8_000),
        false,
    )?;
    if check.exit_code == 0 {
        return Ok(());
    }
    let boot_xfce = "sudo mkdir -p /etc/lightdm/lightdm.conf.d && \
        printf '[Seat:*]\\nautologin-user=debian\\nautologin-user-timeout=0\\n' | sudo tee /etc/lightdm/lightdm.conf.d/50-vmm-autologin.conf >/dev/null && \
        sudo systemctl restart lightdm && \
        i=0; while [ $i -lt 30 ]; do \
            if pgrep -u debian -x xfce4-session >/dev/null 2>&1 && test -r /home/debian/.Xauthority; then exit 0; fi; \
            sleep 0.4; i=$((i+1)); \
        done; exit 1";
    let res = remote::exec_command(disk, boot_xfce, None, None, None, Some(25_000), false)?;
    if res.exit_code != 0 {
        bail!("timed out waiting for XFCE desktop session to start via LightDM autologin");
    }
    Ok(())
}

fn ensure_gui_tools(disk: &Path) -> Result<()> {
    let check = remote::exec_command(
        disk,
        "command -v xdotool >/dev/null && command -v scrot >/dev/null && command -v wmctrl >/dev/null && python3 -c 'import pyatspi' >/dev/null 2>&1",
        None,
        None,
        None,
        Some(10_000),
        false,
    )?;
    if check.exit_code == 0 {
        return Ok(());
    }
    let install = remote::exec_command(
        disk,
        "sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq xdotool scrot wmctrl python3-pyatspi at-spi2-core",
        None,
        None,
        None,
        Some(120_000),
        false,
    )?;
    if install.exit_code != 0 {
        bail!(
            "failed to install GUI tools (xdotool, scrot, wmctrl, python3-pyatspi) in guest: {}",
            install.stderr.trim()
        );
    }
    Ok(())
}

fn run_checked(disk: &Path, command: &str, timeout_ms: u64) -> Result<String> {
    let res = remote::exec_command(disk, command, None, None, None, Some(timeout_ms), false)?;
    if res.exit_code != 0 {
        let detail = if !res.stderr.trim().is_empty() {
            res.stderr.trim()
        } else {
            res.stdout.trim()
        };
        bail!("guest GUI command failed (exit {}): {detail}", res.exit_code);
    }
    Ok(res.stdout)
}

fn run_atspi(disk: &Path, mode: &str, params: &Value, timeout_ms: u64) -> Result<Value> {
    let params_json = serde_json::to_string(params)?;
    let cmd = x11_run(&format!(
        "python3 - {} {}",
        shell_quote(mode),
        shell_quote(&params_json)
    ));
    let res = remote::exec_command(
        disk,
        &cmd,
        None,
        None,
        Some(ATSPI_HELPER_PY),
        Some(timeout_ms),
        false,
    )?;
    let stdout = res.stdout.trim();
    let stderr = res.stderr.trim();
    match serde_json::from_str::<Value>(stdout) {
        Ok(parsed) if res.exit_code == 0 => Ok(parsed),
        Ok(parsed) => bail!(
            "{}",
            parsed
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("AT-SPI2 helper failed")
        ),
        Err(_) if !stderr.is_empty() => bail!("AT-SPI2 helper failed: {stderr}"),
        Err(_) => bail!("AT-SPI2 helper failed: {stdout}"),
    }
}

fn query_elements(disk: &Path, args: &Value) -> Result<Value> {
    let params = json!({
        "app": args.get("app").and_then(Value::as_str),
        "role": args.get("role").and_then(Value::as_str),
        "query": args.get("query").and_then(Value::as_str),
        "limit": args.get("limit").and_then(Value::as_u64).unwrap_or(120).clamp(1, 300),
    });
    run_atspi(disk, "elements", &params, 20_000)
}

fn click_element(disk: &Path, args: &Value) -> Result<Value> {
    let name = args
        .get("name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("'name' is required for click_element"))?;
    let params = json!({
        "name": name,
        "role": args.get("role").and_then(Value::as_str),
        "app": args.get("app").and_then(Value::as_str),
        "nth": args.get("nth").and_then(Value::as_u64).unwrap_or(0),
        "button": args.get("button").and_then(Value::as_u64).unwrap_or(1).clamp(1, 3),
        "count": args.get("count").and_then(Value::as_u64).unwrap_or(1).clamp(1, 3),
    });
    let mut result = run_atspi(disk, "click_element", &params, 25_000)?;
    if let Some(obj) = result.as_object_mut() {
        obj.insert("action".to_string(), json!("click_element"));
    }
    Ok(result)
}

fn wait_for_condition(disk: &Path, args: &Value) -> Result<Value> {
    let timeout_ms = args
        .get("timeoutMs")
        .or_else(|| args.get("timeout_ms"))
        .and_then(Value::as_u64)
        .unwrap_or(15_000)
        .clamp(500, 120_000);
    let title = args
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let name = args
        .get("name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let download = args.get("download").and_then(Value::as_bool).unwrap_or(false);
    let filename = args
        .get("filename")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    if title.is_none() && name.is_none() && !download {
        bail!("wait_for requires at least one of 'title', 'name', or 'download: true'");
    }

    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let title = title.map(str::to_ascii_lowercase);
    loop {
        if let Some(tl) = &title {
            let wins = list_windows(disk).unwrap_or_default();
            if let Some(found) = wins.into_iter().find(|w| {
                w.get("title")
                    .and_then(Value::as_str)
                    .is_some_and(|s| s.to_ascii_lowercase().contains(tl.as_str()))
            }) {
                return Ok(json!({ "action": "wait_for", "matched": "window", "window": found }));
            }
        }
        if let Some(n) = name {
            let q = json!({
                "app": args.get("app").and_then(Value::as_str),
                "role": args.get("role").and_then(Value::as_str),
                "query": n,
                "limit": 10,
            });
            if let Ok(res) = run_atspi(disk, "elements", &q, 10_000) {
                if let Some(first) = res
                    .get("elements")
                    .and_then(Value::as_array)
                    .and_then(|a| a.first())
                {
                    return Ok(json!({ "action": "wait_for", "matched": "element", "element": first }));
                }
            }
        }
        if download {
            let dl_cmd = "mkdir -p ~/Downloads && find ~/Downloads -maxdepth 1 -type f -printf '%T@\t%s\t%f\n' 2>/dev/null";
            if let Ok(out) = run_checked(disk, dl_cmd, 10_000) {
                if let Some(file) = parse_completed_download(&out, filename) {
                    return Ok(json!({ "action": "wait_for", "matched": "download", "file": file }));
                }
            }
        }

        if Instant::now() >= deadline {
            bail!("wait_for timed out after {timeout_ms}ms");
        }
        std::thread::sleep(Duration::from_millis(500));
    }
}

fn capture_screenshot(
    disk: &Path,
    save_path: Option<&str>,
    include_elements: bool,
    args: &Value,
) -> Result<GuiOutcome> {
    // Unique per call so concurrent MCP servers driving the same VM cannot clobber each other.
    let unique = format!(
        "{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    );
    let guest_tmp = format!("/tmp/.vmm-gui-shot-{unique}.png");
    let wake = x11_run("sh -c 'sudo loginctl unlock-sessions >/dev/null 2>&1 || true; sudo chvt 7 >/dev/null 2>&1 || true; xset s off -dpms >/dev/null 2>&1; xset s reset >/dev/null 2>&1; pkill -x light-locker >/dev/null 2>&1 || true; true'");
    let cmd = format!(
        "({wake}) && ({shot}) && sudo chmod 644 {p} && if pgrep -u debian -x xfce4-session >/dev/null 2>&1; then echo xfce; else echo lightdm; fi",
        p = guest_tmp,
        wake = wake,
        shot = x11_run(&format!("scrot -o {guest_tmp}"))
    );
    let shot = run_checked(disk, &cmd, 20_000).and_then(|session| {
        let local_tmp = std::env::temp_dir().join(format!("vmm-gui-{unique}.png"));
        let local_tmp_str = local_tmp.to_string_lossy().to_string();
        let downloaded = remote::file_operation(disk, "download", &guest_tmp, Some(&local_tmp_str), None)
            .and_then(|_| Ok(fs::read(&local_tmp)?));
        let _ = fs::remove_file(&local_tmp);
        Ok((session.trim().to_string(), downloaded?))
    });
    // In the LightDM greeter scrot runs as root, so sticky /tmp needs sudo to remove the file.
    let _ = remote::exec_command(
        disk,
        &format!("sudo rm -f {guest_tmp}"),
        None,
        None,
        None,
        Some(5_000),
        false,
    );
    let (session, bytes) = shot?;

    if let Some(dest) = save_path {
        let p = Path::new(dest);
        if let Some(parent) = p.parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(p, &bytes)?;
    }

    let (width, height) = png_dimensions(&bytes).unwrap_or((1280, 800));
    let windows = if session == "xfce" {
        list_windows(disk).unwrap_or_default()
    } else {
        Vec::new()
    };

    let mut data = json!({
        "action": if include_elements { "snapshot" } else { "screenshot" },
        "session": session,
        "width": width,
        "height": height,
        "bytes": bytes.len(),
        "windows": windows,
    });
    if include_elements && session == "xfce" {
        if let Ok(elems) = query_elements(disk, args) {
            if let Some(arr) = elems.get("elements") {
                data["elements"] = arr.clone();
            }
        }
    }
    if let Some(dest) = save_path {
        data["savedTo"] = json!(dest);
    }
    let return_image = should_return_image(args);
    if !return_image {
        data["imageReturned"] = json!(false);
    }
    Ok(GuiOutcome {
        data,
        png_bytes: if return_image { Some(bytes) } else { None },
    })
}

fn should_return_image(args: &Value) -> bool {
    args.get("returnImage")
        .or_else(|| args.get("return_image"))
        .and_then(Value::as_bool)
        .unwrap_or(true)
}

fn screenshot_after_action(
    disk: &Path,
    mut base: Value,
    save_path: Option<&str>,
    args: &Value,
) -> Result<GuiOutcome> {
    std::thread::sleep(Duration::from_millis(350));
    let shot = capture_screenshot(disk, save_path, false, args)?;
    if let (Some(obj), Some(shot_obj)) = (base.as_object_mut(), shot.data.as_object()) {
        for (k, v) in shot_obj {
            if k != "action" {
                obj.insert(k.clone(), v.clone());
            }
        }
    }
    Ok(GuiOutcome {
        data: base,
        png_bytes: shot.png_bytes,
    })
}

fn list_windows(disk: &Path) -> Result<Vec<Value>> {
    let out = remote::exec_command(
        disk,
        &format!("({}) 2>/dev/null || true", x11_run("wmctrl -lG")),
        None,
        None,
        None,
        Some(10_000),
        false,
    )?;
    Ok(parse_wmctrl_windows(&out.stdout))
}

fn parse_wmctrl_windows(raw: &str) -> Vec<Value> {
    let mut out = Vec::new();
    for line in raw.lines() {
        let parts: Vec<&str> = line.split_whitespace().collect();
        // wmctrl -lG: id desktop x y width height host title...
        let [id, _, x, y, w, h, _, title @ ..] = parts.as_slice() else {
            continue;
        };
        if title.is_empty() {
            continue;
        }
        let num = |s: &str| s.parse::<i64>().unwrap_or(0);
        let (x, y, w, h) = (num(x), num(y), num(w), num(h));
        let title = title.join(" ");
        if title == "Desktop" || title == "xfce4-panel" {
            continue;
        }
        out.push(json!({
            "id": id,
            "x": x,
            "y": y,
            "width": w,
            "height": h,
            "title": title,
        }));
    }
    out
}

fn resolve_window_id(disk: &Path, args: &Value) -> Result<String> {
    if let Some(id) = args
        .get("windowId")
        .or_else(|| args.get("window_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Ok(id.to_string());
    }
    let query = args
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("either 'windowId' or 'title' is required"))?
        .to_ascii_lowercase();
    let windows = list_windows(disk)?;
    for w in &windows {
        if let (Some(id), Some(title)) = (
            w.get("id").and_then(Value::as_str),
            w.get("title").and_then(Value::as_str),
        ) {
            if title.to_ascii_lowercase().contains(&query) {
                return Ok(id.to_string());
            }
        }
    }
    bail!("no open window matching title '{query}'")
}

fn req_coords(args: &Value) -> Result<(i64, i64)> {
    let x = args
        .get("x")
        .and_then(Value::as_i64)
        .ok_or_else(|| anyhow!("integer 'x' coordinate is required"))?;
    let y = args
        .get("y")
        .and_then(Value::as_i64)
        .ok_or_else(|| anyhow!("integer 'y' coordinate is required"))?;
    if !(0..=4096).contains(&x) || !(0..=4096).contains(&y) {
        bail!("coordinates ({x}, {y}) are out of valid screen range");
    }
    Ok((x, y))
}

fn validate_key_spec(key: &str) -> Result<()> {
    if key.len() > 64 {
        bail!("key specification is too long");
    }
    if !key
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'_' | b'-' | b' '))
    {
        bail!("invalid key specification '{key}'");
    }
    Ok(())
}

fn parse_completed_download(listing: &str, filename_filter: Option<&str>) -> Option<Value> {
    let want = filename_filter
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty());
    let mut best: Option<(f64, u64, &str)> = None;
    for line in listing.lines() {
        let mut cols = line.splitn(3, '\t');
        let Some(mtime) = cols.next().and_then(|s| s.parse::<f64>().ok()) else {
            continue;
        };
        let Some(bytes) = cols.next().and_then(|s| s.parse::<u64>().ok()) else {
            continue;
        };
        let Some(name) = cols.next().map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        if name.ends_with(".part") || name.ends_with(".crdownload") {
            return None;
        }
        if name.starts_with('.') || bytes == 0 {
            continue;
        }
        if let Some(w) = &want {
            if !name.to_ascii_lowercase().contains(w) {
                continue;
            }
        }
        if best.is_none_or(|(prev_t, _, _)| mtime > prev_t) {
            best = Some((mtime, bytes, name));
        }
    }
    let (_, bytes, name) = best?;
    Some(json!({
        "name": name,
        "path": format!("/home/{}/Downloads/{name}", crate::preseed::USER),
        "bytes": bytes,
    }))
}

fn png_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    // 8-byte signature, then the IHDR chunk: length, type, width, height (big-endian).
    let (sig, rest) = bytes.split_first_chunk::<8>()?;
    let (_, rest) = rest.split_first_chunk::<8>()?;
    let (w, rest) = rest.split_first_chunk::<4>()?;
    let (h, _) = rest.split_first_chunk::<4>()?;
    (sig == b"\x89PNG\r\n\x1a\n").then(|| (u32::from_be_bytes(*w), u32::from_be_bytes(*h)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_and_wmctrl_and_validation_work() -> Result<()> {
        assert_eq!(crate::base64_encode(b""), "");
        assert_eq!(crate::base64_encode(b"f"), "Zg==");
        assert_eq!(crate::base64_encode(b"fo"), "Zm8=");
        assert_eq!(crate::base64_encode(b"foo"), "Zm9v");
        assert_eq!(crate::base64_encode(b"foobar"), "Zm9vYmFy");

        let sample = "\
0x01000003 -1 0    0    1280 28   my-debian-anki xfce4-panel
0x01000018 -1 0    0    1280 800  my-debian-anki Desktop
0x02400007  0 0    28   1280 772  my-debian-anki Kaishi 1.5k - AnkiWeb — Mozilla Firefox
0x03000012  0 100  80   900  640  my-debian-anki User 1 - Anki
";
        let wins = parse_wmctrl_windows(sample);
        assert_eq!(wins.len(), 2);
        assert_eq!(wins[0]["id"], "0x02400007");
        assert_eq!(wins[0]["title"], "Kaishi 1.5k - AnkiWeb — Mozilla Firefox");
        assert_eq!(wins[1]["title"], "User 1 - Anki");

        assert!(validate_key_spec("ctrl+l").is_ok());
        assert!(validate_key_spec("Return").is_ok());
        assert!(validate_key_spec("Return; rm -rf /").is_err());

        assert_eq!(req_coords(&json!({"x": 640, "y": 400}))?, (640, 400));
        assert!(req_coords(&json!({"x": -1, "y": 400})).is_err());
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        png.extend_from_slice(&[0, 0, 5, 0, 0, 0, 3, 32]);
        assert_eq!(png_dimensions(&png), Some((1280, 800)));
        assert_eq!(png_dimensions(&png[..20]), None);
        assert!(ATSPI_HELPER_PY.contains("scrollTo"));
        assert!(ATSPI_HELPER_PY.contains("SCREEN_W"));

        // Download listing parser waits while .part/.crdownload exists and picks newest matching file
        assert!(parse_completed_download("100.0\t512\tdeck.apkg.part\n99.0\t1024\told.apkg\n", None).is_none());
        let done = parse_completed_download(
            "100.0\t1024\told.apkg\n250.5\t4096\tKaishi_1.5k.apkg\n260.0\t0\tempty.txt\n",
            Some("kaishi"),
        )
        .unwrap();
        assert_eq!(done["name"], "Kaishi_1.5k.apkg");
        assert_eq!(done["path"], "/home/debian/Downloads/Kaishi_1.5k.apkg");
        assert_eq!(done["bytes"], 4096);

        assert!(should_return_image(&json!({})));
        assert!(should_return_image(&json!({"returnImage": true})));
        assert!(!should_return_image(&json!({"returnImage": false})));
        assert!(!should_return_image(&json!({"return_image": false})));

        // Batch step normalization supports both canonical {action, ...} and shorthands
        let parsed = parse_batch_steps(&json!({
            "steps": [
                { "action": "click_element", "name": "Harness" },
                { "click_element": { "name": "Profile" } },
                { "wait_ms": 250 },
                { "screenshot": true }
            ]
        }))?;
        assert_eq!(parsed.len(), 4);
        assert_eq!(parsed[0].0, "click_element");
        assert_eq!(parsed[0].1["name"], "Harness");
        assert_eq!(parsed[1].0, "click_element");
        assert_eq!(parsed[1].1["name"], "Profile");
        assert_eq!(parsed[2].0, "wait_ms");
        assert_eq!(parsed[2].1["ms"], 250);
        assert_eq!(parsed[3].0, "screenshot");

        // Rejects empty steps and nested batch
        assert!(parse_batch_steps(&json!({ "steps": [] })).is_err());
        assert!(parse_batch_steps(&json!({ "steps": [{ "action": "batch", "steps": [] }] })).is_err());
        Ok(())
    }
}
