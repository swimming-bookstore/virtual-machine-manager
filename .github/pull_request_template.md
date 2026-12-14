## Summary

<!-- What does this PR change and why? -->

## Verification

- [ ] `./build-macos.sh` succeeds with zero warnings (`-warnings-as-errors`)
- [ ] `cargo test --lib --bins` passes
- [ ] Tests use an isolated temporary `VMM_DIR` (never touching `~/Library/Application Support/virtual-machine-manager`)
- [ ] Relevant [`docs/`](docs/) pages updated if MCP tools, UI spec, or backup behavior changed
