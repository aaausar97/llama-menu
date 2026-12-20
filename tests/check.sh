#!/bin/bash
run_checks() (
set -eu
unset LLAMA_SERVER_ALLOW_REMOTE
offline=${2:-}
cd "$1"
tmp=$(mktemp -d "${TMPDIR:?}/llama-check.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT

for script in llama models ./*.sh tests/*.sh; do bash -n "$script"; done
echo 'PASS: shell syntax (including setup.sh and setup-wired-memory.sh)'

xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/core-tests" LaunchCore.swift tests/LaunchCoreTests.swift
"$tmp/core-tests" "$tmp"
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/child-tests" \
    LaunchCore.swift OwnedChild.swift tests/OwnedChildTests.swift
profile='(version 1)(allow default)(deny network*)(deny signal)(allow signal (target self) (target children))'
if [[ "$offline" == --offline ]]; then
    "$tmp/child-tests"
else
    sandbox-exec -p "$profile" "$tmp/child-tests"
fi
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/probe-tests" LaunchCore.swift ProbeClient.swift tests/ProbeTests.swift
if [[ "$offline" == --offline ]]; then
    "$tmp/probe-tests" --offline
else
    /usr/bin/python3 tests/fixture.py "$tmp" "$tmp/probe-tests" "$tmp"
fi
bash build.sh "$tmp/build"
echo 'PASS: macOS 14 Cocoa app and launch helper compiled'
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D MENU_TEST -o "$tmp/menu-tests" \
    LaunchCore.swift OwnedChild.swift ProbeClient.swift ServerInventory.swift Tailnet.swift GatewayPublication.swift \
    TailnetGateway.swift TailnetRelay.swift MenuObservation.swift llama-menu.swift tests/MenuTests.swift -framework Cocoa
if [[ "$offline" == --offline ]]; then
    LLAMA_SERVER_BIN=/bin/bash LLAMA_MODELS_DIR="$tmp" "$tmp/menu-tests" "$tmp"
    /bin/cp llama "$tmp/build/llama"
    if /bin/bash "$tmp/build/llama" tailnet >"$tmp/usage" 2>&1 ||
        ! grep -q 'llama-launch: Use llama tailnet status' "$tmp/usage"; then
        echo 'FAIL: tailnet wrapper did not dispatch to validated CLI usage' >&2
        exit 1
    fi
    echo 'PASS: built wrapper dispatches tailnet usage without querying a service'
    /usr/bin/vtool -show-build "$tmp/build/llama-launch" | grep 'minos 14.0'
    /usr/bin/vtool -show-build "$tmp/build/llama-menu.app/Contents/MacOS/llama-menu" | grep 'minos 14.0'
    run_tailnet_fixtures --gateway
    for script in tests/discovery.sh tests/shell-launch.sh tests/auth-launch.sh; do
        /bin/bash "$script" --build-only
    done
    echo 'PASS: discovery, menu observability, shell and auth integration helpers compiled (socket fixtures not run)'
else
    LLAMA_SERVER_BIN=/bin/bash LLAMA_MODELS_DIR="$tmp" sandbox-exec -p "$profile" "$tmp/menu-tests" "$tmp"
    /bin/bash tests/tailnet.sh --gateway
    bash tests/discovery.sh
    bash tests/shell-launch.sh
    bash tests/auth-launch.sh
fi
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -eu
    root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
    case "${1:-}" in
        --offline) exec /bin/bash "$root/tests/tailnet.sh" --check ;;
        '') run_checks "$root" ;;
        *) echo 'Usage: tests/check.sh [--offline]' >&2; exit 2 ;;
    esac
fi
