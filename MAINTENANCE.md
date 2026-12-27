# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-27 — Independent Chat and Embeddings launches

- Individual Start and Restart check only the requested role’s model and listener. Configured ports must still differ, and a running sibling’s actual host and port are protected. **Start / Apply Pair** still checks both before replacing either.
- Sandbox RED: `bash tests/discovery.sh --profile` exited 1 with `Chat restart was blocked by the stopped Embeddings role's occupied saved port`. The fixture also covers missing sibling model files, retained PIDs and readiness, and live sibling endpoint conflicts.
- GREEN (independent Hermes rerun, exit 0): `bash tests/discovery.sh --profile` covered an occupied sibling port, missing sibling settings, and live sibling endpoint conflicts. `--profile-ui`, `--wrong-role`, `--owned-direct` on the assigned IPv4, and the full discovery suite also passed. No live validation ran.

## 2026-12-27 — Combined port controls and empty chat probe replies

- **Chat + Embeddings** exposes **Chat Port** (`11434`) and **Embeddings Port** (`8081`) with independent edits and resets. Existing explicit port preferences are reused; Single Server keeps **Server Port**.
- RED: `bash tests/discovery.sh --profile-ui` failed on the missing **Chat Port** label. The focused offline `ProbeTests` failed on a typed assistant response with an empty string. The one-token chat check now accepts that reply without accepting untyped content, wrong roles or payloads, or error envelopes.
- GREEN: `bash tests/discovery.sh --profile-ui`, `--profile`, `--wrong-role`, `bash tests/tailnet.sh --probe`, `--menu-endpoint`, `bash tests/auth-launch.sh`, and focused `LaunchCoreTests` passed.
- The default pair fixture checks actual spawned arguments and copy actions with no sockets on the default ports; listener and probe results are injected. The override fixture uses real dynamic loopback sockets with authenticated readiness, exact copies and metrics. No live model, unrelated `8081` listener, or logged-in visual check was used.

## 2026-12-27 — Nomic embeddings and two-server profile

- Generated GUI and CLI launches support explicit roles and Auto Nomic detection. Owned readiness proves the actual role once per verified listener; auth and live metrics remain separate. The opt-in pair uses independent children and ports, keeps saved intent separate from live copies, and uses native request-aware idle sleep.
- RED (exit 1): focused `LaunchCoreTests` returned chat argv for known Nomic fixtures; `bash tests/auth-launch.sh` showed false CLI readiness on an invalid chat body; `bash tests/discovery.sh --wrong-role` showed ready for a model that rejected generation; `--profile` reported `missing or disabled action: Start / Apply Pair`; `--profile-ui` reported `settings has no usable profile/role/model/embedding port controls`.
- GREEN (exit 0): focused `LaunchCoreTests`, `bash tests/auth-launch.sh`, `bash tests/shell-launch.sh`, all three focused discovery modes, and `bash tests/discovery.sh`. Fixtures observed equal ports, occupied and racing listeners without losing healthy chat, wrong-role errors, opposite-route refusals, independent readiness/restart/stop, exact copies, keyed metrics and stale/disabled status. `bash tests/discovery.sh --owned-direct 10.0.0.48` passed both exact local binds.
- `bash tests/check.sh --offline`, `bash tests/tailnet.sh --menu-endpoint`, and `bash tests/tailnet.sh --bundle-rebuild` exited 0 using physical scratch. The signed-bundle check was a scratch rebuild, not a release artifact. No live models, native idle timing, real Keychain, logged-in desktop, ZIP transfer, Gatekeeper acceptance, remote smoke or Agent Harness changes.

## 2026-12-27 — t_187bc8e1 (attached status dropdown)

- The menu bar icon opens a transient dropdown. Refreshes, model launches and copies stay there with live metrics; Host/Port and tuning remain in the explicit **Settings & Inspection…** window.
- The dropdown shows **Started outside llama-menu · read-only** only for a detected separate `llama-server`. A generic port conflict or unknown endpoint gets a neutral status. A detected process without a verified loopback listener stays read-only and is not sampled. **Settings & Inspection** retains detailed diagnostics.
- Ownership regression RED: `bash tests/tailnet.sh --menu-endpoint` exited 1 on legacy external labels and false external telemetry for generic occupied/unknown endpoints. Coverage also checks stopped state, verified external telemetry, process-only and non-loopback observations, exit/stale clearance, and collision/copy protection.
- GREEN: `bash tests/discovery.sh --owned-direct 10.0.0.48` exited 0 on loopback and the assigned IPv4. It checks in-place metrics, keyboard focus/selection, refreshes, copies, dismissal, and that only the explicit settings action opens the inspection window. Both are local AppKit fixtures with a local anchor host and programmatic dispatch, not second-Mac traffic or a logged-in visual check. No desktop input, browser or live service was used.
- `bash tests/discovery.sh`, `bash tests/check.sh --offline`, `bash tests/tailnet.sh --menu-endpoint`, `bash tests/tailnet.sh --bundle-rebuild`, and `git diff --check` exited 0. `bash tests/discovery.sh --owned-direct` without the required IPv4 exited 2 with usage.

## 2026-12-26 — Primary status panel

- Clicking the status icon now opens one persistent **Settings & Inspection** panel. **Refresh Server** checks readiness and rescans models; **Refresh Chat** checks server readiness for the displayed URL without opening it. The separate **Open Web Chat** action is unchanged.
- Baseline `bash tests/discovery.sh --owned-direct 10.0.0.48` exited 1 on both addresses: `primary status button did not open a persistent panel (tracking NSMenu attached: true)`.
- GREEN (exit 0) on both exact binds: the same visible text view rendered periodic samples `3 → 9 → 17` on loopback and `1 → 9 → 17` on the assigned IPv4. Both refreshes, readiness changes, repeated model launches, the modal port edit, verified copies, stale/disabled states, and dismissal passed with native AppKit controls.
- `bash tests/discovery.sh`, `bash tests/check.sh --offline`, `bash tests/tailnet.sh --menu-endpoint`, and `bash tests/tailnet.sh --bundle-rebuild` all exited 0 using a physical scratch parent. AppKit actions and key events were programmatic; no logged-in pointer/menu, browser, or live-service smoke ran.
