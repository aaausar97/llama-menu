# llama-menu

Custom macOS menu bar app for managing a local llama.cpp server. Built for Apple Silicon Macs.

## Why llama-menu?

Running local LLMs on macOS shouldn't be complicated. **llama-menu** gives you the ease of Ollama with ~70% less overhead — no background daemon, no abstraction layer, no wasted RAM. Just a lean menu bar app that manages a llama.cpp server directly.

**The problem:** Tools like Ollama and LM Studio are convenient but resource-hungry. They run background processes, use extra RAM for abstraction layers, and limit your control over server flags. On a 24GB MacBook Pro, every gigabyte counts.

**The solution:** llama-menu is a lightweight native macOS app that:

- Uses **zero background resources** when idle (no daemon, no process)
- Gives you **direct control** over llama.cpp launch flags within a loopback-only policy
- **Auto-swaps models** seamlessly — agents like Pi, Claude Code, and Hermes keep working when you switch
- Scans `~/.models/` automatically — drop in a `.gguf` file and it appears in the menu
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

- 🤖 Menu bar icon with live status: model name, generation speed, idle time
- **Zero-config model management** — just drop `.gguf` files into `~/.models/`
- **One-click model switching** — click any model in the menu to load it
- **Live performance metrics** — real-time token throughput in status line + detailed metrics submenu
- **Seamless agent integration** — Pi, Claude Code, and other agents keep working when you swap models (inspired by llama-swap)
- **Context Size** picker (4K–128K) — pop-out submenu
- **KV Cache Type** picker (F16, Q8_0, Q4_0, Q4_1, Q5_0, Q5_1, IQ4_NL) — pop-out submenu
- **Batch Size** picker (512, 1024, 2048, 4096) — pop-out submenu
- **Memory Lock** and **High Priority** toggles (OFF by default)
- **Flash Attention** toggle (ON by default)
- **Speculative Decoding** — submenu with draft model selection
- **Sampling Presets** — Standard, Reasoning, Creative, Structured modes
- **Custom Flags** — edit llama-server arguments while keeping the listener on loopback
- **Unload Model** — stops server, frees RAM
- **Open Web Chat** — opens the running app-owned server, or the configured loopback endpoint if stopped
- **Refresh** — re-scans `~/.models/` for new files
- Server does NOT auto-start on launch — you control when models load
- Auto-unloads model from RAM after 3 minutes of idle time

## Screenshot

```
🤖 ● Qwen3.5-9B-Q4_K_M.gguf ~33 tok/s
─────────────────────────────────────────────
Qwen3.5-9B-Q4_K_M.gguf (5.3 GB) ✓
gemma-4-12B-it-Q4_K_M.gguf (7.1 GB)
google_gemma-4-26B-A4B-it-Q4_K_M.gguf (16 GB)
─────────────────────────────────────────────
Advanced Settings
  Memory Lock: OFF
  High Priority: OFF
  Flash Attention: ON
  ▸ Context: 16K        ← pop-out: 4K, 8K, 16K ✓, 32K, 64K, 128K
  ▸ KV Cache: q8_0      ← pop-out: F16, Q8_0 ✓, Q4_0, Q4_1, Q5_0, Q5_1, IQ4_NL
  ▸ Batch Size: 2048     ← pop-out: 512, 1024, 2048 ✓, 4096
  ─────────────────────
  ▸ Speculative Decoding
    Enable
    Draft: Qwen3.5-0.8B-Q4_K_M.gguf (553 MB)
  ▸ Sampling: Standard    ← pop-out: Standard ✓, Reasoning, Creative, Structured
  📊 Metrics              ← live performance data
  ─────────────────────
  Custom Flags...
  Reset to Defaults
─────────────────────────────────────────────
Unload Model
─────────────────────────────────────────────
Start Server  Stop Server  Restart Server
─────────────────────────────────────────────
Open Web Chat  Refresh  Quit
```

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

llama-menu displays real-time performance data with near-zero overhead:

**Status line** (always visible):
- `● ModelName ~33 tok/s` — actively generating tokens
- `● ModelName reading...` — processing prompt
- `● ModelName idle 3m` — loaded but idle
- `● ModelName loading...` — server starting
- `○ Stopped` — no server

**Metrics submenu** (Advanced → 📊 Metrics):
- `Gen: 33 tok/s` — generation throughput
- `Prompt: 120 tok/s` — prompt processing throughput
- `Generated: 847 tokens` — total tokens generated this session
- `Decodes: 971` — total decode iterations

The menu checks health every 5 seconds and reads `/metrics` only for its own ready server. Checks don't overlap. Missing measurements and failed metrics requests show **unavailable**, not zero or an earlier sample.

## Menu Bar App Usage

### Status Line
- **Generating**: `● ModelName ~33 tok/s` — shows live generation speed
- **Reading**: `● ModelName reading...` — processing prompt input
- **Ready**: `● ModelName idle 3m` — loaded, waiting for requests
- **Loading**: `● ModelName loading...` — server starting up
- **Stopped**: `○ Stopped` — click a model to start

### Quick Settings (always visible in Advanced)
- **Context Size** — pick 4K, 8K, 16K (default), 32K, 64K, 128K
- **KV Cache** — pick F16, Q8_0 (default), Q4_0, Q4_1, Q5_0, Q5_1, IQ4_NL
- **Batch Size** — pick 512, 1024, 2048 (default), or 4096. The app remembers this choice across launches for all models. **Reset to Defaults** clears it.
- **Memory Lock** — toggle --mlock on/off (OFF by default)
- **High Priority** — toggle --prio 2 on/off (OFF by default)
- **Flash Attention** — toggle -fa on/off (ON by default)

### Speculative Decoding (hover to expand)
- Enable/disable toggle
- Pick draft model from available files in `~/.models/`
- Requires a small draft model (e.g., Qwen3.5-0.8B)

### Sampling Presets (hover to expand)
- **Standard** — balanced for general tasks (temp 0.7, top-p 0.9, top-k 40)
- **Reasoning** — raw sampling for chain-of-thought models (temp 1.0, top-p 1.0, top-k 0). For QwQ, DeepSeek-R1, gpt-oss.
- **Creative** — DRY + XTC for fiction/roleplay (temp 0.8, top-p 0.95)
- **Structured** — low temp for JSON/grammar outputs (temp 0.3, top-p 0.7)

### Metrics (hover to expand)
- Live generation throughput (tok/s)
- Live prompt processing throughput (tok/s)
- Total tokens generated
- Total decode calls

### Server Control
- **Start Server** — loads model and starts serving
- **Stop Server** — asks this app’s server to exit
- **Restart Server** — stop + start (applies new settings)
- **Unload Model** — stops server, frees model RAM

### Other
- **Open Web Chat** — opens the running app-owned server, or the configured loopback endpoint if stopped
- **Refresh** — re-scans `~/.models/` for new files

## Server Flags Explained

### Default Flags (Smart Defaults for Apple Silicon)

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
--tools all                # Built-in server tools
--jinja                    # Jinja templates (function calling)
--ui-mcp-proxy             # MCP server CORS proxy
--metrics                  # Enable metrics endpoint
--host 127.0.0.1           # Default loopback address (LLAMA_SERVER_HOST)
--port 11434               # Default TCP port (LLAMA_SERVER_PORT)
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
| `--tools all` | Enables built-in server-side tools: read_file, write_file, exec_shell, grep_search, file_glob_search, edit_file, apply_diff, get_datetime. |
| `--jinja` | Enables Jinja template engine. Required for modern model chat templates and function calling. |
| `--ui-mcp-proxy` | Proxies MCP server connections through llama-server. Fixes CORS errors when connecting MCP servers from the web UI. |
| `--metrics` | Enables the `/metrics` endpoint for live performance monitoring. |
| `--mlock` | Pins model and KV cache in physical RAM. Prevents macOS from paging to disk. Safe if model uses <70% of RAM. OFF by default. |
| `--prio 2` | Higher scheduling priority. Reduces chance of inference threads being interrupted. OFF by default. |
| `--sleep-idle-seconds 180` | Auto-unloads model from RAM after 3 minutes of no requests. Server stays running, model reloads on next request. |

### Advanced Flags (in Advanced Settings submenu)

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
```

### Who controls a server?

- The menu controls only the server started by **this running copy** of the app. Stop, Unload and Quit never stop a CLI server. While the app is loading or stopping a model, it won't launch a second one.
- `llama` and `models serve` share one CLI owner per user and home directory. Either launch command can replace that owner's server. `llama stop` and `llama restart` require a live CLI owner, even if `LLAMA_SERVER_BIN` has since changed. A small `llama-launch` supervisor runs only for the lifetime of the CLI child; it isn't an installed service.
- `llama status` and `models list` show other local servers as **read-only**, alongside the CLI-owned PID, mode and RAM when available. `models current` prints just the model filename while the CLI owns a server; otherwise it reports endpoint status. Only the CLI supervisor supplies a local model filename or running marker.
- The menu and CLI look for observable processes belonging to your user whose executable is named exactly `llama-server`. They show PIDs and actual TCP listeners, including non-default ports. Each controller also recognizes its own child under another executable name. A server controlled by the other interface is never adopted.
- Health checks use numeric loopback only. Wildcard binds use `127.0.0.1` or `::1` in the same address family. Other binds, processes without visible listeners, and shared or changing endpoints can show **unknown**. A listener alone doesn't mean the server is ready. Readiness and menu metrics for an owned child require that child's own stable listener.
- If no identified listener accounts for the configured loopback endpoint, an HTTP response there is **external/unverified**. Launch preflight checks the endpoint in the actual launch arguments, including Custom Flags: an occupied TCP port (even without HTTP) or an inconclusive check prevents starting. Health checks don't follow redirects or send credentials.
- Replacements validate the launch plan first. If the endpoint changes, the new target is checked before stopping the owned child; a conflict leaves it running. The controller waits for the child to exit and checks the target again before launch. A busy controller, lost ownership or a three-second stop timeout blocks replacement; there's no forced kill. An interrupted stop can still finish, but won't start a replacement.
- Once the supervisor confirms the child exited, use `llama start` or `models serve` again, even after a late stop.
- CLI control uses a private `$HOME/.llama-menu` directory (0700) and `owner` file (0600). Use a real, non-symlinked home directory. Damaged state or a supervisor crash without a confirmed exit blocks control. Remove stale `owner` only after independently confirming both the supervisor and server have exited. Never bypass a busy or slow stop.

### Launch paths and overrides

- `LLAMA_SERVER_BIN`: an optional executable file path. An invalid override is an error; with no override, lookup checks `PATH`, then `/opt/homebrew/bin` and `/usr/local/bin`.
- `LLAMA_MODELS_DIR`: an optional model directory used by the app, `llama start`, and `models` (including list, download, and delete). Defaults to `$HOME/.models`, or the account home when `HOME` is unset. Relative overrides are resolved from the working directory; quote values containing spaces.
- `LLAMA_SERVER_HOST`: unset defaults to `127.0.0.1`. Use a dotted-decimal IPv4 loopback literal (`127.x.x.x`) or IPv6 `::1` (unbracketed in the setting). `localhost` means `127.0.0.1` without DNS. Blank values, wildcards, non-loopback addresses, other hostnames and Unix sockets are rejected. Remote mode is unavailable.
- `LLAMA_SERVER_PORT`: unset defaults to `11434`. Explicit values must be ASCII decimal digits representing `1`–`65535`; blanks, signs and whitespace are invalid.
- The GUI reads its own environment, which need not match an interactive shell. These settings apply to the GUI, `llama start` / `llama restart` (including `spec`) and `models serve`. For example, `LLAMA_SERVER_HOST=::1 LLAMA_SERVER_PORT=18080 llama start` uses `http://[::1]:18080` for clients.
- Custom Flags start with the generated GUI arguments. A nonempty edit replaces the other flags, and quotes group tokens without shell expansion. Use at most one `--host ADDRESS` and `--port PORT` pair to override those fields; omitted fields use the configured values. Duplicate, alternate and `--flag=value` bind forms are rejected. Known built-in presets that override the port (such as `--embd-gemma-default`) are also rejected; use `-m` and explicit options instead. Native `LLAMA_ARG_HOST` and `LLAMA_ARG_PORT` are not endpoint settings for these launches.

All generated launches include `--metrics`; with Custom Flags, include it yourself if wanted. The GUI uses the selected batch size; `llama start` (including `spec`) sets 512; `models serve` leaves it to llama-server. Only the GUI and `models serve` enable the MCP proxy by default.

## Building from Source

```bash
bash build.sh                    # .build/llama-menu.app and .build/llama-launch
bash models list                 # wrappers in the checkout use .build/llama-launch
bash tests/check.sh              # temporary build, core, HTTP, menu and shell regressions
```

`bash setup.sh` builds both Swift executables for macOS 14+ and installs the newly built app to `/Applications/llama-menu.app` and `llama`, `models`, and their sibling `llama-launch` to `/usr/local/bin`. The installed CLI does not need Swift build tools. The tracked app binary is not used for the source install. Setup, the rebuilt app and both wrappers leave the legacy launch agent untouched.

Tests use macOS `sandbox-exec`, system Python 3 and temporary files under `TMPDIR`. The discovery fixtures run independent executables on ephemeral loopback ports; test helpers restrict inspection to fixture PIDs and their own children. Menu tests exercise menu items and fake children without launching the app. No model or live server is required.

### llama.cpp response assumptions

- `GET /health`: HTTP 200 with `{"status":"ok"}` means ready; 503 means loading. A malformed success body isn't ready.
- `GET /metrics`: Prometheus text, one sample per series. Rates are `llamacpp:predicted_tokens_seconds` and `llamacpp:prompt_tokens_seconds`. Counts are `llamacpp:tokens_predicted_total`, `llamacpp:prompt_tokens_total` and `llamacpp:n_decode_total`; whole values can use decimal or exponent notation.
- The read-only client also understands `/v1/models` (`data[].id` verbatim), `/props` (`model_path`, `total_slots`, `default_generation_settings.n_ctx`) and `/slots` (array of slot IDs with optional `n_ctx` and `is_processing`). The menu doesn't poll these routes or enable slots.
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
Enable `--no-mmap` in Advanced Settings (workaround for a known Apple Silicon bug).

### MCP servers won't connect from web UI
Make sure `--ui-mcp-proxy` is enabled (it is by default).

### Server is slow
- Make sure `-ngl 99` is set (GPU offload)
- Make sure `-fa auto` is set (Flash Attention)
- Check GPU activity in Activity Monitor.

### Out of memory
- Reduce context size (try 8K instead of 16K)
- Use a more aggressive KV cache quantization (Q4_0)
- Unload model when not in use (auto-unloads after 3 min idle)

### Metrics not showing
- Make sure the server is started with `--metrics` flag (enabled by default)
- Check the running endpoint's `/metrics` route (default: `curl http://127.0.0.1:11434/metrics`).

## References

- [Tuning llama.cpp on Apple Silicon: 7 Flags That Matter](https://medium.com/@michael.hannecke/tuning-llama-cpp-on-apple-silicon-843f37a6c3dc)
- [llama.cpp Apple Silicon docs](https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md#metal)
- [llama-swap](https://github.com/mostlygeek/llama-swap) — seamless model switching inspiration
- [Google Gemma 4 docs](https://ai.google.dev/gemma/docs/core)
- [Qwen3.5 docs](https://qwen.readthedocs.io/)

## License

MIT
