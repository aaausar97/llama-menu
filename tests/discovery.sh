#!/bin/bash
set -eu
if [[ ${1:-} == --owned-direct && $# -ne 2 ]]; then
    echo 'Usage: bash tests/discovery.sh --owned-direct <assigned-IPv4>' >&2
    exit 2
fi
unset LLAMA_SERVER_ALLOW_REMOTE
tmp=$(mktemp -d "${TMPDIR:?}/llama-discovery.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
target="$(uname -m)-apple-macosx14.0"
xcrun swiftc -target "$target" tests/fixtures/Listener.swift -o "$tmp/llama-server"
case "${1:-}" in
    --selection-ui|--host-port|--lifecycle-ui|--profile|--wrong-role|--profile-ui|--server-logs|--server-memory) ;;
    *)
        xcrun swiftc -target "$target" -D PROBE_TEST -o "$tmp/llama-launch" \
            Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Launch/OwnedChild.swift Sources/Shared/Discovery/ProbeClient.swift \
            Sources/Shared/Discovery/ServerInventory.swift Sources/Shared/Tailnet/TailnetValidation.swift Sources/Shared/Tailnet/GatewayPublication.swift \
            Sources/CLI/Tailnet.swift Sources/CLI/TailnetGateway.swift Sources/CLI/TailnetRelay.swift Sources/CLI/llama-launch.swift
        xcrun swiftc -target "$target" -D PROBE_TEST -o "$tmp/inventory-tests" \
            Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Discovery/{ProbeClient,ServerInventory}.swift tests/Shared/InventoryTests.swift
        ;;
esac
xcrun swiftc -target "$target" -D PROBE_TEST -D MENU_TEST -o "$tmp/menu-observability" \
    Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Launch/OwnedChild.swift Sources/Shared/Discovery/ProbeClient.swift \
    Sources/Shared/Discovery/ServerInventory.swift Sources/Shared/Tailnet/TailnetValidation.swift Sources/Shared/Tailnet/GatewayPublication.swift \
    Sources/Menu/MemoryProtection.swift Sources/Menu/MenuObservation.swift Sources/Menu/llama-menu.swift tests/Menu/MenuObservability.swift -framework Cocoa
if [[ ${1:-} == --build-only ]]; then exit 0; fi
profile='(version 1)(allow default)(deny network*)(deny signal)
    (deny mach-lookup (global-name "com.apple.cfprefsd.agent")
                      (global-name "com.apple.cfprefsd.daemon"))
    (allow signal (target self) (target children))
    (allow network-bind network-inbound (local tcp "localhost:*"))
    (allow network-outbound (remote tcp "localhost:*"))
    (deny network-outbound (remote tcp "localhost:8081"))'
if [[ ${1:-} == --owned-direct ]]; then
    host=$2
    # Profile literals are numeric IPv4 only, and the runner requires an exact local bind.
    [[ $host =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]
    [[ $host != 127.* && $host != 0.* ]]
    # Seatbelt's IP socket filters accept only localhost or *. Limit the
    # extra permission to one kernel-assigned port, and bind the exact IP.
    port=$(/usr/bin/python3 -c 'import socket, sys
with socket.socket() as s:
    s.bind((sys.argv[1], 0))
    print(s.getsockname()[1])' "$host")
    profile="$profile
        (allow network-bind network-inbound (local tcp \"*:$port\"))
        (allow network-outbound (remote tcp \"*:$port\"))"
    set -- "$@" "$port"
fi
/usr/bin/sandbox-exec -p "$profile" /usr/bin/python3 tests/discovery.py "$tmp" "$@"
