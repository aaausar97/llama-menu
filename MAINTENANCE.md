# Maintenance

Keep the newest five dated entries here. See the [README](README.md) for no-install use and the [guide](docs/guide.md#checks) for checks.

## 2026-12-30 — Shared sources and tests grouped by purpose

- Grouped shared Swift sources under Launch, Discovery, and Tailnet, and moved Swift checks and the test listener into purpose-specific folders. Updated compiler inputs and documented the layout in the README. Root commands, test shell entrypoints, and Python runners stayed in place.
- `bash -n` passed for all ten shell scripts. Local path checks passed, and all Swift files retained their exact bytes and modes. In physical scratch, `bash tests/check.sh --offline`, `bash tests/discovery.sh --lifecycle-ui`, and `LLAMA_MENU_REFRESH_TRACE=1 bash tests/discovery.sh --profile-ui` all exited 0; no live launch.

## 2026-12-29 — First-row server controls and contextual role retry

- The dropdown and Settings put **Start Server**, **Stop Server**, and **Open Web Chat** first; Chat + Embeddings uses **Start Pair** and **Stop Pair**. No general refresh button. Restart, Unload, Apply, role controls, and explicit model selection remain available. Settings fits the same 490 pt width used by the dropdown.
- Models are rescanned while either view is open. Health and telemetry keep polling without replaying role probes for the same listener. A transient failure offers a retry for the affected owned role only; it does not restart the server or repeat the sibling’s probe.
- Passed `bash tests/discovery.sh` with `--lifecycle-ui`, `--selection-ui`, `--profile-ui`, `--profile`, `--wrong-role`, `--server-memory`, and `--host-port`; `tests/Menu/MenuTests.swift` also passed via `run_menu_fixture` under `tests/tailnet.sb`. The rendered lifecycle fixture checks action order, uniqueness and clipping in both 490 pt views, selection without launch, exact child replacement, busy/freed ports, contextual retry, and timer-driven model/health/telemetry updates without extra inference probes.
- Checks used scratch preferences and synthetic fixture children. No packaged app, browser, logged-in pointer test, real inference, installation, or live service was used.

## 2026-12-29 — P0: Explicit lifecycle controls and retryable bind conflicts

- Model and profile selection and tuning edits are save-only. **Apply Model** switches models on the active Host/Port; separate **Restart Server** applies saved Host/Port. **Apply Single** replaces a running pair only after confirmation. Both views keep Start, Stop and Restart visible when disabled, with Unload Model visible in Single Server. Exact-child, same-bind ownership, pre-stop and post-stop checks still apply.
- Inventory and endpoint previews no longer disable launch buttons or show a persistent occupied status. On-attempt conflict alerts point to the Host/Port settings or override to correct. Retry directly after freeing the port. The app neither adopts nor stops unrelated listeners.
- Test-first RED (exit 1), `bash tests/discovery.sh --lifecycle-ui`: the rendered dropdown and Settings each lacked **Restart Server** after changing the selected model; Settings also left **Start Server** visible but disabled after the busy attempt from the dropdown. Saved output: `$TMPDIR/p0-lifecycle-red.log`.
- Review GREEN (exit 0): `bash tests/discovery.sh --lifecycle-ui`, `--selection-ui`, `--profile-ui`, `--host-port`, `--profile`, `--wrong-role`, and `--server-memory`. Native fixtures distinguished fully visible disabled controls from missing or clipped ones, clicked Apply Model and Apply Single, checked conflict remedies and retry without refresh, and verified exact fixture-child replacement. `tests/Menu/MenuTests.swift` via `run_menu_fixture` under `tests/tailnet.sb` also passed: Apply Model kept active Host/Port through A→B→A with pending edits; separate Restart used both pending values. Logs: `$TMPDIR/p0-review-*.log`.
- Physical scratch only. Confirmation choices were fixture-injected after real button dispatch. No release build, offline suite, installed app, logged-in compositor, assigned non-loopback listener, or remote check was run.

## 2026-12-28 — Source and asset layout (t_15151ed1)

- Swift sources are grouped by compile consumer; the tracked app template is under `resources/`, legacy tools under `scripts/`, and detailed guidance under `docs/`. Root build and CLI entry points and `.build/` outputs are unchanged. `setup.sh` remains explicit installation only.
- OMP implementation checks (exit 0): `bash tests/tailnet.sh --bundle-rebuild` passed fresh build, rebuild, deep strict signature verification, and protected-output refusal checks. In a scratch source copy, `bash build.sh` produced both default `.build/` outputs and `/usr/bin/codesign --verify --deep --strict .build/llama-menu.app` passed.
- Independent replay evidence is a separate handoff. Graphical acceptance was not run.

## 2026-12-28 — Role readouts and memory in the status dropdown (t_dbaacd90, t_e53f9103)

- Both readouts show managed model, active endpoint and readiness once per role. The duplicate verified Web chat address is omitted; stopped, pending and error notices remain distinct. Copy actions still use verified live values, not saved settings.
- **Server RAM** in the dropdown is RSS for live app-owned children, including while starting. Mac-wide swap and macOS pressure are independent, as are missing readings and measured zeros. Only Warning and Critical show advice. Neither pressure nor swap stops a server or confers readiness or control. Memory refresh remains independent of HTTP.
- Test-first REDs (exit 1): `bash tests/discovery.sh --profile-ui` found the repeated Chat address/readiness, embedding placeholders and incorrect token copy. `bash tests/discovery.sh --server-memory` found the Warning row without the advice and pressure glyph. Final GREEN (0): both commands, plus `LLAMA_MENU_REFRESH_TRACE=1 bash tests/discovery.sh --profile-ui`. Native fixtures check both readouts, tagged decode rows, and same-open Warning→Normal with unchanged nonzero swap and no automatic stop; supported metrics and elevated advice fit the initial dropdown viewport.
- `bash tests/check.sh --offline` passed (0), including scratch bundle signature verification. One run passed signing but exited 1 at the known intermittent `A preset changed lifecycle, PID or endpoint` assertion; the replay passed. No packaged app was opened.

## Ongoing launch and verification guidance

- Individual Start and Restart check only the requested role’s model and listener. Configured ports must differ, and a running sibling’s actual endpoint is protected. **Start Pair** checks both before replacing either. Saved settings do not change live listeners until applied.
- **Chat + Embeddings** has independently editable and resettable **Chat Port** (`11434`) and **Embeddings Port** (`8081`). Existing explicit port preferences are reused; Single Server keeps **Server Port**.
- Generated GUI and CLI launches support explicit roles and Auto Nomic detection. Owned readiness proves the actual role once per verified listener; authentication and live metrics remain separate. The one-token Chat probe accepts a typed assistant reply with an empty string, but not untyped content, wrong roles or payloads, or error envelopes. Generated launches use native request-aware idle sleep.
- The default pair fixture checks actual spawn arguments and copy actions with injected listener and probe results and no sockets on the default ports. The override fixture uses dynamic loopback sockets to check authenticated readiness, exact copies, and metrics. Scratch fixture and bundle checks do not substitute for live or packaged acceptance.
- Owned embeddings use role-specific telemetry in the dropdown, **Settings & Inspection**, and **Advanced Settings → Metrics**. No generation or completed-request metric rows are shown. Input totals and rates can be reported independently; zero throughput is meaningful when the same fresh sample reports positive input tokens. Missing, stale, disabled and reset states remain distinct; rates are suppressed on reset. **Backend Decode Calls** is not an API request count.
