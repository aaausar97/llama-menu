#!/bin/bash
set -eu
unset LLAMA_SERVER_ALLOW_REMOTE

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
profile='(version 1)(allow default)(deny network*)(deny signal)(allow signal (target self) (target children))'
sandbox-exec -p "$profile" "$tmp/child-tests"
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/probe-tests" LaunchCore.swift ProbeClient.swift tests/ProbeTests.swift
/usr/bin/python3 tests/fixture.py "$tmp" "$tmp/probe-tests" "$tmp"
bash build.sh "$tmp/build"
echo 'PASS: macOS 14 Cocoa app and launch helper compiled'
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D MENU_TEST -o "$tmp/menu-tests" \
    LaunchCore.swift OwnedChild.swift ProbeClient.swift ServerInventory.swift llama-menu.swift tests/MenuTests.swift -framework Cocoa
LLAMA_SERVER_BIN=/bin/bash LLAMA_MODELS_DIR="$tmp" sandbox-exec -p "$profile" "$tmp/menu-tests" "$tmp"
bash tests/discovery.sh
bash tests/shell-launch.sh
bash tests/auth-launch.sh
