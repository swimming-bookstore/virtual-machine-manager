# Virtual Machine Manager — UI Specification & Storyboard

This document is the **single source of truth** for the macOS app's visual layout, navigation storyboard, interaction states, and HIG rules. AI agents must read this file before modifying any UI in `Sources/` and must not deviate from it without explicit user approval.

**Approved master visual reference:**
- [`docs/mockups/app-ui.html`](mockups/app-ui.html) — Authoritative interactive specification covering the Full-Width 50pt Stationary Top Bar (`0px` right-control shift), State-Adaptive Collapsible Left Sidebar (`Search`, `Running (n)` and `Paused (n)` `16:10` preview cards, `Stopped (n)` compact rows, `+ New`), Center Guest Canvas, Unified Plugin Architecture (`42pt` `[ Tool ▾ ]` Jump-Bar + stationary per-VM switch), consistent embedded Row 1 `+` composers across `Checkpoints` / `Shared Folders` / `Port Forwards` / `Backups` / `Memory`, built-in `Settings`, `⌘,` App `Settings` window (iconless 2-column `Port Forwards` + `Plugins`), `+ New Virtual Machine` & `Rename` sheets, and Single-Window First-Run Debian 13 Setup.
- Supporting Liquid Glass component catalogs: [`docs/mockups/liquid-glass-components.html`](mockups/liquid-glass-components.html) and [`docs/mockups/liquid-glass-forms.html`](mockups/liquid-glass-forms.html).

Where this document and any mockup disagree, this document wins; update the mockup to match.

---

## 1. Design Constitution (Apple HIG + Liquid Glass)

Authoritative references:
- [Apple HIG — Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos)
- [Apple HIG — Patterns](https://developer.apple.com/design/human-interface-guidelines/patterns)
- [Apple HIG — Materials (Liquid Glass)](https://developer.apple.com/design/human-interface-guidelines/materials)
- [WWDC25 Session 356 — Build a SwiftUI app with the new design](https://developer.apple.com/videos/play/wwdc2025/356/)

1. **Two layers, never mixed.**
   - **Control layer = Liquid Glass.** Interactive floating controls sit above the quiet content layer: top-bar capsule/circle buttons, search capsule, segmented controls, push buttons (`.glass` / `.glassProminent`), pop-up menus, context menus, modal sheets, and native alerts. Use native APIs behind `#available(macOS 26.0, *)` (`.glassEffect`, `GlassEffectContainer`, `.buttonStyle(.glass/.glassProminent)`, capsule and circle shapes). On macOS 14–15, fall back to `.bordered` / `.borderedProminent` and `.ultraThinMaterial` / `.regularMaterial`.
   - **Content layer = minimal.** Grouped sections use one shared quiet container (`VMMGroup`) with soft fill, `16pt` corner radius, subtle `0.5pt` top specular hairline, and inset row separators—never glass-on-glass. The guest framebuffer, terminal canvas, and logs are content.
2. **Spatial stability (`0px` toolbar shift).**
   - The full-height collapsible `LeftSidebar` (`216pt`, `⌃⌘S`) owns its own `50pt` top bar (window traffic lights on leading edge, `Hide Sidebar` button on trailing edge) separated from the main pane by a full-height vertical divider.
   - The main content `50pt` top bar sits strictly over `[GuestCanvas + RightInspector]` (showing `Show Sidebar` beside the traffic lights only when the sidebar is collapsed). Top-right `[Show/Hide Inspector]` (`⌥⌘I`) never shifts horizontally when switching VMs, toggling the left sidebar, or opening/closing the right inspector.
   - Inside the `42pt` Right Inspector header bar, the per-VM plugin switch (`Toggle` `.switch`) stays at invariant coordinates on the bar whether the plugin is `On` or `Off`—never inside a body hero card.
3. **Unified Embedded Row-1 Composer Grammar.**
   - **Zero floating always-open creation forms** above cards, and **zero On/Off gatekeeper hero cards** inside plugin bodies.
   - **Single-card panes (`Checkpoints`, `Shared Folders`, `Settings`):** Omit redundant inner section titles (`"History"`, `"Folders"`, `"Hardware"`) and place pane-level `+` or `Show in Finder` (`folder`) on the `42pt` Inspector header bar.
   - **Multi-section panes (`Port Forwards`, `Backups → Configure`):** Keep concise `11pt` semibold `.secondary` section headers (`Forwards`, `Detected`, `Source Directories ▾`, `SQLite Databases`, `Exclude Patterns`, `Tools`) with `+` on each editable section header.
   - Clicking `+` always reveals an on-demand inline composer embedded as **Row 1 inside the `VMMGroup` card** with a subtle accent tint and inset divider.
4. **Minimal wording ("Show, Don't Tell").**
   - Use concise, factual macOS titles, counts, and status labels (`Running (2)`, `Paused (1)`, `Stopped (2)`, `History`, `Configure`, `Forwards`, `Detected`, `Up to Date`). Never place editorial slogans or tutorial prose inside UI elements.
   - Placeholders are short nouns (`Search`, `Name`, `Name (optional)`, `Folder`, `Path`, `Pattern`, `Mac Port`, `VM Port`), never example values.
   - Use standard macOS terms: **Choose…** for opening `NSOpenPanel`, **Show in Finder** for revealing a file/directory.
5. **Row actions are always visible.** Inline row actions (`Restore`, `Delete`, `Remove`, `Open in Browser`, `⋯`) are compact borderless `.secondary` icon buttons, always visible, blooming into subtle circular pills on hover (red-tinted for destructive actions), and mirrored in context menus.
6. **Error and validation hierarchy.**

   | Scenario | Required Pattern | Forbidden Pattern |
   | :--- | :--- | :--- |
   | Out-of-range numeric input (e.g. Storage GB) | Clamp to `[min, max]` + `NSSound.beep()` on commit (`onSubmit` / blur) | Floating toast banner, modal `.alert`, or clearing the field |
   | Non-numeric / empty numeric input | Revert to last saved value + `NSSound.beep()` on commit | Floating toast banner or modal `.alert` |
   | Form text validation inside a sheet (e.g. VM name) | Inline `.red` text directly beneath the `TextField` | Separate modal alert on top of the sheet |
   | Backend / system failure (resize, backup, update, port, share, checkpoint) | Native macOS `.alert("<Title>", ...)` with an `"OK"` button | Web-style floating top/bottom toast banner |
   | Destructive confirmation (Delete VM, Stop VM, Restore, Delete Backup/Checkpoint, Remove Port, Uninstall Plugin) | Iconless `VMMConfirmationSheet` (`~272pt` modal sheet with `Cancel` `.cancelAction` + prominent action `.defaultAction`, §3.15) | Floating toast banner or icon-heavy custom dialog |
7. **Sibling symmetry.** Controls in the same group share one visual rhythm. `CPU`, `Memory`, and `Storage` (both in `Settings` and when expanded in `New Virtual Machine`) all show icon, label, value with units (`.monospacedDigit()`), slider without tick marks, and `.caption` `.secondary` `.monospacedDigit()` min/max bounds.
8. **Keyboard & Typography.**
   - Every sheet binds `.keyboardShortcut(.cancelAction)` to `Cancel` and `.keyboardShortcut(.defaultAction)` to the primary action.
   - Every toolbar and inspector command is also available in the menu bar (§3.13).
   - Semantic colors only (`.primary`, `.secondary`, `.tertiary`, `.red`, `.green`, `.orange`, accent) and `.monospacedDigit()` on every numeric readout.

---

## 2. App Storyboard & Navigation Flow

```mermaid
flowchart TD
    Launch["App Launch"] --> HasBase{"Golden image ready?"}
    HasBase -->|First Run / Rebuild| SetupWin["Unified Setup Window: Set Up Debian 13<br/>Upfront Set Up -> In-Window Checklist<br/>(Sources/Welcome.swift + QuickStart.swift)"]
    SetupWin -->|Complete| Workspace["Workspace Window (multi-window)<br/>(Sources/Welcome.swift)"]
    HasBase -->|Ready| Workspace

    Workspace --> LeftSB["Full-Height Left Sidebar (216pt, ⌃⌘S)<br/>Own 50pt Top Bar (traffic lights + Hide Sidebar)<br/>Search + Running (n) & Paused (n) 16:10 Previews + Stopped (n) Rows<br/>Footer: + New"]
    Workspace --> TopBar["Main Content 50pt Top Bar (right of Sidebar)<br/>Left: (Show Sidebar when collapsed) + Active VM name<br/>Right: Inspector (⌥⌘I)"]
    Workspace --> Canvas["Center Guest Canvas<br/>(Sources/Install.swift)"]
    Workspace --> Inspector["Right Inspector (340pt, ⌥⌘I)<br/>42pt [ Tool ▾ ] Jump-Bar + Bar Actions + Switch<br/>(Sources/SidePanel.swift)"]

    LeftSB -->|+ New / Search Create| NewVMSheet["Sheet: New Virtual Machine<br/>Name + Collapsible Hardware + Start automatically"]
    LeftSB -->|Rename…| RenameSheet["Sheet: Rename Virtual Machine"]
    LeftSB -->|Delete…| DeleteAlert["Alert: Delete “name”?"]
    LeftSB -->|Open in New Window / ⌘N| Workspace
    LeftSB -->|Stop…| StopAlert["Alert: Stop “name”?"]

    Inspector --> Terminal["⌥⌘1 Terminal (Plugin)<br/>Auto-hiding sub-tabs (Sources/Shell.swift)"]
    Inspector --> Backups["⌥⌘2 Backups (Plugin)<br/>History | Configure (Sources/Backups.swift)"]
    Inspector --> Checkpoints["⌥⌘3 Checkpoints (Plugin)<br/>Headerless card + Row 1 '+' (Sources/SidePanel.swift)"]
    Inspector --> Updates["⌥⌘4 Updates (Plugin)<br/>Status + Updated + Activity Log (Sources/Updates.swift)"]
    Inspector --> Ports["⌥⌘5 Port Forwards (Plugin)<br/>Forwards + Detected (Sources/SidePanel.swift)"]
    Inspector --> Shares["⌥⌘6 Shared Folders (Plugin)<br/>Headerless card + Row 1 '+' (Sources/SidePanel.swift)"]
    Inspector --> Memory["⌥⌘7 Memory (Plugin)<br/>MEMORY.md | SOUL.md | skills/ | daily/"]
    Inspector --> Settings["⌥⌘8 Settings (Built-In)<br/>Headerless CPU / Memory / Storage card"]
    Workspace --> AppSettingsWin["⌘, App Settings Window<br/>2-Column Sidebar: Port Forwards | Plugins"]
```

---

## 3. Screen-by-Screen Specification & State Matrix

### 3.1 First-Run Setup Window (`Sources/Welcome.swift` + `Sources/QuickStart.swift`)
- **Single Unified Window** (`~435pt` wide, titled `Set Up Debian 13` / `Quick Start`): eliminates the separate two-window splash → checklist handoff.
- **Initial Ready-to-Start State (before clicking `Set Up`):**
  - Centered real app icon (`84pt`, `NSApp.applicationIconImage` falling back to `Resources/AppIcon.icns`).
  - Title `Set Up Debian 13` (19pt semibold) and subtitle `Download Debian 13 for this Mac · About 10 minutes` (or `Download Debian 13 for this Mac, about 10 minutes`, `.secondary`).
  - Full-width `.glassProminent` `Set Up` button bound to `.defaultAction`.
- **In-Window Checklist State (after clicking `Set Up`, or during `Rebuild Golden Image…`):**
  - Header: `Set Up Debian 13` + `About 10 minutes` (`.secondary`).
  - One `VMMGroup` checklist card, one row per step, status icon aligned to the first line's vertical center (done = green checkmark, active = accent spinner, waiting = `.tertiary` empty circle, failed = red `✕`, cancelled = `.secondary` `⊖`).
  - Active step details:
    - Downloading: determinate `ProgressView` + `.monospacedDigit()` byte progress (`412 MB of 980 MB`) and `%`.
    - Installing: live `232×146` (`10pt` radius) installer preview thumbnail with bottom-right `.glass` `Open Preview` button.
    - Failed: `.red` `Installer failed.` caption.
    - Cancelled: `.secondary` `Cancelled` caption.
  - Trailing footer actions:
    - Downloading: `Reset` (`.glass`) + `Cancel` (`.glass`, `.cancelAction`).
    - Other running steps: `Reset` (`.glass`).
    - Failed / Cancelled: `Reset` (`.glass`) + `Try Again` (`.glassProminent`, `.defaultAction`).
  - Transitions automatically to the main Workspace window upon saving the golden snapshot.

### 3.2 Workspace Window, Split-View `50pt` Top Bars & Multi-Window (`Sources/Welcome.swift` + `Sources/App.swift`)
- **Layout:** Full-height 2-column split `HStack`:
  1. Collapsible Full-Height Left Sidebar (`216pt` wide, toggled via `⌃⌘S`), with its own `50pt` top bar and full-height trailing divider.
  2. Main Workspace Column (`VStack`): `50pt` main top bar over `[Center Guest Canvas | Collapsible Right Inspector (340pt, ⌥⌘I)]`.
- **Main Content `50pt` Top Bar (strictly over the main column, never overflowing over the sidebar):**
  - **Leading:** When the sidebar is collapsed, live traffic-light clearance (`zoomButton.maxX + 14pt`, or `14pt` in full screen) + circular `Show Sidebar` (`sidebar.leading`, `.glass`) button; when the sidebar is open, starts cleanly at `14pt` leading inset. Followed by active VM name (semibold; no `⋯` menu, state dot, or lock badge).
  - **Trailing (locked at invariant coordinates — `0px` horizontal shift across all states):**
    - Circular `Toggle Inspector` (`sidebar.trailing`, `⌥⌘I`, `.glassProminent` when open, `.glass` when closed).
- **Multi-Window Support (`WindowGroup`):**
  - Any number of workspace windows may be open simultaneously, each selecting an active VM independently.
  - `File ▸ New Window` (`⌘N`) opens a new workspace window.
  - `Open in New Window` (from any VM's `⋯` menu or context menu) opens a dedicated workspace window focused on that VM. If a VM is actively attached in another window, other windows viewing that VM display the `Open in another window` canvas state with `Show Window`.

### 3.3 State-Adaptive Left Sidebar (`216pt`, `Sources/Welcome.swift`)
- **Own `50pt` Sidebar Top Bar:**
  - Extends to the top of the window (`y = 0`), housing the macOS window traffic lights on the leading edge, draggable titlebar space in the middle, and the circular `Hide Sidebar` (`sidebar.leading`, `.glass`) button on the trailing edge.
- **Top Pinned Search Bar:**
  - Concentric Liquid Glass `Search` capsule (`magnifyingglass` + `Search` field + clear `×` button when non-empty).
  - Live **fuzzy subsequence matching** across VM names (`Esc` clears; `↩` selects top match or opens `New Virtual Machine` pre-filled with the query when zero VMs match).
  - **Zero-match state:** Quiet card showing `No matching virtual machines` and a full-width `.glassProminent` `Create “<query>”` button.
- **Scrollable State-Adaptive VM List:**
  - **`Pinned (<n>)` section** (shown at the top whenever 1+ matching VMs are pinned; hidden when 0 VMs are pinned):
    - Uses the same state-adaptive geometry as the rest of the sidebar: Running/Paused pinned VMs render as `16:10` preview cards (`0.84` opacity when paused) and Stopped pinned VMs render as compact single-line rows (zero dead black `16:10` boxes).
    - Pinned cards/rows do not display a `pin.fill` icon (grouping under `Pinned (<n>)` is the indicator; `Unpin` is in the `⋯` and context menus). Pinned VMs are moved out of `Running (<n>)`, `Paused (<n>)`, and `Stopped (<n>)` so no VM appears twice.
    - Pin state is persisted by stable machine key in `pinned-machines.json` inside `SupportDir` (survives restarts and renames; pruned when a VM is deleted).
  - **`Running (<n>)` section** (shown whenever 1+ unpinned matching VMs are running, starting, pausing, or stopping from running):
    - Quiet `VMMGroup`-styled cards (`selected-ring` accent border when selected) showing a live `16:10` guest preview thumbnail (`10pt` concentric radius, natural brightness) above a compact footer row: VM name on the left (no state dot) and `⋯` menu button on the right.
  - **`Paused (<n>)` section** (shown whenever 1+ unpinned matching VMs are paused, or stopping from paused):
    - Same `VMMGroup`-styled `16:10` preview cards as `Running (<n>)` (saved `pausePreview` thumbnail at `0.84` opacity), keeping identical geometry when pausing/resuming.
  - **`Stopped (<n>)` section** (shown whenever 1+ unpinned matching VMs are stopped):
    - Compact single-line rows (no dead black `16:10` boxes, no state dot): VM name on the left and `⋯` menu button on the right.
  - **VM `⋯` Pop-Up & Context Menu:** `Pause` / `Resume` / `Start`, `Stop…` (when active), divider, `Pin` / `Unpin`, `Open in New Window`, `Rename…`, divider, `Delete…` (destructive; always clickable—if `Delete Protection` is enabled in `Settings`, presents the native `“<name>” Is Protected` alert with `Cancel` and `Open Settings`).
- **Pinned Footer Bar:**
  - `+ New` button (`.glass`, full-width, `⇧⌘N`).

### 3.4 Center Guest Canvas (`Sources/Install.swift` + `Sources/Welcome.swift`)

| VM State | Center Canvas Presentation |
| :--- | :--- |
| Running | Live guest framebuffer edge-to-edge, pointer and keyboard captured, no overlay. |
| Paused | Full-brightness `pausePreview` + one centered `56pt` clear circular Liquid Glass Play button (`play.fill`). |
| Stopped | Quiet dark canvas (`#0B0C0E`) + one centered `56pt` clear circular Liquid Glass Play button (`play.fill`). |
| Transitioning (`Starting…`, `Pausing…`, `Stopping…`) | Preview/dark canvas + centered subtle progress spinner. |
| Open in another window | Dimmed canvas + `Open in another window` label + `.glass` / `.glassProminent` `Show Window` button. |
| Zero VMs exist | Centered `+ New Virtual Machine` button opening the `New Virtual Machine` sheet. |

### 3.5 Unified Plugin Architecture & `42pt` Right Inspector Shell (`Sources/SidePanel.swift`)
- **Unified Plugin Classification:**
  - **Only `Settings` (`⌥⌘8`) is built-in (non-plugin)**—it is always enabled globally and per-VM and has no On/Off switch.
  - **All 7 other bundled tools ARE Plugins** (plus any user-installed plugins from `~/.vmm/plugins/` or `VMM_DIR/plugins/`):
    1. `Terminal` (`terminal`, `⌥⌘1`)
    2. `Backups` (`archivebox`, `⌥⌘2`)
    3. `Checkpoints` (`clock.arrow.circlepath`, `⌥⌘3`)
    4. `Updates` (`arrow.triangle.2.circlepath`, `⌥⌘4`)
    5. `Port Forwards` (`link`, `⌥⌘5`)
    6. `Shared Folders` (`folder`, `⌥⌘6`)
    7. `Memory` (`brain`, `⌥⌘7`)
  - All 7 bundled plugins default to **enabled** globally and per-VM (preserving 100% backward compatibility with existing VMs and MCP tools).
  - Turning a plugin **Off globally** in `Plugins` (`⌘,`) hides it from the Inspector `[ Tool ▾ ]` Jump-Bar across all VMs. If the currently selected tool is turned off globally, the Inspector falls back cleanly to the first enabled plugin (or `Settings`).
  - Turning a plugin **Off per-VM** via the `42pt` Inspector bar switch keeps it selectable in `[ Tool ▾ ]` (labeled `Off` in the menu's trailing column) and renders a quiet centered `<Tool> Off` empty state in the body while keeping the bar switch in the exact same position so it can be toggled back On in 1 click.
- **`42pt` Unified Inspector Header Bar:**
  - **Leading `[ <Icon> <Tool Name> ▾ ]` Jump-Bar Menu:**
    - Capsule Liquid Glass pop-up menu button displaying the active tool's icon (accent when On, `.secondary` when Off), title, and downward chevron.
    - Menu contents: all globally enabled plugins (checkmark on active tool, icon, title, and trailing shortcut—or `Off` when disabled on this VM), divider, and `Settings` (`⌥⌘8`).
  - **Trailing Control Cluster (left to right):**
    1. **Contextual tool icon actions** (always-on circular Liquid Glass icon buttons `VMMBarIconButton`, shown only when the active tool is On):
       - `Terminal`: `+` (`New Terminal Tab`, disabled while paused, stopped, or transitioning), `↗` (`Open in Terminal.app`), and `↻` (`Reconnect`, shown only when disconnected).
       - `Checkpoints`: `+` / `×` (toggles embedded Row 1 checkpoint composer).
       - `Shared Folders`: `+` / `×` (toggles embedded Row 1 shared-folder composer).
       - `Memory`: `+` / `×` (`New Skill`, shown when `skills/` segment is active) + `📁` (`Show in Finder`, reveals `machines/<VM>/memory/`).
       - `Settings`: `📁` (`Show in Finder`, reveals `disk.img`).
    2. **Stationary Per-VM Plugin Switch** (`Toggle` `.switch`): rendered for every plugin (`isPlugin == true`), hidden only on `Settings`. Never shifts horizontally between `On` and `Off`.
- **Default tool:** Each VM remembers its selected tool and opens on `Terminal` by default (falling back to the first enabled plugin or `Settings` if `Terminal` is globally disabled).

### 3.6 Terminal (`Sources/Shell.swift` + `Sources/SidePanel.swift`)
- **Auto-Hiding Top Sub-Tab Bar:**
  - When **1 shell tab** is open: **zero sub-tab bars** are shown (`100%` of the body below the `42pt` header is pure terminal canvas; `+` and `Open in Terminal.app` live on the `42pt` header bar).
  - When **2+ shell tabs** are open: a compact top sub-tab strip appears above the terminal canvas showing shell pills (`bash`, `zsh`, …) with `×` on the active tab. Closing a tab when 2 remain collapses back to the clean single-session view; closing the last session resets to 1 fresh shell session.
- **Stopped / Paused VM State:**
  - When the VM is stopped or paused, the dark terminal canvas displays a quiet centered status (`Virtual machine stopped` or `Virtual machine paused`) with a compact `.glassProminent` `Start` or `Resume` button directly underneath (selecting `Terminal` itself never auto-boots a stopped VM without clicking `Start`).

### 3.7 Backups (`Sources/Backups.swift`)
- **Top 2-Segment Switcher:** **`History | Configure`** (`Configure` shows a subtle `7pt` orange dot whenever a `Borg` or `Borgmatic` tool update is available).
- **First-Load & Missing-Tools Handling:**
  - While probing on first load: quiet `Checking backups…` card with inline indeterminate progress bar.
  - When `Borg` / `Borgmatic` are not yet installed in the guest: `Set Up Backups` card (`Requires Borg and Borgmatic` + `.glassProminent` `Install`, transitioning to `Installing…` with progress bar) + anchored `Tools` card below (`Not installed` / `Installing…`).
- **Segment 1 — `History`:**
  1. **Status Card (`VMMGroup`):**
     - Has backups: `7pt` green dot + `Last Backup` + `<relative date>, <size>` (`.monospacedDigit()`) + `.glassProminent` `Back Up Now`.
     - No backups yet: `No Backups` + `Add a source in Configure` / `Ready to back up` + `Back Up Now` (disabled when no sources configured).
     - Busy (`Backing Up…` / `Restoring…`): live phase subtitle + inline progress bar.
  2. **`History` Section:**
     - Shows the 3 most recent archives (`<date>`, `.monospacedDigit()` `<size>`, always-visible `Restore` `arrow.counterclockwise` and destructive `Delete` `trash` buttons, plus `Show All (<n>)` / `Show Less` toggle row when `> 3` archives exist, or `None` when empty).
- **Segment 2 — `Configure`:**
  1. **`Source Directories ▾` / `Patterns ▾`:**
     - Header: glass pop-up `Picker` switching between `Source Directories` and `Patterns`, plus trailing `+` / `×` button.
     - Embedded Row 1 composer (2-line full-width layout inside the card so long paths never truncate): `[Prefix ▾]` (in `Patterns` mode: `R`, `+`, `-`, `!`) + monospaced `Path` / `Pattern` field on row 1; trailing `Choose…` (`.glass`) + `Add` (`.glassProminent`) on row 2.
     - Rows: monospaced directory paths (or colored `R` / `+` / `-` / `!` prefix badges + pattern) with always-visible `Remove` (`minus`) button; `None` when empty.
  2. **`SQLite Databases`:**
     - Header `+` / `×` opens embedded Row 1 2-line composer (`Name` field on line 1; monospaced `Path` field + `Choose…` + `Add` on line 2).
     - Rows show `name` on line 1, `.secondary` monospaced `path` on line 2, and `Remove` (`minus`); `None` when empty.
  3. **`Exclude Patterns`:**
     - Header `+` / `×` opens embedded Row 1 composer (monospaced `Pattern` field + `Add`).
     - Monospaced rows with `Remove` (`minus`); `None` when empty.
  4. **`Tools`:**
     - Trailing `Update` (`.glass`) button in the section header when a newer version is available, rows for `Borg` and `Borgmatic` with `.monospacedDigit()` version strings, and `<Tool> <version> is available.` caption when an update exists.

### 3.8 Checkpoints (`MachineCheckpointsView` in `Sources/SidePanel.swift`)
- **Single Headerless `VMMGroup` Card** (no `"History"` header, no top hero card; `+` lives on the `42pt` Inspector header bar):
  - Clicking `+` on the `42pt` bar opens an **embedded Row 1 composer** inside the card: `[ Name (optional) ]` (`TextField`, auto-focused) + `.glassProminent` `Create`. Pressing `↩` or clicking `Create` with an empty name immediately creates an auto-named checkpoint; typing a name creates a named checkpoint.
  - While `Creating…` or `Restoring…`, an inline indeterminate progress row appears at the top of the card.
  - Rows show checkpoint `name` on line 1, `.monospacedDigit()` timestamp on line 2, and always-visible `Restore` (`arrow.counterclockwise`, confirms via `Restore Checkpoint?`) + destructive `Delete` (`trash`, confirms via `Delete Checkpoint?`) buttons.
  - Empty state (when not adding): single quiet `None` row inside the card.

### 3.9 Updates (`MachineUpdatesView` in `Sources/Updates.swift`)
- **Order, top to bottom (no hero gatekeeper card; per-VM switch lives on the `42pt` bar):**
  1. **Status Card (`VMMGroup`):**
     - Idle: `Updates` + `Check for Debian updates` + `.glassProminent` `Update`.
     - Running: `Updating…` + live APT phase subtitle + `.glass` `Stop` + inline indeterminate progress bar.
     - Completed (up to date): `7pt` green dot + `Up to Date` + `Checked <time>` + `.glassProminent` `Update`.
     - Completed (packages updated): `7pt` green dot + `<n> Packages Updated` + `<time>, <duration>` + `.glassProminent` `Update`.
  2. **`Updated` Section** (shown after a run that upgraded packages): package name on left, `.monospacedDigit()` new version on right.
  3. **`Activity Log (<n>)` Disclosure:**
     - Auto-opens while updating and auto-collapses when finished; header shows trailing `Copy Log` (`doc.on.doc` → `checkmark`) while expanded; bounded monospaced log box (`minHeight: 140`, `maxHeight: 240`).

### 3.10 Port Forwards (`MachinePortsView` in `Sources/PortsPane.swift`)
- **No hero card** (per-VM switch lives on the `42pt` bar). Two concise sections:
  1. **`Forwards` Section** (with trailing `All…` button opening `Settings → Port Forwards` (`⌘,`) beside `+` / `×` on the section header):
     - Embedded Row 1 composer: centered monospaced `[ Mac Port ] → [ VM Port ]` (`VM Port` defaults to `Mac Port` if left blank) + `.glassProminent` `Add`. Adding a Mac port that is already enabled on another VM succeeds and saves the new rule as Off (`enabled = false`).
     - Single-line numeric rows (zero `127.0.0.1:` prefix, rule names, or process subtitles): `[<hostPort>] → [<guestPort>]` (`.monospacedDigit()`), where clicking either `<hostPort>` or `<guestPort>` edits that port directly inline (`↩` commits, `Esc` cancels).
     - Trailing row controls: `Open in Browser` (`arrow.up.right`), per-row temporary pause `.switch` `Toggle` (toggling On when another VM already has `<hostPort>` enabled keeps the switch Off and presents the iconless `Port <hostPort> Is in Use` `OK` sheet without modifying the other VM), and `Remove` (`minus`, presenting the iconless `Remove “<hostPort> → <guestPort>”?` confirmation sheet). Empty state: `None`.
  2. **`Detected` Section** (shown when the VM is running and listening guest TCP ports other than SSH `:22` and already-forwarded guest ports are detected):
     - Compact rows showing `:<port>` (`.monospacedDigit()`) on the left and a 1-click `.glass` `Forward` button on the right (creates `[<port>] → [<port>]`).

### 3.11 Shared Folders (`MachineSharesView` in `Sources/SidePanel.swift`)
- **Single Headerless `VMMGroup` Card** (no `"Folders"` header, no hero card, and **no `+ Downloads` / `+ Desktop` preset chips**; `+` lives on the `42pt` Inspector header bar):
  - Clicking `+` on the `42pt` bar opens an **embedded Row 1 2-line composer** inside the card:
    - Line 1: monospaced `Folder` field + `.glass` `Choose…` (`NSOpenPanel` directory picker, auto-filling `/mnt/<slug>` when guest `Path` is empty).
    - Line 2: monospaced guest `Path` field + `Read Only` / `Read & Write` mode control + `.glassProminent` `Add`.
  - Rows:
    - Line 1: monospaced `<guestPath>` — clicking edits the guest mount path inline (`↩` commits, `Esc` cancels).
    - Line 2: `.secondary` `<hostPath>, ` + clickable `Read Only` ↔ `Read & Write` toggle.
    - Trailing controls: per-row temporary unmount `.switch` `Toggle` + `Remove` (`minus`), plus `Show in Finder` in the row context menu.
  - Empty state (when not adding): single quiet `None` row inside the card.

### 3.12 Memory (`MachineMemoryView` in `Sources/SidePanel.swift`)
- **No hero card** (per-VM switch, `Show in Finder`, and contextual `+` when `skills/` is active all live on the `42pt` Inspector header bar).
- **4-Segment Switcher:** **`MEMORY.md | SOUL.md | skills/ | daily/`** above **one `VMMGroup` card**:
  - `MEMORY.md` & `SOUL.md`: full-height monospaced editor inside the card (no placeholder text; auto-refreshes on MCP/external updates while preserving unsaved local edits) with trailing `Revert` (`.glass`) + `Save` (`.glassProminent`) footer row whenever modified.
  - `skills/`:
    - List view: optional embedded Row 1 composer (`[ Name ]` + `.glassProminent` `Add`, toggled by `+` on the `42pt` bar) above single-line `skills/<name>.md` rows with destructive `Delete` (`trash`) button and disclosure chevron (`None` when empty).
    - Drill-in view (clicking a skill or creating one): Row 1 header `[ ← skills/<name>.md ]` back button + `Delete` (`trash`) above the full-height monospaced editor + dirty `Revert` / `Save` actions.
  - `daily/`:
    - List view: single-line `daily/YYYY-MM-DD.md` rows (newest first; `None` when empty).
    - Drill-in view: Row 1 header `[ ← daily/YYYY-MM-DD.md ]` back button above the full-height read-only monospaced viewer.

### 3.13 Settings (`MachineSettings` in `Sources/Install.swift`)
- **Built-in non-plugin pane** (no On/Off switch on the `42pt` bar; `folder` `Show in Finder` sits on the `42pt` Inspector header bar).
- **Two Headerless `VMMGroup` Cards + Destructive Action Button** (no `"Hardware"` title above the card, no bottom `Show in Finder` button below the card):
  1. **Hardware Card** (3 symmetric rows, disabled while VM is running, paused, or transitioning):
     1. **CPU:** `cpu` icon + `CPU` + `"\(cpu) core(s)"` (`.secondary`, `.monospacedDigit()`), slider (`1...maxCPU`, no ticks), bounds `1 core` / `"\(maxCPU) cores"`.
     2. **Memory:** `memorychip` icon + `Memory` + `"\(memory) GB"`, slider (`1...maxMemory`, no ticks), bounds `1 GB` / `"\(maxMemory) GB"`.
     3. **Storage:** `internaldrive` icon + `Storage` + concentric numeric `TextField` (`GB`, clamp to `diskLower...diskUpper` + `NSSound.beep()` on out-of-range, revert + `NSSound.beep()` on non-numeric), slider (`0...diskUpper` track with locked `diskLower` floor), proportional bounds `"\(diskLower) GB"` / `"\(diskUpper) GB"`.
  2. **Live Options Card** (2-row `VMMGroup`, always editable even while the VM is running, paused, or transitioning):
     1. `Memory Balloon` + native `.switch` `Toggle` (on by default; opt-out persisted via `machines/<VM>/memory-balloon-off`; live-toggling Off immediately restores `targetVirtualMachineMemorySize` to 100% guest RAM, and toggling On dynamically reclaims idle guest memory under macOS `.warning` / `.critical` memory pressure).
     2. `Delete Protection` + native `.switch` `Toggle` (persisted via `machines/<VM>/delete-protected`).
  3. **`Delete Virtual Machine…` Button** (full-width `.glass` capsule button, `.controlSize(.large)`, `.red` label, below the `Delete Protection` card):
     - Always clickable; presents the native `“<name>” Is Protected` alert when `Delete Protection` is enabled, or `Delete “<name>”?` when unlocked (matching the sidebar and menu bar `Delete…` action).

### 3.14 App-Wide `Settings` Window (`AppSettingsView`, `⌘,`, `Sources/AppSettingsView.swift` + `Sources/SidePanel.swift`)
- Accessible from `Virtual Machine Manager ▸ Settings…` (`⌘,`) and from `All…` in the per-VM `Port Forwards` inspector. Zero extra toolbar/sidebar buttons in the workspace window.
- Full-height 2-column split window (`~600×468pt`):
  - **Left Category Sidebar (`152pt`, iconless text rows):**
    - Dedicated `44pt` top bar housing the macOS window traffic lights.
    - Two plain-text category rows (no icons or count badges): `Port Forwards` and `Plugins`.
    - Remembers the last selected category in `settings-ui.json` inside `SupportDir` (defaulting to `Port Forwards`).
  - **Right Detail Column:**
    - `44pt` header bar displaying the active category title (`Port Forwards` or `Plugins`) above the scrollable content pane.
- **Category 1 — `Port Forwards` (centralized cross-VM port forwards):**
  - When `Port Forwards` is turned off globally in `Plugins`: centered `Port Forwards Off` + `.glass` `Enable in Plugins` button.
  - **Filter Bar:** Concentric Liquid Glass `Search` capsule (matches port numbers and VM names) + `All | Active | Conflicts` segmented control (`Conflicts` displays a `7pt` orange dot whenever 2+ rules across VMs share the same `Mac Port`).
  - **`Forwards` Section** (unified table sorted numerically by `Mac Port`, then VM name; trailing `+` / `×` on the section header):
    - Embedded Row 1 composer: `[ Machine ▾ ]` (Liquid Glass pop-up menu) + monospaced `[ Mac Port ] → [ VM Port ]` + `.glassProminent` `Add` (adding a Mac port already enabled on another VM saves the new rule as Off so at most one VM has a given Mac port enabled at once).
    - 2-line stack rows (zero `127.0.0.1:` prefix, zero machine pills):
      - Line 1: `[<hostPort>] → [<guestPort>]` (`.monospacedDigit()`; clicking either port chip edits inline, `↩`/blur commits, `Esc` cancels).
      - Line 2 (`.secondary`): plain `<VM Name>` text.
      - Trailing controls: `Open in Browser` (`arrow.up.right`), per-row temporary pause `.switch` `Toggle` (toggling On when another VM already has `<hostPort>` enabled keeps the switch Off and presents `Port <hostPort> Is in Use` with `OK`, never modifying the other VM), and `Remove` (`minus`, presenting the iconless `Remove “<hostPort> → <guestPort>”?` confirmation sheet), mirrored in row context menu (`Open in Browser`, `Copy Local URL`, `Enable`/`Start`/`Resume “<VM>”`, `Remove…`).
      - Empty state: `None`.
  - **`Detected` Section** (shown when running VMs have unforwarded listening guest TCP ports other than SSH `:22`):
    - 2-line rows sorted by port: `:<port>` (`.monospacedDigit()`) on line 1, plain `.secondary` `<VM Name>` on line 2, and `.glass` `Forward` button on the right.
- **Category 2 — `Plugins` (`PluginsSettingsPane`):**
  - Two clean sections (compact single-line rows, no multi-line marketing blurbs):
    1. **`Installed`** (with trailing `+` button on the section header opening `NSOpenPanel` to install a custom plugin bundle/folder):
       - Lists user-installed plugins (icon, name, `.monospacedDigit()` version, `Show in Finder` `folder`, destructive `Uninstall` `trash` with iconless confirmation sheet, and global `.switch` `Toggle`), or `None` when no third-party plugins are installed.
    2. **`Built-In`**:
       - Lists all 7 bundled plugins (`Terminal`, `Backups`, `Checkpoints`, `Updates`, `Port Forwards`, `Shared Folders`, `Memory`) with icon, name, `Show in Finder` (`folder`), and global `.switch` `Toggle`.

### 3.15 Modal Sheets & Native Alerts
- **`New Virtual Machine` Sheet (`~388pt` wide, `Sources/Welcome.swift`):**
  - Title: `New Virtual Machine`.
  - **Name (`VMMGroup`):** `Name` label + trailing `TextField` (pre-filled with unique default name or search query) + inline `.red` validation caption beneath when duplicate or invalid.
  - **Collapsible `Hardware` (`VMMGroup`):**
    - Summary row: `Hardware` on left, `<n> cores, <m> GB, <d> GB` (`.monospacedDigit()`, `.secondary`) + disclosure chevron on right (collapsed by default).
    - Clicking expands the 3 symmetric `CPU`, `Memory`, and `Storage` slider rows inside the same `VMMGroup` card (matching `Settings` §3.13 1:1).
  - **Creation Options (`VMMGroup`):**
    - `Start automatically` + `.switch` `Toggle` (on by default).
    - `Delete protection` + `.switch` `Toggle` (on by default; writes `machines/<VM>/delete-protected` on creation).
  - **Footer:** `Cancel` (`.glass`, `.cancelAction`) + `Create` (`.glassProminent`, `.defaultAction`, disabled when name is empty/invalid or while cloning).
- **`Rename Virtual Machine` Sheet (`NameMachine`, `~340pt` wide):**
  - Title `Rename Virtual Machine`, `.secondary` `Choose a new name for “<name>”.`, `Name` `TextField`, inline `.red` validation error when invalid/duplicate, `Cancel` (`.cancelAction`) + `Rename` (`.defaultAction`).
- **Confirmation Sheets (`VMMConfirmationSheet`, iconless modal sheets) & Native Error `.alert`s:**
  - Confirmation popups use `VMMConfirmationSheet` (`~272pt` centered modal sheet with **no app icon**, bold `<Verb> “<Target>”?` title, declarative `.secondary` message, and side-by-side `Cancel` `.cancelAction` + prominent action `.defaultAction` capsule buttons). Backend error dialogs remain native `OK` `.alert`s.

  | Dialog | Message | Buttons |
  | :--- | :--- | :--- |
  | `Delete “<name>”?` | `The virtual machine and its disk will be deleted. This can’t be undone.` | `Cancel` / `Delete` (destructive) |
  | `“<name>” Is Protected` | `Turn off Delete Protection in Settings to delete this virtual machine.` | `Cancel` / `Open Settings` (default) |
  | `Stop “<name>”?` | `The virtual machine will be powered off immediately. Unsaved work in the guest may be lost.` | `Cancel` / `Stop` (destructive) |
  | `Restore Backup?` | `Files in this virtual machine will be restored from <date>. A safety backup is saved first.` | `Cancel` / `Restore` (destructive) |
  | `Delete Backup?` | `The backup from <date> will be deleted. This can’t be undone.` | `Cancel` / `Delete` (destructive) |
  | `Restore “<name>”?` | `This virtual machine will roll back to this checkpoint. Changes made since then will be replaced.` | `Cancel` / `Restore` (destructive) |
  | `Delete “<name>”?` (checkpoint) | `This checkpoint will be deleted. This can’t be undone.` | `Cancel` / `Delete` (destructive) |
  | `Delete “<file>”?` (skill) | `This skill file will be deleted from the virtual machine’s memory. This can’t be undone.` | `Cancel` / `Delete` (destructive) |
  | `Remove “<hostPort> → <guestPort>”?` | `This port forward will be removed from this virtual machine.` (or `… from “<name>”.` in `Settings`) | `Cancel` / `Remove` (destructive) |
  | `Port <hostPort> Is in Use` | `Turn off port <hostPort> on “<owner>” to enable it on this virtual machine.` (or `… on “<target>”.` in `Settings`) | `OK` (default) |
  | `Uninstall “<plugin>”?` | `This plugin will be removed from Virtual Machine Manager.` | `Cancel` / `Uninstall` (destructive) |
  | `Backup Error`, `Update Failed`, `Couldn’t Update Settings`, `Couldn’t Update Shared Folders`, `Couldn’t Update Port Forwards`, `Checkpoint Error`, `Memory Error`, `Plugin Error` | message | `OK` |

### 3.16 Menu Bar Shortcuts (`.commands` in `Sources/App.swift`)
- **File:** `New Virtual Machine…` `⇧⌘N`, `New Window` `⌘N`, divider, `Close Window` `⌘W`, divider, `Rebuild Golden Image…`.
- **Machine** (targets active VM in key window): `Start` / `Resume` `⌘R`, `Pause` `⌥⌘P`, `Stop…` `⌥⌘.`, divider, `Open in New Window`, `Rename…`, divider, `Delete…` `⌘⌫` (presents `“<name>” Is Protected` when Delete Protection is enabled), divider, `Open in Terminal.app` `⇧⌘T`.
- **View:** `Show/Hide Sidebar` `⌃⌘S`, `Show/Hide Inspector` `⌥⌘I`, `Find Virtual Machine…` `⌘F`, divider, `Terminal` `⌥⌘1`, `Backups` `⌥⌘2`, `Checkpoints` `⌥⌘3`, `Updates` `⌥⌘4`, `Port Forwards` `⌥⌘5`, `Shared Folders` `⌥⌘6`, `Memory` `⌥⌘7`, `Settings` `⌥⌘8`, divider, `Enter Full Screen` `⌃⌘F`.

---

## 4. Visual Snapshot Baselines (`tests/__Snapshots__/`)

Golden PNG baselines are stored in `tests/__Snapshots__/` and verified by `./scripts/test-ui-snapshots.sh` in an isolated temporary `VMM_DIR`.
- Any unapproved visual change fails `./scripts/test-ui-snapshots.sh` and writes actual/diff PNGs to `/tmp/vmm-snapshot-diffs/`.
- Re-record baselines (`./scripts/test-ui-snapshots.sh --record`) only when implementing user-approved spec updates, then re-run `./scripts/test-ui-snapshots.sh` to verify 100% deterministic pass.
