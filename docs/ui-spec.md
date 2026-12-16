# Virtual Machine Manager — UI Specification & Storyboard

This document is the **single source of truth** for the macOS app's visual layout, navigation storyboard, interaction states, and HIG rules. AI agents must read this file before modifying any UI in `Sources/` and must not deviate from it without explicit user approval.

**Approved visual references:**
- [`docs/mockups/right-panel-redesign.html`](mockups/right-panel-redesign.html) — Terminal-First Right Panel (Option 2): minimal toolbar (`Play/Pause`, `Stop…`, `Show Inspector`), 4-segment icon-only picker inside the inspector header, opening to **Terminal** by default instead of Settings.
- [`docs/mockups/create-vm-wizard.html`](mockups/create-vm-wizard.html) — Single-page in-tab New Virtual Machine view (generated name, Hardware sliders matching Settings, Start automatically, Cancel / Create).
- [`docs/mockups/inspector-redesign.html`](mockups/inspector-redesign.html) — Redesigned Inspector (Unified Hero Status Card with inline progress drawer, fluid Backups & Updates state transitions, semantic pattern prefix badges, anchored Tools card, bounded Activity Log, harmonized Settings).
- [`docs/mockups/new-tab-redesign.html`](mockups/new-tab-redesign.html) — Redesigned New Tab view (unified Grid/List switcher, 16:10 VM preview cards, floating Liquid Glass command row).
- [`docs/mockups/browser-tabs.html`](mockups/browser-tabs.html) — Chrome-style Liquid Glass VM tabs, multi-window tabs (no left sidebar).
- [`docs/mockups/liquid-glass.html`](mockups/liquid-glass.html) — inspector tools, Quick Start, Welcome splash, sheets, and alerts.
- [`docs/mockups/liquid-glass-components.html`](mockups/liquid-glass-components.html) — component-by-component Liquid Glass catalog (always-transparent clear glass slider thumb + blue tinted glass track fill, gliding glass active tab pills, concentric glass inputs, luminous glass progress bars, hover-blooming glass row icons).
- [`docs/mockups/liquid-glass-forms.html`](mockups/liquid-glass-forms.html) — Liquid Glass form redesign (16pt concentric grouped cards with top specular hairline, tinted inline composer trays, Settings, Backups, NameMachine sheet, Quick Start).

Where this document and the mockups disagree, this document wins; fix the mockup.

> [!IMPORTANT]
> Status (2026-12-11): the Liquid Glass redesign below has been **approved, but it is not implemented yet**. Until each screen is implemented, the snapshot baselines in `tests/__Snapshots__/` still show the old UI. Re-record them only as part of implementing the matching section (see §4).

---

## 1. Design Constitution (Apple HIG + Liquid Glass)

Authoritative references:
- [Apple HIG — Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos)
- [Apple HIG — Patterns](https://developer.apple.com/design/human-interface-guidelines/patterns)
- [Apple HIG — Materials (Liquid Glass)](https://developer.apple.com/design/human-interface-guidelines/materials)
- [WWDC25 Session 356 — Build a SwiftUI app with the new design](https://developer.apple.com/videos/play/wwdc2025/356/)

1. **Two layers, never mixed.**
   - **Control layer = Liquid Glass.** Every interactive control floats above the content: toolbar buttons and groups, the inspector segmented control, push buttons (`.glass` / `.glassProminent`), pop-up menus, context menus, sheets, alerts, and the floating sidebar. Use the native APIs behind `#available(macOS 26.0, *)` (`.glassEffect`, `GlassEffectContainer`, `.buttonStyle(.glass/.glassProminent)`, capsule and circle shapes). On macOS 14–15, fall back to `.bordered` / `.borderedProminent` and `.ultraThinMaterial`.
   - **Content layer = minimal.** Grouped sections use a soft fill (`.formStyle(.grouped)` look) with **no borders, no shadows, and no per-colour-scheme opacity math**. Rows have inset separators. The guest framebuffer, terminal canvas and logs are content.
   - **Never glass-on-glass.** Never apply Liquid Glass to content cards or rows.
2. **One section style app-wide.** Replace `SidePanelLauncherSection`, `BackupContentGroup` and `vmmGlassCard` (used on content) with one shared quiet section view (`VMMGroup`). Section header: 11pt semibold `.secondary`, with optional trailing controls. Section footer: 11pt `.secondary`. Corner radius 16 (concentric with 10pt inner form inputs and capsule controls) with a subtle 0.5pt top specular hairline and no glass-on-glass.
3. **Minimal wording.**
   - Use as few words as possible.
   - Don't use "·" (middle dot) separators. Use a comma, or one fact per line.
   - Placeholders are short nouns (`Name`, `Path`, `Pattern`), never example values.
   - Use Title Case for button and window titles.
   - Use the standard macOS terms: **Choose…** for a button that opens a file chooser, **Show in Finder** for revealing a file.
4. **Icons only when they carry information.** No decorative leading icons on status headers or on rows whose section title already says what they are.
5. **Row actions are always visible.** Inline row actions (Restore, Delete, Remove) are small borderless `.secondary` icon buttons, always visible, blooming into a subtle circular Liquid Glass pill on hover (red-tinted for destructive actions), and duplicated in the row's context menu. Never hover-only.
6. **Standard HIG patterns.**
   - Pop-up menus (`Picker` `.menu`) for mutually exclusive modes.
   - Segmented controls for a small fixed set of views.
   - On-demand inline composers.
   - Native sheets and alerts for modality.
7. **Error and validation hierarchy.**

   | Scenario | Required Pattern | Forbidden Pattern |
   | :--- | :--- | :--- |
   | Out-of-range numeric input (e.g. Storage GB) | Clamp to `[min, max]` + `NSSound.beep()` on commit (`onSubmit` / blur) | Floating toast banner, modal `.alert`, or clearing the field |
   | Non-numeric / empty numeric input | Revert to last saved value + `NSSound.beep()` on commit | Floating toast banner or modal `.alert` |
   | Form text validation inside a sheet (e.g. VM name) | Inline `.red` text directly beneath the `TextField` | Separate modal alert on top of the sheet |
   | Backend / system failure (resize, backup, update) | Native macOS `.alert("<Title>", ...)` with an `"OK"` button | Web-style floating top/bottom toast banner |
   | Destructive confirmation (Delete VM, Stop VM, Restore, Delete Backup) | Native macOS `.alert(...)` with `.cancel` + `.destructive` roles | Custom hand-rolled confirmation `.sheet` |
8. **Sibling symmetry.** Controls in the same group share one structure. Example: CPU, Memory and Storage all show icon, label and value **with units**, then a slider, then `.caption` `.secondary` `.monospacedDigit()` min/max bounds. No tick marks on any of them.
9. **Keyboard.**
   - Every sheet binds `.keyboardShortcut(.cancelAction)` to Cancel and `.keyboardShortcut(.defaultAction)` to the primary button.
   - Every toolbar and inspector command is also in the menu bar (§3.11).
10. **Typography and colour.**
    - Semantic styles only (`.primary`, `.secondary`, `.tertiary`, `.red`, `.green`, accent).
    - `.monospacedDigit()` on every number.
    - Body 13pt, captions and headers 11pt.
    - Corner radii: window 22, section 16, sheet inputs 12, section inputs 10, controls capsule or circle (concentric).

---

## 2. App Storyboard & Navigation Flow

```mermaid
flowchart TD
    Launch["App Launch"] --> HasVMs{"Golden image & VMs?"}
    HasVMs -->|First Run| Splash["Welcome splash<br/>(Sources/Welcome.swift)"]
    Splash -->|Quick Start| QuickStart["Quick Start Window<br/>(Sources/QuickStart.swift)"]
    HasVMs -->|Ready| BrowserWin["Browser Window (multi-window)<br/>(Sources/Welcome.swift)"]

    BrowserWin --> TabBar["Upper-left Liquid Glass Tab Bar<br/>VM tabs (max 168pt) + New Tab (+)"]
    BrowserWin --> NewTab["New Tab (Liquid Glass)<br/>Fuzzy Search + VM list + Create"]
    BrowserWin --> CreateVM["New Virtual Machine Page<br/>Name + Hardware + Start automatically"]
    BrowserWin --> Detail["VM Tab: guest screen<br/>(Sources/Install.swift)"]
    BrowserWin --> Inspector["Inspector (⌥⌘I)<br/>MachineSidePanel (Sources/SidePanel.swift)"]

    NewTab -->|Create| CreateVM
    NewTab -->|Rename| NameSheet["Sheet: Rename Virtual Machine"]
    NewTab -->|Delete| DeleteAlert["Alert: Delete “name”?"]
    TabBar -->|Move Tab to New Window / ⌘N| BrowserWin

    Detail -->|Stop| StopAlert["Alert: Stop “name”?"]

    Inspector --> Terminal["⌥⌘1 Terminal<br/>(Sources/Shell.swift)"]
    Inspector --> Backups["⌥⌘2 Backups<br/>(Sources/Backups.swift)"]
    Inspector --> Updates["⌥⌘3 Updates<br/>(Sources/Updates.swift)"]
    Inspector --> Memory["⌥⌘5 Memory<br/>(Sources/SidePanel.swift)"]
    Inspector --> Settings["⌥⌘4 Settings<br/>(Sources/Install.swift)"]
    BrowserWin --> AppPlugins["⌘, Plugins Window<br/>(Sources/SidePanel.swift)"]

    Backups -->|Restore| RestoreAlert["Alert: Restore Backup?"]
    Backups -->|Delete| DeleteBackupAlert["Alert: Delete Backup?"]
    Backups -->|Backend Error| BackupErrAlert["Alert: Backup Error"]
    Updates -->|Backend Error| UpdateErrAlert["Alert: Update Failed"]
    Settings -->|Backend Error| SettingsErrAlert["Alert: Couldn’t Update Settings"]
```

Removed in this redesign:
- the **left sidebar** (`NavigationSplitView` sidebar) and sidebar toggle;
- the **Open in New Window** (`rectangle.on.rectangle`) pop-up button in the toolbar;
- the inspector **New Tab** launcher page and `MachineSideTool.newTab`;
- browser-style closable inspector tabs and their `+` button;
- the custom **DeleteMachine** sheet;
- the **Close Terminal Tab?** alert;
- the Updates **second page** (log view with back button).

---

## 3. Screen-by-Screen Specification & State Matrix

### 3.1 Welcome Splash (`Sources/Welcome.swift`, first run)
- **Content:**
  - The **real app icon** at 84pt. Prefer `NSApp.applicationIconImage`, falling back to `Resources/AppIcon.icns`. No gradient or SF Symbol fallback, and no extra mask or background.
  - Title `Welcome`.
  - Subtitle `Download Debian 13 for this Mac.`
- **Control:** one large `.glassProminent` `Quick Start` button at full width, bound to `.defaultAction`.

### 3.2 Browser Window (`Sources/Welcome.swift` + `Sources/Install.swift`)
- **Layout:** Chrome-style multi-window tabbed browser with **no left sidebar** and trailing `.inspector` (shown only on VM tabs). The VM framebuffer starts cleanly below the 52pt top bar and fills 100% of the width from `x = 0` to the right edge (or inspector).
- **Upper-left Liquid Glass Tab Bar:**
  - Sits right after the traffic lights: a lightweight translucent outer rail containing open tabs (no nested glass-on-glass), followed by a matching circular Liquid Glass `+` button (`New Tab`, `⌘T`). Nothing appears between `+` and the trailing controls (no window title or status subtitle in the toolbar).
  - **Words on the glass surface (never under it):** the active tab applies `.glassEffect(.regular.interactive(), in: .capsule)` + `.glassEffectID` directly to the tab's content view so macOS renders the label, status dot, and `×` button cleanly on top of the Liquid Glass lens as it glides between tabs.
  - Chrome-style uniform tab sizing: all open tabs share the same width—**168pt max**, shrinking evenly as more tabs open down to a **72pt min**, then scrolling horizontally inside the strip—with single-line tail truncation (`…`) and a hover `.help` tooltip showing the full name.
  - VM tab shows status dot (green = running, orange = paused/starting, `.tertiary` = stopped) + VM name + hover/active `×` close button.
  - `New Tab` shows `+` icon + `New Tab` + close button.
  - `New Virtual Machine` shows `+` icon + `New Virtual Machine` + close button.
  - **Closing a VM tab (`×` or `⌘W`) does not pause or stop the VM** (it stays running in the background; quitting the app pauses all running VMs). Closing the last tab closes the window (matching Chrome).
  - Tab context menu: `Move Tab to New Window`, divider, `Close Tab` (`⌘W`), `Close Other Tabs`.
- **New Tab (Liquid Glass Unified Grid / List):**
  - **Floating Liquid Glass command row** (`40pt` uniform height, centered above the content):
    - Liquid Glass `Search` capsule (live **fuzzy subsequence matching** with accent-highlighted matched characters, `↑`/`↓` selection, `↩` to open or create when no match, `Esc` to clear).
    - Liquid Glass 2-segment icon toggle switching between **Grid** (default, `maxWidth: 820pt`) and **List** (`maxWidth: 640pt`), remembered via `@AppStorage`.
    - Circular Liquid Glass `Plugins` (`puzzlepiece.extension`, `⌘,`) button opening the Plugins settings window.
    - `.glassProminent` `+ New` capsule button (changes to `+ Create` while typing).
  - **Unified alphabetical order (no `Active` / `Stopped` sections):** machines stay in a stable position when started or paused.
  - **Grid view (default):** 3-column responsive grid of quiet sculpted cards (`18pt` outer radius, soft fill + `0.5pt` top specular hairline, no glass-on-glass):
    - Clean, unobstructed `16:10` preview thumbnail (`11pt` concentric radius): shows real `pausePreview` / guest preview when running or paused (full natural brightness, no dark shade), and a quiet neutral matte surface with no center icon when stopped or before a frame is captured (no `Open` / `Other Window` chips).
    - 2-line footer: VM name on line 1, status dot + status text (`Running`, `Paused`, `Stopped`, or transitional `Starting…` / `Pausing…` / `Stopping…`, no IP address) on line 2, with a vertically centered `⋯` action blooming into circular Liquid Glass on hover (`Open in New Window`, `Rename…`, divider, `Delete…`). No inline Start/Play button.
  - **List view:** single quiet `VMMGroup` (`16pt` radius) with inset dividers aligned to the VM name (`leadingInset: 156`); each row (`minHeight: 100pt`) has a readable `128×80` (`16:10`, `10pt` radius) preview thumbnail, 2-line VM name + status dot/text stack (no IP), and always-visible `⋯` action (no inline Start/Play button, no `Open`/`Other Window` badges, and no redundant bottom `+ New Virtual Machine` row).
  - **No-match search state:** quiet centered card with `No matching virtual machines`, one-line subtitle, and a `.glassProminent` `Create “<query>”` button (`↩`). Creating from a search query `<query>` opens the `New Virtual Machine` page pre-filled with `My Debian <query>` (omitting the prefix if `<query>` already starts with `My Debian`).
  - Clicking an open VM jumps to its tab (or focuses its window if open in another window). Clicking an unopened VM replaces the `New Tab` with that VM.
- **New Virtual Machine Page (in-tab, replacing `New Tab`):**
  - Centered `480pt` column, minimal copy (no subtitles or helper paragraphs).
  - Header: circular Liquid Glass `←` back button + `New Virtual Machine` (19pt semibold).
  - **Name** (`VMMGroup`): `Name` label + concentric glass `TextField` pre-filled with generated name (`My Debian xxxx`, or `My Debian <query>` when launched from search). Inline `.red` error beneath the field on duplicate/invalid name.
  - **Hardware** (`VMMSection` with `"Hardware"` header, identical slider grammar to `MachineSettings` §3.9):
    - `CPU`: `1...maxCPU`, default `2 cores`.
    - `Memory`: `1...maxMemory`, default `2 GB`.
    - `Storage`: `0...510` track scale with locked floor at `8 GB` (smallest golden snapshot size), default `8 GB`, proportional bounds via `StorageScaleLayout`, numeric `GB` input with clamp + `NSSound.beep()`.
  - **Start automatically** (`VMMGroup`): single row with `Start automatically` label + native macOS `Toggle` (on by default).
  - **Actions** (trailing): `Cancel` (`.glass`, `.cancelAction`, returns to `New Tab`) and `Create` (`.glassProminent`, `.defaultAction`, disabled when name is empty or cloning). While creating, displays a quiet `Creating “<name>”…` card with an indeterminate progress bar, then opens the new VM in the same tab (and boots it if `Start automatically` is enabled).
- **Toolbar (trailing — persistent across all tabs, disabled on `New Tab` so the right glass island never jumps or disappears):**
  - **No** `Open in New Window` pop-up button.
  - One Liquid Glass group: `Play/Pause` (`play.fill` / `pause.fill`) and `Stop…` (`stop.fill`), disabled on `New Tab`.
  - When the inspector is hidden (including on `New Tab`), a separate Liquid Glass circle `Show Inspector` (`sidebar.trailing`, `⌥⌘I`), disabled on `New Tab`.
- **VM Canvas States:**

  | State | Canvas |
  | :--- | :--- |
  | Running | Guest framebuffer edge to edge (`x = 0` to right edge/inspector), pointer and keyboard captured, no overlay. |
  | Paused | `pausePreview` (full natural brightness, no dark shade) + one centred 56pt transparent Liquid Glass (`.glass`, `.circle`, not tinted blue) Play button. |
  | Stopped | Black canvas + one centred 56pt transparent Liquid Glass (`.glass`, `.circle`) Play button. No status caption. |
  | Open in another window | Dimmed preview + `.glassProminent` `Show Window` + caption `Open in another window`. |

- **Stop confirmation:** see §3.10.

### 3.3 Multiple Windows (`WindowGroup` in `Sources/App.swift`)
- Any number of browser windows can be open simultaneously, each with its own independent tab list and active tab.
- `File ▸ New Window` (`⌘N`) opens a new browser window starting on `New Tab`.
- `Move Tab to New Window` (from a tab's context menu) moves that VM tab into a fresh browser window without stopping it.
- The toolbar auto-hides in Full Screen (`⌃⌘F`).

### 3.4 Quick Start Window (`Sources/QuickStart.swift`)
- **Window title:** `Quick Start`.
- **Header:** title `Set Up Debian 13` (20pt semibold) and subtitle `About 10 minutes` (`.secondary`). No dynamic headline.
- **Steps:**
  - One quiet grouped section, one row per step.
  - The status icon is **pinned to the vertical centre of the title's first line** (`HStack(alignment: .firstTextBaseline)` + `alignmentGuide`), never the row centre.
  - Icons: done = green checkmark; active = accent spinner; waiting = `.tertiary` empty circle; failed = red ✕; cancelled = neutral ⊖ (`.secondary`).
  - Done and waiting rows show **only the title** (no `Done` / `Waiting` captions). Waiting titles are `.secondary`, and the active title is semibold. The active row has no tinted background.
- **Active step detail (only on the active row):**
  - Downloading: linear determinate `ProgressView`, then a caption row with `412 MB of 980 MB` on the left and `42%` on the right (`.monospacedDigit()`). No time-remaining estimate.
  - Installing: installer preview (232×146, radius 10) with a small glass `Open Preview` button in the bottom-right corner.
  - Failed: short red caption `Installer failed.` No log button.
  - Cancelled: `.secondary` caption `Cancelled`.
- **Footer (trailing):**

  | State | Buttons |
  | :--- | :--- |
  | Downloading | `Reset` (`.glass`, always visible) + `Cancel` (`.glass`, `.cancelAction`) |
  | Installing / other running states | `Reset` |
  | Failed / Cancelled | `Reset` + `Try Again` (`.glassProminent`, `.defaultAction`) |

### 3.5 Inspector Shell (`MachineSidePanel` in `Sources/SidePanel.swift`)
- **Toolbar:**
  - One **divider-free icon-only Liquid Glass pill bar** (no `|` separators between icons), in fixed order: Terminal (`terminal`, ⌥⌘1), Backups (`archivebox`, ⌥⌘2), Updates (`arrow.triangle.2.circlepath`, ⌥⌘3), optional Memory (`brain`, ⌥⌘5 — visible while `vmm-memory` is enabled globally), and Settings (`gearshape`, ⌥⌘4).
  - The active tool sits on a gliding Liquid Glass capsule lens (`VMMGlassTabRailBackground` + `vmmGlassTabSurface`). Each icon has a `.help` tooltip with name and shortcut, e.g. `Terminal  ⌥⌘1`.
  - Per-tool actions sit between the segmented control and the trailing `Hide Inspector` glass circle (`sidebar.trailing`, ⌥⌘I).
- **Rules:**
  - There is always exactly one selected tool, remembered per machine. A machine opens on **Terminal** the first time (not Settings).
  - Selecting Terminal does not start a stopped machine; the terminal shows the stopped status (`[Virtual machine stopped]`) with no inline Start button. `Open in Terminal.app` and the Backups/Updates actions still start it when needed.
  - No closable tabs, no `+`, no empty state.

### 3.6 Terminal (`MachineShellPane` in `Sources/Shell.swift`)
- **Body:** terminal canvas edge to edge, with no divider and no tinted sub-tab bar.
- **Sub-tabs:**
  - A crystal-clear Liquid Glass rail floating at the top-left over the canvas (`.safeAreaInset(edge: .top)` + soft scroll edge), with an elevated luminous Liquid Glass active pill behind crisp foreground labels, a matching glass `+` circle, and `Open in Terminal.app` (`arrow.up.forward`) as a matching circular Liquid Glass button at the rightmost edge of the sub-tab bar.
  - The selected sub-tab shows a close ✕. These are the **only** closable tabs in the app.
  - Each sub-tab is labelled with its connected shell (`bash`, `zsh`, …), or `Terminal` while not connected.
  - Closing the last sub-tab leaves one fresh session, so Terminal is never empty.
- **Toolbar actions:**
  - `Reconnect` (`arrow.clockwise`), only when disconnected.

### 3.7 Backups (`MachineBackupsView` in `Sources/Backups.swift`)
Mirrors the borgmatic `/etc/borgmatic/config.yaml` structure. The config is generated inside the VM via `borgmatic config generate`, read over SSH when the VM is online, and read-only from `disk.img` when it is stopped. The UI does **not** show the config path or offer to edit the YAML.

Order, top to bottom:

1. **Unified Hero Status Card** (`VMMHeroStatusCard`, `16pt` concentric `VMMGroup` with one stable title, one concise progressive subtitle, optional subtle 7pt green status dot when up-to-date/backed-up, trailing Liquid Glass action pill, and an inline Liquid Glass progress bar with no repeated caption underneath):
   - First load for a machine: `Checking backups…` + inline indeterminate Liquid Glass progress bar. Every section below is hidden until loaded (never flashes `No Backups` or `Set Up Backups`). Backup state is kept per machine, so switching inspector tools does not reload.
   - Tools missing: `Set Up Backups` + `Requires Borg and Borgmatic` + `.glassProminent` `Install`. The **Tools** card stays anchored below (`Not installed`) so transitioning to Installed never feels like a blank void exploding into cards.
   - Installing tools: `Installing…` (title stays stable) + `Starting virtual machine` / `Resuming virtual machine` → `Borg and Borgmatic` + inline indeterminate Liquid Glass progress bar; Tools rows show `Installing…`.
   - No backups yet: `No Backups` + `Add a source below` (or `Ready to back up`) + `Back Up Now` (disabled until a source exists).
   - Ready (has backups): subtle 7pt green dot + `Last Backup` + `Today, 18:02, 1.42 GB` + `.glassProminent` `Back Up Now`.
   - Backing up: `Backing Up…` (title stays stable) + `Starting virtual machine` → `Creating snapshot` + inline Liquid Glass progress bar.
   - Restoring: `Restoring…` (title stays stable) + `Starting virtual machine` → `Saving safety backup` + inline Liquid Glass progress bar.
   - Source, exclude and SQLite edits appear in their section immediately; a failed save shows `Backup Error` and reloads the real state.
2. **History** (renamed from Snapshots; glides in smoothly once tools are installed and the first backup exists):
   - The 3 most recent backups, each with a relative date (`Today, 18:02`, `Yesterday, 18:00`, `Dec 9, 18:01`) and a `.monospacedDigit()` size.
   - Then a `Show All (n)` row.
   - Always-visible Restore (`arrow.counterclockwise`) and Delete (`trash`) icon buttons, plus the context menu `Restore…` / `Delete…`.
3. **Source Directories / Patterns:**
   - Header: a glass pop-up `Picker(.menu)` switching between `Source Directories` (`source_directories`) and `Patterns` (`patterns`), which are mutually exclusive. A trailing glass `+` circle opens an inline composer.
   - Directory rows: a guest-probed folder or file icon + the full path + an always-visible remove (`minus`) button.
   - Pattern rows: semantic prefix badge (`R` accent, `+` green, `-` red, `!` orange) + monospaced pattern body + a remove button.
   - Directory composer: `Path` field + `Choose…` (`.glass`) + `Add` (`.glassProminent`, disabled while empty).
   - Pattern composer: glass prefix pop-up (`R` / `+` / `-` / `!`) + monospaced `Pattern` field + `Choose…` + `Add`.
   - Empty: `None`.
4. **Exclude Patterns** (`exclude_patterns`), visible in both modes:
   - Monospaced rows with no icon, each with an always-visible remove button.
   - Header `+` opens an inline composer.
   - Empty: `None`.
5. **SQLite Databases** (`sqlite_databases`), always present when tools are installed:
   - Rows have no icon: `name` on line 1 and `path` as an 11pt `.secondary` monospaced line 2, plus an always-visible remove button.
   - Header `+` opens an inline composer: `Name` + `Path` + `Choose…` + `Add`.
   - No automatic SQLite detection.
   - Empty: `None`.
6. **Tools** (last section; anchored in Not Installed, Installing, and Installed states for visual continuity):
   - Rows `Borg` and `Borgmatic`, each with its installed version right-aligned (`.monospacedDigit()`), `Installing…` while installing, or `Not installed` before setup.
   - When a newer version exists:
     - one `Update` (`.glass`, small) in the **section header**, which updates both tools;
     - a one-line footer such as `Borg 1.4.2 is available.`
   - When both are current: no button and no footer.
- **Dialogs:** native `.alert` for `Restore Backup?`, `Delete Backup?` and `Backup Error` (§3.10).

### 3.8 Updates (`MachineUpdatesView` in `Sources/Updates.swift`)
Single scrollable page, with no secondary view or back button. Order, top to bottom:

1. **Unified Hero Status Card** (`VMMHeroStatusCard`, identical grammar to Backups — no decorative icon box, no repeated caption under the progress bar):
   - Idle: `Updates` + `Check for Debian updates` + `.glassProminent` `Update`.
   - Starting / Connecting / Updating: `Updating…` (title stays stable) + `Starting virtual machine` / `Resuming virtual machine` / `Connecting` → live APT phase + `.glass` `Stop` + inline indeterminate Liquid Glass progress bar.
   - Stopping: `Stopping…` + inline indeterminate Liquid Glass progress bar (`Stop` disabled).
   - Completed (up to date): subtle 7pt green dot + `Up to Date` + `Checked today at 18:02` + `.glassProminent` `Update`.
   - Completed (packages updated): subtle 7pt green dot + `<n> Packages Updated` + `Today at 18:04, 14.2s` + `.glassProminent` `Update`.
2. **Updated** (glides in after a run that changed packages):
   - Rows show the package name + the **new version only** (`openssl 3.5.1`). No old → new arrows.
3. **Activity Log:**
   - Disclosure header `Activity Log (n) ›`, collapsed by default after a run and opened automatically while updating.
   - When open, the log is a quiet, bounded monospaced card (`16pt` radius, `minHeight: 140`, `maxHeight: 240`, never snapping full-height), and the header shows a glass `Copy Log` circle (`doc.on.doc` → `checkmark` for 1.5s after copying).
   - Hidden when idle with no log output.
- **Dialogs:** native `.alert("Update Failed")` with `OK`.

### 3.9 Settings (`MachineSettings` in `Sources/Install.swift`)
- **One `Hardware` section** (`VMMSection` with `"Hardware"` header and a subtle inline `lock.fill` indicator when running, paused, or transitioning).
- **Rows, in order, with identical structure:**
  1. **CPU:** `cpu` icon + `CPU` + `"\(cpu) cores"` (`.secondary`, `.monospacedDigit()`); `VMMGlassSlider(1...maxCPU)` (always-transparent clear Liquid Glass capsule thumb + blue tinted Liquid Glass fill + floating glass value pill on drag) with no ticks; bounds `1 core` and `"\(maxCPU) cores"`.
  2. **Memory:** `memorychip` icon + `Memory` + `"\(memory) GB"`; `VMMGlassSlider(1...maxMemory)` with no ticks; bounds `1 GB` and `"\(maxMemory) GB"`.
  3. **Storage:** `internaldrive` icon + `Storage` + a concentric translucent Liquid Glass `TextField` (62pt, right-aligned, `.monospacedDigit()`) + `GB`; `VMMGlassSlider(trackRange: 0...diskUpper, allowedRange: diskLower...diskUpper)` with subtle locked floor indicator; proportional bounds via `StorageScaleLayout` (`"\(diskLower) GB"`, `"\(diskUpper) GB"`).
- **Below the group:** one small `.glass` `Show in Finder` button, trailing-aligned (reveals the disk image via `NSWorkspace.activateFileViewerSelecting`). This replaces the `Open Disk in Finder` row and its section.
- **Per-VM `Memory` inspector tab (`MachineMemoryView`, ⌥⌘5, visible while `vmm-memory` is enabled globally):**
  - When toggled off for the VM: `VMMHeroStatusCard` (`Memory Off` + `Agents won’t read or save maintenance notes for this VM`) with a `.glassProminent` `Turn On` button.
  - When enabled for the VM (two quiet cards):
    1. `VMMHeroStatusCard` (`Memory` + `Helps AI agents maintain this virtual machine`) with trailing `Show in Finder` (`.glass`, revealing `machines/<VM>/memory/`) and per-VM `.switch` `Toggle`.
    2. File section (`Stored with this virtual machine and cloned automatically on fork.`) using exact standard tabs (`MEMORY.md`, `SOUL.md`, `skills/` with `+` inline composer and `trash` delete confirmation `.alert`, and read-only `daily/`), concentric `10pt` monospaced `TextEditor` with starter `# VM Maintenance Notes` / `# Maintenance Rules` placeholders, and `Revert` / `Save` buttons when modified.
- **App-wide `Plugins` settings window (`PluginsSettingsView`, `Virtual Machine Manager ▸ Settings…`, `⌘,`):**
  - Single quiet `Plugins` section (`Toggle per virtual machine in Inspector ▸ Memory (⌥⌘5).`) with header `+` (`NSOpenPanel` `Choose`), plugin name/version/description, `Show in Finder`, user-plugin `Uninstall` `.alert`, and global `.switch` `Toggle`.
- **State matrix:**
  - **VM running, paused or transitioning:** sliders and the Storage `TextField` are disabled. There is **no** extra caption.
  - **Storage `TextField` commit** (`onSubmit` / blur):
    - integer within `diskLower...diskUpper`: update the slider and resize the disk;
    - integer outside the range: clamp to the nearest bound, play `NSSound.beep()`, sync the slider, and resize if the value changed (**no popup**);
    - empty or non-integer: revert to `savedDiskGB` and play `NSSound.beep()` (**no popup**).
  - **Backend resize or save error:** native `.alert("Couldn’t Update Settings")` with `OK`.

### 3.10 Sheets & Alerts
- **Rename sheet** (`NameMachine`, system glass sheet, ~340pt wide):
  - Title `Rename Virtual Machine`.
  - One `.secondary` line: `Choose a new name for “<name>”.`
  - Rounded `TextField` (placeholder `Name`).
  - Optional inline `.red` error beneath the field.
  - Buttons: `Cancel` (`.glass`, `.cancelAction`) and `Rename` (`.glassProminent`, `.defaultAction`, disabled when the name is empty or busy).
- **Alerts** (native `.alert`; app icon shown by the system; title phrased as a question; one-sentence consequence):

  | Alert | Message | Buttons |
  | :--- | :--- | :--- |
  | `Delete “<name>”?` | `The virtual machine and its disk will be removed. This can’t be undone.` | `Cancel` / `Delete` (destructive). A failure shows an `OK` error alert. Replaces the DeleteMachine sheet. |
  | `Stop “<name>”?` | `The virtual machine will be powered off immediately. Unsaved work in the guest may be lost.` | `Cancel` / `Stop` (destructive) |
  | `Restore Backup?` | `Restore files from <date> into this VM? A safety backup is saved first.` | `Cancel` / `Restore` |
  | `Delete Backup?` | `Delete the backup from <date>?` | `Cancel` / `Delete` (destructive) |
  | `Backup Error`, `Update Failed`, `Couldn’t Update Settings` | message | `OK` |

- Use typographic quotes `“ ”` around machine names.

### 3.11 Menu Bar & Context Menus (`.commands` in `Sources/App.swift`)
- **File:** `New Window` ⌘N, `New Tab` ⌘T, `New Virtual Machine` ⇧⌘N, divider, `Close Tab` ⌘W, divider, `Rebuild Golden Image…`.
- **Machine** (targets the active VM tab): `Start` ⌘R, `Pause` ⌥⌘P, `Stop…` ⌥⌘., divider, `Rename…`, `Delete…` ⌘⌫, divider, `Open in Terminal.app` ⇧⌘T.
- **View:** `Show/Hide Inspector` ⌥⌘I, divider, `Terminal` ⌥⌘1, `Backups` ⌥⌘2, `Updates` ⌥⌘3, `Settings` ⌥⌘4, divider, `Enter Full Screen` ⌃⌘F.
- **Window (macOS & Chrome tab switching):** `Show Next Tab` `⌃⇥` (also `⇧⌘]` / `⌥⌘→`), `Show Previous Tab` `⌃⇧⇥` (also `⇧⌘[` / `⌥⌘←`), `Tab 1`–`Tab 8` `⌘1`–`⌘8`, `Last Tab` `⌘9`. Standard Apple menu titles so macOS System Settings › Keyboard › App Shortcuts can rebind them.
- **Context menus:**
  - Browser tab: `Move Tab to New Window`, divider, `Close Tab`, `Close Other Tabs`.
  - New Tab VM row: `Open in New Window`, `Rename…`, divider, `Delete…`.
  - Backup history row: `Restore…`, divider, `Delete…`.
  - Source, exclude and SQLite rows: `Remove`.

---

## 4. Visual Snapshot Baselines (`tests/__Snapshots__/`)

Golden PNG baselines are stored in `tests/__Snapshots__/` and verified by `./scripts/test-ui-snapshots.sh`.
- Any unapproved visual change to a snapshotted view fails the test and writes actual and diff PNGs to `/tmp/vmm-snapshot-diffs/`.
- Re-record baselines (`./scripts/test-ui-snapshots.sh --record`) only after the matching section of this spec is implemented and the user has confirmed the result.
- Expected changes when the redesign lands:

  | Baseline | Change |
  | :--- | :--- |
  | `machine_settings_stopped.png` / `machine_settings_running.png` | One group, CPU units, no ticks, `Show in Finder` button |
  | `machine_updates_overview.png` | Single-page Updates |
  | `side_panel_new_tab.png` | **Delete**: the New Tab page no longer exists. Add baselines for the inspector segmented control and the Backups page instead. |
