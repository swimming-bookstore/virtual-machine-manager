---
name: ui-design
description: >-
  Enforces strict "Simple UX, 100% Complete Functionality" and "Show, Don't Tell" macOS UI and mockup rules,
  plus mandatory post-approval screenshot, README, docs/, site/, and skill synchronization for Virtual Machine Manager.
  Use this skill before designing any UI mockup, proposing UX options, editing docs/ui-spec.md, or modifying SwiftUI/AppKit views in Sources/.
---

# UI & UX Design Skill — Simple UX, 100% Complete Functionality

Follow these rules whenever designing, prototyping, or implementing UI for Virtual Machine Manager:

## 1. Simple UX != Cutting Features (100% Functional Completeness)

- **Never delete or cripple existing features in the name of simplicity:** Every redesign option MUST keep **100% of existing product capabilities** accessible and operable inside the app (never punt core actions to Finder or omit supported modes/controls).
  - **Window & VM management:** Multi-window (`Open in New Window`, `⌘N`), fuzzy search (`↩` to open or create), live `16:10` previews, `Rename…`, `Delete…`, `+ New` (including `Start automatically` and `CPU`/`Memory`/`Storage`), and 2-column App `Settings` (`⌘,`: centralized cross-VM `Port Forwards` + `Plugins` management to install/uninstall/toggle user & bundled plugins).
  - **Terminal:** Multiple shell tabs (`+` / `×`), live shell name (`bash`, `zsh`), `Open in Terminal.app`, and `Reconnect` when disconnected.
  - **Backups (Borgmatic):** Setup/Install & `Borg`/`Borgmatic` tool updates, `Back Up Now`, `History` (`Show All (n)`, `Restore`, `Delete`), both `Source Directories` and `Patterns` (`R`, `+`, `-`, `!`), `Exclude Patterns`, and `SQLite Databases` (`name` + `path` + `Choose…`).
  - **Checkpoints:** Instant 1-click & named checkpoints, `History` (`Restore`, `Delete`), and per-VM enable/disable.
  - **Updates:** `Update` / `Stop`, live APT phase progress, updated package list, bounded `Activity Log (n)` disclosure, and `Copy Log`.
  - **Memory (AI Notes):** Per-VM enable/disable (so users can block AI agent read/write on specific VMs), `Show in Finder`, `MEMORY.md`, `SOUL.md`, `skills/` (create, select, edit, delete), and read-only `daily/` logs.
  - **Shared Folders & Port Forwards:** Per-VM and per-row temporary enable/disable toggles (pause a rule without deleting it), add/remove, inline edit (`Mac Port` & `VM Port`, guest mount path, `Read Only` / `Read & Write`), `Open in Browser` for ports, and live detected/quick options where approved.
  - **Hardware (`Settings`):** `CPU`, `Memory`, `Storage` (slider + typed `GB` with clamp + `NSSound.beep()`), locked indicator when running/paused, live `Memory Balloon` and `Delete Protection` switches (editable even while running/paused), `Delete Virtual Machine…`, and `Show in Finder`.
- **Achieve simplicity through organization, hierarchy, and progressive disclosure** (collapsible drawers, clean pop-up menus, inline edit-on-demand, unified controls)—never by throwing features away.

## 2. Show, Don't Tell (Zero Extra Editorial Words Inside UI)

- **Production copy only inside mockups and views:** Keep concise, factual macOS headers, counts, and status labels (`Active (3)`, `Stopped (2)`, `Hardware`, `History`, `Up to Date`), and never inject editorial slogans, technical rationales, or tutorial prose inside UI elements (`"In RAM"`, `"— Zero Dead Boxes"`, `"100% width preserved"`). Put all design reasoning *outside* the simulated macOS window.

## 3. Spatial Stability & Single-Purpose Organization

- **Never cluster unrelated features into `Settings`:** Keep `Hardware` focused on hardware (`CPU`, `Memory`, `Storage`, `Show in Finder`), and give each tool its own dedicated view.
- **Zero icon jumping (`0px` shift):** Keep top-right window controls (`Inspector`) anchored at invariant coordinates across all states and panel toggles.

## 4. Prototyping & Verification Workflow

1. **Strictly ONE single component per turn (3 complete options for that 1 component only):** Hold the rest of the window constant, vary **only one component** across Option 1 / Option 2 / Option 3 (all 3 functionally complete), and explain every design choice and trade-off *outside* the mockup window.
2. **Verify every HTML prototype before presenting:** Extract and execute `<script>` blocks against macOS JavaScriptCore (`/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc`) across all design states so missing helpers or runtime errors never break the preview.

## 5. Post-Approval Visual Assets, Docs, Website & Skill Sync (Mandatory)

Whenever a user-approved UI or feature/MCP change lands:

1. **UI Spec & Master Mockup (`docs/ui-spec.md`, `docs/mockups/app-ui.html`):** Update both to match the approved contract, and verify `docs/mockups/app-ui.html`'s inline `<script>` in macOS JavaScriptCore (`jsc`).
2. **UI Snapshot Baselines (`tests/__Snapshots__/`):** Run `./scripts/test-ui-snapshots.sh` (use `--record` only when golden baselines intentionally change, then re-run without `--record`).
3. **Website Gallery & Playground Screenshots (`site/static/assets/gallery/*.png`, `docs/assets/app-window-anki.png`):** If a card or inspector pane gained rows, verify fixed close-up frame heights in `scripts/generate_gallery_assets.swift` so bottom buttons never clip, run `./scripts/generate-gallery-assets.sh` to deterministically re-render all 20 Light/Dark Retina gallery PNGs plus `docs/assets/app-window-anki.png`, and update matching `<img width="..." height="...">` attributes and captions in `site/templates/gallery.html` if any shot's pixel dimensions or controls changed.
4. **Hero & Social Preview (`docs/assets/hero.png`, `docs/assets/social-preview.png`):** Re-render from the updated `02-ssh-terminal-dark.png` (also updates the symlinks under `site/static/assets/`):
   ```sh
   swiftc -parse-as-library -O -module-cache-path target/swift-module-cache -o .build/vmm-render-hero scripts/render_hero.swift && .build/vmm-render-hero
   ```
5. **Visual Check:** Inspect `docs/assets/app-window-anki.png`, every affected gallery PNG (checking for zero clipping), and `docs/assets/hero.png` to confirm the updated UI renders cleanly.
6. **README, Docs, Website & Skill Sync:** Audit and update every user-facing and agent-facing reference affected by the change so docs never drift behind code:
   - `README.md` (feature bullets and 13-tool MCP summary table)
   - `docs/*.md` (`docs/mcp-agents.md`, `docs/architecture.md`, `docs/backups.md`, `docs/releasing.md`)
   - `site/content/docs/*.md` (`app-guide.md`, `mcp-tools.md`, `cli-architecture.md`, etc.) and `site/templates/{index,gallery}.html`
   - `.agents/skills/virtual-machine/SKILL.md` (note: `integrations/antigravity/virtual-machine-manager/skills/virtual-machine/SKILL.md` symlinks to it, and `./build-macos.sh` bundles it into `virtual-machine-manager.app`)
   - Run `./scripts/build-site.sh` to verify Zola link checking (`zola check --skip-external-links`) and static site generation succeed cleanly (and remove temporary `_site/` build output if untracked).
