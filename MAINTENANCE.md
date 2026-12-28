# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-27 — Compact role readout and opt-in refresh diagnostic

- The dropdown groups ready, starting and stopped roles with their endpoint, model and available measurements. **Backend Decode Calls** is not a request count. Missing measurements are omitted; real zeros, stale/authentication warnings, and actionable errors remain. The detailed readouts and refresh policy are unchanged.
- `LLAMA_MENU_REFRESH_TRACE=1` at launch writes allowlisted JSONL to stderr for one window: at most 60 seconds from the first successful dropdown show or 256 events. Closing and reopening does not reset it. It follows a poll through inventory/selection, authentication/role checks, metrics scrape, sample application, and the decode row’s layout and viewport. It does not prove compositor presentation or change refresh behavior.
- A poll already in progress at first show may be untraced; an initial viewport or skip event can therefore lack a poll ID. Clearing a managed observation on stop or replacement also clears its viewport poll ID; a reopened stopped row does not inherit the last live scrape. A missing scrape field means that no valid numeric value was parsed for that field, whether absent or invalid. The trace never records raw metric text or launch-error text.
- Fixture REDs: `bash tests/discovery.sh --profile-ui` failed on the required compact Chat line at 490 pt; with the compact change but no trace, `LLAMA_MENU_REFRESH_TRACE=1 bash tests/discovery.sh --profile-ui` failed on missing JSONL after the AppKit assertions passed. Neither RED reproduces the owner-only stall, which remains unclassified.
- A multiline filename in a genuine fixture launch error could forge the decode trace with a scratch-only text-scanning mutation (RED). The tagged telemetry rows reject the forgery, preserve the visible Embeddings value, and report the missing Chat row as absent. During two stock ticks, the profile UI fixture checks the entire request delta per managed listener with tracing off/on: two public health checks, six auth-control requests, two metrics scrapes and two model reads, with no role probes or other requests.
- GREEN (exit 0): `bash tests/discovery.sh --profile-ui` with trace unset, `1`, and `01`; discovery `--profile` and `--wrong-role`; `bash tests/auth-launch.sh`; `bash tests/tailnet.sh --menu-endpoint`; `bash tests/check.sh --offline`. The profile fixture recorded two distinct automatic decode changes in one open view and the same request counts with tracing off/on. The time window and event cap were tested with a fake clock. No live models, owner session, real credentials, remote test or assigned-IPv4 check.

## 2026-12-27 — Embeddings decode/input telemetry semantics

- Owned embeddings now use one role-specific telemetry layout in the compact dropdown, **Settings & Inspection**, and **Advanced Settings → 📊 Metrics**: `Generation: n/a`, `Input throughput`, `Input tokens`, `Backend decode calls` (from `llamacpp:n_decode_total`), `Completed requests: not reported`, plus `Processing now` and `Queued now`.
- Legacy all-zero embeddings prompt fields are no longer rendered as measured zero activity before any positive input evidence. Missing/stale/disabled/reset states keep their own labels, rates are suppressed on reset, and genuine `Input throughput: 0 tok/s` is still shown when the same fresh sample reports positive cumulative input tokens.
- `tests/MenuObservability.swift` now replays copied raw captures from b8500 `before.prom` and `after.prom` plus b13735 `metrics-3`, keeps the compact dropdown open, and checks glyph-bounds visibility for `Embeddings · Backend decode calls` and `Embeddings · Input tokens` inside the default viewport across successive periodic samples.
- Single-role embeddings fixtures now inject nonzero generation counters/rates and still require generation suppression (`Generation: n/a`, no `Gen`/`Generated` rows or tok/s badge).
- RED: `bash tests/discovery.sh --profile-ui` (with `TMPDIR` set to a physical scratch parent) exited 1 with `settings did not expose both live roles and verified actions`, showing the previous embeddings rows (`Gen`, `Prompt`, `Generated`, `Prompt total`, `Decodes`).
- GREEN: `bash tests/discovery.sh --profile-ui`, `--wrong-role`, `--profile`, and `bash tests/check.sh --offline` (same physical `TMPDIR`) all exited 0.
- Paired viewport re-review (`--profile-ui`): RED (1) clipped `Prompt total`; GREEN (0) kept all seven Chat rows and the three Embeddings highlights visible without scrolling across the initial b8500 sample and both periodic updates, and verified profile resizing on reuse.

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
