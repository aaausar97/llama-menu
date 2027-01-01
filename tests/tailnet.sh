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

phase_worker() {
    ulimit -c 0 -t 45 -f 131072 -n 128
    local phase=$1 root=$2 host_home=$3
    shift 3
    cd -- "$root"
    export CLANG_MODULE_CACHE_PATH="$TMPDIR/module-cache"
    if [[ $phase == run ]]; then
        echo control >>"$TMPDIR/../sentinel"
        exec /usr/bin/sandbox-exec -D "SCRATCH=$TMPDIR" -D "CHECKOUT=$root" -D "HOST_HOME=$host_home" \
            -f "$root/tests/tailnet.sb" /bin/bash -eu -c "$(declare -f run_sandboxed_fixtures)"$'\nrun_sandboxed_fixtures "$@"' tailnet-tests "$@"
    fi

    # Swift macro plugins apply their own sandbox. Finish all trusted builds
    # before any fixture can modify scratch.
    source tests/check.sh
    case "${1:-}" in
        --check) mkdir "$TMPDIR/check"; build_checks "$TMPDIR/check" --offline ;;
        --probe) build_probe_fixture "$TMPDIR" ;;
        --menu-endpoint) build_menu_fixture "$TMPDIR" ;;
        --bundle-rebuild) build_bundle_rebuild_fixture "$root" "$TMPDIR" ;;
        *) build_tailnet_fixture "$@" ;;
    esac
}

build_seconds=180
run_seconds=90
case "${1:-}" in
    ''|--gateway|--probe|--menu-endpoint) [[ $# -le 1 ]] || exit 2 ;;
    --bundle-rebuild) [[ $# -le 1 ]] || exit 2; build_seconds=300 ;;
    --check) [[ $# -le 1 ]] || exit 2; build_seconds=360; run_seconds=120 ;;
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
worker=$(declare -f build_tailnet_fixture run_sandboxed_fixtures phase_worker)
watchdog() {
    local phase=$1 seconds=$2
    shift 2
    /usr/bin/env -i PATH=/usr/bin:/bin HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch" LC_ALL=C \
        /usr/bin/perl -e '
        ($label, $wall_seconds) = splice @ARGV, 0, 2;
        print STDERR "Starting $label (timeout ${wall_seconds}s)\n";
        $pid = fork(); defined $pid or die "fork: $!";
        if (!$pid) { setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"; }
        $SIG{ALRM} = sub {
            kill "KILL", -$pid;
            waitpid($pid, 0);
            print STDERR "FAIL: $label timed out after ${wall_seconds}s\n";
            exit 124;
        };
        alarm $wall_seconds;
        waitpid($pid, 0);
        exit ($? & 127 ? 128 + ($? & 127) : $? >> 8);
    ' "tailnet ${1:-default} $phase" "$seconds" /bin/bash -eu -c "$worker"$'\nphase_worker "$@"' \
        "tailnet-$phase" "$phase" "$root" "$host_home" "$@"
}

watchdog build "$build_seconds" "$@"
watchdog run "$run_seconds" "$@"
