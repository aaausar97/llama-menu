#!/bin/bash
set -eu

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
tmp=$(mktemp -d "${TMPDIR:?}/llama-check.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

for script in llama models ./*.sh tests/*.sh; do bash -n "$script"; done
echo 'PASS: shell syntax (including setup.sh and setup-wired-memory.sh)'

xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/core-tests" LaunchCore.swift tests/LaunchCoreTests.swift
"$tmp/core-tests" "$tmp"
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/child-tests" \
    LaunchCore.swift OwnedChild.swift tests/OwnedChildTests.swift
"$tmp/child-tests"
bash build.sh "$tmp/build"
echo 'PASS: macOS 14 Cocoa app and launch helper compiled'
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D MENU_TEST -o "$tmp/menu-tests" \
    LaunchCore.swift OwnedChild.swift llama-menu.swift tests/MenuTests.swift -framework Cocoa
LLAMA_SERVER_BIN=/bin/bash LLAMA_MODELS_DIR="$tmp" "$tmp/menu-tests" "$tmp"
bash tests/shell-launch.sh "$tmp/build/llama-launch"
