#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

ZOLA_VERSION="${ZOLA_VERSION:-0.23.6}"
ZOLA_VERSION="${ZOLA_VERSION#v}"

resolve_zola() {
  if command -v zola >/dev/null 2>&1; then
    local installed
    installed="$(zola --version 2>/dev/null | awk '{print $2}')"
    if [ "$installed" = "$ZOLA_VERSION" ]; then
      command -v zola
      return 0
    fi
  fi

  local bin_dir="$ROOT_DIR/.build/zola-${ZOLA_VERSION}"
  local bin_path="$bin_dir/zola"
  if [ -x "$bin_path" ]; then
    echo "$bin_path"
    return 0
  fi

  local os arch target
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os:$arch" in
    Linux:x86_64)         target="x86_64-unknown-linux-gnu" ;;
    Linux:aarch64|Linux:arm64) target="aarch64-unknown-linux-gnu" ;;
    Darwin:arm64)         target="aarch64-apple-darwin" ;;
    Darwin:x86_64)        target="x86_64-apple-darwin" ;;
    *)
      echo "Unsupported platform for automatic Zola download: $os/$arch" >&2
      exit 1
      ;;
  esac

  mkdir -p "$bin_dir"
  local url="https://github.com/getzola/zola/releases/download/v${ZOLA_VERSION}/zola-v${ZOLA_VERSION}-${target}.tar.gz"
  echo "Downloading Zola v${ZOLA_VERSION} (${target})..." >&2
  curl -fL "$url" | tar -xz -C "$bin_dir" zola
  chmod +x "$bin_path"
  echo "$bin_path"
}

ZOLA_BIN="$(resolve_zola)"
"$ZOLA_BIN" --version

rm -rf "$ROOT_DIR/_zola_src" "$ROOT_DIR/_site"
cp -RL "$ROOT_DIR/site" "$ROOT_DIR/_zola_src"

# Also resolve text-stub symlinks when git checkout has core.symlinks=false
for asset in "$ROOT_DIR/_zola_src/static/assets/"*.png; do
  [ -f "$asset" ] || continue
  size="$(wc -c < "$asset" | tr -d ' ')"
  if [ "$size" -lt 256 ]; then
    rel_target="$(tr -d '\r\n' < "$asset")"
    resolved="$ROOT_DIR/site/static/assets/$rel_target"
    if [ -f "$resolved" ]; then
      cp "$resolved" "$asset"
    fi
  fi
done

"$ZOLA_BIN" --root "$ROOT_DIR/_zola_src" check --skip-external-links
"$ZOLA_BIN" --root "$ROOT_DIR/_zola_src" build --output-dir "$ROOT_DIR/_site"
rm -rf "$ROOT_DIR/_zola_src"

ls -la "$ROOT_DIR/_site" "$ROOT_DIR/_site/docs" "$ROOT_DIR/_site/assets"
