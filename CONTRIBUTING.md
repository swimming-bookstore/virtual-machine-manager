# Contributing to Virtual Machine Manager

Thank you for helping improve Virtual Machine Manager! To keep the app fast, native, and rock-solid on macOS, please review these guidelines before opening a pull request.

---

## 1. Prerequisites

- **macOS 14.0+** (Apple Silicon or Intel Mac)
- **Xcode Command Line Tools** (`xcode-select --install`)
- **Rust stable toolchain** ([rustup.rs](https://rustup.rs))

---

## 2. Build & Test Safely

> [!IMPORTANT]
> **Never run tests or scripts against real user VMs** in `~/Library/Application Support/virtual-machine-manager`. All automated tests isolate state using a temporary `VMM_DIR` under `/tmp` / `NSTemporaryDirectory()`.

### Build the Native App Bundle
`swiftc` runs with `-warnings-as-errors`, so all compiler warnings must be resolved:
```sh
./build-macos.sh
```

### Run Rust Tests
```sh
cargo test --lib --bins
```

### Run SwiftUI Visual Snapshot Tests
```sh
./scripts/test-ui-snapshots.sh
```

---

## 3. macOS UI & HIG Rules

Virtual Machine Manager is a **100% native macOS SwiftUI + AppKit application** (no Electron, no web views, no third-party UI frameworks).

1. Read **[`docs/ui-spec.md`](docs/ui-spec.md)** and **[`AGENTS.md`](AGENTS.md)** before changing any SwiftUI or AppKit view in `Sources/`.
2. For UI layout changes or new sheets/screens, share a visual screenshot or mockup in an issue or discussion first so we align on Apple Human Interface Guidelines and Liquid Glass layering before changing golden snapshots.
3. Update `docs/ui-spec.md` and run `./scripts/test-ui-snapshots.sh` whenever an approved UI change lands.

---

## 4. Submitting a Pull Request

- Keep pull requests focused on one logical change.
- Update relevant documentation under [`docs/`](docs/) in the same pull request whenever MCP tools, backup behavior, or CLI flags change.
- Ensure `./build-macos.sh` and `cargo test --lib --bins` pass cleanly with zero warnings.
