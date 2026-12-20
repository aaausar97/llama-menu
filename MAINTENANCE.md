# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-19 — t_b8b4516b

- The GUI, `llama` and `models serve` share the validated loopback launch endpoint. A conflicting new target no longer stops the current child. See README for the environment and Custom Flags rules.
- RED: core tests found missing Custom Flags endpoint pairs; wrapper tests showed default instead of configured IPv6 argv; the raw TCP collision allowed startup; the menu stopped its child before checking the new address. GREEN: `bash tests/check.sh` passed in a loopback-only sandbox on a disposable copy, including both builds, menu/editor endpoints, raw TCP collision rejection and preservation of the owned child.
- Rework GREEN: focused sandboxed core and menu checks passed; both preset spellings are rejected, ordinary custom argv is preserved, and the running fake child is not stopped.

## 2026-12-19 — t_f1f1e5a1

- Menu and CLI reports now show local llama-server PIDs and actual listening addresses. External servers are read-only. A shared, missing or replaced listener cannot supply the owned child's readiness or metrics. Launch defaults and stop authority are unchanged.
- RED: sandboxed `tests/discovery.sh` failed with `AssertionError: Not running` for an independent non-default listener. GREEN: the same fixture reported `External (read-only)` with its PID and endpoint. Sandboxed `tests/check.sh` passed, including IPv4/IPv6, multiple and shared listeners, restart, unavailable metrics, menu rows and CLI ownership.
- Follow-up: a listener shared with an unrelated executable incorrectly showed `ready`, and `models current` appended external rows to the owned filename. Sandboxed `tests/discovery.sh` and `tests/check.sh` passed after the fixes, including no health or metrics requests to the shared socket and clearing menu samples on a same-address rebind.
- Darwin libproc reports IPv4-mapped listeners as `AF_INET6` with only the IPv4 flag and without the `::ffff:` prefix. Render these as IPv4 at discovery so probes, default occupancy and collisions use the same address. Sandboxed `tests/discovery.sh` and `tests/check.sh` both passed (exit 0), including the mapped and mixed-family socket regressions.

## 2026-12-19 — t_e33ba77d

- Menu and CLI health checks now use cancellable URLSession requests. Occupancy is distinct from readiness; missing metrics no longer show old or zero values. See README for wire assumptions.
- RED: stalled preflight blocked the menu and the CLI used curl instead of retrying 503. GREEN: `bash tests/check.sh` passed with isolated loopback fixtures, including socket cancellation, gated startup, stale menu results and child ownership. Download curl is unchanged.

## 2026-12-19 — t_24b535a6

- The app controls only its own child; `llama` and `models serve` share a separate, short-lived CLI supervisor. No name-based stops or legacy server agent unloads. See README for read-only endpoints and stale state recovery.
- CLI reports use owner snapshots, including custom executable names. A confirmed exit permits a fresh start, never an automatic replacement. `bash tests/check.sh` covers reporting, recycled PIDs, replacement validation, late stops and GUI readiness.
- During startup, CLI reports now show busy ownership instead of guessing from health. The gated regression first reported `Not running`; sandboxed `bash tests/check.sh` then passed with both probe outcomes and the correct child PID after readiness.

## 2026-12-19 — t_341cc31f

- The GUI remembers batch size across launches and uses it in generated arguments and the editor seed. Reset clears the choice (default 2048). All generated profiles now include `--metrics` once; CLI batch policies and custom overrides are unchanged.
- RED: core argv lacked GUI batch size and both wrappers lacked metrics. GREEN: `bash tests/check.sh`, isolated AppKit picker/reload/reset smoke and `git diff --check` passed. The existing Cocoa `try?` warning remains.
