# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-25 — t_395865b9 (GUI Serve target reservation)

- Forwarding stops immediately. A passive child retains the exact loopback port through worker detachment and app exit unless both the original node's route is gone and the foreground process was reaped. A private proxy cleanup failure can leave **Cleanup Required** without keeping the port. See README Network for recovery and the limits of the reservation.
- Sandbox RED: `tests/tailnet.sh --menu-network errors` exited 1 because unverified stop released the target with the exact route still present. GREEN: `--menu-network errors`, `lifecycle`, `paths`, `--gateway`, and `--bundle-rebuild` all exited 0. The socket-free process fixture confirmed explicit release and reap, plus retention on EOF and invalid input; no live services or TCP tests ran.
- The combined offline suite (`tests/tailnet.sh --check` or `tests/check.sh --offline`) has a 120-second wall-clock watchdog. The additional fixture scenarios and real child-process protocol checks pushed the combined run past 90 seconds even though the menu and gateway checks passed. Other modes keep 90 seconds; CPU limits and sandbox restrictions are unchanged.

## 2026-12-25 — t_0ea5d27d (native private Tailnet HTTPS)

- **Network** defaults to **Local Only**. The headless fixture drives read-only setup and explicit consent, refuses ineligible backends and existing Serve rules, and exercises authenticated HTTPS copy, disable while pending, local identity and copy after disable, restart, backend exit, and quit. An unverified reap or a replacement node's empty config leaves **Cleanup Required**; relaunch never resumes sharing. See the README for safe recovery.
- In the offline fixtures, missing and wrong Basic credentials were denied on both chat and embedding paths. Authenticated POST fixtures exercised distinct responses through the generated proxy configuration to the same sealed backend, without real inference or a second backend.
- Focused sandbox RED (`tests/tailnet.sh --menu-network lifecycle`, `paths`, `errors`) exited 1 for wrong-node teardown, missing chat-path controls, and an unsanitized tool error respectively. The focused fixtures went GREEN (exit 0). The README provides a disposable logged-in VM smoke path; no live GUI, Keychain, Serve/TLS, Caddy, or Agent Harness chat was run.

## 2026-12-20 — t_4d48c8ba (per-model tuning fallback consistency)

- Unified generated-launch tuning, menu edits, and Custom Flags editor seeding around the same persisted per-model tuning source. Revert now removes only the selected model profile, then reloads that model via `GUISettings.load(for:..., defaults:...)`, preserving the displayed legacy batch fallback.
- Added a focused regression in `MenuTests` for: revert to fallback + legacy batch `512` + context-only edit must persist `512` (not hardcoded `2048`), and kept model-tuning unavailable messaging prioritized to the Custom Flags hint whenever Custom Flags are set.
- Offline RED was `context-only edit after revert lost displayed legacy batch fallback`; final GREEN: `tests/check.sh --offline` and `tests/tailnet.sh --gateway` exited 0.

## 2026-12-20 — t_d3f4cffc

- **Advanced Settings → Server Port** saves the next-launch port, with a port-only reset to `11434`. Explicit local Custom Flags take precedence over `LLAMA_SERVER_PORT`, then the saved port; invalid environment values still block launch. The CLI ignores GUI preferences. Changing the selection does not interrupt the active listener or change the copied URL; use **Restart Server** to apply it. A rejected preflight leaves the current child running.
- Sandbox RED: `tests/check.sh --offline` exited 1 at “saved GUI port selected in generated launch” (`11434` instead of `8001`); the menu fixture then exited 1 at “Advanced Settings lacks editable Server Port and dedicated reset.” Final GREEN: `tests/check.sh --offline` and `tests/tailnet.sh --gateway` exited 0 with a physical scratch `TMPDIR`.
- Headless fixtures drove edit/correction, resets, pending and active ports, and verified copy before and after an explicit restart from `11434` to `8001`. Injected availability and auth proofs covered collision refusal and an authenticated loopback launch with a dummy key. Both app/CLI builds and integration helpers compiled; no normal app launch, live Keychain or servers, or socket integration was exercised.

## 2026-12-20 — t_0d314793

- A verified external listener now shows its public model ID and measurements next to its read-only row. The menu distinguishes ambiguous or unverified listeners, disabled metrics, authentication, and failed or stale samples. Public details do not establish readiness or confer control.
- A model ID advertised while a listener was loading stays visible but is not copyable. Local model copy needs details fetched and accepted under ready health in the current continuous ready phase; leaving ready or changing identity clears that gate, independent of the readout. Gateway copy and endpoint copy availability are unchanged. The headless menu fixture holds the ready details batch and, with the loading model and metrics still shown, checks the copy stays disabled and writes nothing until release. Before the fix it failed `loading model ID was copyable while ready details were held` (exit 133, trap); afterwards `tests/check.sh --offline` and `tests/tailnet.sh --gateway` exited 0.
- RSS, CPU and uptime remain out of scope: process-only rows show identity without additional cross-process sampling or implied token measurements.
- The bounded offline menu tracer failed on the missing primary-menu readout before production changes (exit 1) and passed after the readout was added (exit 0).
