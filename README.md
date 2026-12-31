# llama-menu

A native macOS menu bar app for running your own GGUF models with llama.cpp. Chat in a browser, connect an OpenAI-compatible coding agent, or serve embeddings. You choose when to start and stop inference; there's no background service to install.

- Browse local models and tune context, cache, batch size, and parallel slots per model.
- Run one model or serve chat and embeddings on separate endpoints.
- See readiness, token rates, and memory readings in the menu bar dropdown.

## Requirements

- **macOS 14 or later on Apple Silicon (arm64)**.
- **Xcode or Command Line Tools** with `xcrun swiftc` for a source build.
- A compatible **`llama-server`** on the app's `PATH`, in `/opt/homebrew/bin` or `/usr/local/bin`, or set via `LLAMA_SERVER_BIN` in the app's environment. Homebrew is optional.
- A **`.gguf` model** that fits your Mac's available storage and memory. Start with a small chat model from the [model guide](docs/MODELS.md).

## Build and open without installing

1. Create the model folder with `mkdir -p "$HOME/.models"` in Terminal. In Finder, press `Shift-Command-G`, enter `~/.models`, and copy your downloaded `.gguf` directly into that folder, not a subfolder. If the app uses `LLAMA_MODELS_DIR`, put the file there instead.
2. Quit any older copy of llama-menu. From the root of an authorized checkout or extracted **source archive**, build, verify, and open the app:

   ```bash
   bash build.sh &&
     /usr/bin/codesign --verify --deep --strict "$(pwd -P)/.build/llama-menu.app" &&
     /usr/bin/open "$(pwd -P)/.build/llama-menu.app"
   ```

   This produces `.build/llama-menu.app` and `.build/llama-launch` without installing anything or editing the asset template. [`setup.sh`](setup.sh) is for [explicit installation](docs/guide.md#explicit-installation), not required here.

3. Click the **llama-menu icon in the macOS menu bar**. Keep the default **Single Server** profile and loopback address (`127.0.0.1`). Select your chat model, then click **Start Server**. Selecting a model doesn't launch it or replace a running one.
4. Wait for **Ready**, choose **Open Web Chat**, and send “Say hello in one sentence.” Or get your first reply from the API below.

## Chat and embeddings API

These examples use your own verified `127.0.0.1` listener with backend authentication off. If you changed a port, substitute the port from that role's copied endpoint. With authentication on, use the hidden token prompt in the guide's [authorized remote smoke test over existing SSH](docs/guide.md#authorized-remote-smoke-test-over-existing-ssh), not a token on the command line.

### Chat

Once Chat shows **Ready**, use **Copy API Endpoint (/v1)** to confirm the port and **Copy Advertised Model ID** to get the ID. Replace `CHAT_ID` inside the JSON quotes with the exact advertised ID. JSON-escape special characters (`\"` for a quote, `\\` for a backslash); use `\u0027` for an apostrophe so it doesn't break the shell's single quotes.

```bash
/usr/bin/curl -q --noproxy '*' --fail-with-body \
  --json '{"model":"CHAT_ID","messages":[{"role":"user","content":"Say hello in one sentence."}],"max_tokens":32}' \
  http://127.0.0.1:11434/v1/chat/completions
```

Look for `choices[0].message` in the response.

### Embeddings

To serve both roles, put an embedding GGUF (such as Nomic Embed Text v1.5) alongside your chat model. In **Settings…**, choose **Server Profile → Chat + Embeddings**, set **Chat Model** and **Embeddings Model**, and click **Start Pair**. Both models need to fit in memory together. Once Embeddings shows **Ready**, use **Copy Embeddings Endpoint (/v1)** to confirm the port and **Copy Embeddings Model ID** to get the ID. For embeddings only, choose **Single Server** with **Server Role → Embeddings**, start the embedding model, and use the live copy actions for the primary port and model ID. See the [pair setup guide](docs/guide.md#chat--embeddings-setup) for details. Replace `EMBED_ID` with the JSON-escaped advertised embeddings ID, using the same escaping as for chat.

```bash
/usr/bin/curl -q --noproxy '*' --fail-with-body \
  --json '{"model":"EMBED_ID","input":"A sample sentence."}' \
  http://127.0.0.1:8081/v1/embeddings
```

Look for a nonempty `data[0].embedding` vector in the response.

## Connect an agent from another machine

Keep **Server Host** at `127.0.0.1` on the Mac. From an authorized client, use an existing SSH account and verify the Mac's SSH host key. Keep this tunnel open while the agent is connected:

```bash
ssh -N -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:11434:127.0.0.1:11434 \
  -L 127.0.0.1:8081:127.0.0.1:8081 \
  MAC_USER@MAC_SSH_HOST
```

Replace `MAC_USER@MAC_SSH_HOST` with your SSH login and host. Omit the `8081` line if you only need chat. If a server uses a different port, put the live port on the right of its `-L` mapping. If the client port on the left is in use, choose a free one. In your agent's OpenAI-compatible provider settings, use the **client-side** loopback base URL ending in `/v1` and the exact advertised model ID for that role. After changing models, wait for **Ready** and copy the new ID.

SSH authenticates access to the tunnel and encrypts traffic between machines; it doesn't authenticate local processes that can reach either loopback listener. For an additional check on protected API routes, use the [Keychain-backed opt-in](docs/guide.md#native-backend-authentication) and store the Bearer token in your client's credential store. Keep tokens out of URLs, logs, and shell history. Binding to a network address isn't authentication, and HTTP isn't TLS. Don't expose a raw listener or send credentials over remote plaintext HTTP. Close the tunnel when finished.

## Controls and metrics

- **Settings…** opens **Settings & Inspection**. Choose a model to tune it; saved settings don't change a running server. **Apply Model** switches the model on the active Host and Port. **Restart Server** loads the selected model and applies saved Host and Port settings. Either can briefly interrupt requests.
- **Stop Server** and **Unload Model** stop the app-owned server. **Quit** also stops the app's servers. In paired mode, **Stop Pair** stops both; use the role-specific controls to stop just one. Outside servers are read-only.
- Chat **Generation** and **Input** rates are in tokens per second; **Generated** and input token totals are counts. **Backend Decode Calls** count backend work, not API requests. Embeddings show reported input, decode, and slot activity rather than chat generation.
- **RAM** is resident memory for the app-owned server process; **Swap** and **Pressure** describe the whole Mac. Missing or stale metrics aren't zero. See [live metrics](docs/guide.md#live-performance-metrics) for details.

## Memory Protection (off by default)

This optional **More Settings** toggle is separate from **Memory Lock**. When on, Critical or unreadable pressure blocks a launch or replacement. **Start Pair** waits for Chat to be ready before checking pressure again for Embeddings. A refused launch can't restore a server already stopped. After a Critical block or cancellation, wait for five uninterrupted seconds of Normal readings, then start manually; nothing retries automatically.

Under sustained Critical pressure, the app may try one graceful stop of the newest verified app-owned load. It must confirm exclusive ownership, a loading response, and no queued or processing requests through unauthenticated metrics. If metrics are missing or require a key, it leaves the process alone. It never targets ready, serving, or outside servers, or forces termination after a timeout. RAM and swap alone never trigger a stop. Protection is best effort, not a substitute for choosing models that fit.

## Common errors

- **No model or `llama-server` not found:** Check that the `.gguf` is directly in the model directory and the server binary is executable and visible to the app. The model list rescans while the dropdown or Settings is open.
- **Port occupied or host unavailable:** In **Settings…**, keep **Server Host** on `127.0.0.1` and choose a free port, or correct an override. The app won't stop an outside listener. Retry, then copy the verified endpoint again.
- **Model won't load or the Mac is under pressure:** Try a smaller GGUF or reduce **Context Size**. Stop an unneeded server before starting another. For an app-owned launch, see **More Settings → Server Log…**.
- **No reply, wrong role, or HTTP 401/403:** Wait for **Ready**, check the role, and recopy both the URL and model ID. If offered, **Retry Chat Check** or **Retry Embeddings Check** reruns verification without restarting. For authentication errors, check the client's Bearer token and the [Keychain setup](docs/guide.md#native-backend-authentication); a healthy `/health` response alone doesn't verify authentication.
- **No metrics:** Generated launches enable metrics. A manually launched server may not expose `/metrics` or may require authentication. See [troubleshooting](docs/guide.md#troubleshooting).

## Open a private app ZIP

A private **app ZIP** contains a built, ad hoc signed `llama-menu.app` at its root; unlike a source archive, it doesn't need a build. Use only the ZIP from a trusted handoff. Compare `/usr/bin/shasum -a 256 /absolute/path/to/llama-menu-signed.zip` with the SHA-256 supplied through a trusted channel. Stop if they differ.

After the digest matches, quit any older copy of llama-menu, substitute the verified ZIP's absolute path, and run:

```bash
(
  set -e
  zip='/absolute/path/to/llama-menu-signed.zip'
  dest=$(mktemp -d "$HOME/Downloads/llama-menu-open.XXXXXXXX")
  /usr/bin/ditto -x -k "$zip" "$dest"
  /usr/bin/codesign --verify --deep --strict "$dest/llama-menu.app"
  /usr/bin/open "$dest/llama-menu.app"
)
```

Strict verification checks bundle integrity; an ad hoc signature doesn't establish publisher identity or notarization. If macOS denies the launch, stop. Don't remove quarantine, disable Gatekeeper, or bypass the refusal. The [source quickstart](#build-and-open-without-installing) is an alternative to using the ZIP, not a Gatekeeper bypass. Bundle verification is not graphical launch acceptance.

## Checkout CLI

After building, `./llama tailnet` with no subcommand prints usage and exits nonzero without querying Tailscale or starting exposure. The example below isolates model files and CLI state from your real home. `./models list` still dispatches `list-status` and can check a local listener's status.

```bash
(
  set -e
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/llama-menu-list.XXXXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  mkdir "$scratch/models"
  HOME="$scratch" LLAMA_MODELS_DIR="$scratch/models" ./models list
)
```

See the [CLI guide](docs/guide.md#bash-scripts) for commands and ownership rules.

## Repository map

- [`build.sh`](build.sh) builds the app and `llama-launch`. [`llama`](llama) and [`models`](models) are the shell entrypoints to the CLI; [`setup.sh`](setup.sh) is for explicit installation.
- [`Sources/Menu`](Sources/Menu) provides the Cocoa app, and [`Sources/CLI`](Sources/CLI) provides `llama-launch`. Both compile the same shared components: [Launch](Sources/Shared/Launch) for launch configuration and child ownership, [Discovery](Sources/Shared/Discovery) for probes and listener inventory, and [Tailnet](Sources/Shared/Tailnet) for tailnet status and gateway publication.
- [`tests/check.sh`](tests/check.sh) is the main check entrypoint. Shell entrypoints and Python runners stay in [`tests/`](tests/), with Swift checks under [Menu](tests/Menu), [CLI](tests/CLI), and [Shared](tests/Shared), and the test listener and sample metrics under [fixtures](tests/fixtures).

## More information

- [Guide](docs/guide.md): launch options, authentication, tailnet, metrics, checks, troubleshooting, and references
- [Models](docs/MODELS.md): GGUF examples and historical measurements

Model switching was inspired by [llama-swap](docs/guide.md#references).

Licensed under the [MIT License](LICENSE). Copyright (c) 2026 Negative Space Holdings.
