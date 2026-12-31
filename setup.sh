#!/bin/bash
# setup.sh — Build and install the app and CLI from this checkout.
set -eu

root=$(cd -- "$(dirname -- "$0")" && pwd)
build=$(mktemp -d "${TMPDIR:-/tmp}/llama-menu-setup.XXXXXXXX")
trap 'rm -rf "$build"' EXIT

echo "=== Setting up llama-menu ==="
bash "$root/build.sh" "$build"

if ! "$build/llama-launch" server-bin > /dev/null; then
    [[ -z "${LLAMA_SERVER_BIN:-}" ]] || exit 1
    echo "Installing llama.cpp..."
    brew install --HEAD llama.cpp
fi

IFS= read -r -d '' models_dir < <("$build/llama-launch" model-dir)
mkdir -p "$models_dir"

echo "Installing scripts and launch helper..."
install -m 755 "$root/llama" "$root/models" "$build/llama-launch" /usr/local/bin/

echo "Installing menu bar app..."
ditto "$build/llama-menu.app" /Applications/llama-menu.app

echo ""
echo "=== Setup complete ==="
echo ""
echo "Next steps:"
echo "  1. Download a model:   models download unsloth/Qwen3.5-9B-GGUF"
echo "  2. Launch app:         open /Applications/llama-menu.app"
echo "  3. (Optional) Add to Login Items in System Settings"
echo ""
echo "Commands:"
echo "  llama start / stop / restart / status"
echo "  models list / serve <filename> / download <HF_repo>"
