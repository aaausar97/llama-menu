#!/bin/bash
set -eu
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "${TMPDIR:?}/llama-auth.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D PROBE_TEST -D AUTH_TEST -o "$tmp/llama-launch" \
    Sources/Shared/LaunchCore.swift Sources/Shared/OwnedChild.swift Sources/Shared/ProbeClient.swift \
    Sources/Shared/ServerInventory.swift Sources/Shared/Tailnet.swift Sources/Shared/GatewayPublication.swift \
    Sources/CLI/TailnetGateway.swift Sources/CLI/TailnetRelay.swift Sources/CLI/llama-launch.swift tests/AuthLaunchTests.swift
if [[ ${1:-} != --build-only ]]; then /usr/bin/python3 tests/auth-launch.py "$tmp"; fi
