#!/bin/bash
set -eu
unset LLAMA_SERVER_ALLOW_REMOTE

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
if [[ ${1:-} != --fixture ]]; then
    tmp=$(mktemp -d "${TMPDIR:?}/llama-shell-test.XXXXXXXX")
    tmp=$(cd "$tmp" && pwd -P)
    trap 'rm -rf "$tmp"' EXIT
    cd "$root"
    xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -D PROBE_TEST -D SHELL_TEST -o "$tmp/llama-launch" \
        Sources/Shared/Launch/LaunchCore.swift Sources/Shared/Launch/OwnedChild.swift Sources/Shared/Discovery/ProbeClient.swift \
        Sources/Shared/Discovery/ServerInventory.swift Sources/Shared/Tailnet/TailnetValidation.swift Sources/Shared/Tailnet/GatewayPublication.swift \
        Sources/CLI/Tailnet.swift Sources/CLI/TailnetGateway.swift Sources/CLI/TailnetRelay.swift Sources/CLI/llama-launch.swift
    if [[ ${1:-} != --build-only ]]; then
        /usr/bin/python3 tests/fixture.py "$tmp" /bin/bash tests/shell-launch.sh --fixture "$tmp"
    fi
    exit
fi
tmp=$2
helper="$tmp/llama-launch"
export PREFLIGHT_URL=$REFUSED_URL
checkout="$tmp/checkout ; [x]"
installed="$tmp/installed bin"
mkdir -p "$tmp/bin" "$tmp/home" "$checkout/.build" "$installed"
export HOME="$tmp/home" LLAMA_MODELS_DIR="$tmp/models space ; [literal]"
chmod 700 "$HOME"
mkdir "$LLAMA_MODELS_DIR"
model='Qwen3.5-9B space ; $[x]|.gguf'
main=Qwen_Qwen3.5-9B-Q4_K_M.gguf
draft=Qwen_Qwen3.5-0.8B-Q4_K_M.gguf
touch "$LLAMA_MODELS_DIR/$model" "$LLAMA_MODELS_DIR/$main" "$LLAMA_MODELS_DIR/$draft"
export CAPTURE="$tmp/argv" CONTROL="$tmp/control"
export DOWNLOAD_DIR="$tmp/new models ; [x]/nested"
export LLAMA_SERVER_BIN="$tmp/custom engine ; [x]" STOPPED="$tmp/stopped"
export PATH="$tmp/bin:$installed:/usr/bin:/bin"

fail() { echo "FAIL: $*" >&2; exit 1; }
kill() { printf 'kill\n' >> "$CONTROL"; }
export -f kill
for cmd in pgrep launchctl pkill; do
    printf '#!/bin/bash\nprintf "%%s\\n" "${0##*/}" >> "$CONTROL"\nexit 1\n' > "$tmp/bin/$cmd"
done
printf '#!/bin/bash\nexit 0\n' > "$tmp/bin/sleep"
cat > "$tmp/bin/curl" <<'EOF'
#!/bin/bash
if [[ $# == 2 && "$1" == -sL && "$2" == https://huggingface.co/api/models/fixture/model ]]; then
    printf '%s\n' '{"siblings":[{"rfilename":"fixture-Q4_K_M.gguf"}]}'
    exit 0
fi
if [[ $# == 6 && "$1 $2 $3 $4" == '-L -C - -o' &&
      "$5" == "$DOWNLOAD_DIR/fixture-Q4_K_M.gguf" &&
      "$6" == https://huggingface.co/fixture/model/resolve/main/fixture-Q4_K_M.gguf ]]; then
    if [[ ! -d "$DOWNLOAD_DIR" ]]; then
        echo 'fixture curl: destination directory missing' >&2
        exit 1
    fi
    printf 'fake GGUF\n' > "$5"
    exit
fi
echo 'unexpected curl polling' >> "$CONTROL"
exit 2
EOF
cat > "$LLAMA_SERVER_BIN" <<'EOF'
#!/bin/bash
trap 'echo stopped >> "$STOPPED"; exit 0' TERM
if [[ -e "$HOME/stubborn" ]]; then trap 'touch "$HOME/requested"' TERM; fi
echo "$$" > "$CAPTURE.pid"
printf 'fake server stdout\n'
printf 'fake server stderr\n' >&2
if [[ ${LLAMA_ARG_HOST+x}${LLAMA_ARG_PORT+x}${LLAMA_ARG_UNIX_SOCKET+x}${LLAMA_ARG_SERVICE_SOCK+x} ]]; then
    touch "$CAPTURE.native-endpoint"
fi
printf '%s\0' "$@" > "$CAPTURE.tmp"
mv "$CAPTURE.tmp" "$CAPTURE"
if [[ -e "$HOME/crash" ]]; then exit 1; fi
for ((i=0;i<600;i++)); do
    [[ -d "${CAPTURE%/*}" && ! -e "$CAPTURE.release" ]] || exit 0
    /bin/sleep 0.05
done
EOF
chmod +x "$tmp/bin/"* "$LLAMA_SERVER_BIN"
cp "$root/llama" "$root/models" "$checkout/"
cp "$helper" "$checkout/.build/llama-launch"
install -m 755 "$root/llama" "$root/models" "$helper" "$installed/"

: > "$CONTROL"
if PREFLIGHT_URL=$PROBE_URL llama stop > "$tmp/out" 2>&1; then fail "unowned stop succeeded: $(cat "$CONTROL")"; fi
[[ ! -s "$CONTROL" ]] || fail 'unowned stop attempted process discovery or control'
echo 'PASS: unowned stop refuses without legacy control'

listing=$(bash "$checkout/models" list)
if ! grep -Fq -- "$model" <<< "$listing"; then
    printf 'FAIL: models list did not show %s from LLAMA_MODELS_DIR\n%s\n' "$model" "$listing" >&2
    exit 1
fi
echo 'PASS: models list uses LLAMA_MODELS_DIR'

# Force the curl fallback without relying on the caller's downloader installations.
ln -s /usr/bin/dirname /usr/bin/python3 /bin/mkdir /usr/bin/du /usr/bin/cut "$tmp/bin/"
if ! LLAMA_MODELS_DIR="$DOWNLOAD_DIR" PATH="$tmp/bin" /bin/bash "$checkout/models" download fixture/model; then
    fail 'models download into an uncreated LLAMA_MODELS_DIR'
fi
[[ $(<"$DOWNLOAD_DIR/fixture-Q4_K_M.gguf") == 'fake GGUF' ]] || fail 'download content missing'
echo 'PASS: models download via curl creates the configured directory'

check_argv() {
    printf '%s\0' "$@" > "$tmp/expected"
    if ! cmp -s "$tmp/expected" "$CAPTURE"; then
        printf 'expected argv:\n' >&2; tr '\000' '\n' < "$tmp/expected" >&2
        printf 'actual argv:\n' >&2; [[ ! -f "$CAPTURE" ]] || tr '\000' '\n' < "$CAPTURE" >&2
        fail 'argv mismatch'
    fi
    rm "$CAPTURE"
}

ready() { grep -Fq 'Server ready on http://127.0.0.1:11434' "$tmp/out" || fail 'health did not report ready'; }
common=(--threads 8 --cache-type-k q8_0 --cache-type-v q8_0 -fa auto --jinja)
endpoint=(--host 127.0.0.1 --port 11434)
llama_default=(-ngl 99 --ctx-size 16384 --batch-size 512 "${common[@]}" --metrics --sleep-idle-seconds 180)

: > "$CONTROL"
touch "$HOME/gate"
bash "$checkout/llama" start > "$tmp/out" 2> "$tmp/err" &
starting=$!
for ((i=0;i<250;i++)); do
    [[ ! -e "$HOME/waiting" ]] || break
    /bin/sleep .02
done
[[ -e "$HOME/waiting" ]] || { cat "$CONTROL" "$tmp/err"; fail 'startup did not retry loading and reach gated readiness probe'; }
offline=$(PROBE_URL=$REFUSED_URL llama status)
touch "$HOME/occupied"
online=$(llama status)
current=$(models current)
listing=$(models list)
rm "$HOME/occupied"
touch "$HOME/ready"
wait "$starting" || { cat "$tmp/err"; fail start; }
rm "$HOME/gate" "$HOME/loading" "$HOME/waiting" "$HOME/ready"
owned=$(llama status)
LLAMA_SERVER_BIN=/missing llama stop || fail 'custom child not stopped across invocations'
[[ $(<"$STOPPED") == stopped ]] || fail 'wrong child stopped'
[[ $owned == *"PID: $(<"$CAPTURE.pid") "* ]] || fail "wrong PID after readiness: $owned"
for output in "$offline" "$online" "$current" "$listing"; do
    [[ $output == *'CLI ownership busy'* && $output != *'Not running'* &&
       $output != *external/unverified* && $output != *PID:* && $output != *Model:* &&
       $output != *'● running'* ]] || fail "wrong report during startup: $output"
done
echo 'PASS: busy CLI ownership during unavailable and responsive probes, owned PID after readiness'
ready
check_argv -m "$LLAMA_MODELS_DIR/$main" "${endpoint[@]}" "${llama_default[@]}"
grep -Fq 'fake server stdout' "$tmp/out" || fail 'llama lost server stdout'
grep -Fq 'fake server stderr' "$tmp/err" || fail 'llama lost server stderr'
echo 'PASS: checkout llama start: exact argv and inherited output'

llama start spec > "$tmp/out" 2> "$tmp/err"
ready
[[ $(<"$tmp/role-hits") == $'/v1/chat/completions\n/v1/chat/completions' ]] || fail 'wrapper chat readiness contract'
status=$(LLAMA_SERVER_BIN=/missing llama status)
[[ $status == *"PID: $(<"$CAPTURE.pid")"* && $status == *"speculative"* ]] || fail "wrong custom child status: $status"
check_argv -m "$LLAMA_MODELS_DIR/$main" "${endpoint[@]}" --spec-draft-model "$LLAMA_MODELS_DIR/$draft" \
    --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 --spec-type draft-simple "${llama_default[@]}"
grep -Fq "$draft" "$tmp/out" || fail 'llama spec did not report draft'
echo 'PASS: installed llama start spec: exact argv and draft output'

# Only the fixture model matches these literals/slug components.
for query in "$model" 'space ; $[x]|' owner/Qwen3.5-9B-space-GGUF; do
    models serve "$query" > "$tmp/out" 2> "$tmp/err"
    ready
    if [[ $query == "$model" ]]; then
        status=$(llama status)
        listing=$(models list)
        current=$(models current)
        [[ $status == *"PID: $(<"$CAPTURE.pid")"* && $status == *standard* && $status == *"$model"* ]] || fail "wrong status: $status"
        [[ $current == "$model" ]] || fail "wrong current model: $current"
        grep -F -- "$model" <<< "$listing" | grep -q '● running' || fail 'missing current model marker'
        [[ $listing == *"PID: $(<"$CAPTURE.pid")"* && $listing == *RAM:* ]] || fail 'missing owner details'
        [[ "$status$listing$current" != *--ctx-size* ]] || fail 'argv leak'
        echo 'PASS: custom engine PID, mode, model with spaces and running marker'
    fi
    check_argv -m "$LLAMA_MODELS_DIR/$model" "${endpoint[@]}" -ngl 99 --ctx-size 16384 \
        "${common[@]}" --metrics --sleep-idle-seconds 180
    grep -Fq -- "Serving: $model" "$tmp/out" || fail "models did not report the resolved model for $query"
    if grep -Fq 'fake server' "$tmp/out" "$tmp/err"; then fail 'models serve leaked server output'; fi
done
echo 'PASS: installed models serve: exact/partial/HF slug resolution, exact argv and quiet background'
llama stop
[[ $(wc -l < "$STOPPED") -eq 5 ]] || fail 'wrappers did not replace each other'
if grep -v '^health$' "$CONTROL"; then fail 'blanket process control or curl polling'; fi
echo 'PASS: shared ownership, custom executable, no blanket control'

refuse() {
    if "$@" > "$tmp/out" 2> "$tmp/err"; then fail "unexpected success: $*"; fi
}

# A stale numeric identity now belongs to a different instance of the same
# executable. Neither its basename nor a live PID is a control capability.
state="$HOME/.llama-menu"
cp "$LLAMA_SERVER_BIN" "$tmp/llama-server"
CAPTURE="$tmp/external" STOPPED="$tmp/foreign-term" "$tmp/llama-server" > /dev/null 2>&1 &
foreign=$!
for ((i=0;i<100;i++)); do [[ ! -e "$tmp/external" ]] || break; /bin/sleep .01; done
[[ -e "$tmp/external" ]] || fail 'external server not running'
printf '%s\n' "$foreign" > "$state/owner"
chmod 600 "$state/owner"
LLAMA_SERVER_BIN="$tmp/llama-server" refuse llama stop
refuse llama restart
refuse models serve "$model"
printf '\002' > "$state/owner" # valid running state without a supervisor lock
refuse llama stop
refuse llama start
rm "$state/owner"
ln -s "$tmp/external" "$state/owner"
refuse llama start
rm "$state/owner"
chmod 755 "$state"
refuse llama start
chmod 700 "$state"
ln -s "$HOME" "$tmp/linked-home"
HOME="$tmp/linked-home" refuse llama start
[[ ! -e "$tmp/foreign-term" && ! -e "$CAPTURE" ]] || fail 'stale identity affected an external instance'
echo 'PASS: stale owner, recycled identity, unsafe and symlinked state'

touch "$HOME/occupied"
for report in 'llama status' 'models list' 'models current'; do
    output=$($report)
    [[ $output == *external/unverified* && $output != *PID:* && $output != *'● running'* ]] || fail "guessed external identity: $output"
done
PREFLIGHT_URL=$PROBE_URL refuse llama start
refuse llama restart
refuse llama stop
PREFLIGHT_URL=$PROBE_URL refuse models serve "$model"
rm "$HOME/occupied"
PREFLIGHT_URL=$PROBE_URL/stall refuse llama start
[[ -e "$tmp/stall" ]] || fail 'timeout probe never reached fixture'
touch "$tmp/external.release"
wait "$foreign"
[[ ! -e "$tmp/foreign-term" && ! -e "$CAPTURE" ]] || fail 'external endpoint adopted'
echo 'PASS: external and inconclusive probes refuse launch'

touch "$HOME/crash"
refuse llama start
if grep -q 'Server ready' "$tmp/out"; then fail 'readiness survived child exit'; fi
refuse llama stop
refuse llama restart
rm "$HOME/crash" "$CAPTURE"
echo 'PASS: early exit with answering endpoint is not readiness'

llama start > "$tmp/out" 2> "$tmp/err" || fail 'reaped early exit poisoned next start'
rm "$CAPTURE"
touch "$CAPTURE.release"
/bin/sleep .4
rm "$CAPTURE.release"
refuse llama stop
refuse llama restart
touch "$HOME/occupied"
PREFLIGHT_URL=$PROBE_URL refuse llama start
rm "$HOME/occupied"
[[ ! -e "$CAPTURE" ]] || fail 'implicit replacement or missing preflight'
echo 'PASS: reaped exits allow fresh start only after preflight'

llama start > "$tmp/out" 2> "$tmp/err"
rm "$CAPTURE"
refuse env LLAMA_SERVER_BIN=/missing llama restart
[[ $(wc -l < "$STOPPED") -eq 5 ]] || fail 'invalid restart stopped server'
touch "$HOME/stubborn"
llama restart spec > "$tmp/out" 2> "$tmp/err"
ready
rm "$CAPTURE"
models serve "$model" > "$tmp/replacement" 2>&1 &
replacing=$!
for ((i=0;i<200;i++)); do [[ ! -e "$HOME/requested" ]] || break; /bin/sleep .01; done
[[ -e "$HOME/requested" ]] || fail 'stop never requested'
refuse llama start
refuse llama stop
if wait "$replacing"; then fail 'replacement succeeded after timeout'; fi
grep -q 'timed out' "$tmp/replacement" || fail 'missing stop timeout'
refuse llama restart
[[ ! -e "$CAPTURE" ]] || fail 'duplicate launch during failed stop'
touch "$CAPTURE.release"
/bin/sleep .4
[[ ! -e "$CAPTURE" ]] || fail 'timeout later launched replacement'
rm "$CAPTURE.release" "$HOME/stubborn"
refuse llama restart
models serve "$model" > "$tmp/out" 2> "$tmp/err" || fail 'completed late stop poisoned fresh serve'
rm "$CAPTURE"
llama stop
echo 'PASS: valid restart, invalid replacement, concurrent and timed-out stop with explicit recovery'

# Interrupt just the requesting client with its own alarm. A second command
# must not "finish" that replacement, even after the child eventually exits.
mkdir -m 700 "$tmp/interrupted"
(
    export HOME="$tmp/interrupted" CAPTURE="$tmp/interrupted/argv"
    touch "$HOME/stubborn"
    llama start > "$tmp/out" 2> "$tmp/err"
    rm "$CAPTURE"
    /usr/bin/perl -e 'alarm 1; exec @ARGV' llama restart > "$tmp/out" 2> "$tmp/err" &
    client=$!
    result=0
    wait "$client" 2>/dev/null || result=$?
    [[ $result -eq 142 ]] || fail "expected interrupted restart, got $result"
    [[ -e "$HOME/requested" ]] || fail 'restart not interrupted during stop'
    refuse llama start
    touch "$CAPTURE.release"
    /bin/sleep .3
    refuse llama restart
    [[ ! -e "$CAPTURE" ]] || fail 'interrupted restart launched replacement'
    rm "$CAPTURE.release" "$HOME/stubborn"
    llama start > "$tmp/out" 2> "$tmp/err" || fail 'completed interrupted stop poisoned fresh start'
    llama stop
)
echo 'PASS: interrupted stop grants no replacement authority'

# A damaged mailbox must never be interpreted as a stop request, even when
# its first byte happens to be the stop opcode.
mkdir -m 700 "$tmp/damaged"
(
    export HOME="$tmp/damaged" CAPTURE="$tmp/damaged/argv" STOPPED="$tmp/damaged/term"
    llama start > "$tmp/out" 2> "$tmp/err"
    printf '\003garbage' > "$HOME/.llama-menu/owner"
    refuse llama stop
    /bin/sleep .4
    [[ ! -e "$STOPPED" ]] || fail 'malformed request signaled child'
    touch "$CAPTURE.release"
)
echo 'PASS: malformed live request cannot signal'

expect_launch_failure() {
    local expected=$1
    shift
    : > "$CONTROL"
    if PREFLIGHT_URL=$PROBE_URL "$@" > "$tmp/out" 2> "$tmp/err"; then fail "accepted invalid launch: $*"; fi
    grep -Fq -- "$expected" "$tmp/err" || { cat "$tmp/err" >&2; fail "missing error: $expected"; }
    [[ ! -s "$CONTROL" && ! -e "$CAPTURE" ]] || fail "side effects before validating: $*"
}
expect_launch_failure 'LLAMA_SERVER_BIN is not an executable regular file' /usr/bin/env LLAMA_SERVER_BIN="$tmp/not found" llama start
expect_launch_failure 'LLAMA_SERVER_BIN is not an executable regular file' /usr/bin/env LLAMA_SERVER_BIN="$tmp/not found" models serve "$model"
(
    export LLAMA_SERVER_HOST=::1 LLAMA_SERVER_PORT=$COLLISION_PORT
    for wrapper in 'llama start' 'models serve'; do
        previous=$(<"$CAPTURE.pid")
        if [[ $wrapper == 'llama start' ]]; then refuse llama start
        else refuse models serve "$model"; fi
        grep -Fq "[::1]:$COLLISION_PORT" "$tmp/err" || fail 'collision did not identify checked endpoint'
        grep -qi 'occupied' "$tmp/err" || fail 'raw collision did not report occupancy'
        [[ ! -e "$CAPTURE" && $(<"$CAPTURE.pid") == "$previous" ]] || fail 'launched against raw listener'
    done
    echo 'PASS: both wrappers reject a real IPv6 raw TCP collision without spawning'
)
(
    export LLAMA_SERVER_HOST=::1 LLAMA_SERVER_PORT=$FREE_IPV6_PORT
    export LLAMA_ARG_HOST=0.0.0.0 LLAMA_ARG_PORT=0 LLAMA_ARG_UNIX_SOCKET="$tmp/native.sock"
    export LLAMA_ARG_SERVICE_SOCK="$tmp/router.sock"
    configured=(--host ::1 --port "$LLAMA_SERVER_PORT")
    spec=(--spec-draft-model "$LLAMA_MODELS_DIR/$draft" --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 --spec-type draft-simple)
    for command in 'llama start' 'llama restart spec' 'models serve'; do
        case $command in
            'llama start') llama start > "$tmp/out" 2> "$tmp/err"
                check_argv -m "$LLAMA_MODELS_DIR/$main" "${configured[@]}" "${llama_default[@]}" ;;
            'llama restart spec') llama restart spec > "$tmp/out" 2> "$tmp/err"
                check_argv -m "$LLAMA_MODELS_DIR/$main" "${configured[@]}" "${spec[@]}" "${llama_default[@]}" ;;
            'models serve') models serve "$model" > "$tmp/out" 2> "$tmp/err"
                check_argv -m "$LLAMA_MODELS_DIR/$model" "${configured[@]}" -ngl 99 --ctx-size 16384 "${common[@]}" --metrics --sleep-idle-seconds 180 ;;
        esac
        grep -Fq "Server ready on http://[::1]:$LLAMA_SERVER_PORT" "$tmp/out" || fail 'missing bracketed configured URL'
        previous=$(<"$CAPTURE.pid")
        stopped=$(wc -l < "$STOPPED")
        LLAMA_SERVER_PORT=$COLLISION_PORT refuse llama restart
        grep -Fq "[::1]:$COLLISION_PORT" "$tmp/err" || fail 'restart checked the wrong endpoint'
        LLAMA_SERVER_PORT=$COLLISION_PORT refuse models serve "$model"
        grep -Fq "[::1]:$COLLISION_PORT" "$tmp/err" || fail 'serve replacement checked the wrong endpoint'
        LLAMA_SERVER_PORT='' refuse llama restart
        grep -Fq 'LLAMA_SERVER_PORT' "$tmp/err" || fail 'restart did not reject invalid port'
        LLAMA_SERVER_HOST='::' refuse models serve "$model"
        grep -Fq 'LLAMA_SERVER_HOST' "$tmp/err" || fail 'serve did not reject invalid host'
        [[ ! -e "$CAPTURE" && $(<"$CAPTURE.pid") == "$previous" && $(wc -l < "$STOPPED") == "$stopped" ]] ||
            fail 'conflicting or invalid replacement affected the owned child'
        [[ $(llama status) == *"PID: $previous "* ]] || fail 'lost owner after rejecting replacement'
    done
    export LLAMA_SERVER_HOST=localhost LLAMA_SERVER_PORT=${REFUSED_URL##*:}
    llama restart > "$tmp/out" 2> "$tmp/err"
    grep -Fq "Server ready on http://127.0.0.1:$LLAMA_SERVER_PORT" "$tmp/out" || fail 'did not move to the free IPv4 endpoint'
    check_argv -m "$LLAMA_MODELS_DIR/$main" --host 127.0.0.1 --port "$LLAMA_SERVER_PORT" "${llama_default[@]}"
    llama stop
    [[ ! -e "$CAPTURE.native-endpoint" ]] || fail 'native endpoint defaults reached the child'
)
expect_launch_failure 'LLAMA_SERVER_HOST' /usr/bin/env LLAMA_SERVER_HOST=0.0.0.0 llama start
expect_launch_failure 'LLAMA_SERVER_PORT' /usr/bin/env LLAMA_SERVER_PORT=0 models serve "$model"
expect_launch_failure 'LLAMA_SERVER_ROLE' /usr/bin/env LLAMA_SERVER_ROLE=EmBeDdInGs llama start
echo 'PASS: configured IPv6 wrapper argv, native defaults neutralized, invalid host and port rejected'
: > "$tmp/role-hits"
LLAMA_SERVER_ROLE=embeddings models serve "$model" > "$tmp/out" 2> "$tmp/err"
ready
check_argv -m "$LLAMA_MODELS_DIR/$model" "${endpoint[@]}" --embeddings -ngl 99 --threads 8 --metrics --sleep-idle-seconds 180
[[ $(<"$tmp/role-hits") == '/v1/embeddings' ]] || fail 'wrapper embeddings readiness contract'
llama stop
echo 'PASS: embeddings override uses native embeddings argv and one embeddings readiness POST'
rm "$LLAMA_MODELS_DIR/$draft"
expect_launch_failure 'Draft model not found:' llama start spec
rm "$LLAMA_MODELS_DIR/$main"
expect_launch_failure 'Model not found:' llama start
expect_launch_failure 'Not found:' models serve 'an absent model'
rm "$installed/llama-launch"
expect_launch_failure 'llama-launch helper missing' llama start
expect_launch_failure 'llama-launch helper missing' models list
echo 'PASS: missing helper, executable, main model and draft fail before process/health commands'

bash "$checkout/models" delete "$model" > "$tmp/out"
[[ ! -f "$LLAMA_MODELS_DIR/$model" ]] || fail 'delete did not use the configured model directory'
echo 'PASS: models delete uses LLAMA_MODELS_DIR'
