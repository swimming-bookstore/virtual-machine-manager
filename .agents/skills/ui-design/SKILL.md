---
name: ui-design
description: >-
  Enforces strict "Simple UX, 100% Complete Functionality" and "Show, Don't Tell" macOS UI and mockup rules
  for Virtual Machine Manager. Use this skill before designing any UI mockup, proposing UX options,
  editing docs/ui-spec.md, or modifying SwiftUI/AppKit views in Sources/.
---

# UI & UX Design Skill — Simple UX, 100% Complete Functionality

Follow these rules whenever designing, prototyping, or implementing UI for Virtual Machine Manager:

## 1. Simple UX != Cutting Features (100% Functional Completeness)

- **Never delete or cripple existing features in the name of simplicity:** Every redesign option MUST keep **100% of existing product capabilities** accessible and operable inside the app (never punt core actions to Finder or omit supported modes/controls).
  - **Window & VM management:** Multi-window (`Open in New Window`, `⌘N`), fuzzy search (`↩` to open or create), live `16:10` previews, `Rename…`, `Delete…`, `+ New` (including `Start automatically` and `CPU`/`Memory`/`Storage`), and `Plugins` management (`⌘,`, install/uninstall/toggle user & bundled plugins).
  - **Terminal:** Multiple shell tabs (`+` / `×`), live shell name (`bash`, `zsh`), `Open in Terminal.app`, and `Reconnect` when disconnected.
  - **Backups (Borgmatic):** Setup/Install & `Borg`/`Borgmatic` tool updates, `Back Up Now`, `History` (`Show All (n)`, `Restore`, `Delete`), both `Source Directories` and `Patterns` (`R`, `+`, `-`, `!`), `Exclude Patterns`, and `SQLite Databases` (`name` + `path` + `Choose…`).
  - **Checkpoints:** Instant 1-click & named checkpoints, `History` (`Restore`, `Delete`), and per-VM enable/disable.
  - **Updates:** `Update` / `Stop`, live APT phase progress, updated package list, bounded `Activity Log (n)` disclosure, and `Copy Log`.
  - **Memory (AI Notes):** Per-VM enable/disable (so users can block AI agent read/write on specific VMs), `Show in Finder`, `MEMORY.md`, `SOUL.md`, `skills/` (create, select, edit, delete), and read-only `daily/` logs.
  - **Shared Folders & Port Forwards:** Per-VM and per-row temporary enable/disable toggles (pause a rule without deleting it), add/remove, inline edit (`Mac Port` & `VM Port`, guest mount path, `Read Only` / `Read & Write`), `Open in Browser` for ports, and live detected/quick options where approved.
  - **Hardware (`Settings`):** `CPU`, `Memory`, `Storage` (slider + typed `GB` with clamp + `NSSound.beep()`), locked indicator when running/paused, and `Show in Finder`.
- **Achieve simplicity through organization, hierarchy, and progressive disclosure** (collapsible drawers, clean pop-up menus, inline edit-on-demand, unified controls)—never by throwing features away.

## 2. Show, Don't Tell (Zero Extra Editorial Words Inside UI)

- **Production copy only inside mockups and views:** Keep concise, factual macOS headers, counts, and status labels (`Active (3)`, `Stopped (2)`, `Hardware`, `History`, `Up to Date`), and never inject editorial slogans, technical rationales, or tutorial prose inside UI elements (`"In RAM"`, `"— Zero Dead Boxes"`, `"100% width preserved"`). Put all design reasoning *outside* the simulated macOS window.

## 3. Spatial Stability & Single-Purpose Organization

- **Never cluster unrelated features into `Settings`:** Keep `Hardware` focused on hardware (`CPU`, `Memory`, `Storage`, `Show in Finder`), and give each tool its own dedicated view.
- **Zero icon jumping (`0px` shift):** Keep top-right window controls (`Inspector`) anchored at invariant coordinates across all states and panel toggles.

## 4. Prototyping & Verification Workflow

1. **Strictly ONE single component per turn (3 complete options for that 1 component only):** Hold the rest of the window constant, vary **only one component** across Option 1 / Option 2 / Option 3 (all 3 functionally complete), and explain every design choice and trade-off *outside* the mockup window.
2. **Verify every HTML prototype before presenting:** Extract and execute `<script>` blocks against macOS JavaScriptCore (`/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc`) across all design states so missing helpers or runtime errors never break the preview.

## 5. Screenshot & Visual Asset Regeneration (After Approved UI Changes)

Whenever a user-approved UI change affects the workspace chrome (top bar, sidebar, canvas, inspector, setup, or plugins):

1. **UI Snapshot Baselines (`tests/__Snapshots__/`):** Run `./scripts/test-ui-snapshots.sh` (use `--record` only when golden baselines intentionally change, then re-run without `--record`).
2. **Website Gallery & Playground Screenshots (`site/static/assets/gallery/*.png`, `docs/assets/app-window-anki.png`):** Run `./scripts/generate-gallery-assets.sh` to deterministically re-render all 20 Light/Dark Retina gallery PNGs plus `docs/assets/app-window-anki.png` from the real SwiftUI views.
3. **Hero & Social Preview (`docs/assets/hero.png`, `docs/assets/social-preview.png`):** Re-render from the updated `02-ssh-terminal-dark.png` (also updates the symlinks under `site/static/assets/`):
   ```sh
   swiftc -parse-as-library -O -module-cache-path target/swift-module-cache -o .build/vmm-render-hero scripts/render_hero.swift && .build/vmm-render-hero
   ```
4. **Visual check:** Inspect `docs/assets/app-window-anki.png`, at least one regenerated gallery PNG, and `docs/assets/hero.png` to confirm the updated UI renders cleanly.
