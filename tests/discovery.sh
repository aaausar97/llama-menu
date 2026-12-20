#!/bin/bash
set -eu
unset LLAMA_SERVER_ALLOW_REMOTE
tmp=$(mktemp -d "${TMPDIR:?}/llama-discovery.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
target="$(uname -m)-apple-macosx14.0"
xcrun swiftc -target "$target" tests/Listener.swift -o "$tmp/llama-server"
xcrun swiftc -target "$target" -D PROBE_TEST -o "$tmp/llama-launch" \
    LaunchCore.swift OwnedChild.swift ProbeClient.swift ServerInventory.swift \
    Tailnet.swift TailnetGateway.swift TailnetRelay.swift llama-launch.swift
xcrun swiftc -target "$target" -D PROBE_TEST -o "$tmp/inventory-tests" \
    LaunchCore.swift ProbeClient.swift ServerInventory.swift tests/InventoryTests.swift
if [[ ${1:-} != --build-only ]]; then /usr/bin/python3 tests/discovery.py "$tmp"; fi
