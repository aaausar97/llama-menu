# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-26 — t_5c065a16 (owned telemetry and persistent inspection)

- Owned metrics poll in common run-loop modes. During menu tracking the owned readout updates without replacing the open menu tree. The original `bash tests/discovery.sh --owned-direct <assigned-IPv4>` RED (exit 1) showed both exact-bound fixtures delivering live measurements while closed, freezing in event tracking, and resuming in default mode. GREEN (exit 0) advanced both in tracking on the same menu tree.
- **Settings & Inspection…** now exposes Host/Port and model tuning directly beside the live readout and verified copies. Other actions remain under **More Settings**; the main **Advanced Settings** menu is unchanged.
- Follow-up `bash tests/discovery.sh --owned-direct 10.0.0.48` was RED on both addresses (exit 1): `FAIL: no directly reachable Context Size and Reset Server Port controls on the panel`. GREEN on both (exit 0), e.g. `PASS: 127.0.0.1:64961 direct Context Size and Reset Server Port saved on one panel without opening a settings menu; focus survived telemetry, both copies worked, metrics showed live/stale/disabled, and Escape closed`.
- The authenticated GUI and read-only CLI fixtures, `bash tests/check.sh --offline`, `bash tests/tailnet.sh --menu-endpoint`, and `bash tests/tailnet.sh --bundle-rebuild` passed again with a physical scratch parent. Event tracking was simulated; the panel used programmatic AppKit control actions, focus, and Escape, not logged-in menu navigation, modal editing, live inference, or remote reachability.

## 2026-12-26 — t_af701210 (GUI Host and Port)

- **Advanced Settings** saves one assigned numeric Host and a Port for the next start or explicit restart; defaults are `127.0.0.1:11434`. The draft GUI Tailnet workflow is gone; CLI Tailnet and read-only gateway observation remain.
- Sandbox RED: `bash tests/tailnet.sh --menu-endpoint` exited 1 at `FAIL: Advanced Settings lacks an editable Server Host defaulting to 127.0.0.1`. GREEN: `bash tests/tailnet.sh --menu-endpoint`, `bash tests/check.sh --offline`, and `bash tests/tailnet.sh --bundle-rebuild` exited 0.
- The combined run used a physical scratch parent from `mktemp -d "$(pwd -P)/.endpoint-check.XXXXXXXX"`; the system scratch path hit `FAIL: malformed tuning uses safe defaults` in the existing tuning fixture. The focused and bundle runners used the physical system scratch parent. Sandbox and watchdog limits are unchanged.
- Injected address and listener evidence does not verify real binds, collisions, or reachability. No interactive app, live inference, Keychain, Serve, Caddy, or client integration checks ran.

## 2026-12-20 — t_4d48c8ba (per-model tuning fallback consistency)

- Unified generated-launch tuning, menu edits, and Custom Flags editor seeding around the same persisted per-model tuning source. Revert now removes only the selected model profile, then reloads that model via `GUISettings.load(for:..., defaults:...)`, preserving the displayed legacy batch fallback.
- Added a focused regression in `MenuTests` for: revert to fallback + legacy batch `512` + context-only edit must persist `512` (not hardcoded `2048`), and kept model-tuning unavailable messaging prioritized to the Custom Flags hint whenever Custom Flags are set.
- Offline RED was `context-only edit after revert lost displayed legacy batch fallback`; final GREEN: `tests/check.sh --offline` and `tests/tailnet.sh --gateway` exited 0.

## 2026-12-20 — t_d3f4cffc

- Introduced the GUI Server Port preference and port-only reset. Sandbox RED: `tests/check.sh --offline` failed at “saved GUI port selected in generated launch”; GREEN: `tests/check.sh --offline` and `tests/tailnet.sh --gateway` exited 0.

## 2026-12-20 — t_0d314793

- A verified external listener now shows its public model ID and measurements next to its read-only row. The menu distinguishes ambiguous or unverified listeners, disabled metrics, authentication, and failed or stale samples. Public details do not establish readiness or confer control.
- A model ID advertised while a listener was loading stays visible but is not copyable. Local model copy needs details fetched and accepted under ready health in the current continuous ready phase; leaving ready or changing identity clears that gate, independent of the readout. Gateway copy and endpoint copy availability are unchanged. The headless menu fixture holds the ready details batch and, with the loading model and metrics still shown, checks the copy stays disabled and writes nothing until release. Before the fix it failed `loading model ID was copyable while ready details were held` (exit 133, trap); afterwards `tests/check.sh --offline` and `tests/tailnet.sh --gateway` exited 0.
- RSS, CPU and uptime remain out of scope: process-only rows show identity without additional cross-process sampling or implied token measurements.
- The bounded offline menu tracer failed on the missing primary-menu readout before production changes (exit 1) and passed after the readout was added (exit 0).
