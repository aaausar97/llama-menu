#!/bin/bash
set -eu
cd -- "$(dirname -- "$0")/.."
tmp=$(mktemp -d "${TMPDIR:?}/llama-auth.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D PROBE_TEST -D AUTH_TEST -o "$tmp/llama-launch" \
    LaunchCore.swift OwnedChild.swift ProbeClient.swift ServerInventory.swift \
    Tailnet.swift GatewayPublication.swift TailnetGateway.swift TailnetRelay.swift llama-launch.swift tests/AuthLaunchTests.swift
if [[ ${1:-} != --build-only ]]; then /usr/bin/python3 tests/auth-launch.py "$tmp"; fi
