# Branch policy and owner runbook

## Pull requests and promotion

- Use a [Conventional Commits](https://www.conventionalcommits.org/) title: `type(scope)!: description`, with a lowercase type and optional scope and `!`. Examples: `docs(ci): explain the PR gate`, `fix: keep the active listener`, `feat(menu)!: change the default launch mode`. For [SemVer](https://semver.org/), fixes are PATCH, backward-compatible features are MINOR, and breaking changes are MAJOR after 1.0.0. Describe breaking changes in the PR and preserve them in the squash commit.
- Fill the [PR template](../.github/pull_request_template.md). Use each plain label once, with its value on the same line. Don't use blank values, HTML comments, or placeholders such as `TBD`. Report what ran and what didn't; the policy checks presence and format, not the evidence itself. For a UI change, replace both `N/A` values below with links to before and after evidence.

  ```text
  Ticket: t_f224f403
  Tests: python3 -B tests/test_pr_policy.py (passed)
  UI before: N/A
  UI after: N/A
  Rollback: Revert the squash commit via a PR to dev, then promote dev again if needed.
  ```

- Squash topic PRs into `dev`, retaining the Conventional Commits title. Forks can target `dev`. Promote only the same repository's exact `dev` branch to `main`, using **Create a merge commit**, not squash or rebase, to preserve `dev` ancestry. Do not delete `dev` after promotion.
- Before merging, recheck the current source and target tip SHAs and that the latest green **PR gate** tested their merge result and current PR metadata. If either tip moved, wait for a fresh test merge and a green gate for it. Do not update `dev` by merging `main` into it just to satisfy a strict status check.
- A release draft requires the latest **Main push CI** run for the exact current `main` SHA to pass. A green PR test merge does not count. See the [owner release runbook](release.md) for dry runs and separate draft authorization.

## Owner only: plan, rehearse, then approve

This is a plan, not authorization. Do not change live settings, rules, branches, or releases by default. The current checks are advisory; review changes to the workflow and validator themselves.

1. **Snapshot.** Take a dated (UTC) snapshot of the repository's existing rulesets, branch protection, merge methods, auto-delete setting, and current `dev`/`main` tip SHAs. Keep rule IDs, exact patterns, check integrations, and settings needed to restore the prior state. Check for overlapping repository or organization rules before proceeding.
2. **Prepare disabled rulesets** only with owner authorization, targeting exactly `refs/heads/dev` and `refs/heads/main` in separate rulesets. No bypass actors, branch deletion, or force pushes. Require PRs and resolved review threads, with zero required approvals, no most-recent-push approval, and no code-owner review requirement. Allow squash only for `dev`, merge commits only for `main`; keep repository auto-delete off. Plan strict up-to-date checks on `dev` only after rehearsal, and neither strict up-to-date checks nor linear-history enforcement on `main`.
3. **Rehearse on GitHub** with disposable PRs before requesting approval. Inspect the actual **PR gate** check run; record the PR/run/check URLs, timestamps, head/base/test-merge SHAs, expected and actual conclusions, and the observed check name and GitHub App ID. Do not guess the integration ID or substitute a workflow label for the observed check name. Include this red/green matrix:

   | Case | Expected gate |
   | --- | --- |
   | Valid topic PR and valid fork PR to `dev`, including a docs-only PR | Green |
   | Valid same-repo `dev` → `main` promotion, including docs-only changes | Green |
   | Invalid title or body on each base; edit red → green and green → red without changing the head SHA | Follows the latest edit |
   | Other branch or fork named `dev` → `main` | Red |
   | Each of Core checks, Rendered checks, and PR policy fails in turn; a dependency is skipped or cancelled | Gate does not pass |
   | Rapid edits or pushes on one PR | Stale run cancelled; latest run determines readiness |

4. **Approve in stages.** Use the hosted evidence observed within seven days before approval. With explicit owner approval, require only the observed **PR gate** from its recorded App and enable `dev` first (strict after rehearsing stale-base behavior). Verify an accepted PR and a blocked PR before seeking separate approval for `main`. Enable `main` without strict or linear history and verify promotion and fork rejection. Stop if the observed check identity, conclusions, or merge choices differ from the plan.
5. **Undo safely.** If enforcement misbehaves, the owner disables only the affected ruleset, restores the corresponding settings from the dated snapshot, and verifies the effective rules and PR behavior. Roll back code with a revert PR into `dev`, then promote with a merge commit if needed. Do not bypass protection, reset protected branches, or force-push.
