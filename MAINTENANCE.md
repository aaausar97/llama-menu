# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-26 — Primary status panel

- Clicking the status icon now opens one persistent **Settings & Inspection** panel. **Refresh Server** checks readiness and rescans models; **Refresh Chat** checks server readiness for the displayed URL without opening it. The separate **Open Web Chat** action is unchanged.
- Baseline `bash tests/discovery.sh --owned-direct 10.0.0.48` exited 1 on both addresses: `primary status button did not open a persistent panel (tracking NSMenu attached: true)`.
- GREEN (exit 0) on both exact binds: the same visible text view rendered periodic samples `3 → 9 → 17` on loopback and `1 → 9 → 17` on the assigned IPv4. Both refreshes, readiness changes, repeated model launches, the modal port edit, verified copies, stale/disabled states, and dismissal passed with native AppKit controls.
- `bash tests/discovery.sh`, `bash tests/check.sh --offline`, `bash tests/tailnet.sh --menu-endpoint`, and `bash tests/tailnet.sh --bundle-rebuild` all exited 0 using a physical scratch parent. AppKit actions and key events were programmatic; no logged-in pointer/menu, browser, or live-service smoke ran.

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
