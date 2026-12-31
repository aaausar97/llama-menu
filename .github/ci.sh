#!/bin/bash
set -euo pipefail

case "$#:${1:-}" in
    1:core|1:rendered) ;;
    *) echo 'Usage: bash .github/ci.sh core|rendered' >&2; exit 2 ;;
esac

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
scratch=$(mktemp -d "$root/.ci-scratch.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
src="$scratch/source"
mkdir -p "$src" "$scratch/home/.models" "$scratch/tmp"
git -C "$root" archive HEAD | /usr/bin/tar -xf - -C "$src"
cd -- "$src"

clean=(/usr/bin/env -i PATH=/usr/bin:/bin HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home"
    LLAMA_MODELS_DIR="$scratch/home/.models" TMPDIR="$scratch/tmp" CLANG_MODULE_CACHE_PATH="$scratch/tmp/module-cache")

case "$1" in
    core)
        "${clean[@]}" /bin/bash build.sh
        /usr/bin/codesign --verify --deep --strict .build/llama-menu.app

        # The list wrapper probes status; deny network even on a developer Mac.
        host_home=$(CDPATH='' cd -- "$HOME" && pwd -P)
        cli=("${clean[@]}" /usr/bin/sandbox-exec -D "SCRATCH=$scratch" -D "CHECKOUT=$src"
            -D "HOST_HOME=$host_home" -f tests/tailnet.sb)
        if "${cli[@]}" ./llama tailnet >"$scratch/usage" 2>&1 ||
            ! grep -Fq 'llama-launch: Use llama tailnet status' "$scratch/usage"; then
            echo 'FAIL: checkout CLI did not reject tailnet without a subcommand with the expected usage' >&2
            cat "$scratch/usage" >&2
            exit 1
        fi
        "${cli[@]}" ./models list >"$scratch/list"
        grep -Fx "=== Models in $scratch/home/.models/ ===" "$scratch/list"
        "${clean[@]}" /bin/bash tests/check.sh --offline
        ;;
    rendered)
        for fixture in --selection-ui --lifecycle-ui --host-port --profile; do
            echo "Running discovery fixture $fixture"
            "${clean[@]}" /bin/bash tests/discovery.sh "$fixture"
        done
        echo 'Running discovery fixture --profile-ui with polling trace'
        "${clean[@]}" LLAMA_MENU_REFRESH_TRACE=1 /bin/bash tests/discovery.sh --profile-ui
        ;;
esac
