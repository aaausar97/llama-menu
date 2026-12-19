#!/bin/bash
set -eu

root=$(cd -- "$(dirname -- "$0")/.." && pwd)
helper=${1:-"$root/.build/llama-launch"}
tmp=$(mktemp -d "${TMPDIR:?}/llama-shell-test.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
checkout="$tmp/checkout ; [x]"
installed="$tmp/installed bin"
mkdir -p "$tmp/bin" "$tmp/home" "$checkout/.build" "$installed"
export HOME="$tmp/home" LLAMA_MODELS_DIR="$tmp/models space ; [literal]"
mkdir "$LLAMA_MODELS_DIR"
model='Qwen3.5-9B space ; $[x]|.gguf'
main=Qwen_Qwen3.5-9B-Q4_K_M.gguf
draft=Qwen_Qwen3.5-0.8B-Q4_K_M.gguf
touch "$LLAMA_MODELS_DIR/$model" "$LLAMA_MODELS_DIR/$main" "$LLAMA_MODELS_DIR/$draft"
export CAPTURE="$tmp/argv" CONTROL="$tmp/control"
export DOWNLOAD_DIR="$tmp/new models ; [x]/nested"
export LLAMA_SERVER_BIN="$tmp/fake llama-server ; [x]"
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
[[ "$*" == '-s http://127.0.0.1:11434/health' ]] || exit 2
printf 'curl\n' >> "$CONTROL"
for ((i=0;i<50;i++)); do
    [[ ! -f "$CAPTURE" ]] || exit 0
    /bin/sleep 0.01
done
exit 1
EOF
cat > "$LLAMA_SERVER_BIN" <<'EOF'
#!/bin/bash
printf 'fake server stdout\n'
printf 'fake server stderr\n' >&2
printf '%s\0' "$@" > "$CAPTURE.tmp"
mv "$CAPTURE.tmp" "$CAPTURE"
EOF
chmod +x "$tmp/bin/"* "$LLAMA_SERVER_BIN"
cp "$root/llama" "$root/models" "$checkout/"
cp "$helper" "$checkout/.build/llama-launch"
install -m 755 "$root/llama" "$root/models" "$helper" "$installed/"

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
common=(--threads 8 --cache-type-k q8_0 --cache-type-v q8_0 -fa auto --tools all --jinja)
endpoint=(--host 127.0.0.1 --port 11434 --sleep-idle-seconds 180)
llama_default=(-ngl 99 --ctx-size 16384 --batch-size 512 "${common[@]}" --metrics "${endpoint[@]}")

bash "$checkout/llama" start > "$tmp/out" 2> "$tmp/err"
ready
check_argv -m "$LLAMA_MODELS_DIR/$main" "${llama_default[@]}"
grep -Fq 'fake server stdout' "$tmp/out" || fail 'llama lost server stdout'
grep -Fq 'fake server stderr' "$tmp/err" || fail 'llama lost server stderr'
echo 'PASS: checkout llama start: exact argv and inherited output'

llama start spec > "$tmp/out" 2> "$tmp/err"
ready
check_argv -m "$LLAMA_MODELS_DIR/$main" --spec-draft-model "$LLAMA_MODELS_DIR/$draft" \
    --spec-draft-type-k q8_0 --spec-draft-type-v q8_0 --spec-type draft-simple "${llama_default[@]}"
grep -Fq "$draft" "$tmp/out" || fail 'llama spec did not report draft'
echo 'PASS: installed llama start spec: exact argv and draft output'

# Only the fixture model matches these literals/slug components.
for query in "$model" 'space ; $[x]|' owner/Qwen3.5-9B-space-GGUF; do
    models serve "$query" > "$tmp/out" 2> "$tmp/err"
    ready
    check_argv -m "$LLAMA_MODELS_DIR/$model" -ngl 99 --ctx-size 16384 \
        "${common[@]}" --ui-mcp-proxy --metrics "${endpoint[@]}"
    grep -Fq -- "Serving: $model" "$tmp/out" || fail "models did not report the resolved model for $query"
    if grep -Fq 'fake server' "$tmp/out" "$tmp/err"; then fail 'models serve leaked server output'; fi
done
echo 'PASS: installed models serve: exact/partial/HF slug resolution, exact argv and quiet background'

expect_launch_failure() {
    local expected=$1
    shift
    : > "$CONTROL"
    if "$@" > "$tmp/out" 2> "$tmp/err"; then fail "accepted invalid launch: $*"; fi
    grep -Fq -- "$expected" "$tmp/err" || { cat "$tmp/err" >&2; fail "missing error: $expected"; }
    [[ ! -s "$CONTROL" && ! -e "$CAPTURE" ]] || fail "side effects before validating: $*"
}
expect_launch_failure 'LLAMA_SERVER_BIN is not an executable regular file' /usr/bin/env LLAMA_SERVER_BIN="$tmp/not found" llama start
expect_launch_failure 'LLAMA_SERVER_BIN is not an executable regular file' /usr/bin/env LLAMA_SERVER_BIN="$tmp/not found" models serve "$model"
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
