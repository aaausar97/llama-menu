#!/bin/bash
build_menu_fixture() {
    local tmp=$1
    xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D MENU_TEST -o "$tmp/menu-tests" \
        Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Launch/OwnedChild.swift Sources/Shared/Discovery/ProbeClient.swift \
        Sources/Shared/Discovery/ServerInventory.swift Sources/Shared/Tailnet/TailnetValidation.swift Sources/Shared/Tailnet/GatewayPublication.swift \
        Sources/CLI/Tailnet.swift Sources/CLI/TailnetGateway.swift Sources/CLI/TailnetRelay.swift \
        Sources/Menu/MemoryProtection.swift Sources/Menu/MenuObservation.swift Sources/Menu/llama-menu.swift tests/Menu/MenuTests.swift -framework Cocoa
}

run_menu_fixture() {
    local tmp=$1 fixture=$2
    shift 2
    if [[ -n "$fixture" ]]; then
        LLAMA_SERVER_BIN=/bin/bash LLAMA_MODELS_DIR="$tmp" "$tmp/menu-tests" "$tmp" "$fixture"
    else
        LLAMA_SERVER_BIN=/bin/bash LLAMA_MODELS_DIR="$tmp" "$@" "$tmp/menu-tests" "$tmp"
    fi
}

build_bundle_rebuild_fixture() {
    local root=$1 tmp=$2 build="$2/build" app="$2/build/llama-menu.app"
    local template="$root/resources/llama-menu.app" snapshot="$2/template.app"
    /usr/bin/ditto "$template" "$snapshot"

    # Model an older frontend on the first build; record actual menu arguments on both.
    printf '%s\n' '#!/bin/bash
if [[ $OLD_SWIFTC == yes && $* == "swiftc -frontend -help-hidden" ]]; then
    echo "  -disable-objc-msgsend-selector-stubs-extra"
    exit 0
fi
if [[ $1 == swiftc && " $* " == *" Sources/Menu/llama-menu.swift "* ]]; then
    printf "%s\n" "$@" >"$TMPDIR/menu-args"
fi
exec /usr/bin/xcrun "$@"' >"$tmp/xcrun"
    chmod +x "$tmp/xcrun"
    local flag=-disable-objc-msgsend-selector-stubs help
    PATH="$tmp:$PATH" OLD_SWIFTC=yes /bin/bash "$root/build.sh" "$build"
    [[ -s "$tmp/menu-args" ]]
    if grep -Fxq -- "$flag" "$tmp/menu-args"; then
        echo "unsupported frontend flag passed: $flag" >&2
        exit 1
    fi
    [[ -x "$build/llama-launch" && -x "$app/Contents/MacOS/llama-menu" ]]
    local icon
    icon=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$app/Contents/Info.plist")
    [[ -f "$app/Contents/Resources/$icon" ]]
    /usr/bin/codesign --verify --deep --strict "$app"
    echo 'PASS: fresh build, configured app icon, and deep strict assembled app signature'

    touch "$app/Contents/Resources/stale-resource"
    cp "$app/Contents/MacOS/llama-menu" "$app/Contents/MacOS/stale-executable"
    help=$(xcrun swiftc -frontend -help-hidden)
    PATH="$tmp:$PATH" OLD_SWIFTC=no /bin/bash "$root/build.sh" "$build"
    if printf '%s\n' "$help" | grep -Eq "^[[:space:]]*$flag([[:space:]]|$)"; then
        grep -Fxq -- "$flag" "$tmp/menu-args"
        echo "PASS: native menu compile retained supported $flag"
    fi
    [[ ! -e "$app/Contents/Resources/stale-resource" && ! -e "$app/Contents/MacOS/stale-executable" ]]
    /usr/bin/codesign --verify --deep --strict "$app"
    echo 'PASS: rebuild removed stale resource and executable and passed deep strict signature verification'
}

run_bundle_rebuild_fixture() {
    local root=$1 tmp=$2 app="$2/build/llama-menu.app"
    local template="$root/resources/llama-menu.app" snapshot="$2/template.app" out
    if /bin/bash "$root/build.sh" "${template%/*}" >"$tmp/refusal" 2>&1 ||
        ! grep -Fq 'output must not be the tracked app bundle' "$tmp/refusal"; then
        echo 'FAIL: build did not refuse to replace the tracked template' >&2
        return 1
    fi
    if /bin/bash "$root/build.sh" "$template/new-output" >"$tmp/refusal" 2>&1 ||
        ! grep -Fq 'output must not be inside the tracked app bundle' "$tmp/refusal"; then
        echo 'FAIL: build did not refuse output inside the tracked template' >&2
        return 1
    fi
    mkdir -p "$tmp/unrelated/llama-menu.app" "$tmp/linked"
    touch "$tmp/unrelated/llama-menu.app/keep"
    ln -s "$app" "$tmp/linked/llama-menu.app"
    for out in "$tmp/unrelated" "$tmp/linked"; do
        if /bin/bash "$root/build.sh" "$out" >"$tmp/refusal" 2>&1 ||
            ! grep -Fq 'refusing to replace output that is not a llama-menu bundle' "$tmp/refusal"; then
            echo 'FAIL: build did not refuse unexpected app output' >&2
            return 1
        fi
    done
    [[ -f "$tmp/unrelated/llama-menu.app/keep" && -L "$tmp/linked/llama-menu.app" ]]
    mkdir -p "$tmp/launcher-dir/llama-launch"
    if /bin/bash "$root/build.sh" "$tmp/launcher-dir" >"$tmp/refusal" 2>&1 ||
        ! grep -Fq 'refusing to replace unexpected llama-launch output' "$tmp/refusal"; then
        echo 'FAIL: build did not refuse to replace a directory with the launcher' >&2
        return 1
    fi
    diff -r "$snapshot" "$template"
    echo 'PASS: protected output paths refused and tracked template unchanged'
}

build_probe_fixture() {
    local tmp=$1
    xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/probe-tests" \
        Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Discovery/ProbeClient.swift tests/Shared/ProbeTests.swift
}

run_probe_fixture() {
    local tmp=$1 mode=$2
    if [[ "$mode" == --offline ]]; then
        "$tmp/probe-tests" --offline
    else
        /usr/bin/python3 tests/fixture.py "$tmp" "$tmp/probe-tests" "$tmp"
    fi
}

build_checks() (
set -eu
tmp=$1

for script in llama models ./*.sh scripts/*.sh tests/*.sh; do bash -n "$script"; done
echo 'PASS: shell syntax (including setup.sh and scripts/setup-wired-memory.sh)'

xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/core-tests" Sources/Shared/Launch/LaunchCore.swift tests/Shared/LaunchCoreTests.swift
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/memory-tests" \
    Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Discovery/{ProbeClient,ServerInventory}.swift Sources/Shared/Launch/OwnedChild.swift \
    Sources/Menu/MemoryProtection.swift tests/Menu/MemoryProtectionTests.swift
xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -o "$tmp/child-tests" \
    Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Launch/OwnedChild.swift tests/Shared/OwnedChildTests.swift
build_probe_fixture "$tmp"
bash build.sh "$tmp/build"
echo 'PASS: macOS 14 Cocoa app and launch helper compiled'
echo 'Building menu test fixture'
build_menu_fixture "$tmp"
if [[ ${2:-} == --offline ]]; then
    echo 'Menu fixture compiled; building gateway, discovery, shell and auth helpers in parallel'
    build_tailnet_fixture --gateway &
    jobs=("$!")
    for script in tests/discovery.sh tests/shell-launch.sh tests/auth-launch.sh; do
        /bin/bash "$script" --build-only &
        jobs+=("$!")
    done
    failed=0
    for job in "${jobs[@]}"; do
        wait "$job" || failed=1
    done
    [[ "$failed" == 0 ]]
    echo 'PASS: discovery, menu observability, shell and auth integration helpers compiled (socket fixtures not run)'
fi
)

run_checks() (
set -eu
tmp=$1
offline=${2:-}
"$tmp/core-tests" "$tmp"
"$tmp/memory-tests"
profile='(version 1)(allow default)(deny network*)(deny signal)(allow signal (target self) (target children))'
if [[ "$offline" == --offline ]]; then
    "$tmp/child-tests"
else
    sandbox-exec -p "$profile" "$tmp/child-tests"
fi
run_probe_fixture "$tmp" "$offline"
if [[ "$offline" == --offline ]]; then
    /usr/bin/codesign --verify --deep --strict "$tmp/build/llama-menu.app"
    echo 'PASS: strict assembled app signature'
    run_menu_fixture "$tmp" ''
    /bin/cp llama "$tmp/build/llama"
    if /bin/bash "$tmp/build/llama" tailnet >"$tmp/usage" 2>&1 ||
        ! grep -q 'llama-launch: Use llama tailnet status' "$tmp/usage"; then
        echo 'FAIL: tailnet wrapper did not dispatch to validated CLI usage' >&2
        exit 1
    fi
    echo 'PASS: built wrapper dispatches tailnet usage without querying a service'
    /usr/bin/vtool -show-build "$tmp/build/llama-launch" | grep 'minos 14.0'
    /usr/bin/vtool -show-build "$tmp/build/llama-menu.app/Contents/MacOS/llama-menu" | grep 'minos 14.0'
    "$TMPDIR/tailnet-tests"
else
    run_menu_fixture "$tmp" '' sandbox-exec -p "$profile"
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
        '')
            unset LLAMA_SERVER_ALLOW_REMOTE
            cd "$root"
            tmp=$(mktemp -d "${TMPDIR:?}/llama-check.XXXXXXXX")
            trap 'rm -rf "$tmp"' EXIT
            build_checks "$tmp"
            run_checks "$tmp" ;;
        *) echo 'Usage: tests/check.sh [--offline]' >&2; exit 2 ;;
    esac
fi
