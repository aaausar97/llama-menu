#!/bin/bash
set -eu
unset LLAMA_SERVER_ALLOW_REMOTE
tmp=$(mktemp -d "${TMPDIR:?}/llama-discovery.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
target="$(uname -m)-apple-macosx14.0"
xcrun swiftc -target "$target" tests/Listener.swift -o "$tmp/llama-server"
xcrun swiftc -target "$target" -D PROBE_TEST -o "$tmp/llama-launch" \
    LaunchCore.swift OwnedChild.swift ProbeClient.swift ServerInventory.swift \
    Tailnet.swift GatewayPublication.swift TailnetGateway.swift TailnetRelay.swift llama-launch.swift
xcrun swiftc -target "$target" -D PROBE_TEST -o "$tmp/inventory-tests" \
    LaunchCore.swift ProbeClient.swift ServerInventory.swift tests/InventoryTests.swift
xcrun swiftc -target "$target" -D PROBE_TEST -D MENU_TEST -o "$tmp/menu-observability" \
    LaunchCore.swift OwnedChild.swift ProbeClient.swift ServerInventory.swift Tailnet.swift GatewayPublication.swift \
    TailnetGateway.swift TailnetRelay.swift MenuGateway.swift MenuPortGuard.swift MenuNetworkRun.swift MenuObservation.swift \
    llama-menu.swift tests/MenuObservability.swift -framework Cocoa
if [[ ${1:-} == --build-only ]]; then exit 0; fi
profile='(version 1)(allow default)(deny network*)(deny signal)
    (allow signal (target self) (target children))
    (allow network-bind network-inbound (local tcp "localhost:*"))
    (allow network-outbound (remote tcp "localhost:*"))'
/usr/bin/sandbox-exec -p "$profile" /usr/bin/python3 tests/discovery.py "$tmp" "$@"
