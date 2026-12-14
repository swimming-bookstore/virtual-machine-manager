# Releasing & Homebrew Cask Packaging

Frictionless 10-second installation (`.dmg` download and `brew install --cask`) is one of the biggest drivers of GitHub stars for macOS open-source apps.

---

## 1. Local DMG & ZIP Packaging

Build `virtual-machine-manager.app` and create `dist/Virtual-Machine-Manager-<version>-<arch>.dmg` + `.sha256`:

```sh
./scripts/package-dmg.sh
```

To sign with an Apple Developer ID certificate and notarize so macOS Gatekeeper opens the app without warnings:

```sh
APPLE_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
APPLE_NOTARY_PROFILE="vmm-notary-profile" \
./scripts/package-dmg.sh 0.1.0
```

---

## 2. Automated GitHub Releases

Pushing any `v*` tag triggers [`.github/workflows/release.yml`](../.github/workflows/release.yml) to build both **Apple Silicon (`arm64`)** and **Intel (`x86_64`)** bundles and attach `.dmg`, `.app.zip`, and `.sha256` checksums to a GitHub Release:

```sh
git tag v0.1.0
git push origin v0.1.0
```

---

## 3. Publishing the Homebrew Tap

1. Create a public GitHub repository named **`swimming-bookstore/homebrew-tap`**.
2. Copy [`Casks/virtual-machine-manager.rb`](../Casks/virtual-machine-manager.rb) into `Casks/virtual-machine-manager.rb` in that tap repository, filling in the `sha256` values from the GitHub Release `.dmg.sha256` files.
3. Users can then install both the macOS app and the `virtual-machine-worker` CLI/MCP binary in one command:

```sh
brew install --cask swimming-bookstore/tap/virtual-machine-manager
```
