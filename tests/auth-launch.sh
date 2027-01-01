#!/bin/bash
set -eu
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "${TMPDIR:?}/llama-auth.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D PROBE_TEST -D AUTH_TEST -o "$tmp/llama-launch" \
    Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Launch/OwnedChild.swift Sources/Shared/Discovery/ProbeClient.swift \
    Sources/Shared/Discovery/ServerInventory.swift Sources/Shared/Tailnet/TailnetValidation.swift Sources/Shared/Tailnet/GatewayPublication.swift \
    Sources/CLI/Tailnet.swift Sources/CLI/TailnetGateway.swift Sources/CLI/TailnetRelay.swift Sources/CLI/llama-launch.swift tests/CLI/AuthLaunchTests.swift
if [[ ${1:-} != --build-only ]]; then /usr/bin/python3 tests/auth-launch.py "$tmp"; fi
