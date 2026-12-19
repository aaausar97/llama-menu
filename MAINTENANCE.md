# Maintenance

Keep the newest five dated entries here. See [README.md](README.md) for setup and checks.

## 2026-12-19 — t_341cc31f

- The GUI remembers batch size across launches and uses it in generated arguments and the editor seed. Reset clears the choice (default 2048). All generated profiles now include `--metrics` once; CLI batch policies and custom overrides are unchanged.
- RED: core argv lacked GUI batch size and both wrappers lacked metrics. GREEN: `bash tests/check.sh`, isolated AppKit picker/reload/reset smoke and `git diff --check` passed. The existing Cocoa `try?` warning remains.

## 2026-12-19 — t_6eaf6bd7

- Debugger handoff: `LaunchCore.swift` owns paths, launch profiles, and argv. Cocoa builds a `Process` from its plan; `llama-launch` emits NUL-delimited plans consumed directly as shell arrays. `models` still resolves HF IDs, partial names, and exact filenames.
- Historical baseline before t_341cc31f: GUI = metrics + MCP proxy, `llama` = explicit batch 512 and optional default draft, `models serve` = MCP proxy only. Nonempty GUI custom argv is a full replacement.
- Source setup builds both binaries and no longer installs the machine-specific launch agent. The legacy plist and lifecycle references remain for existing installs; agent cleanup is separate.
- RED `bash tests/shell-launch.sh`: `FAIL: models list did not show Qwen3.5-9B space ; $[x]|.gguf from LLAMA_MODELS_DIR` (exit 1). GREEN `bash tests/check.sh`: shell syntax, core profiles/resolvers, macOS 14 app/helper builds, and fake checkout/installed shell integrations passed. An isolated Cocoa menu smoke using a temporary AppKit entry point passed without invoking app lifecycle. `git diff --check` passed.
- Existing Cocoa metrics `try?` warning remains. No host setup, live server, or network download was exercised.
- Follow-up checks: the isolated AppKit editor smoke failed on a missing draft before the fix and passed with both existing and missing drafts afterward, without a main model or server executable. The synthetic curl fixture failed on the missing destination before the fix; `bash tests/check.sh` passed afterward, including exact/partial/HF matching and the download into a new nested override directory. No network was used.
