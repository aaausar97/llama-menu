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
- **One-click model switching** — click any model in the menu to launch/switch immediately
- **Live performance metrics** — token throughput and counts for the app’s server or one verified external listener
- **Seamless agent integration** — Pi, Claude Code, and other agents keep working when you swap models (inspired by llama-swap)
- **Context Size** picker (4K–128K) — pop-out submenu
- **KV Cache Type** picker (F16, Q8_0, Q4_0, Q4_1, Q5_0, Q5_1, IQ4_NL) — pop-out submenu
- **Per-model tuning** — Context, KV Cache, Batch Size, and Parallel Slots are saved by model path for the next generated launch/restart; **Revert Model Tuning to Fallback** restores that model to legacy defaults (including legacy global Batch fallback when no profile exists)
- **Workload Presets** — quick snapshots for Single Request and Concurrent Requests, then fine-tune individual values
- **Server Port** — save a loopback port for the next launch without interrupting a running server
- **Memory Lock** and **High Priority** toggles (OFF by default)
- **Flash Attention** toggle (ON by default)
- **Speculative Decoding** — submenu with draft model selection
- **Sampling Presets** — Standard, Reasoning, Creative, Structured modes
- **Custom Flags** — edit replacement llama-server arguments while keeping the listener on loopback (supersedes generated model tuning while set)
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
  ▸ Server Port: 11434   ← edit or reset just the port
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

llama-menu displays the latest performance data from the selected listener:

**Status line** (always visible):
- `● ModelName ~33 tok/s` — actively generating tokens
- `● ModelName reading...` — processing prompt
- `● ModelName idle 3m` — loaded but idle
- `● ModelName loading...` — server starting
- `○ Stopped` — no server

**Metrics readout** (in Advanced → 📊 Metrics for the app’s server, next to the **External (read-only)** row for an external server):
- `Gen: 33 tok/s` — generation throughput
- `Prompt: 120 tok/s` — prompt processing throughput
- `Prompt total` and `Generated` — prompt and generated token totals since the server's last reset
- `Processing` and `Queued` — active processing and deferred requests, when reported
- `Decodes` — total decode iterations, when reported

The menu checks readiness every 5 seconds (more often during app startup). Rows show **This app** or **External (read-only)**, with PID, observed address and readiness. If the app has no running server, it samples one verified numeric loopback listener, including a wildcard that covers loopback. It does not sample process-only or unverified endpoints, or choose between multiple eligible or overlapping listeners. The app never takes control of an external server.

External telemetry uses anonymous, read-only GETs without redirects. The menu can show a single printable ID from the current public `/v1/models` response and any public measurements even if readiness or another route is unavailable. Long IDs are shortened with an ellipsis in the menu, not when copied. A gateway's authenticated startup snapshot is used only for its copy action, not for the live readout. Copy still requires a ready listener and rechecks its identity. If `/metrics` is disabled or missing, add `--metrics` the next time you launch the server manually. If it requires authentication, `--metrics` is not a substitute for credentials, and the menu does not reuse a key.

Checks don't overlap. Missing measurements are not zero, but a reported zero is shown as zero. An unrelated Prometheus response doesn't supply llama.cpp measurements. Stale numbers are hidden, including the rate in the menu status line. After a counter reset, new totals appear immediately and rates resume with the next valid sample. Process-only observations show identity, not CPU, memory, uptime, or estimated token counts.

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
- **Batch Size** — pick 512, 1024, 2048 (default), or 4096 for the selected model.
- **Parallel Slots** — keep **Automatic (native)** for llama-server defaults, or save an explicit 1, 2, or 4 slots for the selected model. Total context is shared across active slots.
- **Workload Presets** — save a complete tuning snapshot per selected model (Single Request or Concurrent Requests), then override Context/KV/Batch/Parallel individually. **Revert Model Tuning to Fallback** removes only the selected model profile.
- Model tuning edits are **save-only**. They never stop/restart the server, change endpoint/auth/tools/exposure/custom flags, or mutate the running child. They apply on the next explicit generated **Start Server** or **Restart Server**.
- Selecting a model row is itself a launch action (or launch+switch when already running).
- **Server Port** — **Edit Server Port…** starts with the saved port and accepts ASCII digits for ports `1`–`65535`. **Reset Server Port to 11434** clears only the port; **Reset to Defaults** also clears it along with other settings. The submenu shows overrides and, when a different port is pending, the active managed port.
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
- Prompt and generated token totals
- Processing and queued requests
- Total decode calls

### Network — optional private Tailnet HTTPS

- **Local Only** is the default. **Set Up Tailscale…** checks prerequisites without changing them; the separate buttons open Tailscale, Keychain Access, or the relevant Tailscale pages only when requested. Set up the [backend key](#authenticated-loopback-backend-for-a-private-https-gateway), select **Authenticate Next Generated Launch**, then explicitly start or restart a generated server. This step keeps the server local. Custom Flags and external listeners cannot be shared here.
- With built-in Tailscale HTTPS and MagicDNS already advertised, a supported Tailscale CLI, an existing Homebrew Caddy, and an empty Serve configuration, choose **Enable Tailnet HTTPS…** and confirm one app-owned foreground Serve session on HTTPS port 443. Enter a separate strong client password (24–72 printable ASCII characters without spaces). No login, enrollment, direct bind, background Serve, Funnel, or broad Serve changes are performed. Use a node where you have exclusive Serve administration; the Tailscale CLI cannot atomically check and start a session.
- While sharing is active and verified, **Network** displays the exact credential-free `https://NODE/v1` URL. Use **Copy Tailnet API Endpoint (/v1)** to copy it. The readout disappears when sharing ends. Verify TLS and use **HTTP Basic** as `llama` with the client password, not the Keychain backend key, a Bearer-only client, or a password embedded in the URL. Chat uses `POST /v1/chat/completions`; embeddings use `POST /v1/embeddings` and require a backend launched for embeddings. Both routes go to the same selected backend; an independently managed embeddings service is neither routed through this session nor changed. Checks at enable time do not run inference. **Copy API Endpoint (/v1)** still copies the verified local address for the managed child.
- **Disable Tailnet HTTPS** revokes forwarding immediately without restarting the local backend. Stop, restart, and quit also end forwarding; reopening the app never resumes it. Once Serve has started, the app releases its loopback port only after it has reaped the foreground process and confirmed the route is gone on the original node. If either proof is missing, **Cleanup Required** blocks sharing. A passive child of the app intentionally keeps the exact loopback port reserved, even after the app quits or disappears; it does not accept connections or forward traffic. The first Quit may leave the app open with **Cleanup Required**; a subsequent Quit can close the app without releasing the reservation. A cleanup marker by itself does not prove the port is held (for example, private proxy cleanup can fail after Serve is verified gone).
- For recovery, quit the app and leave the owner-only `~/.llama-menu/gui-serve-recovery` marker in place. It records the loopback port and, for new sessions, the original node ID and DNS name. Ask the administrator to independently verify that the **exact original HTTPS route** to `127.0.0.1:<recorded port>` is absent on that **original node** and that the original foreground Serve session is gone. An empty config on another node is not evidence. Only after both checks, manually identify any remaining guard by its current ownership of that exact listener and the app's private guard entry point (`--private-menu-port-guard`) before releasing it. Do not signal a process based on recovered identity alone. Do not reuse the port or archive the marker until both checks succeed and the app is no longer running. If you cannot establish those facts, leave the guard and marker alone and stay Local Only. Never use a global reset, turn off mappings by port, or touch other Serve rules. Killing the guard or shutting down the OS removes the kernel reservation; neither proves that the route or session is gone.

### Server Control
- **Start Server** — loads model and starts serving
- **Stop Server** — asks this app’s server to exit
- **Restart Server** — applies the next-launch settings. Saving or resetting the port never restarts the server. Use **Restart Server** to change the active port; if the new port is occupied or cannot be checked, the current server stays running. **Copy API Endpoint (/v1)** continues to use the verified listener, not the saved port.
- **Unload Model** — stops server, frees model RAM

### Other
- **Open Web Chat** — opens the running app-owned server, or the configured loopback endpoint if stopped
- **Copy API Endpoint (/v1)** — copies the selected listener's loopback API URL, or HTTPS when one active, verified CLI gateway matches that exact read-only listener. The URL contains no credentials, query, or fragment. If the gateway changes while the menu is open, reopen or refresh it before copying; the old action won't silently switch to loopback.
- **Copy Advertised Model ID** — copies one eligible ID from `/v1/models` exactly as advertised, not a filename or a configured default. Missing, failed, stale, or multi-model responses disable the action. For a published gateway this uses a bounded startup snapshot, which may be absent even when the gateway works.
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
--jinja                    # Jinja templates (client function calling)
--metrics                  # Enable metrics endpoint
--host 127.0.0.1           # Default loopback address (LLAMA_SERVER_HOST)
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
llama tailnet status     # Detect Tailscale; does not start exposure
```

### Who controls a server?

- The menu controls only the server started by **this running copy** of the app. Stop, Unload and Quit never stop a CLI server. While the app is loading or stopping a model, it won't launch a second one.
- `llama` and `models serve` share one CLI owner per user and home directory. Either launch command can replace that owner's server. `llama stop` and `llama restart` require a live CLI owner, even if `LLAMA_SERVER_BIN` has since changed. A small `llama-launch` supervisor runs only for the lifetime of the CLI child; it isn't an installed service.
- `llama status` and `models list` show other local servers as **read-only**, alongside the CLI-owned PID, mode and RAM when available. `models current` prints just the model filename while the CLI owns a server; otherwise it reports endpoint status. Only the CLI supervisor supplies a local model filename or running marker.
- The menu and CLI look for observable processes belonging to your user whose executable is named exactly `llama-server`. They show PIDs and actual TCP listeners, including non-default ports. Each controller also recognizes its own child under another executable name. A server controlled by the other interface is never adopted.
- Health checks use numeric loopback only. Wildcard binds use `127.0.0.1` or `::1` in the same address family. Other binds, processes without visible listeners, and shared or changing endpoints can show **unknown**. A listener alone doesn't mean the server is ready. External telemetry needs a verified, unambiguous listener; copy actions also require readiness and recheck listener identity before writing.
- If no identified listener accounts for the configured loopback endpoint, an HTTP response there is **external/unverified**. Launch preflight checks the endpoint in the actual launch arguments, including Custom Flags: an occupied TCP port (even without HTTP) or an inconclusive check prevents starting. Health checks don't follow redirects or send credentials.
- Replacements validate the launch plan first. If the endpoint changes, the new target is checked before stopping the owned child; a conflict leaves it running. The controller waits for the child to exit and checks the target again before launch. A busy controller, lost ownership or a three-second stop timeout blocks replacement; there's no forced kill. An interrupted stop can still finish, but won't start a replacement.
- Once the supervisor confirms the child exited, use `llama start` or `models serve` again, even after a late stop.
- CLI control uses a private `$HOME/.llama-menu` directory (0700) and `owner` file (0600). Use a real, non-symlinked home directory. Damaged state or a supervisor crash without a confirmed exit blocks control. Remove stale `owner` only after independently confirming both the supervisor and server have exited. Never bypass a busy or slow stop.

### Launch paths and overrides

- `LLAMA_SERVER_BIN`: an optional executable file path. An invalid override is an error; with no override, lookup checks `PATH`, then `/opt/homebrew/bin` and `/usr/local/bin`.
- `LLAMA_MODELS_DIR`: an optional model directory used by the app, `llama start`, and `models` (including list, download, and delete). Defaults to `$HOME/.models`, or the account home when `HOME` is unset. Relative overrides are resolved from the working directory; quote values containing spaces.
- `LLAMA_SERVER_HOST`: unset defaults to `127.0.0.1`. Use a dotted-decimal IPv4 loopback literal (`127.x.x.x`) or IPv6 `::1` (unbracketed in the setting). `localhost` means `127.0.0.1` without DNS. Blank values, wildcards, non-loopback addresses, other hostnames and Unix sockets are rejected in all modes.
- `LLAMA_SERVER_PORT`: overrides the saved GUI port. The CLI uses this variable or `11434` and never reads GUI preferences. Explicit values must be ASCII decimal digits representing `1`–`65535`; blanks, signs and whitespace are invalid. Invalid environment values block launch even when Custom Flags supply a port.
- The GUI reads its own environment, which need not match an interactive shell. These settings apply to the GUI, `llama start` / `llama restart` (including `spec`) and `models serve`. For example, `LLAMA_SERVER_HOST=::1 LLAMA_SERVER_PORT=18080 llama start` uses `http://[::1]:18080` for clients.
- Custom Flags are for local mode only. A nonempty edit replaces the generated arguments and must include a single local model path (`-m` or `--model`). Quotes group tokens without shell expansion. Use at most one `--host ADDRESS` and `--port PORT` pair. An explicit custom port wins; if omitted, the GUI uses `LLAMA_SERVER_PORT`, then the saved **Server Port** (default `11434`). An omitted host uses the configured loopback address. Duplicate, alternate and `--flag=value` bind forms are rejected. So are native API-key settings, server tools, MCP settings, native config/router paths and presets that can change launch policy, and native tunneling flags. Use a local GGUF and explicit inference options instead.
- The child intentionally does not inherit native `LLAMA_ARG_*`, `LLAMA_API_KEY`, `LLAMA_SERVER_ROUTER_PORT`, `LLAMA_SERVER_CHILD_ROLE` or Vertex AI `AIP_*` settings. They can change the endpoint, authentication, logging or enabled features behind the launcher's back. Use the launch settings above instead.

Generated launches keep Jinja for client function calling, without built-in server tools or the MCP proxy. They include `--metrics`; with local Custom Flags, include it yourself if wanted. The GUI uses the selected batch size; `llama start` (including `spec`) sets 512; `models serve` leaves it to llama-server.

### Authenticated loopback backend for a private HTTPS gateway

`LLAMA_SERVER_ALLOW_REMOTE=1` opts a generated GUI or CLI launch into backend authentication. Unset or `0` keeps ordinary unauthenticated loopback mode; anything else refuses launch. **The opt-in does not expose a service.** The backend still binds only to loopback. Starting the app or backend does not start a gateway or tunnel, change networking settings, or adopt an existing listener.

If you configure a separate private gateway, terminate HTTPS and enforce client authentication on **every forwarded route**, including health, UI assets and all methods. Forward only to the explicitly launched, authenticated loopback instance; never publish or reuse an unauthenticated local listener. Use the managed key as the gateway's backend `Authorization: Bearer` credential; do not send it over a remote plaintext HTTP connection. Direct non-loopback binds are refused even with the opt-in: upstream [native authentication](https://github.com/ggml-org/llama.cpp/blob/master/tools/server/server-http.cpp) exempts `/health` and `/v1/health`, some versions also exempt embedded UI assets (including `/`), and upstream can handle CORS `OPTIONS` before authentication. Exact exceptions are version-specific; the gateway must not rely on native auth alone.

**Provisioning and rotation:**

1. In Keychain Access, select the **login** keychain and choose **File → New Password Item**. Set **Keychain Item Name** (service) to `com.llama-menu.backend` and **Account Name** to `llama-server`. Use a unique, randomly generated password of 32–256 ASCII letters, digits, hyphens or underscores. Keep one matching generic password entry; don't put the value in shell commands, environment settings or Custom Flags.
2. Set the opt-in in the launching GUI process's environment or on the CLI command (for example, `LLAMA_SERVER_ALLOW_REMOTE=1 llama start`). Use a trusted llama.cpp build that supports `LLAMA_API_KEY`. Approve access for the rebuilt app and/or `llama-launch` if Keychain prompts; do not grant access to all applications. A missing, malformed or inaccessible item blocks launch before a running child is stopped. Authenticated launches use generated settings only.
3. To rotate, stop forwarding first (stop any foreground Serve command, then the gateway). Edit the password in Keychain Access and restart the owned backend with the opt-in still set. The CLI gateway rereads the item at startup; update the backend secret separately if you run your own proxy. Before restoring forwarding, verify the intended backend rejects missing and wrong credentials and accepts the new one on a protected route; `/health` alone does not test authentication.

The launcher reads the Keychain item using macOS Security. The CLI supervisor reads it independently before approving replacement. The managed key is injected into `LLAMA_API_KEY` only when spawning the server. It is not in argv, preferences or owner files; both child output streams are discarded in authenticated mode, and generated launches do not enable file logging. Same-user process inspection or debugging may still reveal a child environment or memory.

Public `/health` is not proof of authentication. In authenticated mode, the menu and CLI report readiness only if `GET /props` returns 401 or 403 both without credentials and with a deliberately invalid Bearer token, then returns valid properties with the configured key. They send that key only to a uniquely owned listener at the exact launch address, and check that the listener hasn't changed. Discovery, health and launch preflight never send keys. The menu uses the launch key for both `/metrics` and `/v1/models` on its authenticated child, only after proof and without an unauthenticated retry. It never borrows keys for external servers. Failed proof clears readiness and disables copying for the owned child. This checks `/props`, not every route, and listener identity is observed rather than cryptographically authenticated.

An authenticated launch that fails verification shows **backend authentication not verified**. The CLI refuses success and asks its supervisor to stop and reap the new child on a failed proof. If public health is still loading when the wait expires, the CLI exits nonzero without declaring readiness; the child may still be running. The app leaves its child under **Stop Server** control. `llama status` and `models list` verify again for a ready candidate, so a missing or rotated Keychain key can withhold the ready label until the backend is restarted. `models current` is only a filename lookup.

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

Set `TMPDIR` to an existing scratch parent before running checks. The normal suite includes socket fixtures that use ephemeral loopback ports. For socket-free checks, `bash tests/check.sh --offline` (equivalently `bash tests/tailnet.sh --check`) enters the same clean, bounded sandbox as the focused `bash tests/tailnet.sh --gateway`. The policy denies network and Mach lookup, restricts signals to self and children, blocks reading host home contents outside the checkout and fixture scratch, and confines writes to scratch. Ancestor metadata is needed for the compiler to resolve paths. Offline checks build both release binaries and the integration helpers, including the headless menu fixture, without running any socket fixtures, Tailscale, Caddy, real llama-server, or Keychain operations. They do not establish live gateway interoperability.

`bash tests/discovery.sh --menu-only` runs the headless AppKit fixtures with an authenticated GUI launch and a separate read-only CLI launch. They use fake loopback servers, an injected test key, isolated preferences and a recording copy sink, not a live model, Keychain or the system clipboard.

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

Verify the menu opens in **Local Only**, **Set Up Tailscale…** reports missing prerequisites, sharing is unavailable, and Quit exits. Do not open setup links or add credentials for this smoke test. The offline fixtures and bundle signature do not establish that a real logged-in menu launches, that live Serve/TLS and Caddy work together, or that Agent Harness can authenticate chat (separate acceptance, `t_3a69a237`).

### llama.cpp response assumptions

- `GET /health`: HTTP 200 with `{"status":"ok"}` means ready; 503 means loading. A malformed success body isn't ready.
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
Enable `--no-mmap` in Advanced Settings (workaround for a known Apple Silicon bug).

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
