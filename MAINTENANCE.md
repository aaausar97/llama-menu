# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-20 — t_281d4873

- Direct HTTPS fails closed unless Tailscale reports `TUN: true` and one IPv4 and one IPv6 node address, each uniquely present on the same active point-to-point `utun` interface with a matching nonzero index and no extra Tailscale node-range addresses. It binds only the selected IP and interface and rechecks the topology before binding and before renewing each short forwarding lease. See the [README direct HTTPS rules](README.md#optional-foreground-tailnet-gateway-cli-owned-backend-only).
- Host verification before bookkeeping: bounded `tests/tailnet.sh --gateway` RED (exit 1) on `7720eea6` production code plus the regression at `TUN: false`, then RED (exit 1) on IPv4-only status after the TUN gate but before the interface work. The focused check and `TMPDIR=scratch bash tests/check.sh --offline` both went GREEN (exit 0), including both builds and compile-only integration helpers. No live Tailscale, Caddy, Keychain, TLS, interface binding, or socket integration was exercised. The orchestrator will rerun checks on the exact commit.

## 2026-12-20 — t_e2a3e6f5

- Added read-only Tailscale detection and Serve config validation, plus an explicit foreground gateway for an authenticated CLI-owned loopback backend. It uses an already installed Caddy for all-route Basic auth. Direct mode requires supplied TLS credentials and must meet the [current README rules for topology, binding, and renewal](README.md#optional-foreground-tailnet-gateway-cli-owned-backend-only). The GUI and default local workflow are unchanged.
- Serve is operator-owned: the CLI does not activate, alter or remove mappings and does not fall back to direct. The read-only check is not an atomic reservation or a reachability test; use an isolated/exclusively managed node and never reuse a stale Serve target. See README for teardown and owner smoke steps.
- Fixture RED: `/bin/bash tests/tailnet.sh` exited 1 before `Tailnet.swift` existed and later caught Darwin accepting an IPv6 scope suffix. `/bin/bash tests/tailnet.sh --gateway` exited 1 before the gateway/relay existed, then passed the injected status, proxy and ownership policy fixtures.
- Offline GREEN: `/bin/bash tests/tailnet.sh --check` passed the sandboxed core, child, probe, menu and tailnet fixtures. Both release binaries reported `minos 14.0`; discovery, shell and auth integration helpers compiled but their socket fixtures were not run. No live services or Keychain used. Caddy, Tailscale, Darwin socket ownership and HTTPS interoperability still need the isolated owner smoke test.

## 2026-12-19 — t_dc16ab19

- Generated launches no longer enable built-in tools or the MCP proxy; client function calling remains available. Custom Flags and inherited native defaults cannot override the managed launch policy. The stale standalone app executable was removed; build and setup still use the app bundle assets.
- The opt-in is an authenticated loopback backend only. See README for Keychain provisioning, rotation and private HTTPS gateway requirements. The CLI verifies supervisor access to the key before stopping its previous child. No direct non-loopback bind or managed exposure.
- RED (bounded runner, exit 1 each): `tests/check.sh` failed at `GUI default argv` with tools and MCP present; `tests/shell-launch.sh` failed `argv mismatch` with tools present; `tests/auth-launch.sh` accepted `LLAMA_SERVER_ALLOW_REMOTE=true` (exit 0) and the dummy logged the inherited native key.
- During verification, the new supervisor entry inherited a blocked SIGTERM on a Swift executor thread. The full check failed with `Stop timed out`; the focused fixture confirmed `SIGTERM was blocked in the managed child`. The supervisor now starts on the main thread.
- Before the readiness rework, bounded `tests/auth-launch.sh` and full `tests/check.sh` passed, including both macOS 14 builds and real loopback fixtures for credential rejection, output suppression and Bearer-protected metrics. `git diff --check` and `plutil -lint` for both plists passed. Sandbox-denied toolchain cache writes were nonfatal.
- Fixtures verify launch and probe plumbing only. They do not exercise real Keychain access, live llama.cpp enforcement or a gateway. Owned metrics use observed socket identity; public health does not prove authentication.
- Authenticated readiness and CLI status require `/props` to reject missing and invalid credentials and accept the configured key on the unchanged, uniquely owned launch socket. Unverified backends aren't labeled ready or sampled for menu metrics. A failed CLI startup proof requests supervisor stop and reap of the new child; the app leaves its child under Stop control. The proof covers `/props` only; the gateway must authenticate every forwarded route.
- Readiness rework offline RED: exact `7c3907d` with the retained test-only GUI regression exited 1: `public health alone marked the authenticated GUI child ready or fetched metrics`.
- Offline GREEN with network and Mach lookup denied: `LaunchCore`, `OwnedChild`, `ProbeTests --offline` (missing and wrong keys denied, correct key accepted, no key sent after ownership loss), `MenuTests` (same-socket reproof, failed proof, rebind and stale cancellation), and `build.sh` for both macOS 14 targets (`vtool` reported `minos 14.0`) passed.
- The updated CLI auth integration fixture compiled and its Python parsed, but it was not run because no isolated macOS loopback namespace was available. Real Keychain, llama.cpp and the gateway were not exercised.

## 2026-12-19 — t_b8b4516b

- The GUI, `llama` and `models serve` share the validated loopback launch endpoint. A conflicting new target no longer stops the current child. See README for the environment and Custom Flags rules.
- RED: core tests found missing Custom Flags endpoint pairs; wrapper tests showed default instead of configured IPv6 argv; the raw TCP collision allowed startup; the menu stopped its child before checking the new address. GREEN: `bash tests/check.sh` passed in a loopback-only sandbox on a disposable copy, including both builds, menu/editor endpoints, raw TCP collision rejection and preservation of the owned child.
- Rework GREEN: focused sandboxed core and menu checks passed; both preset spellings are rejected, ordinary custom argv is preserved, and the running fake child is not stopped.

## 2026-12-19 — t_f1f1e5a1

- Menu and CLI reports now show local llama-server PIDs and actual listening addresses. External servers are read-only. A shared, missing or replaced listener cannot supply the owned child's readiness or metrics. Launch defaults and stop authority are unchanged.
- RED: sandboxed `tests/discovery.sh` failed with `AssertionError: Not running` for an independent non-default listener. GREEN: the same fixture reported `External (read-only)` with its PID and endpoint. Sandboxed `tests/check.sh` passed, including IPv4/IPv6, multiple and shared listeners, restart, unavailable metrics, menu rows and CLI ownership.
- Follow-up: a listener shared with an unrelated executable incorrectly showed `ready`, and `models current` appended external rows to the owned filename. Sandboxed `tests/discovery.sh` and `tests/check.sh` passed after the fixes, including no health or metrics requests to the shared socket and clearing menu samples on a same-address rebind.
- Darwin libproc reports IPv4-mapped listeners as `AF_INET6` with only the IPv4 flag and without the `::ffff:` prefix. Render these as IPv4 at discovery so probes, default occupancy and collisions use the same address. Sandboxed `tests/discovery.sh` and `tests/check.sh` both passed (exit 0), including the mapped and mixed-family socket regressions.
