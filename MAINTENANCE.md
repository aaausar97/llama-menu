# Maintenance

Keep only the newest five dated entries here; drop the oldest when adding one. Keep ongoing guidance separate. See the [README](README.md) for no-install use and the [guide](docs/guide.md#checks) for checks.

## 2027-01-01 — Separate build and fixture deadlines (t_02d06364)

- Hosted Core 53104968461 on Xcode 16.4 exited 124 after Cocoa compiled but before helper completion. [Offline checks](docs/guide.md#checks) now give trusted builds and sandboxed execution separate deadlines. Hosted Core and Rendered reruns are pending.
- An independent `bash tests/tailnet.sh --bundle-rebuild` run with `TMPDIR` set to a physical scratch directory passed both builds, deep strict signature verification on each, stale resource and executable cleanup, and output path refusals.
- `bash tests/tailnet-watchdog.sh` first caught the shared timeout (124 instead of 0). With scaled deadlines, the slow build now passes, hangs in either phase exit 124 and leave no child running, and failures propagate statuses 17 and 23. `/bin/bash -n` passed for all three changed scripts.

## 2027-01-01 — Offline Swift builds (t_93b914dc)

- Hosted Core checks run 53076015062 on Xcode 16.4 denied the nested sandbox for Swift’s `@TaskLocal` plugin. [Offline checks](docs/guide.md#checks) now finish trusted builds before entering the unchanged fixture sandbox. Hosted rerun pending.
- Local shell syntax, `git diff --check`, `bash tests/check.sh --offline` and `bash tests/tailnet.sh --bundle-rebuild` passed. Both runs confirmed the sandbox blocked writes to a private sentinel outside fixture scratch.

## 2026-12-31 — Release reproducibility gate (t_20034ee0)

- [Packaging](docs/release.md) now compares two independently built and verified release manifests before creating the version directory.
- `python3.14 -B tests/test_release_package.py`: the divergent second app fixture first failed (`ValueError` not raised), then all six offline tests passed, including rejection without output.

## 2026-12-31 — CI integration and generated robot icon (t_5bf270f5)

- Integrated the approved `ci` delta while retaining the cleanup’s exact Tailnet validation and CLI sources, README, and MIT license. See the [CI job split and local replay](docs/guide.md#pull-request-ci), [branch policy](docs/branch-policy.md), and [release runbook](docs/release.md).
- Test-first red: `bash build.sh` built the old template, but `/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' .build/llama-menu.app/Contents/Info.plist` exited 1 because the key was absent.
- Green: `bash build.sh`, `plutil -lint`, and the same plist lookup passed; `Robot.icns` was present, the old resources were absent, and deep strict signature verification passed. `iconutil -c iconset` yielded all ten expected sizes; pixel inspection found centered artwork with transparent margins on every side. A second icon render and conversion matched byte-for-byte.
- `bash tests/tailnet.sh --bundle-rebuild` initially failed at `iconutil` under the Mach lookup ban. It passed after allowing only `/usr/bin/iconutil` to read the LaunchServices type database, with the network ban unchanged. Shell syntax passed for the three changed shell scripts. `python3 -B -m unittest discover -s tests` passed all 39 tests, including trace and offline release fixtures.
- HEAD-based CI and native release packaging remain owner checks. No hosted operations, installation, service launches, or packaged-app launch were performed.

## 2026-12-31 — v1 cleanup (t_17077e9e)

- Removed the machine-specific server LaunchAgent sample. Setup does not migrate any installed legacy agent or Serve route. The separate wired-memory administrator tool remains isolated pending an owner decision.
- The app and CLI share exact tailnet address and DNS validation and gateway publication. Tailscale status parsing and subprocess support are CLI inputs; the menu's gateway fixture still compiles the CLI producer to exercise the copy contract.
- The README shows local CLI inspection; optional HTTPS gateway commands and safety guidance are in the [tailnet guide](docs/tailnet.md).
- Shell syntax passed for all ten scripts. A scratch `bash build.sh` built both executables and the assembled app passed deep strict signature verification. Discovery, shell, auth, and menu gateway-copy test inputs compiled without running those fixtures.

## Ongoing launch and verification guidance

- Individual Start and Restart check only the requested role’s model and listener. Configured ports must differ, and a running sibling’s actual endpoint is protected. **Start Pair** checks both before replacing either. Saved settings do not change live listeners until applied.
- **Chat + Embeddings** has independently editable and resettable **Chat Port** (`11434`) and **Embeddings Port** (`8081`). Existing explicit port preferences are reused; Single Server keeps **Server Port**.
- Generated GUI and CLI launches support explicit roles and Auto Nomic detection. Owned readiness proves the actual role once per verified listener; authentication and live metrics remain separate. The one-token Chat probe accepts a typed assistant reply with an empty string, but not untyped content, wrong roles or payloads, or error envelopes. Generated launches use native request-aware idle sleep.
- The default pair fixture checks actual spawn arguments and copy actions with injected listener and probe results and no sockets on the default ports. The override fixture uses dynamic loopback sockets to check authenticated readiness, exact copies, and metrics. Scratch fixture and bundle checks do not substitute for live or packaged acceptance.
- Owned embeddings use role-specific telemetry in the dropdown, **Settings & Inspection**, and **Advanced Settings → Metrics**. No generation or completed-request metric rows are shown. Input totals and rates can be reported independently; zero throughput is meaningful when the same fresh sample reports positive input tokens. Missing, stale, disabled and reset states remain distinct; rates are suppressed on reset. **Backend Decode Calls** is not an API request count.
