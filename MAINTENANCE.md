# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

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

## 2026-12-19 — t_6eaf6bd7

- `LaunchCore.swift` owns paths, launch profiles, and argv. `models` resolves HF IDs, partial names, and exact filenames.
- Historical baseline before t_341cc31f: GUI = metrics + MCP proxy, `llama` = explicit batch 512 and optional default draft, `models serve` = MCP proxy only. Nonempty GUI custom argv is a full replacement.
- Source setup builds both binaries and no longer installs the machine-specific launch agent.
- RED `bash tests/shell-launch.sh`: `FAIL: models list did not show Qwen3.5-9B space ; $[x]|.gguf from LLAMA_MODELS_DIR` (exit 1). GREEN `bash tests/check.sh`: shell syntax, core profiles/resolvers, macOS 14 app/helper builds, and fake checkout/installed shell integrations passed. An isolated Cocoa menu smoke using a temporary AppKit entry point passed without invoking app lifecycle. `git diff --check` passed.
- Existing Cocoa metrics `try?` warning remains. No host setup, live server, or network download was exercised.
- Follow-up checks: the isolated AppKit editor smoke failed on a missing draft before the fix and passed with both existing and missing drafts afterward, without a main model or server executable. The synthetic curl fixture failed on the missing destination before the fix; `bash tests/check.sh` passed afterward, including exact/partial/HF matching and the download into a new nested override directory. No network was used.
