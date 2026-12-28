# llama-menu

Custom macOS menu bar app for managing a local llama.cpp server. Built for Apple Silicon Macs.

## Why llama-menu?

Running local LLMs on macOS shouldn't be complicated. **llama-menu** gives you the ease of Ollama with ~70% less overhead — no background daemon, no abstraction layer, no wasted RAM. Just a lean menu bar app that manages a llama.cpp server directly.

**The problem:** Tools like Ollama and LM Studio are convenient but resource-hungry. They run background processes, use extra RAM for abstraction layers, and limit your control over server flags. On a 24GB MacBook Pro, every gigabyte counts.

**The solution:** llama-menu is a lightweight native macOS app that:

- Uses **zero background resources** when idle (no daemon, no process)
- Gives you **direct control** over llama.cpp launch flags, with one explicitly selected bind address
- **Auto-swaps models** seamlessly — agents like Pi, Claude Code, and Hermes keep working when you switch
- Scans `~/.models/` automatically when you open the menu bar dropdown — drop in a `.gguf` file to add a model
- Applies **Apple Silicon optimizations** out of the box (Flash Attention, KV cache quantization, wired memory)
- Shows **live performance metrics** — token throughput, generation speed, and more

**Use cases:**

- **Local AI development** — fast model switching for testing different LLMs
- **On-premise deployment** — standardized, reproducible local LLM workflow across teams
- **Agentic coding** — Pi, Claude Code, Cursor all connect seamlessly via OpenAI-compatible API
- **Privacy-first inference** — everything runs locally, no data leaves your machine

![Menu Bar](https://img.shields.io/badge/menu%20bar-%F0%9F%A4%96-blue)
![Platform](https://img.shields.io/badge/platform-macOS%20Apple%20Silicon-lightgrey)
![License](https://img.shields.io/badge/license-MIT-green)

## Features

- 🤖 Menu bar icon opens an attached dropdown with live model status, generation speed and idle time
- **Zero-config model management** — just drop `.gguf` files into `~/.models/`
- **One-click model switching** — click a model in the dropdown, or select it and press Return
- **Live performance metrics** — per-role measurements for managed servers, or public telemetry for one verified external listener
- **Chat and embeddings** — automatic Nomic embedding setup, explicit single-server roles, and an opt-in two-server profile
- **Seamless agent integration** — Pi, Claude Code, and other agents keep working when you swap models (inspired by llama-swap)
- **Context Size** (4K–128K) and **KV Cache Type** (F16, Q8_0, Q4_0, Q4_1, Q5_0, Q5_1, IQ4_NL) controls
- **Per-model tuning** — Context, KV Cache, Batch Size, and Parallel Slots are saved by model path for the next generated launch/restart; **Revert Model Tuning to Fallback** restores that model to legacy defaults (including legacy global Batch fallback when no profile exists)
- **Workload Presets** — quick snapshots for Single Request and Concurrent Requests, then fine-tune individual values
- **Server Host** and port controls — save a bind address and **Server Port** in Single Server, or separate **Chat Port** and **Embeddings Port** in Chat + Embeddings, without interrupting running servers
- **Memory Lock** and **High Priority** toggles (OFF by default)
- **Flash Attention** toggle (ON by default)
- **Speculative Decoding** — submenu with draft model selection
- **Sampling Presets** — Standard, Reasoning, Creative, Structured modes
- **Custom Flags** — edit replacement llama-server arguments while still validating the listener (supersedes generated model tuning while set)
- **Unload Model** — stops server, frees RAM
- **Open Web Chat** — opens the app-owned server address, or the configured address if stopped
- **Refresh Server** — rechecks the server and rescans for models
- **Refresh Chat** — rechecks the server without opening a browser or repeating a successful inference probe
- Server does NOT auto-start on launch — you control when models load
- Generated servers unload models after three minutes without work, using llama.cpp’s request-aware idle sleep

## Status Dropdown

```
Web chat: http://127.0.0.1:11434 — server ready
[Refresh Server] [Refresh Chat] [Open Web Chat]

Chat · Ready · 127.0.0.1:11434
Model: Qwen3.5-9B-Q4_K_M.gguf
Backend Decode Calls: 42
Generation: 33 tok/s

Models
Qwen3.5-9B-Q4_K_M.gguf (5.3 GB) ✓
gemma-4-12B-it-Q4_K_M.gguf (7.1 GB)
[Start Server] [Stop Server] [Restart Server] [Unload Model]

[Copy API Endpoint (/v1)] [Copy Advertised Model ID] [Quit]
[Settings & Inspection…]
```

The compact dropdown groups measurements under **Chat** and **Embeddings** when those roles are managed. It omits unreported measurements but shows measured zeros and warnings. **Backend Decode Calls** counts backend decode operations, not API requests. **Settings & Inspection…** retains the detailed readout.

**RSS** is the resident memory of each live server process started by the app, even while it is starting if measured. It does not include descendants or outside servers. The single **Mac** row shows system-wide swap used and memory pressure (Normal, Warning, or Critical), independently of the servers. Unavailable readings are omitted; measured zero bytes are shown as `0 B`.

In **Settings & Inspection… → More Settings**, choose **Server Log…** for an app-owned server. The read-only snapshot labels the launch profile and role and shows up to 128 recent lifecycle and recognized diagnostic lines, not raw server output. Reopen it to update. Stop or a failed spawn retains the last log; a successful spawn replaces only that slot’s history, even if the new server later fails readiness. Logs are in memory only; outside servers have no log action.

## Requirements

- macOS 14+ (Apple Silicon)
- [Homebrew](https://brew.sh)
- Xcode or Xcode Command Line Tools (`xcrun swiftc`; `xcode-select --install` if needed)
- ~20GB free disk space (for models)

## Quick Start

```bash
# 1. Install llama.cpp (HEAD build for latest Apple Silicon optimizations)
brew install --HEAD llama.cpp

# 2. Clone this repo
git clone https://github.com/aaausar97/llama-menu.git ~/dev/llama-menu
cd ~/dev/llama-menu

# 3. Run the setup script
bash setup.sh

# 4. Download a model (any HuggingFace repo ID works)
models download unsloth/Qwen3.5-9B-GGUF

# 5. Set wired memory limit (one-time, persists across reboots)
bash setup-wired-memory.sh

# 6. Launch the menu bar app
open /Applications/llama-menu.app
```

## Open a signed ZIP without installing

Use the exact ZIP from the release owner and obtain its SHA-256 digest through a trusted channel. The app in this ZIP is **ad hoc signed and not notarized**. Strict signature verification checks the bundle’s integrity; an ad hoc signature does not identify a publisher.

If needed, fetch the ZIP from the owner’s Mac over your **existing** authorized SSH setup. Replace the remote user, SSH host, and ZIP path. No SSH configuration changes are required.

```bash
(
  set -e
  dest="$(mktemp -d "$HOME/Downloads/llama-menu-transfer.XXXXXXXX")"
  /usr/bin/scp 'MAC_USER@MAC_SSH_HOST:/Users/MAC_USER/Downloads/llama-menu-signed.zip' \
    "$dest/llama-menu-signed.zip"
  printf 'ZIP: %s\n' "$dest/llama-menu-signed.zip"
  /usr/bin/shasum -a 256 "$dest/llama-menu-signed.zip"
)
```

Compare the digest with the owner’s before proceeding. If you didn’t use SCP, run `/usr/bin/shasum -a 256` on the downloaded ZIP. Stop if the digest differs. Replace `ZIP` below with the verified file’s absolute path. This assumes the ZIP contains `llama-menu.app` at its root.

```bash
(
  set -e
  ZIP='/absolute/path/to/llama-menu-signed.zip'
  dest="$(mktemp -d "$HOME/Downloads/llama-menu-open.XXXXXXXX")"
  /usr/bin/ditto -x -k "$ZIP" "$dest"
  app="$dest/llama-menu.app"
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$app"
  /usr/bin/codesign --display --verbose=4 "$app"
  printf 'Verified app: %s\n' "$app"
)
```

Check that strict verification succeeded and that the signature is displayed as ad hoc. Open the verified copy normally, substituting the printed absolute app path:

```bash
APP='/absolute/path/to/extracted/llama-menu.app'
/usr/bin/open "$APP"
```

Normal `open` leaves macOS launch policy in force. A standalone `spctl` assessment can reject an ad hoc signature even when macOS permits a normal local launch, so it is not a prerequisite. If macOS refuses to open the app, **stop**. Do not disable Gatekeeper, remove quarantine, or bypass the refusal. Prefer `bash build.sh` from the exact source revision identified by the release owner (see [Building from Source](#building-from-source)), then verify and open that locally built bundle normally. Neither path runs setup or installs anything in `/Applications`. The Mac still needs a supported `llama-server` on PATH or Homebrew’s standard path and local `.gguf` files.

## Model Management

### Downloading from HuggingFace

Any HuggingFace repo ID works — no registry needed:

```bash
# Download by repo ID (auto-detects Q4_K_M quantization)
models download unsloth/Qwen3.5-9B-GGUF
models download bartowski/gemma-4-12B-it-GGUF
models download bartowski/google_gemma-4-26B-A4B-it-GGUF

# Check what's downloaded
models list
```

Files are saved to `~/.models/` and appear in the menu bar app automatically.

### Model Lineup (tested on M5 Pro 24GB)

| Model | File Size | RAM Usage | Best For |
|-------|-----------|-----------|----------|
| Qwen3.5-9B-Instruct Q4_K_M | 5.3GB | ~6.5GB | Daily driver — agentic, tool calling |
| Gemma 4 12B Instruct Q4_K_M | 7.1GB | ~7.5GB | Coding, 128K context, multimodal |
| Gemma 4 26B-A4B Q4_K_M | 16GB | ~16GB | Best reasoning, MoE (4B active) |
| Qwen3.5-0.8B Q4_K_M (draft) | 553MB | ~0.5GB | Speculative decoding (hidden from main list) |

## Chat + Embeddings setup

**Single Server** is the default. In **Settings & Inspection…**, leave **Server Role** on **Auto** for normal chat and known Nomic Embed Text v1, v1.5 and v2 models. Auto uses bounded GGUF metadata and a narrow canonical Nomic filename fallback, not generic “embed” or BERT names. Choose **Chat** or **Embeddings** explicitly for ambiguous models. The choice applies on the next launch. Generated Nomic embedding launches use `--embeddings --pooling mean`; other explicit embedding models use native pooling. If native pooling produces no pooled vector, use a verified pooling setting in single-server **Custom Flags**. Custom Flags replace generated argv; the role chooses what to verify, not which flags to add. CLI generated launches use Auto by default; use `LLAMA_SERVER_ROLE=chat` or `LLAMA_SERVER_ROLE=embeddings` on `llama start` or `models serve` to override it.

For two independent listeners:

1. Place a chat GGUF and an embedding GGUF (for example, Nomic Embed Text v1.5) in `~/.models/`. Open the attached dropdown and choose **Settings & Inspection…**. Select **Server Profile → Chat + Embeddings**, then choose **Chat Model** and **Embeddings Model**. Both children share this Mac’s memory; start with models that fit together. Embeddings launches omit chat templates, speculative decoding, sampling and chat KV/context tuning.
2. Leave **Server Host** at `127.0.0.1` for local or SSH-forwarded use. Both launches use this host. **Chat Port** defaults to `11434`; **Embeddings Port** defaults to `8081`. Use two different free ports. Each port has its own Edit and Reset actions. Reset restores just that port’s default. Existing explicit values are kept on upgrade and when you reopen settings. **Chat Port** is the same saved primary setting called **Server Port** in Single Server. `LLAMA_SERVER_PORT`, if set, still overrides the primary port only. **Chat + Embeddings** requires generated arguments; if you have Custom Flags, choose **More Settings → Clear Custom Flags** or keep **Single Server**.
3. Choose **Start / Apply Pair**. The app verifies both launch plans and checks the exact addresses before replacing any owned child. Both children start without waiting for the other model to load. A verified, unchanged child is kept. Saved settings do not change the live listener or the copy address until applied. **Start** or **Restart** for either role checks only that role’s model and listener; the configured ports must still differ. Use **Start / Apply Pair** to change the shared host while both roles are running. **Stop Server** stops Chat; **Stop Embeddings** stops only the embeddings child. Switching the profile back to **Single Server** only saves intent; stop any still-running embeddings child separately, or use **Quit** to stop both.
4. Wait for each role to show **ready**. Owned readiness requires one bounded request to that role’s real API using the exact returned model ID, after listener ownership and any configured authentication are verified. A valid assistant reply can contain an empty string if the one-token chat probe stops immediately. **Refresh Server** and **Refresh Chat** can retry transient probe failures. Periodic polls do not retry failed probes, and neither kind of refresh reruns a successful probe on the same listener. Wrong-role responses leave a role/path error instead of a ready label. **Open Web Chat** does not use an embeddings-only launch.
5. Copy **Copy API Endpoint (/v1)** and **Copy Advertised Model ID** for Chat. Copy **Copy Embeddings Endpoint (/v1)** and **Copy Embeddings Model ID** for Embeddings. Use the four live values, not saved port numbers or guessed filenames. The dropdown shows both active roles; **Settings & Inspection** shows separate metrics, stale/disabled states, and independent controls. The app never adopts or stops an outside listener. Its generated idle sleep tracks requests inside llama.cpp, not generation token counts, so embedding traffic does not look idle just because it generates no tokens.

### Authorized remote smoke test over existing SSH

Run only on a Mac and client you’re authorized to test. On the server Mac, use the loopback pair above and copy both base URLs and IDs. On the remote client, keep this SSH session open in one terminal. If the copied URLs use other ports, substitute those port numbers in both halves of each `-L` option so the **same copied loopback URLs** work unchanged. If a client-side port is already occupied, `ExitOnForwardFailure` refuses the tunnel; use free ports instead.

```bash
ssh -N -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:11434:127.0.0.1:11434 \
  -L 127.0.0.1:8081:127.0.0.1:8081 \
  MAC_USER@MAC_SSH_HOST
```

In a second **Bash** terminal on the remote client, paste the four copied values when prompted. If using [native backend authentication](#native-backend-authentication), enter the token at the hidden prompt; otherwise press Return. The header is not in the command line, URL, shell history, or response. Don’t run with shell tracing enabled.

```bash
(
  set -e
  set +x
  read -r -p 'Chat base URL (/v1): ' CHAT_URL
  read -r -p 'Chat advertised model ID: ' CHAT_MODEL
  read -r -p 'Embeddings base URL (/v1): ' EMBED_URL
  read -r -p 'Embeddings advertised model ID: ' EMBED_MODEL
  read -r -s -p 'Backend token (empty if off): ' TOKEN
  printf '\n'
  request() {
    local response status body
    if [[ -n $TOKEN ]]; then
      response="$('/usr/bin/curl' --noproxy '*' --silent --show-error \
        --write-out $'\n%{http_code}' \
        --header @<(printf 'Authorization: Bearer %s\n' "$TOKEN") --json "$2" "$1")"
    else
      response="$('/usr/bin/curl' --noproxy '*' --silent --show-error \
        --write-out $'\n%{http_code}' --json "$2" "$1")"
    fi
    status="${response##*$'\n'}"
    body="${response%$'\n'*}"
    [[ $status == 200 ]] || {
      printf '%s\n' "$body"
      return 1
    }
    printf '%s\n' "$body"
  }
  for url in "$CHAT_URL" "$EMBED_URL"; do
    [[ $url =~ ^http://127\.0\.0\.1:[0-9]+/v1$ ]] || exit 2
  done
  chat_json="$(python3 -c 'import json,sys; print(json.dumps({"model":sys.argv[1],"messages":[{"role":"user","content":"Say hello."}],"max_tokens":32}))' "$CHAT_MODEL")"
  request "$CHAT_URL/chat/completions" "$chat_json"
  printf '\n'
  inputs=(
    'A sample sentence.'
    'The quick brown fox jumps over the lazy dog.'
    'Telemetry distinguishes input tokens from generated words and counts of HTTP requests.'
  )
  for i in "${!inputs[@]}"; do
    embed_json="$(python3 -c 'import json,sys; print(json.dumps({"model":sys.argv[1],"input":sys.argv[2]}))' "$EMBED_MODEL" "${inputs[$i]}")"
    request "$EMBED_URL/embeddings" "$embed_json"
    printf '\n'
    if [[ $i -lt 2 ]]; then /bin/sleep 6; fi
  done
)
```

Expect a chat `choices[0].message`, then three embeddings responses with nonempty `data[0].embedding` vectors (the helper enforces exact HTTP 200). Keep the compact dropdown open while those three requests run, verify Chat remains unchanged after its baseline probe, and send no extra chat requests. Stop the SSH session afterward. These are owner-run requests against real models from a second machine. The sandbox fixtures prove launch argv, actual-role checks, copy values and isolated loopback behavior; they do not prove real inference, signing provenance, Gatekeeper acceptance, SSH reachability or client integration. No Agent Harness edits are needed to run these checks.

To compare listener metrics, use the copied embeddings base URL converted to root metrics: `${EMBED_URL%/v1}/metrics` (not `/v1/metrics`). Run it after the app’s periodic poll (or repeat it) because throughput gauges are scrape-window-sensitive:

```bash
(
  set -e
  set +x
  read -r -p 'Embeddings base URL (/v1): ' EMBED_URL
  [[ $EMBED_URL =~ ^http://127\.0\.0\.1:[0-9]+/v1$ ]] || exit 2
  read -r -s -p 'Backend token (empty if off): ' TOKEN
  printf '\n'
  metrics_url="${EMBED_URL%/v1}/metrics"
  if [[ -n $TOKEN ]]; then
    /usr/bin/curl --noproxy '*' --silent --show-error --write-out $'\n%{http_code}' \
      --header @<(printf 'Authorization: Bearer %s\n' "$TOKEN") "$metrics_url"
  else
    /usr/bin/curl --noproxy '*' --silent --show-error --write-out $'\n%{http_code}' "$metrics_url"
  fi
)
```

Compare dropdown values to `llamacpp:n_decode_total` and, when reported, `llamacpp:prompt_tokens_total` / `llamacpp:prompt_tokens_seconds`. A sample with positive prompt total and `prompt_tokens_seconds 0` is still meaningful for that sample. Very brief processing bursts may not appear in a five-second gauge window.

## Seamless Model Switching (llama-swap inspired)

When you switch models in the menu bar app, the server restarts with the new model. **Connected agents like Pi and Claude Code keep working** — they just use the new model on the next request.

### How it works

llama-server ignores the `model` field in OpenAI API requests — it always uses whatever model was loaded with `-m`. So agents can send any model name (e.g., `local-model`) and the server uses the currently loaded model.

### Configuring third-party agents

Point agents to `http://127.0.0.1:11434/v1` and set the model name to anything (e.g., `local-model`):

**Pi** (`~/.pi/agent/models.json` and `~/.pi/agent/settings.json`):
```json
{
  "providers": {
    "llamacpp": {
      "baseUrl": "http://127.0.0.1:11434/v1",
      "models": [{"id": "local-model"}]
    }
  }
}
```
```json
{
  "defaultModel": "local-model",
  "defaultProvider": "llamacpp"
}
```

**Claude Code** (`~/.claude/settings.json`):
```json
{
  "model": "local-model"
}
```

**Hermes** (`~/.hermes/config.yaml`):
```yaml
providers:
  llamacpp:
    api: http://127.0.0.1:11434/v1
    default_model: local-model
    models: ["local-model"]
    name: llama.cpp
```

When you switch models in the menu bar, the next agent request uses the new model automatically. No need to restart agents.

## Live Performance Metrics

llama-menu displays the latest performance data from the selected listener:

**Status line** (at the top of the dropdown readout):
- `● ModelName ~33 tok/s` — actively generating tokens
- `● ModelName reading...` — processing prompt
- `● ModelName idle 3m` — loaded but idle
- `● ModelName loading...` — server starting
- `○ Stopped` — no server detected
- `Started outside llama-menu · read-only` — a `llama-server` process was detected that the app did not start

**Metrics readout** (live in the dropdown and **Settings & Inspection**, with listener identity beside the measurements):
- Chat listeners show `Gen`, `Prompt`, `Generated`, and `Prompt total` in the usual llama.cpp meaning.
- Owned embeddings listeners show `Generation: n/a`, `Input throughput`, `Input tokens`, and `Backend decode calls` (`llamacpp:n_decode_total`).
- Embeddings `Completed requests` is intentionally `not reported` (no proxy request counting).
- Chat keeps `Processing` and `Queued`; owned embeddings use `Processing now` and `Queued now` for those instantaneous gauges, including real reported zeros.
- Before any positive embeddings input accounting is observed, upstream `prompt_tokens_* = 0` is treated as `not reported` rather than inferred inactivity; once positive input totals are present, a reported `Input throughput: 0 tok/s` is shown as genuine zero.

The app polls health and telemetry every five seconds (more often while starting). For owned servers, **ready** also requires a role probe on the current listener. External detection remains read-only: its health label reports `/health`, not proof of chat or embedding inference. An occupied or unknown endpoint alone is not evidence of another `llama-server`. For PID, listener, and diagnostic details, open **Settings & Inspection**.

If the app has no managed server, it samples one verified numeric loopback listener, including a wildcard that covers loopback. It does not sample process-only or unverified endpoints, or choose between multiple eligible or overlapping listeners. An independently started `llama-server` bound only to a non-loopback address can still show **No verified loopback listener**. It remains read-only and intentionally unsampled, even if another machine can reach it.

External telemetry uses anonymous, read-only GETs without redirects. The menu can show a single printable ID from the current public `/v1/models` response and any public measurements even if readiness or another route is unavailable. Long IDs are shortened with an ellipsis in the menu, not when copied. A gateway's authenticated startup snapshot is used only for its copy action, not for the live readout. Copy still requires a ready listener and rechecks its identity. If `/metrics` is disabled or missing, add `--metrics` the next time you launch the server manually. If it requires authentication, `--metrics` is not a substitute for credentials, and the menu does not reuse a key.

Checks don't overlap. Missing measurements are not zero, but a reported zero is shown as zero. An unrelated Prometheus response doesn't supply llama.cpp measurements. Stale numbers are hidden, including the rate in the menu status line. After a counter reset, new totals appear immediately and rates resume with the next valid sample. Process-only observations show identity, not CPU, memory, uptime, or estimated token counts.

## Menu Bar App Usage

### Status Line
- **Generating**: `● ModelName ~33 tok/s` — shows live generation speed
- **Reading**: `● ModelName reading...` — processing prompt input
- **Ready**: `● ModelName idle 3m` — loaded, waiting for requests
- **Loading**: `● ModelName loading...` — server starting up
- **Stopped**: `○ Stopped` — no server detected; click a model to start when the endpoint is free

### Settings & Inspection

Click the menu bar icon to open the dropdown. Refresh the server or chat readiness and switch models without closing it. Only **Open Web Chat** opens your browser. Use Tab to move between controls, Up/Down to select a model, and Return to launch it. Click away, click the icon again, or press Escape to dismiss the dropdown. **Quit** exits the app and stops its managed server.

Choose **Settings & Inspection…** to close the dropdown and open the settings window. Host and Port each have **Edit** and **Reset** buttons, with model tuning directly below them. Memory, priority, flash attention, speculative decoding, sampling, Custom Flags and Reset to Defaults are under **More Settings**.

### Model Tuning and Settings
- **Context Size** — pick 4K, 8K, 16K (default), 32K, 64K, 128K
- **KV Cache** — pick F16, Q8_0 (default), Q4_0, Q4_1, Q5_0, Q5_1, IQ4_NL
- **Batch Size** — pick 512, 1024, 2048 (default), or 4096 for the selected model.
- **Parallel Slots** — keep **Automatic (native)** for llama-server defaults, or save an explicit 1, 2, or 4 slots for the selected model. Total context is shared across active slots.
- **Workload Presets** — save a complete tuning snapshot per selected model (Single Request or Concurrent Requests), then override Context/KV/Batch/Parallel individually. **Revert Model Tuning to Fallback** removes only the selected model profile.
- Model tuning edits are **save-only**. They never stop/restart the server, change endpoint/auth/tools/exposure/custom flags, or mutate the running child. They apply on the next explicit generated **Start Server** or **Restart Server**.
- Clicking a model row or pressing Return on the selected row launches that model, even if it is already the running model. Moving the keyboard selection alone does not launch it.
- **Memory Lock** — toggle --mlock on/off (OFF by default)
- **High Priority** — toggle --prio 2 on/off (OFF by default)
- **Flash Attention** — toggle -fa on/off (ON by default)

### Speculative Decoding (in More Settings)
- Enable/disable toggle
- Pick draft model from available files in `~/.models/`
- Requires a small draft model (e.g., Qwen3.5-0.8B)

### Sampling Presets (in More Settings)
- **Standard** — balanced for general tasks (temp 0.7, top-p 0.9, top-k 40)
- **Reasoning** — raw sampling for chain-of-thought models (temp 1.0, top-p 1.0, top-k 0). For QwQ, DeepSeek-R1, gpt-oss.
- **Creative** — DRY + XTC for fiction/roleplay (temp 0.8, top-p 0.95)
- **Structured** — low temp for JSON/grammar outputs (temp 0.3, top-p 0.7)

### Server Host and Server Port

1. In **Settings & Inspection**, choose **Edit** next to **Server Host**. Keep `127.0.0.1` for local-only access, or enter one IP assigned to an active interface on this Mac. For example, enter `100.115.189.67` only if that exact IP is assigned locally. Enter IPv6 without brackets. DNS names, wildcards, multicast, broadcast, mapped IPv4 and scoped or link-local IPv6 are not accepted.
2. Choose **Edit** next to **Server Port** and enter an unused TCP port (`1`–`65535`, ASCII digits). The default is `11434`. Each row has its own **Reset** button; **More Settings → Reset to Defaults** clears both.

Saving leaves the running server and copy address unchanged. Choose a model or **Start Server** if stopped, or choose **Restart Server** to apply the saved address and port. Switching models while running keeps the previously applied Host/Port preferences. If the new address is unavailable or its port is occupied (including by a wildcard listener), the app normally refuses before stopping the current server. If it has to reuse its own socket, it checks ownership before stopping and checks for conflicts again after the child exits.

**Binding is not authentication; HTTP is not TLS.** Only use a non-loopback address on a network you trust and restrict access separately. Selecting a Host doesn't configure Tailscale, HTTPS, or access policy.

A remote caller using a menu-owned server's exact non-loopback bind does not change its ownership. It still appears as **This app** and uses the same metrics display and server-reported counters as a managed loopback bind. The counters describe work on the server, not where callers connect from.

**Upgrading from the draft GUI Tailnet feature:** The new app does not clean up legacy Serve routes or port reservations. If you previously shared a server, arrange cleanup separately and independently verify that the old route is gone and the reservation is released before reusing the endpoint.

Once the server is ready, choose **Copy API Endpoint (/v1)**. The default base URL is `http://127.0.0.1:11434/v1`. For a server bound to the example IP on port `8001` it is `http://100.115.189.67:8001/v1`; IPv6 URLs have brackets, e.g. `http://[fd12::beef]:8001/v1`. Use the actual URL and the ID from **Copy Advertised Model ID** (or `/v1/models`). Run each example against the appropriate model on the selected endpoint, not two independent servers on the same address and port:

```bash
BASE_URL=http://100.115.189.67:8001/v1

# Chat: load a chat model; replace the example ID with the advertised chat model ID.
curl "$BASE_URL/chat/completions" -H 'Content-Type: application/json' \
  -d '{"model":"Qwen_Qwen3.5-9B-Q4_K_M.gguf","messages":[{"role":"user","content":"Say hello."}]}'

# Embeddings: launch an embedding model with embeddings enabled (--embeddings).
# Replace the example ID with the advertised embedding model ID.
curl "$BASE_URL/embeddings" -H 'Content-Type: application/json' \
  -d '{"model":"nomic-embed-text-v1.5.Q4_K_M.gguf","input":"A sample sentence."}'
```

Optional authentication is configured separately. With the [Keychain opt-in](#native-backend-authentication), protected routes expect `Authorization: Bearer <backend token>`; keep the token out of the URL and logs and don't send it over remote plaintext HTTP.

### Server Control
- **Start Server** — loads model and starts serving
- **Stop Server** — asks this app’s server to exit
- **Restart Server** — applies pending Host and Port settings and reloads the model
- **Unload Model** — stops server, frees model RAM

### Other
- **Open Web Chat** — opens the app-owned server address, or the configured address if stopped
- **Copy API Endpoint (/v1)** — copies the verified listener's active HTTP URL, or HTTPS when one active, verified CLI gateway matches the selected read-only listener. The URL contains no credentials, query, or fragment. If the gateway changes, an already offered HTTPS copy action won't silently fall back to loopback. Wait for the readout to update or use **Refresh Server** before trying again.
- **Copy Advertised Model ID** — copies one eligible ID from `/v1/models` exactly as advertised, not a filename or a configured default. Missing, failed, stale, or multi-model responses disable the action. For a published gateway this uses a bounded startup snapshot, which may be absent even when the gateway works.
- **Refresh Server** — rechecks the server and rescans for models
- **Refresh Chat** — rechecks the server without opening a browser or repeating a successful inference probe

## Server Flags Explained

### Default Chat Flags (Smart Defaults for Apple Silicon)

Applied automatically when you click "Start Server":

```bash
-m /path/to/model.gguf    # Model file path
-ngl 99                    # Offload ALL layers to Metal GPU
--ctx-size 16384           # Context window (configurable in menu)
--batch-size 2048          # Prompt batch size (configurable in menu)
--threads 8                # CPU threads (match P-cores)
--cache-type-k q8_0        # KV cache K quantization (configurable)
--cache-type-v q8_0        # KV cache V quantization (configurable)
-fa auto                   # Flash Attention (auto-enable)
--jinja                    # Jinja templates (client function calling)
--metrics                  # Enable metrics endpoint
--host 127.0.0.1           # Default address (GUI Server Host or LLAMA_SERVER_HOST can override)
--port 11434               # Default TCP port (GUI Server Port or LLAMA_SERVER_PORT can override)
--sleep-idle-seconds 180   # Auto-unload after 3 min idle
```

### What Each Flag Does

| Flag | Why |
|------|-----|
| `-ngl 99` | Offloads all model layers to the Metal GPU. Without this, inference falls back to CPU (100x slower). |
| `--ctx-size` | Maximum context window. Higher = more memory. 16K is the sweet spot for most tasks. |
| `--threads 8` | Number of CPU threads. Set to your P-core count (not total cores). |
| `--cache-type-k/v q8_0` | Quantizes KV cache to 8-bit. Halves KV cache RAM with negligible quality loss. Requires Flash Attention. Allowed values: `f16`, `q8_0`, `q4_0`, `q4_1`, `q5_0`, `q5_1`, `iq4_nl`. |
| `-fa auto` | Enables Metal Flash Attention. Faster prefill, smaller memory per token. **Required** for KV cache quantization to work. |
| `--jinja` | Enables modern chat templates and client-side function calling. It does not enable built-in server tools. |
| `--metrics` | Enables the `/metrics` endpoint for live performance monitoring. |
| `--mlock` | Pins model and KV cache in physical RAM. Prevents macOS from paging to disk. Safe if model uses <70% of RAM. OFF by default. |
| `--prio 2` | Higher scheduling priority. Reduces chance of inference threads being interrupted. OFF by default. |
| `--sleep-idle-seconds 180` | Auto-unloads model from RAM after 3 minutes of no requests. Server stays running, model reloads on next request. |

### Advanced Flags (in Custom Flags)

| Flag | Default | When to Use |
|------|---------|-------------|
| `--no-mmap` | OFF | Workaround if model loading hangs at ~75% on Apple Silicon |
| `-cb` (continuous batching) | OFF | Multi-user server setups |
| `-np N` (parallel slots) | 1 | Multiple concurrent users/agents. Each slot needs its own KV cache. |
| `--temp` | 0.7 | Sampling temperature. 0.7 for general tasks, 1.0 for reasoning models. |
| `--top-p` | 0.9 | Nucleus sampling. 0.9 for general, 1.0 for reasoning models. |
| `--min-p` | 0.05 | Minimum probability threshold. |
| `--repeat-penalty` | 1.1 | Penalize repetition. 1.1 for general, 1.0 for reasoning models. |

### Flags That Do Nothing on Apple Silicon

From the [Tuning llama.cpp on Apple Silicon](https://medium.com/@michael.hannecke/tuning-llama-cpp-on-apple-silicon-843f37a6c3dc) article:

- `--numa` — NUMA is for multi-socket x86. Apple Silicon has unified memory.
- `--main-gpu`, `--tensor-split`, `--split-mode` — Multi-GPU coordination. Macs have one GPU.
- `--cpu-mask`, `--cpu-strict`, `--poll` — CPU affinity. macOS ignores these.
- `--no-kv-offload` — Forces KV cache to CPU. Bad on Apple Silicon (shared memory).
- `--cuda-*`, ROCm flags — NVIDIA/AMD only.

## Wired Memory Setup

The single most important tuning step for Apple Silicon. The GPU driver has a wired memory limit that can prevent large models from loading even when you have enough RAM.

```bash
# Run once — sets limit to 70% of your RAM and persists across reboots
bash setup-wired-memory.sh
```

For a 24GB Mac, this sets the limit to ~16GB. This is a **ceiling**, not a reservation — the GPU only uses what it needs.

## Bash Scripts

### `models` — Model Management (no registry needed)

`serve` and `delete` accept HF repo IDs, partial names, or exact filenames. `download` takes an HF repo ID.

```bash
models list                                    # Show all .gguf files in the model directory
models download unsloth/Qwen3.5-9B-GGUF       # Download any HF repo (auto-detects Q4_K_M)
models serve Qwen3.5-9B-Q4_K_M.gguf          # Start server with model (by exact name)
models serve unsloth/Qwen3.5-9B-GGUF          # Start server with model (by HF slug)
models serve Qwen3.5-9B                       # Start server with model (by partial name)
models delete Qwen3.5-9B-Q4_K_M.gguf         # Delete model file (by exact name)
models delete unsloth/Qwen3.5-9B-GGUF         # Delete model file (by HF slug)
models current                                 # Show CLI-owned model or endpoint status
```

**Name resolution** for `serve` and `delete`:
- **HF repo ID** — e.g. `unsloth/Qwen3.5-9B-GGUF` (matched by repo name components)
- **Partial name** — e.g. `Qwen3.5-9B` (matched by filename substring)
- **Exact filename** — e.g. `Qwen3.5-9B-Q4_K_M.gguf`

### `llama` — Server Control

```bash
llama start              # Start Qwen_Qwen3.5-9B-Q4_K_M.gguf
llama start spec         # Also use Qwen_Qwen3.5-0.8B-Q4_K_M.gguf as draft
llama stop               # Stop server
llama restart [spec]     # Stop and start the default model, optionally with draft
llama status             # Check health and CLI child details
llama tailnet status     # Detect Tailscale; does not start exposure
```

### Who controls a server?

- The menu controls only children started by **this running copy** of the app. Stop, Unload and Quit never stop a CLI server. The default **Single Server** does not start another model while one is loading or stopping; the opt-in profile gives each role its own child.
- `llama` and `models serve` share one CLI owner per user and home directory. Either launch command can replace that owner's server. `llama stop` and `llama restart` require a live CLI owner, even if `LLAMA_SERVER_BIN` has since changed. A small `llama-launch` supervisor runs only for the lifetime of the CLI child; it isn't an installed service.
- `llama status` and `models list` show other local servers as **read-only**, alongside the CLI-owned PID, mode and RAM when available. `models current` prints just the model filename while the CLI owns a server; otherwise it reports endpoint status. Only the CLI supervisor supplies a local model filename or running marker.
- The menu and CLI look for observable processes belonging to your user whose executable is named exactly `llama-server`. They show PIDs and actual TCP listeners, including non-default ports. Each controller also recognizes its own child under another executable name. A server controlled by the other interface is never adopted.
- The GUI and CLI check role readiness at the exact launch address. CLI and external telemetry use numeric loopback; external wildcard binds use `127.0.0.1` or `::1` in the same address family. Process-only rows and shared or changing endpoints can show **unknown**. Copy actions require a ready, verified listener and recheck identity before writing. Managed model-ID copies require the current listing to match the ID used in the role probe.
- If no identified listener accounts for the configured endpoint, an HTTP response there is **external/unverified**. Launch preflight checks the exact address and port in the launch arguments, including Custom Flags: a TCP conflict (even without HTTP) or an inconclusive check prevents starting. Health checks don't follow redirects or send credentials.
- Replacements validate the launch plan first. If the endpoint changes, the new target is checked before stopping the owned child; a conflict leaves it running. The controller waits for the child to exit and checks the target again before launch. A busy controller, lost ownership or a three-second stop timeout blocks replacement; there's no forced kill. An interrupted stop can still finish, but won't start a replacement.
- Once the supervisor confirms the child exited, use `llama start` or `models serve` again, even after a late stop.
- CLI control uses a private `$HOME/.llama-menu` directory (0700) and `owner` file (0600). Use a real, non-symlinked home directory. Damaged state or a supervisor crash without a confirmed exit blocks control. Remove stale `owner` only after independently confirming both the supervisor and server have exited. Never bypass a busy or slow stop.

### Launch paths and overrides

- `LLAMA_SERVER_BIN`: an optional executable file path. An invalid override is an error; with no override, lookup checks `PATH`, then `/opt/homebrew/bin` and `/usr/local/bin`.
- `LLAMA_MODELS_DIR`: an optional model directory used by the app, `llama start`, and `models` (including list, download, and delete). Defaults to `$HOME/.models`, or the account home when `HOME` is unset. Relative overrides are resolved from the working directory; quote values containing spaces.
- In the GUI, each field resolves independently: explicit **Custom Flags** `--host ADDRESS` or `--port PORT`, then `LLAMA_SERVER_HOST` or `LLAMA_SERVER_PORT` from the app's own environment, then the saved **Server Host** or **Server Port**. A malformed environment value blocks launch even when overridden. The effective address must be assigned and valid at launch; an invalid or unavailable saved host is never replaced silently with the default.
- The CLI ignores GUI preferences. `LLAMA_SERVER_HOST` still accepts only `127.x.x.x`, `::1`, or `localhost`, and defaults to `127.0.0.1`. `LLAMA_SERVER_PORT` defaults to `11434`. For example, `LLAMA_SERVER_HOST=::1 LLAMA_SERVER_PORT=18080 llama start` uses `http://[::1]:18080`. In explicit GUI overrides and the CLI, `localhost` still means `127.0.0.1` without DNS; the saved Host field requires a literal IP.
- Custom Flags are available only without the managed Keychain auth opt-in. An edit replaces generated arguments and must include a single local model path (`-m` or `--model`). Quotes group tokens without shell expansion. Duplicate, alternate and `--flag=value` bind forms are rejected. So are native API-key settings, server tools, MCP settings, native config/router paths and presets that can change launch policy, and native tunneling flags. Use a local GGUF and explicit inference options instead.
- The child intentionally does not inherit native `LLAMA_ARG_*`, `LLAMA_API_KEY`, `LLAMA_SERVER_ROUTER_PORT`, `LLAMA_SERVER_CHILD_ROLE` or Vertex AI `AIP_*` settings. They can change the endpoint, authentication, logging or enabled features behind the launcher's back. Use the launch settings above instead.

Generated chat launches keep Jinja for client function calling, without built-in server tools or the MCP proxy. Both generated roles include `--metrics`; with local Custom Flags, include it yourself if wanted. For chat, the GUI uses the selected batch size, `llama start` (including `spec`) sets 512, and `models serve` leaves it to llama-server.

### Native backend authentication

`LLAMA_SERVER_ALLOW_REMOTE=1` opts a generated GUI or CLI launch into backend authentication. Unset or `0` keeps ordinary unauthenticated mode; anything else refuses launch. The opt-in doesn't change the bind address or start a gateway or tunnel. The CLI backend stays on loopback.

If you configure a separate private gateway, use an authenticated loopback backend and enforce client authentication on **every forwarded route** over HTTPS. Upstream [native authentication](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/server-http.cpp) exempts `/health` and `/v1/health`, and may also exempt embedded UI assets or handle CORS `OPTIONS` before authentication. Exact exceptions are version-specific; the gateway must not rely on native auth alone.

**Provisioning and rotation:**

1. In Keychain Access, select the **login** keychain and choose **File → New Password Item**. Set **Keychain Item Name** (service) to `com.llama-menu.backend` and **Account Name** to `llama-server`. Use a unique, randomly generated password of 32–256 ASCII letters, digits, hyphens or underscores. Keep one matching generic password entry; don't put the value in shell commands, environment settings or Custom Flags.
2. Set the opt-in in the launching GUI process's environment or on the CLI command (for example, `LLAMA_SERVER_ALLOW_REMOTE=1 llama start`). Use a trusted llama.cpp build that supports `LLAMA_API_KEY`. Approve access for the rebuilt app and/or `llama-launch` if Keychain prompts; do not grant access to all applications. A missing, malformed or inaccessible item blocks launch before a running child is stopped. Authenticated launches use generated settings only.
3. To rotate, stop forwarding first (stop any foreground Serve command, then the gateway). Edit the password in Keychain Access and restart the owned backend with the opt-in still set. The CLI gateway rereads the item at startup; update the backend secret separately if you run your own proxy. Before restoring forwarding, verify the intended backend rejects missing and wrong credentials and accepts the new one on a protected route; `/health` alone does not test authentication.

The launcher reads the Keychain item using macOS Security. The CLI supervisor reads it independently before approving replacement. The managed key is injected into `LLAMA_API_KEY` only when spawning the server. It is not in argv, preferences or owner files. The authenticated CLI discards both child output streams; the menu never echoes them and retains only the fixed diagnostic categories described above. Generated launches do not enable file logging. Same-user process inspection or debugging may still reveal a child environment or memory.

Public `/health` is not proof of authentication or inference. In authenticated mode, the menu and CLI require `GET /props` to deny both a missing credential and a deliberately invalid Bearer token, then return valid properties with the configured key. The key is sent only to a uniquely owned listener at the exact launch address, with identity rechecks and without proxies or redirects. After that proof, the role probe and managed `/metrics` and `/v1/models` reads use the key without an unauthenticated retry. Discovery, health, launch preflight and external telemetry never send keys. Failed proof clears readiness and disables copying. This does not test every route’s authentication and listener identity is observed rather than cryptographically authenticated.

An authenticated launch that fails key verification shows **backend authentication not verified**. The CLI refuses and reaps a new child if authentication or the role check fails at startup. For ordinary local launches that are still loading when the startup wait ends, the CLI instead returns **Server still loading** and leaves the child running. Once `/health` reports ready, an explicit `llama status` can verify the role on that exact owned listener. CLI status rechecks socket identity and authentication when applicable without repeating a successful role probe; `models list` does not initiate a role probe. The app leaves a failed child under its role’s Stop control. A missing or rotated Keychain key can withhold the ready label until restart. `models current` is only a filename lookup.

### Optional foreground tailnet gateway (CLI-owned backend only)

`llama tailnet status` checks the standard [macOS Tailscale CLI paths](https://tailscale.com/docs/reference/tailscale-cli): the `/Applications/Tailscale.app` executable first (Standalone or App Store), then `/opt/homebrew/bin/tailscale` and `/usr/local/bin/tailscale`. There is no PATH lookup, shell evaluation, or fallback to another executable when the selected client fails. The command distinguishes a missing CLI, unavailable status, unsupported JSON/state, a disconnected client, and a running node with validated self IPs. MagicDNS and HTTPS certificate eligibility are reported only when the status provides evidence for them. Detection is not proof of a listener, an issued certificate, firewall policy or remote reachability.

The gateway requires an existing Homebrew Caddy at `/opt/homebrew/bin/caddy` or `/usr/local/bin/caddy`, a ready **CLI-owned** authenticated backend (`llama start` or `models serve` with `LLAMA_SERVER_ALLOW_REMOTE=1`), and an independent client password. The gateway won't adopt a GUI-owned or external listener. It rechecks the backend's `/props` key proof and only passes bytes to connections accepted by the original child, not by a process that reuses its port. Stop the gateway before stopping, restarting or rotating the backend. Use a supported Tailscale/Caddy build; an unrecognized result is a refusal, not a fallback.

The foreground CLI reports when forwarding is enabled. At that same transition it can publish a short-lived, credential-free copy address for its matching read-only backend in the menu: verified MagicDNS and HTTPS port for Serve, or the verified IP and port for direct HTTPS. The menu does not manage this CLI gateway or use the published address for probes, web chat, or launch. It won't choose between competing live gateways for one listener. Publication is a same-user local snapshot of the forwarding proof, not a reachability or TLS check; clients still need to verify HTTPS and authenticate separately.

The private `~/.llama-menu/gateways` records are display data only. The gateway stops forwarding before removing its own record; an expired record is unusable but is not proof its writer is gone. If a fresh, unique match cannot be established, the menu offers local copy instead. An already offered HTTPS copy action rechecks both the gateway and listener before copying and never silently substitutes a loopback URL.

Create a private file containing a Caddy bcrypt hash (cost 10–16), from an interactive terminal. Use a different strong password from the Keychain backend key. The gateway account is `llama`; clients must support HTTP Basic over verified HTTPS, including on `/health`, UI routes, `OPTIONS`, and API requests.

```bash
(umask 077; /opt/homebrew/bin/caddy hash-password --algorithm bcrypt --bcrypt-cost 12 > "$HOME/llama-gateway.hash")
```

Omit `--plaintext` so the password is not in argv. [Caddy v2.10.2](https://github.com/caddyserver/caddy/blob/v2.10.2/modules/caddyhttp/caddyauth/command.go) prompts without echo when stdin is a terminal and prints the raw bcrypt `$2a$…` hash, not a base64 wrapper (despite the CLI help text). The hash file does not contain the backend key. Caddy gets the generated configuration through stdin, with no admin endpoint, access logs or configuration persistence; its standard output and error are suppressed. The backend key is inserted only on the private upstream leg. The gateway and localhost traffic do not protect against root or a compromised process running as your user.

**Preferred: operator-owned Tailscale Serve.** Use a node where you control Serve administration exclusively and MagicDNS and HTTPS are **already** enabled. The helper requires a completely empty Serve config before starting and rejects all conflicting, persistent, public, ambiguous or unknown configurations. It never writes Tailscale config or starts Serve, and never starts direct mode for you.

```bash
llama tailnet serve-check 443 19001
llama tailnet gateway-serve 443 19001 "$HOME/llama-gateway.hash"
```

Use an unused loopback port that is different from both the backend and HTTPS listener. In a second terminal, run the exact foreground command printed by the helper: `TAILSCALE_BE_CLI=1 '<detected-cli>' serve --https=443 http://127.0.0.1:19001`. Do not use `--bg`, an alternate target or path, public ingress, or any override/reset. Cancel if Tailscale requests consent or changes to policy. Once the gateway observes one exact foreground HTTPS root mapping to its loopback listener, it permits forwarding. Serve terminates HTTPS; only the hop from Serve to the gateway uses plaintext HTTP on this Mac. `serve-check` reports configuration, not whether traffic can reach the gateway.

In Tailscale v1.92.5 [the JSON status command](https://github.com/tailscale/tailscale/blob/v1.92.5/cmd/tailscale/cli/serve_legacy.go) marshals the full config, including `Foreground`. The [target parser](https://github.com/tailscale/tailscale/blob/v1.92.5/ipn/serve.go) preserves the explicit `http://127.0.0.1:19001` URL with no trailing slash. A target spelled `localhost` stays `localhost` in the v1.92.5 foreground command, so it does not pass the helper's exact check.

Stop the foreground Serve command with Ctrl-C **first**, then verify `serve-check` reports an empty config and stop the gateway if it hasn't exited. The helper's [read-only checks](https://github.com/tailscale/tailscale/blob/main/ipn/serve.go) cannot atomically reserve a listener in Tailscale, prove who owns a matching foreground session, or prevent another administrator from racing a config change. The forwarding lease expires if checks stop; a detected conflict or changed session closes the gate. If either process crashes or is killed, the helper cannot remove a stale Tailscale mapping. Stop your foreground Serve process, verify the config is empty, and **do not reuse the gateway port until then**. A Caddy child left by a forced kill cannot reach the now-closed private backend socket. Do not use the workflow on an already-shared Serve node or where another operator can change those mappings concurrently.

**Explicit alternative: direct HTTPS.** Use only on a trusted, exclusively managed Mac. Tailscale must report [`TUN: true`](https://github.com/tailscale/tailscale/blob/v1.92.5/ipn/ipnstate/ipnstate.go) and exactly one IPv4 and one IPv6 node address. In a single local interface snapshot, both addresses must appear exactly once, on the same active, running, non-loopback, point-to-point interface named `utun` followed only by digits, with the same nonzero interface index. An extra Tailscale node-range address on that interface blocks direct mode; ordinary link-local addresses do not. Single-stack, userspace-only, and ambiguous setups cannot establish this association. Use Serve instead if available.

This check correlates CLI status with local interface addresses; it does not prove which process or VPN provider owns the interface. Trust the host and its configuration, and do not use direct mode with conflicting VPNs or administrators. The gateway rechecks status and the interface before binding and before each short forwarding lease is renewed. These are snapshot checks, not an atomic guarantee or a test of live reachability.

Choose one of the two numeric IPs from `llama tailnet status`. The gateway binds only the requested IP and interface, not a wildcard or LAN address. Supply an existing PEM certificate (and chain) with the selected IP in its SAN and its PEM private key. Arrange client trust yourself; the helper does not obtain certificates, alter trust stores or change tailnet policy.

```bash
llama tailnet gateway-direct "$TAILNET_IP" 8443 /absolute/path/cert.pem /absolute/path/key.pem "$HOME/llama-gateway.hash"
```

For clients that omit SNI when connecting by IP, direct mode sets Caddy's [`default_sni`](https://github.com/caddyserver/caddy/blob/v2.10.2/modules/caddytls/connpolicy.go) to the selected IP. Do not put another proxy or Serve route in front of the direct listener. Verify TLS on clients; do not use `curl -k` or send passwords to an HTTP URL. Use Ctrl-C to close the gateway.

**Owner-run smoke test (isolated test tailnet/node only):**

1. Use a disposable node/account, a test backend, a new gateway password and a second test-tailnet peer. Check reported addresses and DNS against that node's Tailscale UI. Confirm `serve-check` is empty and keep an unused `19001` reserved for this test. Start the authenticated CLI backend and the Serve gateway, then run the printed foreground command. Check `serve-check 443 19001` now reports the exact mapping.
2. From the peer, use the printed node's `https://` MagicDNS URL. Check that unauthenticated `/`, `/health`, `/v1/models` and `OPTIONS /health` all return 401, as does a wrong password entered at the `curl --user llama` prompt. Then use `curl --user llama https://NODE/v1/models` and try a streaming completion with a test model. An off-tailnet or ACL-denied peer should not connect. These are reachability and auth tests; the detection output alone proves neither.
3. Stop Serve first. Check the config is empty, a new request cannot reach the gateway, and the unchanged backend still works only on loopback. On a disposable run, start the gateway before Serve and stop the gateway while Serve is still running: no backend traffic should pass, and the loopback gateway port must stay unused until you stop Serve and verify empty. Also check that a pre-existing route, external backend or unauthenticated backend is refused, without modifying the existing route.
4. On a node that meets the direct-mode requirements, test each assigned IP separately. Test with a trusted cert, the same unauthorized route matrix and a LAN peer that cannot reach the interface-bound listener. Use brackets in the IPv6 HTTPS URL, not in the CLI IP argument. Verify disconnect or backend loss ends forwarding. None of these live checks is part of the offline test suite.

## Building from Source

```bash
bash build.sh                    # .build/llama-menu.app and .build/llama-launch
bash models list                 # wrappers in the checkout use .build/llama-launch
bash tests/check.sh              # temporary build, core, HTTP, menu and shell regressions
bash tests/check.sh --offline    # both builds and offline fixtures, always via the tailnet sandbox
```

`bash setup.sh` builds both Swift executables for macOS 14+ and installs the newly built app to `/Applications/llama-menu.app` and `llama`, `models`, and their sibling `llama-launch` to `/usr/local/bin`. The installed CLI does not need Swift build tools. The source bundle contains only assets; the stale standalone executable is no longer distributed. Setup, the rebuilt app and both wrappers leave any existing legacy launch agent untouched; the sample plist is not an authenticated launch path.

Set `TMPDIR` to a physical, existing scratch parent before running checks. The normal suite uses ephemeral loopback sockets. For socket-free checks, `bash tests/check.sh --offline` (equivalently `bash tests/tailnet.sh --check`) enters the same bounded sandbox as `bash tests/tailnet.sh --menu-endpoint`, `bash tests/tailnet.sh --gateway`, and `bash tests/tailnet.sh --bundle-rebuild`. The sandbox denies network and Mach lookup, restricts signals to self and children, blocks host home data outside the checkout and scratch, and confines writes to scratch. Offline checks build both release binaries and the integration helpers, without running socket fixtures, Tailscale, Caddy, real llama-server, or Keychain operations. The menu endpoint fixture injects address availability and socket observations; it doesn't establish live binding or reachability.

`bash tests/discovery.sh --menu-only` runs the headless AppKit fixtures with an authenticated GUI launch and a separate read-only CLI launch. They use fake loopback servers, an injected test key, isolated preferences and a recording copy sink, not a live model, Keychain or the system clipboard. `bash tests/discovery.sh --owned-direct <assigned-IPv4>` requires an explicit IPv4 assigned to this Mac. It exercises the attached dropdown and explicit settings window with exact-bound fixtures on loopback and that IPv4. It uses programmatic AppKit actions and responder events, including a simulated event-tracking run-loop mode. Both fixtures are local; they do not post desktop input, open a browser, or demonstrate traffic from a second Mac.

`bash tests/discovery.sh` also runs focused local fixtures. For example, run it with `--wrong-role`, `--profile`, or `--profile-ui` for single-server role verification, two-child ownership and collisions (including explicit refresh after role HTTP 503s), or settings and copy behavior. The settings fixture checks exact default launch arguments and copies with socket-free children and injected listener/probe results. It then uses real loopback sockets on dynamically assigned override ports to check authenticated readiness, copies and metrics. It does not bind or connect to the default ports. `bash tests/auth-launch.sh` checks that a loading local child survives the CLI startup wait and that explicit status verifies and caches its role on the same listener, alongside authenticated launch refusals.

`bash tests/discovery.sh --server-memory` exercises the dropdown with owned loopback fixtures and controlled memory readings, without assuming the host’s swap usage or inducing memory pressure. The full discovery suite also runs it.

**Logged-in debugger smoke test (disposable macOS VM only):** In a disconnected VM, log in to a fresh local test account with an empty home, no models, no Tailscale or Caddy, and no backend key. In a source copy in that VM (not a shared host directory), build and verify the local bundle, then run its executable from that account's GUI Terminal or attach a debugger to it:

```bash
scratch=$(mktemp -d "$(pwd -P)/.gui-smoke.XXXXXXXX")
mkdir "$scratch/models"
TMPDIR="$scratch" bash build.sh "$scratch/build"
/usr/bin/codesign --verify --deep --strict "$scratch/build/llama-menu.app"
env -i HOME="$HOME" PATH=/usr/bin:/bin TMPDIR="$scratch" \
    LLAMA_MODELS_DIR="$scratch/models" LLAMA_SERVER_PORT=49181 \
    "$scratch/build/llama-menu.app/Contents/MacOS/llama-menu"
```

Click the status icon and verify the dropdown is attached to the icon and no settings window opens. Use both refresh buttons in succession; neither should dismiss it or open a browser. Tab through the controls, and verify that clicking away, clicking the status icon again, and pressing Escape each dismiss the dropdown without reopening it. Then choose **Settings & Inspection…** explicitly. Verify that **Server Host** is `127.0.0.1`, **Server Port** is `11434` (overridden to `49181` for the next launch), and no server is running. Open **More Settings** and edit Host and Port in succession. Check that invalid Host input can be corrected without losing the window, valid edits persist, **Close** and Escape dismiss settings, and **Quit** exits. The fixtures and bundle signature do not establish logged-in pointer/menu interaction or network reachability.

### llama.cpp response assumptions

- `GET /health`: HTTP 200 with `{"status":"ok"}` means the backend reports healthy; 503 means loading. Owned role readiness also validates `POST /v1/chat/completions` (one non-streaming token) or `POST /v1/embeddings` (one short input and one finite numeric vector).
- `GET /metrics`: Prometheus text, one sample per series. Rates are `llamacpp:predicted_tokens_seconds` and `llamacpp:prompt_tokens_seconds`. Totals are `llamacpp:tokens_predicted_total`, `llamacpp:prompt_tokens_total` and `llamacpp:n_decode_total`. Slot activity is `llamacpp:requests_processing` and `llamacpp:requests_deferred`. Whole values can use decimal or exponent notation. Unrecognized or invalid fields don't replace other valid measurements.
- `GET /v1/models`: `data[].id` is read verbatim. The menu uses `/props` for authenticated readiness and does not poll or enable `/slots`.
- HTTP 401/403 indicate authentication problems; 404/405/501 indicate unsupported routes. For metrics and slots, an explicit `not_supported_error` or “This server does not support … endpoint” error also means disabled, not a generic server failure.

See [MAINTENANCE.md](MAINTENANCE.md) for the handoff and check history.

## Performance

On an M5 Pro 24GB MacBook Pro:

| Model | Context | Speed | RAM |
|-------|---------|-------|-----|
| Qwen3.5-9B Q4_K_M | 16K | ~33 tok/s | ~6.5GB |
| Gemma 4 12B Q4_K_M | 16K | ~28 tok/s | ~7.5GB |
| Gemma 4 26B-A4B Q4_K_M | 8K | ~12 tok/s | ~16GB |

Measured with default flags: `-ngl 99 -fa auto --cache-type-k/v q8_0`

## Troubleshooting

### "Model won't load" / Metal allocation failures
Run the wired memory setup:
```bash
bash setup-wired-memory.sh
```

### Model loading hangs at ~75%
Add `--no-mmap` using **More Settings → Custom Flags** (workaround for a known Apple Silicon bug).

### Server is slow
- Make sure `-ngl 99` is set (GPU offload)
- Make sure `-fa auto` is set (Flash Attention)
- Check GPU activity in Activity Monitor.

### Out of memory
- Reduce context size (try 8K instead of 16K)
- Use a more aggressive KV cache quantization (Q4_0)
- Unload model when not in use (auto-unloads after 3 min idle)

### Metrics not showing
- If `/metrics` is disabled or missing, include `--metrics` on your next manual launch (the app’s generated launches already include it). This does not fix an authentication error.
- In local mode, check the running endpoint's `/metrics` route (default: `curl http://127.0.0.1:11434/metrics`). In authenticated mode, an unauthenticated metrics request is expected to be refused.

## References

- [Tuning llama.cpp on Apple Silicon: 7 Flags That Matter](https://medium.com/@michael.hannecke/tuning-llama-cpp-on-apple-silicon-843f37a6c3dc)
- [llama.cpp Apple Silicon docs](https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md#metal)
- [llama-swap](https://github.com/mostlygeek/llama-swap) — seamless model switching inspiration
- [Google Gemma 4 docs](https://ai.google.dev/gemma/docs/core)
- [Qwen3.5 docs](https://qwen.readthedocs.io/)

## License

MIT
