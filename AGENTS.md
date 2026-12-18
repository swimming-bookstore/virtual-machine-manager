---
description: Project-wide build, safety, and macOS UI specification rules for AI coding agents.
---

# AGENTS.md — Virtual Machine Manager

This file is the authoritative instruction contract for AI coding agents working in this repository (Antigravity, Claude Code, Cursor, Codex, etc.).

## 1. UI Mockup-First & Spec-First Rule (Strict)

**Never make unrequested or surprise UI changes, and always show a visual UI mockup for user approval before implementing any UI redesign or new screen/sheet.**

1. Before editing any SwiftUI/AppKit view in `Sources/`, **read [`docs/ui-spec.md`](docs/ui-spec.md)** first, and use the approved interactive mockup [`docs/mockups/app-ui.html`](docs/mockups/app-ui.html) as the visual reference.
2. **UI Mockup First**: For any UI redesign, layout change, or new screen/sheet, **present an interactive visual mockup** (e.g., an HTML mockup artifact matching the macOS inspector/sheet layout and interactive states) and **wait for explicit user approval** before editing any SwiftUI/AppKit views in `Sources/`.
3. Do **not** add, remove, rename, or restyle controls, labels, sliders, popups, sheets, alerts, or toolbar items unless:
   - The user explicitly asked for and approved the mockup/change, **and**
   - You update [`docs/ui-spec.md`](docs/ui-spec.md) to reflect the new contract.
4. If a requested UI change creates an inconsistency with sibling controls (for example, adding min/max bounds to one slider in a section but not the others), **check the Design Constitution in `docs/ui-spec.md`** or ask the user before improvising.
5. After any intentional UI change, run `./scripts/test-ui-snapshots.sh` (or `./scripts/test-ui-snapshots.sh --record` only when the visual change is explicitly approved by the user) to verify there are no unintended visual regressions.

## 2. macOS HIG & Liquid Glass Invariants (Never Violate)

Follow Apple's official [Human Interface Guidelines — Patterns](https://developer.apple.com/design/human-interface-guidelines/patterns), [Materials (Liquid Glass)](https://developer.apple.com/design/human-interface-guidelines/materials), and [WWDC25 Session 356 — Build a SwiftUI app with the new design](https://developer.apple.com/videos/play/wwdc2025/356/):

- **Native macOS only**: Pure SwiftUI + AppKit targeting macOS 14+, adopting macOS 26 Tahoe **Liquid Glass** via `#available(macOS 26.0, *)` (`.glassEffect`, `GlassEffectContainer`, `.buttonStyle(.glassProminent)`, concentric capsule controls) with clean `.ultraThinMaterial` / `.regularMaterial` fallbacks on macOS 14–15. Never add third-party UI frameworks or web-style components.
- **Liquid Glass functional layering**: Reserve Liquid Glass for the floating navigation & control layer (floating action bars, capsule primary/toolbar controls, pop-up menus, modal sheets) above a quiet, scrollable content layer. Never stack glass on glass or apply Liquid Glass to every content card/row.
- **Standard HIG Patterns**: Use native macOS patterns for Entering Data (on-demand composers/sheets rather than cluttered always-open inputs, pop-up dropdown `Picker` `.menu` for mutually exclusive mode choices), File Management (`NSOpenPanel`), Modality (sheets with `.cancelAction`/`.defaultAction`), Feedback, and Settings.
- **No floating toast/error banners**: Never add web-style floating top/bottom notification banners over content.
  - **Field/range input errors**: Clamp out-of-range numeric values to the nearest bound (or revert non-numeric text) on commit (`onSubmit` / focus lost) and play `NSSound.beep()`. Never show an alert or banner for simple range typos.
  - **Form-sheet validation errors** (e.g. invalid VM name in `NameMachine`): Show concise inline `.red` caption/callout text directly beneath the field.
  - **Real operation/backend failures** (disk resize failure, backup failure, update failure): Present a native macOS `.alert(..., isPresented:)` with an `"OK"` button.
  - **Destructive / confirmation actions** (Delete VM, Stop VM, Restore Backup, Delete Backup): Present a native macOS `.alert(...)` with `.cancel` and `.destructive` button roles.
- **Visual symmetry**: Sibling controls in the same card/section (e.g., CPU, Memory, Storage in `MachineSettings`) must share the same visual rhythm (labels, fonts, spacing, endpoint bounds).
- **Keyboard shortcuts**: Every modal sheet must bind `.keyboardShortcut(.cancelAction)` to Cancel and `.keyboardShortcut(.defaultAction)` to the primary action.
- **Semantic styling**: Use system materials, semantic colors (`.primary`, `.secondary`, `.red`), and `.monospacedDigit()` for numeric readouts. Never hardcode arbitrary hex colors for standard controls.

## 3. Build, Test & Data Safety Rules

- **Never touch the user's real VMs**:
  - Real VMs live in `~/Library/Application Support/virtual-machine-manager`.
  - All tests MUST run with an isolated temporary `VMM_DIR` under `NSTemporaryDirectory()` / `/tmp`. Never run any test or script against the user's real Application Support directory.
- **Build app bundle**:
  ```sh
  ./build-macos.sh
  ```
  (`swiftc` runs with `-warnings-as-errors`; fix all warnings.)
- **Run UI visual snapshot tests** (isolated, zero VM impact):
  ```sh
  ./scripts/test-ui-snapshots.sh
  ```
  To intentionally update golden PNG baselines after user-approved UI changes:
  ```sh
  ./scripts/test-ui-snapshots.sh --record
  ```
- **Run full Swift integration tests** (auto-isolated to temp `VMM_DIR` in `tests/app_test.swift`):
  ```sh
  swiftc -warnings-as-errors -disable-sandbox \
    -module-cache-path target/swift-module-cache -pch-output-dir target/swift-pch \
    -target "$(uname -m)-apple-macosx14.0" -import-objc-header Sources/Bridge.h \
    -framework SwiftUI -framework Combine -framework AppKit -framework Virtualization -lsqlite3 \
    -o .build/vmm-app-tests \
    Sources/LibraryModel.swift Sources/Welcome.swift Sources/QuickStart.swift Sources/Guest.swift Sources/GuestSession.swift Sources/Install.swift \
    Sources/Shell.swift Sources/Backups.swift Sources/Updates.swift Sources/GlassComponents.swift Sources/SidePanel.swift Sources/InspectorPanes.swift \
    Sources/ControlServer.swift tests/app_test.swift target/release/libvirtual_machine_worker.a
  .build/vmm-app-tests
  ```
