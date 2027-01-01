#!/bin/bash
set -eu
cd -- "$(dirname -- "$0")"
fixture=$(mktemp -d "${TMPDIR:?}/tailnet-watchdog.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir "$fixture/tests"
cp tailnet.sb "$fixture/tests/"
# Scale only the disposable driver's --check deadlines, including the old shared one.
sed -e 's/=120/=1/g' -e 's/=360/=4/g' tailnet.sh >"$fixture/tests/tailnet.sh"
cat >"$fixture/tests/check.sh" <<'EOF'
hang() {
    sleep "${1:-30}" &
    echo "child $!"
    wait "$!"
}
build_checks() {
    case $(cat scenario) in
        slow) sleep 2 ;;
        build) hang ;;
        fail) return 17 ;;
    esac
    touch "$1/built"
}
run_checks() {
    [[ -f "$1/built" ]]
    echo running
    case $(cat scenario) in
        run) hang ;;
        slow-run) hang 2 ;;
        error) return 23 ;;
    esac
}
EOF

check() {
    local status=0 child i
    echo "$1" >"$fixture/scenario"
    TMPDIR="$fixture" /bin/bash "$fixture/tests/tailnet.sh" --check >"$fixture/log" 2>&1 || status=$?
    cat "$fixture/log"
    if [[ $status != "$2" ]]; then
        echo "FAIL: $1 expected $2, got $status" >&2
        exit 1
    fi
    case $1 in
        build|fail) if grep -qx running "$fixture/log"; then exit 1; fi ;;
        *) grep -qx running "$fixture/log" ;;
    esac
    if [[ $2 == 124 ]]; then
        child=$(awk '/^child / {print $2}' "$fixture/log")
        [[ -n $child ]]
        for ((i=0; i<20; i++)); do
            if ! kill -0 "$child" 2>/dev/null; then return 0; fi
            sleep 0.05
        done
        echo "FAIL: $1 timeout left child $child alive" >&2
        exit 1
    fi
}
check slow 0
check slow-run 124
check build 124
check run 124
check fail 17
check error 23
echo 'PASS: separate tailnet deadlines, process group cleanup and exit statuses'
