+++
title = "AT-SPI2 GUI Automation"
description = "Give AI agents Playwright-like semantic control over any native Linux desktop application or browser using Linux's AT-SPI2 accessibility tree."
weight = 50

[extra]
category = "AI Agents & MCP"
+++

## Why Semantic `AT-SPI2` Beats Pixel-Guessing Computer Use

Most "computer use" sandboxes stream raw desktop screenshots to a vision model and ask it to guess `(x, y)` pixel coordinates. That approach is slow, expensive in vision tokens, and breaks whenever a window moves, DPI changes, or a list needs scrolling.

Virtual Machine Manager's `virtual_machine_gui` tool (`src/gui.rs`) queries the Linux desktop's **`AT-SPI2` accessibility bus** directly inside the XFCE session alongside live `1280×800` framebuffer screenshots:

1. **Deterministic Element Discovery:** Reads real widget labels, roles (`button`, `link`, `input`, `menu`, `tab`), states, and exact bounding boxes across GTK, Qt (Anki, Calibre), Electron, and Firefox applications.
2. **Automatic Scroll-Into-View:** `click_element` automatically scrolls off-screen accessible nodes into view before clicking.
3. **Event-Driven Synchronization:** `wait_for` blocks cleanly until a target window title, UI widget, or file download in `~/Downloads` appears—eliminating flaky `sleep 5` guesses.

---

## The Core Loop: `snapshot` → `click_element` → `wait_for`

Always prefer this three-step semantic loop when driving desktop or web UIs inside a VM:

### Step 1: Inspect the Screen & Accessibility Tree (`snapshot`)

```json
{
  "vm": "My Debian Anki",
  "action": "snapshot",
  "app": "Anki",
  "limit": 80
}
```

`snapshot` returns:
- Live PNG screenshot of the `1280×800` XFCE desktop (and optionally saves it to `savePath` on macOS).
- All open X11 window titles and IDs.
- Interactive `AT-SPI2` elements with `name`, `role`, `app`, and screen bounds.

<div class="callout tip">
<div class="callout-title">Token-Efficient Element Queries</div>

When you do not need a fresh PNG image, call `action: "elements"` with `query` or `role` (for example `{"action": "elements", "role": "button", "query": "Sync"}`) to query the accessibility tree in a few milliseconds using minimal context tokens.

</div>

### Step 2: Click by Accessible Label & Role (`click_element`)

```json
{
  "vm": "My Debian Anki",
  "action": "click_element",
  "name": "Good",
  "role": "button",
  "screenshotAfter": true
}
```

- Exact label matches take priority over case-insensitive substring matches.
- When multiple identical buttons appear (such as `"Delete"` rows in a table), pass `"nth": 0`, `"nth": 1`, etc.
- Set `"button": 3` to open a right-click context menu on the matched element.

### Step 3: Wait Deterministically (`wait_for`)

Wait for a dialog window, a newly rendered UI element, or an active browser download to complete:

```json
{
  "vm": "My Debian Anki",
  "action": "wait_for",
  "title": "Preferences",
  "timeoutMs": 10000
}
```

Waiting for a browser file download in `~/Downloads` (automatically waits until temporary `.part` / `.crdownload` files finalize):

```json
{
  "vm": "research-sandbox",
  "action": "wait_for",
  "download": true,
  "filename": ".apkg",
  "timeoutMs": 60000
}
```

---

## Typing, Shortcuts & Window Management

### Opening Web Pages in Guest Firefox (`open_url`)

Launches or reuses Firefox inside the XFCE desktop and navigates to the target URL:

```json
{
  "vm": "research-sandbox",
  "action": "open_url",
  "url": "http://127.0.0.1:1111"
}
```

### Keyboard Input (`type` and `key`)

Click or focus an input field first, then type text or send X11 shortcuts:

```json
{
  "vm": "research-sandbox",
  "action": "type",
  "text": "わたし (watashi)",
  "delayMs": 25
}
```

Send keyboard shortcuts (`Return`, `Tab`, `Escape`, `space`, `ctrl+l`, `ctrl+s`, `alt+F4`, `Page_Down`):

```json
{
  "vm": "research-sandbox",
  "action": "key",
  "key": "ctrl+l"
}
```

### Managing Windows (`windows`, `focus`, `close`)

Bring an application window to the foreground and optionally maximize it across the `1280×800` desktop so more elements fit without scrolling:

```json
{
  "vm": "My Debian Anki",
  "action": "focus",
  "title": "Anki",
  "maximize": true
}
```

---

## Low-Level Coordinate Fallbacks

For custom canvas applications (like games, image editors, or custom WebGL canvases) that do not expose standard `AT-SPI2` nodes, `virtual_machine_gui` also supports pixel-accurate pointer control across the `1280×800` screen:

- `"click"` / `"double_click"`: `{ "x": 640, "y": 400, "button": 1 }`
- `"move"`: `{ "x": 320, "y": 180 }`
- `"scroll"`: `{ "x": 640, "y": 400, "direction": "down", "clicks": 5 }`
