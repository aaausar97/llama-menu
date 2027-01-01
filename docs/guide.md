# llama-menu guide

See the [README](../README.md) for the no-install build and private app ZIP instructions. Commands that refer to checkout files are run from the source root, not `docs/`.

## Status Dropdown

```
[Start Server] [Stop Server] [Open Web Chat] [Quit]

Chat · Ready · 127.0.0.1:11434
Model: Qwen3.5-9B-Q4_K_M.gguf
Backend Decode Calls: 42
Generation: 33 tok/s · Input: 64 tok/s
Generated: 1 token · Input: 36 tokens
RAM: 6.4 GiB · Swap: 0 B · Pressure: ● Normal

Models
Qwen3.5-9B-Q4_K_M.gguf (5.3 GB) ✓
gemma-4-12B-it-Q4_K_M.gguf (7.1 GB)
[Restart Server] [Unload Model] [Settings…]

[Copy API Endpoint (/v1)] [Copy Advertised Model ID]
```

The dropdown and **Settings & Inspection** show one model, active endpoint and readiness summary per managed role. The readout uses the advertised model when available, otherwise the launch filename. A verified Chat address is not repeated above the controls. While Chat is pending or has failed, the Web chat notice can appear without repeating that address. When stopped, the notice labels the configured Web chat address, not a live listener. The copy actions still require a verified live listener.

**RAM** is the resident memory (RSS) of each live server process started by the app, including while starting if measured. In paired mode, **Chat** and **Emb** identify the two processes. RSS excludes descendants and outside servers. **Swap** and **Pressure** on the same line are system-wide. Pressure is **Normal**, **Warning**, or **Critical** regardless of the swap amount; only Warning and Critical suggest trying a smaller model. These are readings, not automatic stop conditions. Unavailable fields are omitted independently; measured zero bytes are shown as `0 B`.

In **Settings & Inspection → More Settings**, choose **Server Log…** for an app-owned server. The read-only snapshot labels the launch profile and role and shows up to 128 recent lifecycle and recognized diagnostic lines, not raw server output. Reopen it to update. Stop or a failed spawn retains the last log; a successful spawn replaces only that slot’s history, even if the new server later fails readiness. Logs are in memory only; outside servers have no log action.

## Models

See the [model guide](MODELS.md) for GGUF download examples and Apple Silicon measurements.

## Chat + Embeddings setup

**Single Server** is the default. In **Settings & Inspection**, leave **Server Role** on **Auto** for normal chat and known Nomic Embed Text v1, v1.5 and v2 models. Auto uses bounded GGUF metadata and a narrow canonical Nomic filename fallback, not generic “embed” or BERT names. Choose **Chat** or **Embeddings** explicitly for ambiguous models. The choice applies on the next launch. Generated Nomic embedding launches use `--embeddings --pooling mean`; other explicit embedding models use native pooling. If native pooling produces no pooled vector, use a verified pooling setting in single-server **Custom Flags**. Custom Flags replace generated argv; the role chooses what to verify, not which flags to add. CLI generated launches use Auto by default; use `LLAMA_SERVER_ROLE=chat` or `LLAMA_SERVER_ROLE=embeddings` on `llama start` or `models serve` to override it.

For two independent listeners:

1. Place a chat GGUF and an embedding GGUF (for example, Nomic Embed Text v1.5) in `~/.models/`. Open the attached dropdown and choose **Settings…**. Select **Server Profile → Chat + Embeddings**, then choose **Chat Model** and **Embeddings Model**. Both children share this Mac’s memory; start with models that fit together. Embeddings launches omit chat templates, speculative decoding, sampling and chat KV/context tuning.
2. Leave **Server Host** at `127.0.0.1` for local or SSH-forwarded use. Both launches use this host. **Chat Port** defaults to `11434`; **Embeddings Port** defaults to `8081`. Use two different free ports. Each port has its own Edit and Reset actions. Reset restores just that port’s default. Existing explicit values are kept on upgrade and when you reopen settings. **Chat Port** is the same saved primary setting called **Server Port** in Single Server. `LLAMA_SERVER_PORT`, if set, still overrides the primary port only. **Chat + Embeddings** requires generated arguments; if you have Custom Flags, choose **More Settings → Clear Custom Flags** or keep **Single Server**.
3. Choose **Start Pair**. The app verifies both launch plans and checks the exact addresses before replacing any owned child. Both children start without waiting for the other model to load. A verified, unchanged child is kept. Saved settings do not change the live listener or the copy address until applied. **Start** or **Restart** for either role checks only that role’s model and listener; the configured ports must still differ. Use **Start Pair** to change the shared host while both roles are running. **Stop Pair** stops both app-owned children, or the remaining child if one has already exited. **Stop Chat** and **Stop Embeddings** affect only the named role.

Selecting **Single Server** leaves running roles visible and controllable. Select a model, then choose **Apply Single** to replace the running pair. **Cancel** keeps the pair running; **Stop and Replace** waits for both exits before launching one server. If either stop fails, check the role’s status. No replacement starts on a failed stop.
4. Wait for each role to show **ready**. Owned readiness requires one bounded request to that role’s real API using the exact returned model ID, after listener ownership and any configured authentication are verified. A valid assistant reply can contain an empty string if the one-token chat probe stops immediately. A transient role-probe failure offers **Retry Chat Check** or **Retry Embeddings Check** for the affected role. This retries the check without restarting the server. Periodic polls neither retry failed role probes nor repeat successful probes on the same listener. Wrong-role responses leave a role/path error instead of a ready label or retry button. **Open Web Chat** does not use an embeddings-only launch.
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

Select a different model and choose **Apply Model** to restart with it on the active Host and Port. Selection alone does not restart the server. Requests can be interrupted during the switch. Wait for **Ready**, then copy the advertised model ID again for your OpenAI-compatible client. For clients on another machine, use the [SSH forwarding instructions](../README.md#connect-an-agent-from-another-machine).

## Live Performance Metrics

llama-menu displays the latest performance data from the selected listener:

The readout groups measurements by listener. An independently started `llama-server` is labeled **read-only**.

- Chat shows generation and input rates in `tok/s`, and generated and input totals in tokens. For example, `Generated: 1 token · Input: 36 tokens` is a count, not a rate.
- **Backend Decode Calls** (`llamacpp:n_decode_total`) counts backend decode calls, not API requests.
- Owned embeddings show reported input, decode and slot measurements. Unreported fields are omitted, including generation and completed-request rows. A reported input total appears even without a throughput reading. A legacy zero input total does not establish input accounting; zero throughput is shown when the same fresh sample reports positive input tokens.
- Processing and queue gauges describe activity now, including reported zeros. Inspection labels the embeddings gauges `Processing now` and `Queued now`.

The app polls health and telemetry every five seconds (more often while starting). For owned servers, **ready** also requires a role probe on the current listener. External detection remains read-only: its health label reports `/health`, not proof of chat or embedding inference. An occupied or unknown endpoint alone is not evidence of another `llama-server`. For PID, listener, and diagnostic details, open **Settings & Inspection**.

If the app has no managed server, it samples one verified numeric loopback listener, including a wildcard that covers loopback. It does not sample process-only or unverified endpoints, or choose between multiple eligible or overlapping listeners. An independently started `llama-server` bound only to a non-loopback address can still show **No verified loopback listener**. It remains read-only and intentionally unsampled, even if another machine can reach it.

External telemetry uses anonymous, read-only GETs without redirects. The menu can show a single printable ID from the current public `/v1/models` response and any public measurements even if readiness or another route is unavailable. Long IDs are shortened with an ellipsis in the menu, not when copied. A gateway's authenticated startup snapshot is used only for its copy action, not for the live readout. Copy still requires a ready listener and rechecks its identity. If `/metrics` is disabled or missing, add `--metrics` the next time you launch the server manually. If it requires authentication, `--metrics` is not a substitute for credentials, and the menu does not reuse a key.

Checks don't overlap. Missing measurements are not zero. An unrelated Prometheus response doesn't supply llama.cpp measurements. Stale numbers are hidden. After a counter reset, new supported totals appear immediately and rates resume with the next valid sample. Process-only outside observations show identity, not CPU, memory, uptime, or estimated token counts.

## Menu Bar App Usage

### Settings & Inspection

Click the menu bar icon to open the dropdown. Both views put **Start Server**, **Stop Server**, **Open Web Chat**, and **Quit** in that order on the first row. In **Chat + Embeddings**, the first two are **Start Pair** and **Stop Pair**. Model files are rescanned automatically while either view is open, and listener health and metrics also update in place. Only **Open Web Chat** opens your browser. Use Up/Down to select a model, then Tab to an enabled action and press Space. **Restart Server** stays visible below the model list even when unavailable. Click away, click the icon again, or press Escape to dismiss the dropdown. **Quit** exits the app and stops its managed server.

Choose **Settings…** beside **Restart Server** and **Unload Model** (or beside the API copy actions in paired mode) to close the dropdown and open **Settings & Inspection**. Host and Port each have **Edit** and **Reset** buttons, with model tuning directly below them. Memory, priority, flash attention, speculative decoding, sampling, Custom Flags and Reset to Defaults are under **More Settings**.

### Model Tuning and Settings
- **Context Size** — pick 4K, 8K, 16K (default), 32K, 64K, 128K
- **KV Cache** — pick F16, Q8_0 (default), Q4_0, Q4_1, Q5_0, Q5_1, IQ4_NL
- **Batch Size** — pick 512, 1024, 2048 (default), or 4096 for the selected model.
- **Parallel Slots** — keep **Automatic (native)** for llama-server defaults, or save an explicit 1, 2, or 4 slots for the selected model. Total context is shared across active slots.
- **Workload Presets** — save a complete tuning snapshot per selected model (Single Request or Concurrent Requests), then override Context/KV/Batch/Parallel individually. **Revert Model Tuning to Fallback** removes only the selected model profile.
- Model tuning edits are **save-only**. They never stop/restart the server, change endpoint/auth/tools/exposure/custom flags, or mutate the running child. They apply on the next explicit generated **Start Server**, **Apply Model**, or **Restart Server**.
- The highlighted row is the tuning target in both views, even on an occupied port. The checkmark identifies the ready managed model. Clicks, arrows and Return in the list never launch. Custom Flags supply their own model and disable generated tuning until cleared.
- **Memory Lock** — toggle --mlock on/off (OFF by default)
- **High Priority** — toggle --prio 2 on/off (OFF by default)
- **Flash Attention** — toggle -fa on/off (ON by default)

### Speculative Decoding (in More Settings)
- Enable/disable toggle
- Pick draft model from available files in `~/.models/`
- Requires a small draft model (e.g., Qwen3.5-0.8B)

### Sampling Presets (in More Settings)

**Standard** passes no sampling flags; llama-server chooses the values. Other presets pass these flags on generated GUI chat launches:

| Preset | `--temp` | `--top-p` | `--top-k` | `--min-p` | `--repeat-penalty` |
|--------|----------|-----------|-----------|-----------|--------------------|
| Reasoning | 1.0 | 1.0 | 0 | 0.0 | 1.0 |
| Creative | 0.8 | 0.95 | 40 | 0.02 | 1.15 |
| Structured | 0.3 | 0.7 | 20 | 0.1 | 1.0 |

**Creative** also sets `--dry-multiplier 0.80`, `--dry-base 1.75`, `--dry-allowed-length 2`, `--xtc-probability 0.50`, and `--xtc-threshold 0.10`.

### Server Host and Server Port

1. In **Settings & Inspection**, choose **Edit** next to **Server Host**. Keep `127.0.0.1` for local-only access, or enter one IP assigned to an active interface on this Mac. Enter IPv6 without brackets. DNS names, wildcards, multicast, broadcast, mapped IPv4 and scoped or link-local IPv6 are not accepted.
2. Choose **Edit** next to **Server Port** and enter an unused TCP port (`1`–`65535`, ASCII digits). The default is `11434`. Each row has its own **Reset** button; **More Settings → Reset to Defaults** clears both.

Saving leaves the running server and copy address unchanged. Select a model and use **Start Server** if stopped, **Apply Model** to switch models without changing the running endpoint, or **Restart Server** to load the selected model and apply saved Host and Port. If the preflight finds that the address is unavailable or its port is occupied (including by a wildcard listener), the app refuses before stopping the current server. The alert tells you where to choose an assigned Host or a free Port. The app rechecks after a managed child exits and never stops an outside listener. After resolving a conflict, retry directly; no refresh is required.

**Binding is not authentication; HTTP is not TLS.** Only use a non-loopback address on a network you trust and restrict access separately. Selecting a Host doesn't configure Tailscale, HTTPS, or access policy.

A remote caller using a menu-owned server's exact non-loopback bind does not change its ownership. It still appears as **This app** and uses the same metrics display and server-reported counters as a managed loopback bind. The counters describe work on the server, not where callers connect from.

Once the server is ready, choose **Copy API Endpoint (/v1)** and **Copy Advertised Model ID**. The default base URL is `http://127.0.0.1:11434/v1`; IPv6 URLs put the address in brackets. See the [local API examples](../README.md#chat-and-embeddings-api), or use [SSH forwarding](../README.md#connect-an-agent-from-another-machine) for a client on another machine. If upgrading from the draft GUI Tailnet feature, see the [migration caution](tailnet.md).

### Server Control
- **Start Server** — loads the selected model and starts serving
- **Stop Server** — asks this app’s server to exit
- **Restart Server** — loads the selected model and applies pending Host and Port settings
- **Apply Model** — switches to a different model while keeping the active Host and Port
- **Unload Model** — stops server, frees model RAM

### Other
- **Open Web Chat** — opens the app-owned server address, or the configured address if stopped
- **Copy API Endpoint (/v1)** — copies the verified listener's active HTTP URL, or HTTPS when one active, verified CLI gateway matches the selected read-only listener. The URL contains no credentials, query, or fragment. If the gateway changes, an already offered HTTPS copy action won't silently fall back to loopback. Wait for the readout to update before trying again.
- **Copy Advertised Model ID** — copies one eligible ID from `/v1/models` exactly as advertised, not a filename or a configured default. Missing, failed, stale, or multi-model responses disable the action. For a published gateway this uses a bounded startup snapshot, which may be absent even when the gateway works.
- **Retry Chat Check** / **Retry Embeddings Check** — appears only after a transient failure of the corresponding owned server's role check; does not restart any server or open a browser

## Server Flags Explained

### Generated Flags

Generated launches request GPU offload with `-ngl 99`, set `--threads 8`, enable `/metrics`, and set llama-server’s request-based idle sleep to 180 seconds. Generated GUI chat launches use the selected [model tuning](#model-tuning-and-settings) for context, batch size, KV cache and parallel slots. Total context is shared across slots; **Automatic (native)** omits `--parallel`.

Chat also uses `--jinja` for chat templates and client-side function calling, not built-in server tools. The GUI’s Flash Attention toggle adds `-fa auto`, letting llama-server choose. Memory Lock (`--mlock`) requests that model memory stay resident; High Priority (`--prio 2`) requests a higher scheduling priority.

### Advanced Flags (in Custom Flags)

**More Settings → Custom Flags** is for **Single Server** without managed backend authentication. The editor starts with generated arguments, but the submitted list **replaces** them: keep exactly one local GGUF path (`-m` or `--model`), quote paths with spaces, and retain any flags you need, including `--metrics`, role-specific flags, and [sampling flags](#sampling-presets-in-more-settings). Role selection chooses the readiness check; it does not add flags.

Omit `--host` or `--port` to use the corresponding environment override or saved setting. See [launch paths and overrides](#launch-paths-and-overrides) for restrictions. Use **Clear Custom Flags** to return to generated arguments on the next launch.

## Legacy wired-memory tool

[`scripts/setup-wired-memory.sh`](../scripts/setup-wired-memory.sh) is a standalone legacy administrator tool, not a build, install or launch prerequisite. It uses `sudo` to set the system-wide GPU wired-memory ceiling to roughly 70% of RAM (not a reservation) and installs a LaunchDaemon to persist it. Do not run it for routine setup or tests.

## Bash Scripts

The examples in this section use installed CLI commands. After a checkout build, use `./llama` and `./models` from the source root instead; they find `.build/llama-launch`.

### `models` — Model Management (no registry needed)

`serve` and `delete` accept HF repo IDs, partial names, or exact filenames. `download` takes an HF repo ID.

```bash
models list                                    # Show all .gguf files in the model directory
models download unsloth/Qwen3.5-9B-GGUF       # Download a GGUF (prefers Q4_K_M)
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
llama restart            # Restart the CLI-owned server with the default model (add spec for a draft)
llama status             # Check health and CLI child details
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

See the [optional tailnet gateway guide](tailnet.md) for CLI-only HTTPS forwarding.

## Explicit installation

[`bash setup.sh`](../setup.sh) is separate from the no-install build. It builds both Swift executables for macOS 14+, may install llama.cpp via [Homebrew](https://brew.sh) if no server is found, and installs the new app to `/Applications/llama-menu.app` and `llama`, `models`, and their sibling `llama-launch` to `/usr/local/bin`. The installed CLI does not need Swift build tools. The tracked bundle at `resources/llama-menu.app` is a template, not a runnable app. `build.sh` renders the same 🤖 used in the menu with macOS’s built-in emoji font and seals the generated icon inside the signed app; no icon assets or fonts are bundled in the source.

Setup, the rebuilt app and both wrappers leave any existing legacy launch agent untouched. If you loaded the old server agent, arrange its removal separately and verify that its listener has stopped before reusing the port. Do not load a saved copy of the agent as part of setup.

## Checks

```bash
bash tests/check.sh              # temporary build, core, HTTP, menu and shell regressions
bash tests/check.sh --offline    # trusted builds, then sandboxed offline fixtures
```

Set `TMPDIR` to a physical, existing scratch parent before running checks. The normal suite uses ephemeral loopback sockets. For socket-free checks, `bash tests/check.sh --offline` (equivalently `bash tests/tailnet.sh --check`) builds both release binaries and the integration helpers without running socket fixtures, Tailscale, Caddy, a real llama-server, or Keychain operations.

All `tests/tailnet.sh` modes finish trusted builds outside the fixture sandbox in a clean environment with a private scratch home. The build watchdog allows 360 seconds for `--check`, 300 seconds for `--bundle-rebuild` (both builds and icon rendering together), and 180 seconds otherwise. After a successful build, a separate watchdog allows 120 seconds for `--check` and 90 seconds otherwise. Both phases apply the same resource limits. A timeout kills the phase’s process group and exits with status 124.

Test binaries, wrapper checks and rejected build paths run only inside [the tailnet sandbox](../tests/tailnet.sb). It denies network access, restricts Mach lookups and signals, blocks host home data outside the checkout and scratch, and confines file writes to scratch. The `--menu-endpoint` fixture injects address availability and socket observations; it doesn't establish live binding or reachability.

`bash tests/discovery.sh --menu-only` runs the headless AppKit fixtures with an authenticated GUI launch and a separate read-only CLI launch. They use fake loopback servers, an injected test key, isolated preferences and a recording copy sink, not a live model, Keychain or the system clipboard. `bash tests/discovery.sh --owned-direct <assigned-IPv4>` requires an explicit IPv4 assigned to this Mac. It exercises the attached dropdown and explicit settings window with exact-bound fixtures on loopback and that IPv4. It uses programmatic AppKit actions and responder events, including a simulated event-tracking run-loop mode. Both fixtures are local; they do not post desktop input, open a browser, or demonstrate traffic from a second Mac.

`bash tests/discovery.sh` also runs focused local fixtures. For example, run it with `--wrong-role`, `--profile`, or `--profile-ui` for single-server role verification, two-child ownership and collisions (including explicit role-check retries after HTTP 503s), or settings and copy behavior. The settings fixture checks exact default launch arguments and copies with socket-free children and injected listener/probe results. It then uses real loopback sockets on dynamically assigned override ports to check authenticated readiness, copies and metrics. It does not bind or connect to the default ports. `bash tests/auth-launch.sh` checks that a loading local child survives the CLI startup wait and that explicit status verifies and caches its role on the same listener, alongside authenticated launch refusals.

`bash tests/discovery.sh --lifecycle-ui` checks the order, uniqueness and visibility of AppKit actions at 490 pt in the dropdown and Settings, in Single Server and Chat + Embeddings. It uses loopback fixture children to check explicit model selection and lifecycle actions, save-only tuning, an unassigned saved host (simulated), busy-port refusal and direct retry, role-check retry without restart, timer-driven refresh without extra inference probes, and confirmed replacement of a pair with a single server.

`bash tests/discovery.sh --server-memory` exercises the dropdown with owned loopback fixtures and controlled memory readings. It checks that Warning advice is visible without scrolling and clears at Normal with swap unchanged, in the same open dropdown for both one and two servers. It does not induce memory pressure or assume the host's swap usage. The full discovery suite also runs it.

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

Click the status icon and verify the dropdown is attached to the icon and no settings window opens. Verify that **Start Server**, **Stop Server**, **Open Web Chat**, and **Quit** are the first row of actions. Tab through the controls, and verify that clicking away, clicking the status icon again, and pressing Escape each dismiss the dropdown without reopening it. Then choose **Settings…** beside **Restart Server** and **Unload Model**. Verify that **Server Host** is `127.0.0.1`, **Server Port** is `11434` (overridden to `49181` for the next launch), and no server is running. Open **More Settings** and edit Host and Port in succession. Check that invalid Host input can be corrected without losing the window, valid edits persist, **Close** and Escape dismiss settings, and **Quit** exits. The fixtures and bundle signature do not establish logged-in pointer/menu interaction or network reachability.

### Pull request CI

Target `dev` for topic PRs. Use a Conventional Commits title such as `docs(ci): explain the PR gate`. Only this repository’s `dev` branch can open a promotion PR to `main`.

Fill in `Ticket:`, `Tests:`, `UI before:`, `UI after:`, and `Rollback:` in the [PR template](../.github/pull_request_template.md) exactly once each, with each value on the same line as its label. Link before and after evidence for UI changes; otherwise use `N/A` for both UI fields.

The [macOS CI workflow](../.github/workflows/ci.yml) runs only for pull requests targeting `dev` or `main`, including docs-only changes and PR edits. A newer run for the same PR cancels stale runs. **PR gate** is the stable rollup: it runs after **Core checks**, **Rendered checks**, and **PR policy**, and passes only if all three succeeded. It is advisory until the owner enables branch rules.

To dry-run either macOS job independently from the checkout root with Xcode or Command Line Tools already available:

```bash
bash .github/ci.sh core
bash .github/ci.sh rendered
```

Each run exports `HEAD` to fresh scratch under the physical checkout path and removes it on exit. The export excludes staged, unstaged and untracked changes; use the underlying build and fixture commands below to test pending changes. The runner uses a scratch home, empty models directory and `TMPDIR`. [Main push CI](../.github/workflows/main-push.yml) runs the same two macOS jobs and adds the offline release tests; this separate push workflow supplies provenance for the [manual release dry run](release.md).

- **Core checks** builds from scratch, verifies the assembled app with `codesign --verify --deep --strict`, checks nonzero `./llama tailnet` usage and `./models list` in a network-denying sandbox, then runs `bash tests/check.sh --offline`.
- **Rendered checks** runs five separate sandboxed discovery invocations: `--selection-ui` for dropdown selection, `--lifecycle-ui` for save-only selection, rendered Start/Stop/Restart, busy-port recovery and timer refresh, `--host-port` for applying a saved bind only on restart, `--profile` for stopping both children or the remaining child, and `--profile-ui` with `LLAMA_MENU_REFRESH_TRACE=1` for timer polling through to visible telemetry.
- **PR policy** runs `python3 -B tests/test_pr_policy.py` (offline, standard library only), then validates the current PR event file. It checks the title, body fields, and source of promotions to `main`; it never runs commands from the PR body.

The hosted `macos-15` runner must support AppKit window creation and layout; failures aren't skipped. These fixtures dispatch actions programmatically with synthetic children on loopback, not through a signed-in desktop with real pointer input. CI does not install or open the packaged app, run real inference, use live settings or services, or establish notarization, Gatekeeper acceptance, or remote reachability.

### llama.cpp response assumptions

- `GET /health`: HTTP 200 with `{"status":"ok"}` means the backend reports healthy; 503 means loading. Owned role readiness also validates `POST /v1/chat/completions` (one non-streaming token) or `POST /v1/embeddings` (one short input and one finite numeric vector).
- `GET /metrics`: Prometheus text, one sample per series. Rates are `llamacpp:predicted_tokens_seconds` and `llamacpp:prompt_tokens_seconds`. Totals are `llamacpp:tokens_predicted_total`, `llamacpp:prompt_tokens_total` and `llamacpp:n_decode_total`. Slot activity is `llamacpp:requests_processing` and `llamacpp:requests_deferred`. Whole values can use decimal or exponent notation. Unrecognized or invalid fields don't replace other valid measurements.
- `GET /v1/models`: `data[].id` is read verbatim. The menu uses `/props` for authenticated readiness and does not poll or enable `/slots`.
- HTTP 401/403 indicate authentication problems; 404/405/501 indicate unsupported routes. For metrics and slots, an explicit `not_supported_error` or “This server does not support … endpoint” error also means disabled, not a generic server failure.

See [MAINTENANCE.md](../MAINTENANCE.md) for the handoff and check history.

## Troubleshooting

### Model won't load / Metal allocation failures
Check that the GGUF fits in available memory. Try a smaller model or context and unload other models first.

### Model loading stalls
If your llama-server build supports `--no-mmap`, try it in local, unauthenticated **Single Server** mode. In [Custom Flags](#advanced-flags-in-custom-flags), append it to the full argument list rather than entering it alone, then choose **Start**. If it does not help, clear Custom Flags and restart to restore generated settings.

### Server is slow
Check GPU activity in Activity Monitor. If you use Custom Flags, check whether you kept the GPU offload option from the generated arguments.

### Out of memory
Try a smaller context or model, a lower-precision KV cache, or **Unload Model** when the server isn’t needed.

### Metrics not showing
- If `/metrics` is disabled or missing, include `--metrics` on your next manual launch (the app’s generated launches already include it). This does not fix an authentication error.
- In local mode, check the running endpoint's `/metrics` route (default: `curl http://127.0.0.1:11434/metrics`). In authenticated mode, an unauthenticated metrics request is expected to be refused.

## References

- [Tuning llama.cpp on Apple Silicon: 7 Flags That Matter](https://medium.com/@michael.hannecke/tuning-llama-cpp-on-apple-silicon-843f37a6c3dc)
- [llama.cpp Apple Silicon docs](https://github.com/ggml-org/llama.cpp/blob/master/docs/build.md#metal)
- [llama-swap](https://github.com/mostlygeek/llama-swap) — seamless model switching inspiration
- [Google Gemma 4 docs](https://ai.google.dev/gemma/docs/core)
- [Qwen3.5 docs](https://qwen.readthedocs.io/)
