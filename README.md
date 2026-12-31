# llama-menu

A native menu bar app for managing local llama.cpp servers on **macOS 14+ (arm64)**. Building requires Xcode or Command Line Tools (`xcrun swiftc`). To serve a model, you also need a compatible `llama-server` (on `PATH`, at a standard Homebrew path, or set via `LLAMA_SERVER_BIN`) and an existing `.gguf` in `~/.models/` or your configured `LLAMA_MODELS_DIR`.

## Build and open without installing

Quit any older copy of llama-menu before opening the new build. From the root of an authorized checkout or extracted **source archive**, run:

```bash
bash build.sh &&
  /usr/bin/codesign --verify --deep --strict "$(pwd -P)/.build/llama-menu.app" &&
  /usr/bin/open "$(pwd -P)/.build/llama-menu.app"
```

The build produces `.build/llama-menu.app` and `.build/llama-launch`. It doesn't install anything or edit the asset template. [`setup.sh`](setup.sh) is for [explicit installation](docs/guide.md#explicit-installation), not required here.

Click the **llama-menu icon in the macOS menu bar** to open its dropdown. The server doesn't start automatically. Select a model, then choose **Start Server**. Selection alone lets you tune it in **Settings & Inspection** without launching. Use **Apply Model** to switch models on the running endpoint, or **Restart Server** to load the selected model and apply saved Host/Port settings. **Stop Server** stops the app-owned process. Wait for **Ready**, then use **Copy API Endpoint (/v1)** and **Copy Advertised Model ID** for the verified live values.

## Memory Protection (off by default)

In **Settings & Inspection → More Settings**, toggle **Memory Protection**. This saved menu-app preference is separate from Memory Lock. Reset to Defaults turns it off. With protection off, pressure warnings are advisory and pair launches can run in parallel. In either mode, switching from Single Embeddings to a pair requires confirmed exit of that server before either new process starts.

When enabled, the app checks macOS memory pressure before replacing a server and again before launch. Critical or unreadable pressure blocks the operation. Start Pair waits for Chat to be Ready before checking again for Embeddings. A later refusal cannot restore a server already stopped. After a Critical block or cancellation, wait for five uninterrupted seconds of Normal readings, then start manually. Nothing retries automatically.

During startup, the app samples once per second. Three continuous seconds of Critical pressure plus a final check can trigger one graceful stop of the newest verified app-owned load. A gap over 1.5 seconds or a non-Critical reading resets the countdown. The app requires a matching process birth identity, an exclusive listener and an explicit loading response. Missing evidence, generic HTTP errors, Warning, resident RAM (RSS) and system swap alone never trigger a stop. Ready, serving and external servers are not targets. A timeout does not force termination. Manual controls remain available after the stop attempt.

The app checks `/metrics` without credentials for zero processing and queued requests, then confirms `/health` still says “Loading model” on the same listener. If startup metrics are unavailable, require a key, or conflict with loading, the app leaves the process alone. On those builds you may see only a warning during a load. Warning or unknown readings from a status refresh also interrupt both countdowns.

This is best effort: the Mac can stall before a check runs, and the server can change state between the final check and the stop request.

## Checkout CLI

After building, `./llama tailnet` with no subcommand prints usage and exits nonzero without querying Tailscale or starting exposure. The example below uses a fresh home and model directory to isolate files from your real models and CLI state. `./models list` still dispatches `list-status` and can check a local listener's status.

```bash
(
  set -e
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/llama-menu-list.XXXXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  mkdir "$scratch/models"
  HOME="$scratch" LLAMA_MODELS_DIR="$scratch/models" ./models list
)
```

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

## Repository map

- [`build.sh`](build.sh) builds the app and `llama-launch`. [`llama`](llama) and [`models`](models) are the shell entrypoints to the CLI; [`setup.sh`](setup.sh) is for explicit installation.
- [`Sources/Menu`](Sources/Menu) provides the Cocoa app, and [`Sources/CLI`](Sources/CLI) provides `llama-launch`. Both compile the same shared components: [Launch](Sources/Shared/Launch) for launch configuration and child ownership, [Discovery](Sources/Shared/Discovery) for probes and listener inventory, and [Tailnet](Sources/Shared/Tailnet) for tailnet status and gateway publication.
- [`tests/check.sh`](tests/check.sh) is the main check entrypoint. Shell entrypoints and Python runners stay in [`tests/`](tests/), with Swift checks under [Menu](tests/Menu), [CLI](tests/CLI), and [Shared](tests/Shared), and the test listener and sample metrics under [fixtures](tests/fixtures).

## More information

- [Guide](docs/guide.md): launch options, authentication, tailnet, metrics, checks, troubleshooting, and references
- [Models](docs/MODELS.md): GGUF examples and historical measurements

Public licensing is pending confirmation of the rights holder and terms; no public license grant is asserted.
