#!/bin/bash
# These fixtures must not have access to the installed CLI, Caddy, Keychain or sockets.
set -eu

run_tailnet_fixtures() {
    local sources=(Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Tailnet/TailnetValidation.swift
                   Sources/CLI/Tailnet.swift tests/Shared/TailnetTests.swift) flags=()
    if [[ ${1:-} == --gateway ]]; then
        sources+=(Sources/Shared/Discovery/ProbeClient.swift Sources/Shared/Discovery/ServerInventory.swift Sources/Shared/Tailnet/GatewayPublication.swift
                  Sources/CLI/TailnetGateway.swift Sources/CLI/TailnetRelay.swift tests/CLI/TailnetGatewayTests.swift)
        flags+=(-D TAILNET_GATEWAY_TEST)
    fi
    xcrun swiftc -target "$(uname -m)-apple-macosx14.0" ${flags[@]+"${flags[@]}"} -o "$TMPDIR/tailnet-tests" "${sources[@]}"
    "$TMPDIR/tailnet-tests"
}

run_sandboxed_fixtures() {
    ulimit -c 0 -t 45 -f 131072 -n 128
    local root=$1
    shift
    cd -- "$root"
    export CLANG_MODULE_CACHE_PATH="$TMPDIR/module-cache"
    case "${1:-}" in
        --check|--probe|--menu-endpoint|--bundle-rebuild)
            # Source the check functions rather than exposing an unsandboxed mode flag.
            source tests/check.sh
            case "$1" in
                --check) run_checks "$root" --offline ;;
                --probe) run_probe_fixture "$TMPDIR" --offline ;;
                --menu-endpoint) run_menu_fixture "$TMPDIR" endpoint ;;
                --bundle-rebuild) run_bundle_rebuild_fixture "$root" "$TMPDIR" ;;
            esac ;;
        *) run_tailnet_fixtures "$@" ;;
    esac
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
scratch=$(/usr/bin/mktemp -d "$parent/llama-tailnet.XXXXXXXX")
trap '/bin/rm -rf -- "$scratch"' EXIT
/bin/mkdir "$scratch/home"
cd "$scratch"
worker=$(declare -f run_tailnet_fixtures run_sandboxed_fixtures)
# The clean watchdog stays outside the profile solely to kill its own child
# process group on timeout. The group leader enters the sandbox before Bash.
/usr/bin/env -i PATH=/usr/bin:/bin HOME="$scratch/home" TMPDIR="$scratch" LC_ALL=C \
    /usr/bin/perl -e '
        $wall_seconds = shift @ARGV;
        $pid = fork(); defined $pid or die "fork: $!";
        if (!$pid) { setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"; }
        $SIG{ALRM} = sub { kill "KILL", -$pid; waitpid($pid, 0); exit 124; };
        alarm $wall_seconds;
        waitpid($pid, 0);
        exit ($? & 127 ? 128 + ($? & 127) : $? >> 8);
    ' "$wall_seconds" /usr/bin/sandbox-exec -D "SCRATCH=$scratch" -D "CHECKOUT=$root" -D "HOST_HOME=$host_home" \
    -f "$root/tests/tailnet.sb" /bin/bash -eu -c "$worker"$'\nrun_sandboxed_fixtures "$@"' tailnet-tests "$root" "$@"
