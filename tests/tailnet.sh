#!/bin/bash
# These fixtures must not have access to the installed CLI, Caddy, Keychain or sockets.
set -eu

build_tailnet_fixture() {
    local sources=(Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Tailnet/TailnetValidation.swift
                   Sources/CLI/Tailnet.swift tests/Shared/TailnetTests.swift) flags=()
    if [[ ${1:-} == --gateway ]]; then
        sources+=(Sources/Shared/Discovery/ProbeClient.swift Sources/Shared/Discovery/ServerInventory.swift Sources/Shared/Tailnet/GatewayPublication.swift
                  Sources/CLI/TailnetGateway.swift Sources/CLI/TailnetRelay.swift tests/CLI/TailnetGatewayTests.swift)
        flags+=(-D TAILNET_GATEWAY_TEST)
    fi
    xcrun swiftc -target "$(uname -m)-apple-macosx14.0" ${flags[@]+"${flags[@]}"} -o "$TMPDIR/tailnet-tests" "${sources[@]}"
}

run_sandboxed_fixtures() {
    # The private parent is outside the profile's writable scratch subtree.
    if { echo sandboxed >>"$TMPDIR/../sentinel"; } 2>/dev/null; then
        echo 'FAIL: sandbox allowed writing outside fixture scratch' >&2
        exit 1
    fi
    source tests/check.sh
    case "${1:-}" in
        --check) run_checks "$TMPDIR/check" --offline ;;
        --probe) run_probe_fixture "$TMPDIR" --offline ;;
        --menu-endpoint) run_menu_fixture "$TMPDIR" endpoint ;;
        --bundle-rebuild) run_bundle_rebuild_fixture "$PWD" "$TMPDIR" ;;
        *) "$TMPDIR/tailnet-tests" ;;
    esac
}

build_and_sandbox() {
    ulimit -c 0 -t 45 -f 131072 -n 128
    local root=$1 host_home=$2
    shift 2
    cd -- "$root"
    export CLANG_MODULE_CACHE_PATH="$TMPDIR/module-cache"
    # Swift macro plugins apply their own sandbox. Finish all trusted builds
    # before any fixture can modify scratch, then replace this worker.
    source tests/check.sh
    case "${1:-}" in
        --check) mkdir "$TMPDIR/check"; build_checks "$TMPDIR/check" --offline ;;
        --probe) build_probe_fixture "$TMPDIR" ;;
        --menu-endpoint) build_menu_fixture "$TMPDIR" ;;
        --bundle-rebuild) build_bundle_rebuild_fixture "$root" "$TMPDIR" ;;
        *) build_tailnet_fixture "$@" ;;
    esac
    echo control >>"$TMPDIR/../sentinel"
    exec /usr/bin/sandbox-exec -D "SCRATCH=$TMPDIR" -D "CHECKOUT=$root" -D "HOST_HOME=$host_home" \
        -f "$root/tests/tailnet.sb" /bin/bash -eu -c "$(declare -f run_sandboxed_fixtures)"$'\nrun_sandboxed_fixtures "$@"' tailnet-tests "$@"
}

wall_seconds=90
case "${1:-}" in
    ''|--gateway|--probe|--menu-endpoint|--bundle-rebuild) [[ $# -le 1 ]] || exit 2 ;;
    --check) [[ $# -le 1 ]] || exit 2; wall_seconds=120 ;;
    *) echo 'Usage: TMPDIR=existing-directory tests/tailnet.sh [--gateway|--check|--bundle-rebuild|--probe|--menu-endpoint]' >&2; exit 2 ;;
esac
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
parent=$(CDPATH= cd -- "${TMPDIR:?Set TMPDIR to an existing scratch parent}" && pwd -P)
host_home=$(cd -- "${HOME:?HOME is required to exclude host files}" && pwd -P)
[[ "$host_home" != / ]] || exit 2
private=$(/usr/bin/mktemp -d "$parent/llama-tailnet.XXXXXXXX")
trap '/bin/rm -rf -- "$private"' EXIT
scratch="$private/work"
/bin/mkdir -p "$scratch/home"
cd "$scratch"
worker=$(declare -f build_tailnet_fixture run_sandboxed_fixtures build_and_sandbox)
# One watchdog bounds the entire process group across build and fixture execution.
/usr/bin/env -i PATH=/usr/bin:/bin HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch" LC_ALL=C \
    /usr/bin/perl -e '
        $wall_seconds = shift @ARGV;
        $pid = fork(); defined $pid or die "fork: $!";
        if (!$pid) { setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"; }
        $SIG{ALRM} = sub { kill "KILL", -$pid; waitpid($pid, 0); exit 124; };
        alarm $wall_seconds;
        waitpid($pid, 0);
        exit ($? & 127 ? 128 + ($? & 127) : $? >> 8);
    ' "$wall_seconds" /bin/bash -eu -c "$worker"$'\nbuild_and_sandbox "$@"' tailnet-build "$root" "$host_home" "$@"
