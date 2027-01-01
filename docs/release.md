# Releases (v1.1.0 and later)

## Replay locally

On native macOS arm64 with Xcode or Command Line Tools, Git and Python 3.12+:

```sh
python3 -B .github/release_package.py v1.1.0 FULL_APPROVED_MAIN_SHA /path/to/output-parent
cd /path/to/output-parent/llama-menu-v1.1.0
shasum -a 256 -c SHA256SUMS
```

Use a full lowercase commit SHA already available in the local repo. Packaging ignores worktree edits, rejects local Git archive attribute overrides and builds from that commit's `git archive`. The clean commit must track the approved root MIT `LICENSE` with SHA-256 `5f8268594dbf386a625db79d45c4a959de155c26cd6a3e18dbe7f567df1d84e1` and the exact line `Copyright (c) 2026 Negative Space Holdings`. A missing or different license blocks packaging; an untracked copy doesn't count.

The version directory must not already exist. Packaging builds the same SHA and version twice from fresh archives with separate home, temporary and output directories. It creates the version directory only if both builds pass verification and `SHA256SUMS` matches for the normalized signed binary ZIP (app, CLI and license), source ZIP and `RELEASE-NOTES.md`. This check also applies on older Swift toolchains without the optional selector-stub flag.

Each build sets both plist versions before signing, then checks the extracted license bytes, app and CLI signatures, and arm64-only architecture. Signatures are ad hoc, not notarized. Git archives use UTC and Swift compiles with stable source paths. For comparisons across runs use the same macOS (including its built-in emoji font), Xcode, Git, Python and compression toolchain as the original build. No install or launch is part of this command.

## Owner rollout and dispatch

1. Review the [branch policy](branch-policy.md) and the new workflows before promotion. Confirm the approved license is unchanged in the candidate commit. Rehearse the local package and an actual **Main push CI** run; record its URL and the tested `main` SHA. The workflow has no path filters or job skips. If GitHub suppresses a push workflow, the release gate stays closed.
2. In `aaausar97/llama-menu`, dispatch **Release draft** on `main` as `aaausar97`, using a stable `vMAJOR.MINOR.PATCH` at or above `v1.1.0` (no prerelease, metadata or leading zeros) and the full approved SHA. Keep **write_draft** off. Both the actor and triggering actor must be the owner, including on reruns. The latest exact run must be a successful **push** of the named workflow on `main` in this repo, not PR CI or an older success superseded by a failed or running attempt. The approved SHA must still be current `main`.
3. Review the dry-run job's notes and hashes, then replay locally for ZIPs. The dry run uploads no Actions artifact and performs no release writes. Never enable writes as part of advisory CI rollout alone.
4. For a separately authorized draft only, the owner must preconfigure the `release-draft` environment for deployments from the `main` **branch** only, with a required reviewer able to approve the owner's run. A workflow reference alone does not protect an environment. Provision a dedicated RSA X.509 recipient certificate as the repository variable `RELEASE_TRANSFER_CERT_PEM` and its private key **only** as the protected environment secret `RELEASE_TRANSFER_KEY_PEM`, never as a repository or organization secret. Verify the protected approval prompt and OpenSSL 3+ availability before using this flow: the macOS build uses Homebrew's `/opt/homebrew/opt/openssl/bin/openssl` (not system LibreSSL), and the Linux writer uses `/usr/bin/openssl`. Leave writes disabled if these prerequisites are not met. The workflow selects Python 3.12 explicitly.
5. With that approval, dispatch the same version and exact SHA with **write_draft** on, then approve the environment. The read-only build uploads only encrypted CMS ciphertext for the same run (one-day retention); the public repository never uploads plaintext release files as Actions artifacts. Do not opt in if even ciphertext retention is unacceptable. The writer uses only the trusted checkout and never executes downloaded content. It authenticates the hand-off and compares the exact bundle against the build's manifest digest. Runs for the same version are serialized; do not queue competing dispatches.

Before a write, the job rejects existing or ambiguous tags, reads the complete authenticated release inventory (including drafts), and validates current `main` and the latest exact push run again before each mutation. It creates only a draft targeting the approved SHA and verifies the returned identity, exact assets and downloaded SHA-256 hashes. A complete, identical managed draft is a verified no-op. Collisions, incomplete inventory, partial drafts or mismatched assets stop the job. Nothing publishes, marks a release latest, creates a tag directly, or touches the v1.0 draft. Do not edit the same version in parallel: GitHub does not make these separate checks and writes atomic.

## Recovery and rollback

On any partial failure or unknown result, stop. Record the run URL, version, SHA and any returned draft/asset IDs. Inspect the authenticated release and tag inventories and hashes before deciding on owner-led recovery. Do not blindly retry, overwrite assets, delete anything, publish, or create a tag as recovery. A writer-only retry has no hand-off for its new run attempt. For rollback, the owner can disable the workflow, cancel queued runs and inventory what already exists; preserve drafts and tags. Revert bad code via `dev` and a fresh, tested promotion, not a history rewrite. If a required gate misbehaves, follow the [branch-policy rollback](branch-policy.md#owner-only-plan-rehearse-then-approve).

## Local ticket-branch cleanup

```sh
python3 -B scripts/cleanup-ticket-branch.py preview ci/t_1234abcd
python3 -B scripts/cleanup-ticket-branch.py apply ci/t_1234abcd FULL_TIP_FROM_PREVIEW
```

Run from the intended checkout while no other Git operation is running. The tool only considers `ci/t_` followed by eight lowercase hex digits, never `dev` or `main`. All worktrees must be clean and none may have that branch checked out. The tip must be an ancestor of local `main` or `dev`; squash-equivalent content does not qualify. Apply rechecks the expected tip and locks the local refs for deletion; it never deletes files, touches remotes or changes Git settings. A concurrent worktree checkout is not atomic with ref deletion. If deletion was a mistake, recreate the local ref from the SHA printed by preview before it is pruned.

Offline release fixtures (on macOS, put Homebrew OpenSSL 3+ ahead of system LibreSSL; on Linux, use OpenSSL 3+ on `PATH`):

```sh
PATH=/opt/homebrew/opt/openssl/bin:$PATH python3.12 -B -m unittest discover -s tests -p 'test_release*.py'
```

The fixtures mock the GitHub API and native package build tools and use disposable repos.
