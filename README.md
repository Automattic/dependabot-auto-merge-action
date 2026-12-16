# dependabot-auto-merge-action

A reusable GitHub Actions workflow that automatically merges Dependabot security PRs after they clear a set of configurable gates.

## Gates

| # | Gate | Default | Notes |
|---|------|---------|-------|
| 1 | Security advisory (GHSA ID) | required | PR must be a security fix, not a routine bump. Falls back to the Dependabot alerts API when PR metadata names no advisory. An alert counts only when its package, ecosystem, manifest directory and patched version all match the update. |
| 2 | CVSS severity | ≥ 7.0 | High or critical. Configurable via `cvss-threshold`. A zero-like or out-of-range score means GitHub has no usable CVSS data, so the PR goes to human review instead. |
| 3 | Compatibility score | ≥ 80% | Direct deps only, going by fetch-metadata's `dependency-type`. Every direct dependency in the PR needs a score, and the lowest one counts. A missing score sends the PR to human review. |
| 4 | No major version bump | always | A major version is where breaking changes live, so a PR that takes any updated dependency across a major version goes to human review, whatever its CVSS. In a grouped PR one major bump is enough. From v1.10. |
| 5 | Age gate | 7 days | Scheduled job merges passing PRs after `age-days` days. |

PRs that fail any gate are labelled `sirt-review-required` (or your custom label) and routed for human review. A person who can merge bypasses all gates by enabling auto-merge on the PR with GitHub's own button. The workflow then posts a one-time audit comment recording who enabled it, when, and a link to the workflow run, and applies the `security-fast-track` label as a marker.

## Merge modes

Each repository picks who merges a PR that clears every gate, with the `merge-mode` input.

- **`unattended`** (the default). The scheduled job merges the PR once it passes the age gate. For simple and internal projects.
- **`human-only`**. A person merges each PR. The scheduled run mentions reviewers on a PR with the review or pending label once its checks settle, once per dependency set or per head commit when dependency metadata is unavailable. It also sends [failing-checks notices](#notify-failing-job-triggers-on-schedule-in-human-only-mode) for high or critical alerts. Both notices skip PRs when an open Dependabot PR with no failing checks includes the same dependencies at equal or higher versions, touches the same manifests, and changes an extra lockfile. When two such PRs cover each other, the lower PR number takes precedence.

Set `review-team`, `review-users` or both in either mode. They are the only inputs that mention anyone, so without them a PR routed to review, or a `human-only` PR that is ready to merge or failing its checks, gets a label or a comment that reaches nobody. In `human-only` mode every PR waits on a person, so they matter more there.

Before v1.9 the only way to keep merges human was to drop the `schedule` trigger from the caller. That still works, and the readiness audit reports such a caller as `human-only`, but the input says what it means.

`sirt-review-required` and `auto-merge-pending` are mutually exclusive workflow states: every evaluation applies one and removes the other, so a re-evaluated PR — say after Dependabot rewrites the branch — never carries both.

### Upgrading

In `human-only` mode, one scheduled comment after checks settle replaces the immediate “passed every gate” comment and the mentions in the routing comment. Add a `schedule` trigger to the caller or reviewers get no mentions. Use `0 */4 * * *` to run every four hours.

## Usage

### 1. Create the caller workflow in your repo

On github.com:

```yaml
# .github/workflows/dependabot-auto-merge.yml
name: Dependabot auto-merge

on:
    pull_request_target:
        types: [opened, synchronize, reopened, labeled, auto_merge_enabled]
    schedule:
        - cron: '0 9 * * *'
        # For human-only, use '0 */4 * * *' to notify reviewers every four hours.

permissions:
    pull-requests: write
    contents: write
    statuses: write
    id-token: write
    vulnerability-alerts: read

jobs:
    dependabot-auto-merge:
        uses: Automattic/dependabot-auto-merge-action/.github/workflows/dependabot-auto-merge.yml@<sha> # v1.12
        permissions:
            pull-requests: write
            contents: write
            statuses: write
            id-token: write
            vulnerability-alerts: read
        with:
            event-name: ${{ github.event_name }}
```

From v1.12, `vulnerability-alerts: read` lets the workflow's `GITHUB_TOKEN` read Dependabot alerts, so a github.com caller needs no GitHub App and no token secret. Grant it in both blocks. `id-token: write` lets the workflow send [telemetry](#telemetry) with a GitHub Actions OIDC token instead of a shared secret. The workflow has no permissions block of its own, so its jobs get exactly what this caller grants, and nothing it leaves out. Grant only the scopes above. The [readiness audit](#auditing-readiness-across-an-organisation) reports any others as a risk.

Pin to the commit SHA a release tag points at, with the tag in a trailing comment — the same way this repo pins third-party actions. Tags name releases; they are not pinning targets, and none of them float. Resolve the SHA with:

```bash
gh api repos/Automattic/dependabot-auto-merge-action/commits/v1.12 --jq .sha
```

On GitHub Enterprise Server, set `GH_HOST` first, for example `export GH_HOST=github.a8c.com`. Every `gh` command in this README then talks to that host.

That's it. All inputs have defaults that match the original P2 configuration, so no extra config is needed unless you want to customize behaviour.

Callers pinned at v1.6 or earlier: the `security-fast-track` label no longer enables auto-merge. Enable auto-merge on the PR instead, with the button or `gh pr merge --auto`. Add `auto_merge_enabled` to `types` when you re-pin, so the audit comment posts on that event rather than on the PR's next push.

#### Upgrading a caller to v1.12

On either host, add `id-token: write` to both permissions blocks and remove the `telemetry-endpoint` and `telemetry-token` secrets. The `DEPENDABOT_TELEMETRY_ENDPOINT` and `DEPENDABOT_TELEMETRY_TOKEN` organisation secrets can go once no caller is pinned to v1.10 or v1.11. v1.12 sends telemetry with an OIDC token and ignores the two secrets, so a caller that still passes them keeps working. A caller without `id-token: write` also keeps working, and sends no telemetry.

On github.com, also add `vulnerability-alerts: read` to both permissions blocks and re-pin. A caller that passes the GitHub App secrets or a `token` secret keeps working, and the workflow still uses them ahead of `GITHUB_TOKEN`. A caller that re-pins without the grant and passes neither still starts, but Gate 1 cannot read alerts, so every security PR it cannot match from PR metadata goes to review.

actionlint 1.7.12 and earlier report `vulnerability-alerts` as an unknown permission scope. If your repo runs actionlint, ignore that one error for this file in `.github/actionlint.yaml`:

```yaml
paths:
    .github/workflows/dependabot-auto-merge.yml:
        ignore:
            - 'unknown permission scope "vulnerability-alerts"'
```

#### On github.a8c.com

GitHub Enterprise Server does not support `vulnerability-alerts`, and fails to parse any workflow that names it, so a caller there passes a GitHub App instead:

```yaml
# .github/workflows/dependabot-auto-merge.yml on github.a8c.com
name: Dependabot auto-merge

on:
    pull_request_target:
        types: [opened, synchronize, reopened, labeled, auto_merge_enabled]
    schedule:
        - cron: '0 9 * * *'
        # For human-only, use '0 */4 * * *' to notify reviewers every four hours.

permissions:
    pull-requests: write
    contents: write
    statuses: write
    id-token: write

# SecEx runners read egress rules from this file, not from the workflow it
# calls.
env:
    SECEX_EGRESS_RULES: 'github.a8c.com,*.github.a8c.com,dependabot-badges.githubapp.com,public-api.wordpress.com'

jobs:
    dependabot-auto-merge:
        uses: Automattic/dependabot-auto-merge-action/.github/workflows/dependabot-auto-merge.yml@<sha> # v1.12
        permissions:
            pull-requests: write
            contents: write
            statuses: write
            id-token: write
        with:
            event-name: ${{ github.event_name }}
        secrets:
            app-client-id: ${{ secrets.DEPENDABOT_APP_CLIENT_ID }}
            app-private-key: ${{ secrets.DEPENDABOT_APP_PRIVATE_KEY }}
```

The workflow mints a short-lived token from the App on each run. See [When the token cannot read Dependabot alerts](#when-the-token-cannot-read-dependabot-alerts) for the App's setup, and for the `token` secret, which still works. A `uses:` line resolves on the host the caller runs on, so a repo on github.a8c.com gets github.a8c.com's copy of this workflow, and a release carries the same commit SHA on both hosts. There, every job runs on the SecEx runner `[self-hosted, secex, gha-runner-2cpu-4gb]`. Pass `runner` to pick another.

### 2. Bootstrap the repo prerequisites

[`scripts/bootstrap.sh`](scripts/bootstrap.sh) configures everything else the workflow needs — auto-merge allowed, a required status check on the default branch, the three labels, Dependabot vulnerability alerts and Dependabot security updates. It also checks that the GitHub Actions app may push to the default branch, but only reports on it, since it never changes existing branch protection. Every step is idempotent: re-runs are safe and report what is already correct.

```bash
./scripts/bootstrap.sh owner/repo --required-check "your-check-name" --dry-run
./scripts/bootstrap.sh owner/repo --required-check "your-check-name"
```

Start with `--dry-run` — it prints every mutation (method, path, payload) without executing anything.

The script uses the gh CLI's credentials (`gh auth login` or `GH_TOKEN`). `GH_TOKEN`/`GITHUB_TOKEN` apply to github.com and ghe.com; for GitHub Enterprise Server set `GH_HOST` and `GH_ENTERPRISE_TOKEN` (or `GITHUB_ENTERPRISE_TOKEN`). Settings mutations need administrative access to the target repo. Two token types work.

A fine-grained PAT needs the repo role **admin**, plus:

| Permission | Level | Used for |
|------------|-------|----------|
| Administration | Read & write | Auto-merge setting, rulesets, vulnerability alerts, security updates |
| Contents | Read & write | Reading merge-related settings such as `allow_auto_merge` |
| Issues | Read & write | Labels |
| Metadata | Read | Implied by the above |

A GitHub App installation token (`GH_TOKEN=ghs_...`) carries no repo role. GitHub reports `permissions.admin: false` even for a fully capable app. Grant the app:

| Permission | Level | Used for |
|------------|-------|----------|
| Administration | Read & write | Auto-merge setting, rulesets, vulnerability alerts, security updates |
| Contents | Read & write | Reading merge-related settings such as `allow_auto_merge` |
| Pull requests | Read & write | Labels, confirmed sufficient in production; Issues was not granted |
| Metadata | Read | Implied by the above |

Preflight only confirms a token can view repo settings. It can't confirm Administration write for either token type, because no read-only check reliably proves it. A probe against `vulnerability-alerts` doesn't work either. That endpoint returns a 404 both when alerts are genuinely disabled and when the token simply lacks access, confirmed live against a repo we don't administer. On GitHub Enterprise Server it 404s for every token while Dependabot is disabled instance-wide, regardless of role. And even a clean success only proves Administration read, not write, so an app granted read-only access would still pass and then fail on every write call. `gh` CLI, `terraform-provider-github`, and `create-pull-request` all handle this the same way. They skip the probe and let each step's own mutating call refuse with its real error. A token that lacks write access fails at the first admin-scoped step with a clear 403, not at preflight.

`--required-check` must match the check-run name exactly as it appears on a PR's Checks tab (for GitHub Actions, the job's name). To list check names on a recent commit: `gh api --paginate repos/OWNER/REPO/commits/COMMIT_SHA/check-runs --jq '.check_runs[].name'`. If the default branch already has required status checks (ruleset or classic branch protection), the script leaves them alone.

If you use custom label names (see the inputs below), create those labels manually instead — the script only manages the default set. The manual equivalents of each step follow.

### 3. Map Dependabot to your lockfiles

Dependabot only updates a lockfile it has been pointed at. Where a lockfile is not at the default path — npm/yarn/pnpm workspaces, composer monorepos, anything outside the repository root — `.github/dependabot.yml` needs an explicit `directory` mapping. Without one the repo passes every check above, and then its security PRs ship without the lockfile update, CI stays red, and auto-merge never fires.

`dependabot-directories` works out where the manifests and lockfiles actually are and proposes the mapping as a pull request. The default branch is never written to directly. It needs `php` (8.2 or newer) and `gh`.

Run it from a checkout of this repo:

```bash
composer install
php bin/dependabot-directories owner/repo --dry-run
php bin/dependabot-directories owner/repo
```

From v1.6 onward it is also attached to the [release](../../releases) as a single `dependabot-directories.phar`, alongside its `sha256`. That drops the Composer step:

```bash
gh release download v1.10 --pattern 'dependabot-directories.phar*'
shasum -a 256 -c dependabot-directories.phar.sha256
chmod +x dependabot-directories.phar
./dependabot-directories.phar owner/repo --dry-run
```

v1.5 predates the tool and carries no such asset.

Start with `--dry-run`: it prints the detected mappings, a unified diff of the proposed `.github/dependabot.yml`, and every call a real run would make — without making any of them. `--detect-only` is shorter still, stopping after the report.

Detection is remote. It reads the file list from the git trees API plus a handful of file contents for workspace declarations, falling back to a blobless shallow clone on the repositories big enough to truncate that API.

| Option | Effect |
|--------|--------|
| `--dry-run` | Report and diff, write nothing |
| `--detect-only` | Report the mappings and stop |
| `--include <dir>` | Treat a soft-excluded directory name (`examples`, `dist`, `fixtures`, …) as real. Repeatable |
| `--enable-version-updates` | Emit the full house template instead of the security-only default |
| `--allow-full-clone` | Permit a full clone when the server refuses a blobless one |
| `--force` | Proceed past the sanity cap of 50 mappings |
| `--format=json` | Print one JSON document on stdout instead of the report. Needs `--dry-run` or `--detect-only`. From v1.9.1 |
| `--version` | Print the release the PHAR was built from, or `dev` from a source checkout. From v1.10 |

`--format=json` is for scripts, such as the platform-workflows audit. The document carries:

- `schema_version`, now `1`. Renaming or removing a field bumps it.
- `tool_version`, the release tag the PHAR was built from, such as `v1.10`. A run from a source checkout says `dev`. From v1.10.
- `repository`, the `owner/repo` given.
- `mode`, `detect-only` or `dry-run`, and `exit_code`, which matches the process exit code.
- `detected` and `missing`, each a list of `{ecosystem, directory, glob, members}`. `missing` is the gap a real run would append. It is `null` when the run stopped before reading the config, as `--detect-only` and a refused config do.
- `config`, with `path`, `present`, `proposed` and `diff`. `proposed` and `diff` are `null` when nothing is missing. `config` itself is `null` when the run never read the file.
- `notes` and `failures`. A grouped note carries every directory, not the five the text report prints.
- `summary`, the same counts as the text report's last line.

Failures still go to stderr as text. Exit 2 prints no document: the run never started.

Generated entries carry `open-pull-requests-limit: 0` by default. That gives Dependabot's **security** updates the directory mapping they need while raising no scheduled version-update PRs — the mapping is the point, the noise is not. `--enable-version-updates` opts in to the full template.

The tool only ever appends. Existing update blocks are never modified or removed, the file's own indentation and comments are preserved, and an entry that already covers a detected directory (including via a `directories:` glob) is left alone. Re-running a mapped repo reports `already covers every detected directory` and writes nothing.

A fine-grained PAT scoped to the repo needs:

| Permission | Level | Used for |
|------------|-------|----------|
| Contents | Read & write | File list, file contents, creating the branch and commit |
| Pull requests | Read & write | Opening and updating the pull request |
| Metadata | Read | Implied by the above |

`--dry-run` needs only the read halves.

See [docs/directory-mapping.md](docs/directory-mapping.md) for the detection rules, the workspace algorithm, and what the tool deliberately refuses to touch.

### 4. Create the required labels (manual alternative)

The workflow needs three labels to exist in your repo. Create them once:

```bash
gh label create "security-fast-track" --color "0075ca" --description "Marks a PR where a person enabled auto-merge, bypassing the gates"
gh label create "auto-merge-pending"  --color "e4e669" --description "Passed all gates; ready to merge after the age gate"
gh label create "sirt-review-required" --color "d93f0b" --description "Requires human security review"
```

### 5. Enable auto-merge on the repo (manual alternative)

Auto-merge must be allowed in your repo settings:

> **Settings → General → Pull Requests → Allow auto-merge** ✓

The workflow's preflight job verifies this at runtime and fails with an error pointing back here if it's disabled.

### 6. Branch protection (manual alternative)

Your default branch needs a branch protection rule (or ruleset) that names at least one required status check. Turning on "Require status checks to pass" without naming a check does not count, because it holds nothing back. Without a named check, a person's auto-merge and the scheduled merge would both merge a PR before its CI finishes.

If classic branch protection turns on "Restrict who can push to matching branches", add the GitHub Actions app to that list. The scheduled merge runs as the GitHub Actions app, so GitHub refuses it otherwise. A ruleset with "Restrict updates" needs GitHub Actions on its bypass list for the same reason.

Prefer a **ruleset** (Settings → Rules → Rulesets). The preflight job verifies both with the default `GITHUB_TOKEN`: ruleset checks from the branch's rules, and classic protection's checks from the summary the branch endpoint carries. On a host whose branch endpoint has no such summary, classic protection details are only readable by admin tokens, so preflight confirms the branch is protected and warns that it cannot verify the checks. If neither names a check, preflight fails with an error pointing back here. (`scripts/bootstrap.sh` creates a ruleset.)

Dependabot vulnerability alerts must also be enabled (**Settings → Advanced Security**). Gate 1 reads them through the Dependabot alerts API. fetch-metadata's own alert lookup is left off, because it can match a dismissed alert and its match skips the open and applicability checks.

Dependabot security updates must be enabled too, on the same settings page. They are what open a security PR, and turning alerts on does not turn them on. With them off, a repository collects alerts and Dependabot never opens a PR for the workflow to evaluate.

## Auditing readiness across an organisation

[`scripts/audit-readiness.sh`](scripts/audit-readiness.sh) reports which repositories are ready for this workflow and what each one is missing. It is the read-only inverse of `bootstrap.sh`: it never issues a non-GET request, so it is safe to hand to anyone who wants to check their own repositories before agreeing to anything.

```bash
./scripts/audit-readiness.sh --repo owner/repo
./scripts/audit-readiness.sh --org my-org --format summary --format team
```

`--repo` is repeatable and needs no organisation read access, so a team lead can audit exactly their own repositories. `--org` sweeps a whole organisation.

The audit reads each repository's caller from `.github/workflows/dependabot-auto-merge.yml`. A repository whose caller has another name needs `--caller-path`, and since every repository in the run is read at that path, audit it on its own. This repository is one: the default name belongs to the reusable workflow, so its own caller lives elsewhere and an organisation sweep reports it blocked.

### Every check reports one of four states

| State | Meaning |
|-------|---------|
| `pass` | configured |
| `fail` | positively observed as not configured |
| `unknown` | your token cannot see it |
| `na` | the repo has no dependency manifest Dependabot reads (npm, Composer, Maven, Gradle, pip, Bundler, Go, Cargo, NuGet, Hex, Pub or Swift), no lockfile from the list below and no open alert, so the check cannot apply |

**`unknown` is not `fail`.** Several of the settings this audit reads are only visible to a token with write or admin access. A repo you cannot fully see is reported `unknown`, never as broken. A repo is `ready` only when nothing failed and nothing is unknown.

### What it checks

1. `Allow auto-merge` is enabled.
2. The default branch has at least one named required status check. A rule that turns status checks on but names none fails, as it does in bootstrap and preflight. Rulesets come first and classic branch protection is the fallback, so a repo the audit calls `ready` is one preflight will not fail.
3. The three labels exist, compared case-insensitively because the Actions runtime is.
4. Dependabot vulnerability alerts are enabled.
5. Dependabot security updates are enabled and not paused. Only an admin token can read this setting. Any other token gets a 404 whether it is on or off, so the check reports `unknown` rather than `fail`.
6. `.github/dependabot.yml` exists. A `.github/dependabot.yaml` is a failure, because Dependabot only reads `.yml`.
7. The caller workflow is present and well formed: a `pull_request_target` trigger, a `schedule` trigger unless the repository is `human-only`, a `merge-mode` the workflow accepts, `labeled` in `types`, a commit SHA rather than a tag, and `pull-requests: write`, `contents: write` and `statuses: write` in both the workflow-level and job-level blocks. A leftover `security-events: read` is allowed but not needed. On GitHub Enterprise Server, a caller that names `vulnerability-alerts` fails, since that host cannot parse it.
8. The repo allows the merge method the workflow will use: the caller's `merge-method`, or squash when it passes none. For a repo that has not adopted yet, `--merge-method` sets the method to check. Nothing else catches this, and a repo with squash disabled passes preflight and then fails at `gh pr merge --squash`.
9. Classic branch protection does not restrict who can push to the default branch, or allows the GitHub Actions app when it does.
10. The workflow can read Dependabot alerts. On github.com, a caller whose calling job is granted `vulnerability-alerts: read` passes, and so does a repo that has not adopted yet, since the README caller grants it. Otherwise a credential must reach the repo as an Actions secret, at repo or organisation level: the App secrets or the token the caller passes. On GitHub Enterprise Server, a repo that has not adopted yet passes with `DEPENDABOT_APP_CLIENT_ID` and `DEPENDABOT_APP_PRIVATE_KEY`, or with the token named by `--alerts-token-secret`. One App secret without the other fails.

It also reports risks, which never change a verdict: a strict required-status-checks policy, an approval rule a bot PR can never satisfy, a ruleset that is not in `ACTIVE` mode, a ruleset that restricts updates to the default branch (its bypass list needs an admin token to read), label colour drift, "alerts enabled but none ever raised", which is what a stub or unresolvable lockfile looks like from outside, on github.a8c.com, a caller whose `SECEX_EGRESS_RULES` does not list `dependabot-badges.githubapp.com`, or grants `id-token: write` without listing the host of `telemetry-url`, `public-api.wordpress.com` by default (`telemetry_unreachable`), a caller that does not grant `id-token: write` and does not set `telemetry: false`, so it sends no telemetry (`telemetry_off`), a caller that grants `id-token: write` and still passes the unused telemetry secrets (`telemetry_secrets_unused`), a caller that grants scopes the workflow does not use, which its jobs inherit (`extra_permissions`), a caller with neither `review-team` nor `review-users`, and a `human-only` caller with no `schedule` trigger, which never mentions reviewers (high severity, `failing_pr_notice_off`).

For a repository with open Dependabot PRs, the audit reads the checks on each one and lists those failing a required check under `dependabot_prs.failing`, with the open alerts each PR would fix. An alert counts when Dependabot linked it to the PR, or when the PR's title or body says it updates the alert's package, since a grouped version update fixes alerts without being linked to them. `dependabot_prs.by_check` groups the PRs by failing check. The same check failing on every PR points at the repository rather than any one dependency. When the default branch names no required check, every failing check counts and `required_known` is false. The audit reads the first 50 PRs and the first 100 open alerts, and `complete` is false when there are more. Any such PR is reported as the `dependabot_prs_failing` risk, `high` when it would fix a high or critical alert.

Dependabot runs each update job as an Actions run with event `dynamic`. The audit reads the last 14 days of them from `repos/{repo}/actions/runs?event=dynamic`, groups them by ecosystem and directory, and lists each group with a failed run under `update_runs.failed`. A failed job opens no PR, so an ecosystem whose registry the Dependabot runner cannot reach collects alerts and never gets a fix. Any such group is reported as the `dependabot_update_runs_failing` risk, `high` while its latest run still fails.

A root lockfile of an ecosystem the workflow does not cover (`uv.lock`, `poetry.lock`, `requirements*.txt`, `Gemfile.lock` or `go.sum`) is reported as a risk, `unsupported ecosystem: <name>`, and listed under `ecosystems.unsupported`. Such a repo is never `na`. The audit asks the dependency graph whether it lists each of these lockfiles. When it does not, or cannot be read, `alert_counts_trusted` is false, because Dependabot raises no alert for a package the dependency graph has not indexed and an alert count of 0 means nothing.

Each adopted repository's merge mode is in its record, and in the `table`, `csv` and `summary` views. A caller with no `schedule` trigger and no `merge-mode` counts as `human-only`. For a `human-only` repository, the checks that only the scheduled merge needs (checks 1, 2, 8 and 9) report `na` rather than `fail`, keeping their detail, and the approval and restricted-update risks are dropped, since a person merges each PR.

A repository that has not adopted yet has no caller to read a mode from, so it is judged as `unattended`. To plan its rollout as `human-only`, pass `--merge-mode human-only`. The flag applies only to repositories with no caller workflow, and never overrides a caller's own mode. Its record shows `merge_mode.source` as `flag`, each `na` detail says the mode was declared by the flag, and the table marks the mode with `*`.

### Output

`--out-dir` always receives `repos.jsonl`, one JSON record per repository, plus a `run.json` describing the run. `--format` selects the rendered views: `table`, `team`, `summary`, `csv` or `jsonl`, and is repeatable. `--from-jsonl` re-renders a previous run's artifact and issues no API call at all. The default `--out-dir` is `$XDG_STATE_HOME/dependabot-auto-merge/audit` (`~/.local/state/dependabot-auto-merge/audit` when `XDG_STATE_HOME` is unset), so a run never writes into the checkout you start it from.

Filters apply to the views, not the artifact: `--team`, `--status`, `--wave`, `--has-dependabot-config`.

The run exits 1 when it cannot vouch for its own coverage: the rate brake tripped, a repository could not be probed (worker errors are copied to `probe-errors.log` in the output directory), or, with `--org`, the organisation's own repository listing could not be read to check the sweep against. The records are still written, and anything not read is `unknown`.

### Team ownership

With `--org`, the audit guesses an owning team for each repository: the smallest team holding admin or maintain, after dropping bot teams by name and org-wide teams by size (`--max-team-size`, default 25% of the in-scope repositories). Use `--explain-owners` to see why each team was kept or dropped, and [`scripts/audit-team-overrides.tsv`](scripts/audit-team-overrides.tsv) to correct the cases it gets wrong. A repository the heuristic cannot place is reported as unassigned, never guessed.

When no team holds admin or maintain, as on a repository that grants only an org-wide team, the audit falls back in order, and `owner.source` says which answer it used:

- **`grant`.** With `--repo`, the repository's own team list, which needs an admin token. An `--org` run has already read every grant from the team index.
- **`codeowners`.** The team that owns `*` in `CODEOWNERS` (`.github/`, the root, then `docs/`, the first one found), taking the last `*` rule as GitHub does. Without a `*` rule, the team that owns the most rules.
- **`committers`.** The team whose members wrote most of the last 30 commits, leaving out bots and teams of more than 25 members. This is a guess from activity, not a grant, and `owner.candidates` lists the next two.

A `CODEOWNERS` team the host does not have is listed in `owner.codeowners_missing` and reported as the `codeowners_team_missing` risk, since GitHub silently requests no review from it. A secret team you are not in looks the same as a missing one.


## Inputs

| Input | Type | Default | Description |
|-------|------|---------|-------------|
| `event-name` | string | **required** | Pass `${{ github.event_name }}` — routes jobs to the correct trigger. |
| `cvss-threshold` | string | `'7.0'` | Minimum CVSS score for Gate 2. Float string, e.g. `'6.5'`. |
| `compatibility-threshold` | number | `80` | Minimum compatibility score % for Gate 3 (direct deps only). |
| `age-days` | number | `7` | Days a PR must be open before the scheduled job merges it. |
| `merge-method` | string | `'squash'` | `squash`, `merge`, or `rebase`. |
| `merge-mode` | string | `'unattended'` | `unattended` or `human-only`. See [Merge modes](#merge-modes). Any other value fails preflight. From v1.9. |
| `fast-track-label` | string | `'security-fast-track'` | Marker label applied when a person enables auto-merge on a PR. Applying it by hand does nothing. |
| `review-label` | string | `'sirt-review-required'` | Label applied when a PR fails a gate. |
| `pending-label` | string | `'auto-merge-pending'` | Label applied when a PR passes all gates. In `unattended` mode the scheduled job merges it after the age gate. In `human-only` mode a person reviews and merges it. |
| `review-team` | string | `''` | GitHub team slugs (`org/team`), comma- or space-separated, @-mentioned when a PR needs a person. That is the routing comment in `unattended` mode, and the ready and failing-checks comments in `human-only` mode. A leading `@` is optional. A bare username still gets a mention, with a warning, since callers before v1.10 had no other way to name a person. Optional, but without it or `review-users` nobody is told. |
| `review-users` | string | `''` | GitHub usernames, comma- or space-separated, @-mentioned in the same comments as `review-team`. A leading `@` is optional. Set it alone or with `review-team`. From v1.10. |
| `runner` | string | `''` | Optional. Runner labels for every job, as a JSON array such as `'["self-hosted","secex","gha-runner-2cpu-4gb"]'`. Empty picks `ubuntu-latest` on github.com and a SecEx runner on github.a8c.com. |
| `telemetry` | boolean | `true` | Send telemetry to WordPress.com. Needs `id-token: write` from the caller. `false` sends nothing. See [Telemetry](#telemetry). From v1.12. |
| `telemetry-url` | string | `'https://public-api.wordpress.com/wpcom/v2/dependabot-auto-merge/telemetry'` | Where telemetry events are sent. Must be https, or nothing is sent. Empty uses the default. From v1.12. |

## Secrets

| Secret | Required | Description |
|--------|----------|-------------|
| `app-client-id` | No | Client ID of a GitHub App with **Dependabot alerts: Read**, which GitHub Enterprise Server callers need. With `app-private-key`, the Gate 1 alerts lookup mints a token from the App, scoped to the calling repository, and uses it ahead of `token`. Pass it from an Actions secret. From v1.8. |
| `app-private-key` | No | Private key of that App. Pass it from an Actions secret. From v1.8. |
| `token` | No | Token used to read Dependabot alerts, by the Gate 1 alerts lookup, when no App is passed. A fine-grained token needs **Dependabot alerts: Read** only. Falls back to `GITHUB_TOKEN` when not passed, which reads alerts on github.com when the caller grants `vulnerability-alerts: read`, and cannot read them on GitHub Enterprise Server. |
| `telemetry-endpoint` | No | Deprecated. Used by v1.10 and v1.11 only, and ignored from v1.12, which sends telemetry to the `telemetry-url` input with an OIDC token. Remove it when you re-pin. |
| `telemetry-token` | No | Deprecated. Used by v1.10 and v1.11 only, and ignored from v1.12. Remove it when you re-pin. |

## Customisation examples

Lower the CVSS threshold and shorten the age gate:

```yaml
with:
    event-name: ${{ github.event_name }}
    cvss-threshold: '6.5'
    age-days: 3
```

Use a different merge method and tag a review team:

```yaml
with:
    event-name: ${{ github.event_name }}
    merge-method: 'merge'
    review-team: 'my-org/security-team'
```

Leave every merge to a person, and tell the owning team about each PR that needs one:

```yaml
with:
    event-name: ${{ github.event_name }}
    merge-mode: 'human-only'
    review-team: 'my-org/my-team'
```

Mention two teams and a person on each PR that needs review:

```yaml
with:
    event-name: ${{ github.event_name }}
    review-team: 'my-org/security-team, my-org/my-team'
    review-users: 'octocat'
```

An entry that is not a valid team slug or username, such as a team without its org, is skipped with a warning in the run log. Each team or person is mentioned once.

Use custom label names:

```yaml
with:
    event-name: ${{ github.event_name }}
    fast-track-label: 'fast-track'
    review-label: 'needs-security-review'
    pending-label: 'dependabot-approved'
```

## Permissions

The calling job must declare:

```yaml
permissions:
    pull-requests: write        # label and comment on PRs, read auto-merge state
    contents: write             # merge PRs
    statuses: write             # record and read eligibility evidence
    id-token: write             # send telemetry with an OIDC token
    vulnerability-alerts: read  # github.com only: read Dependabot alerts with GITHUB_TOKEN
```

These are the minimum required, except `id-token: write`, without which the workflow runs the same and sends no telemetry. Leave out `vulnerability-alerts` on GitHub Enterprise Server, which fails to parse it. From v1.12 the workflow has no permissions block of its own, so its jobs get every scope the caller grants. Grant no more than these. The fast-track check reads the PR's auto-merge state through the pulls API, which `pull-requests` covers. If your repo uses a restrictive default permissions policy, set them explicitly on the job as shown in the usage example above.

**`statuses: write` is a breaking change for callers pinned at v1.6 or earlier.** Add it to both `permissions` blocks when you re-pin. A caller that still grants `security-events: read` can keep it, since the workflow no longer requests it. Without `statuses: write` GitHub refuses to start the reusable workflow, because a called workflow cannot hold a permission its caller did not grant. The workflow writes a `dependabot-auto-merge/eligibility` commit status when a PR passes the gates, and the scheduled merge will not act on a PR without one. See [How it works](#scheduled-merge-job-triggers-on-schedule) for why a label is not enough.

### When the token cannot read Dependabot alerts

On github.com, the workflow's `GITHUB_TOKEN` reads Dependabot alerts when the caller grants `vulnerability-alerts: read`, as in [step 1](#1-create-the-caller-workflow-in-your-repo). On GitHub Enterprise Server it cannot. Without the grant, an App or a `token` secret, the alerts API returns a 403 and the Gate 1 step fails the job with `Resource not accessible by integration`. Pass a GitHub App, or a token, that can read them.

If the lookup succeeds but the later Dependabot alerts API call fails, what happens depends on why the API was called:

- **PR metadata named no advisory.** The API is the only advisory source, so the Gate 1 fallback step fails the job.
- **PR metadata named an unscored advisory.** The API call is a best-effort attempt to recover a real score, so a failure only logs a warning and the PR goes to human review, exactly as if the API had never been consulted. The job stays green.

#### A GitHub App (from v1.8)

The [github.a8c.com caller](#on-githuba8ccom) passes an App's client ID and private key. A github.com caller can pass one too, and the workflow uses it ahead of `GITHUB_TOKEN`. Just before the alerts lookup, the workflow mints a token from them with `actions/create-github-app-token`. The token reads Dependabot alerts in the calling repository only and expires within the hour. The caller cannot mint the token itself and pass it in, because a job that calls a reusable workflow has no steps, and GitHub drops job outputs that hold secrets.

1. Create a GitHub App owned by the organisation, with one repository permission, **Dependabot alerts: Read**, and no webhook.
2. Install it on the organisation, on all repositories or on the ones that call this workflow.
3. Store its client ID as `DEPENDABOT_APP_CLIENT_ID` and a private key as `DEPENDABOT_APP_PRIVATE_KEY`, as organisation **Actions** secrets. The caller runs on `pull_request_target`, which reads Actions secrets even when Dependabot triggers it. The same values stored only as Dependabot secrets reach the workflow empty, and it falls back to `token` or `GITHUB_TOKEN`.

When both secrets are passed and the token cannot be minted, for example because the App is not installed on the repository, the job fails at the minting step with the action's error. It does not fall back to `token`.

#### A token

A PAT, or a fine-grained token with **Dependabot alerts: Read** on the target repo, still works. The workflow uses it when no App is passed. v1.7 also passed the secret to `dependabot/fetch-metadata`, so on a private repo a token scoped to alerts alone failed that step with `Resource not accessible by personal access token` when it listed the PR's commits. From v1.7.1, fetch-metadata uses `GITHUB_TOKEN` and the secret needs alerts access only:

```yaml
jobs:
    dependabot-auto-merge:
        uses: Automattic/dependabot-auto-merge-action/.github/workflows/dependabot-auto-merge.yml@<sha> # v1.12
        permissions:
            pull-requests: write
            contents: write
            statuses: write
        with:
            event-name: ${{ github.event_name }}
        secrets:
            token: ${{ secrets.DEPENDABOT_ALERTS_TOKEN }}
```

Store it as a repository or organisation secret named `DEPENDABOT_ALERTS_TOKEN` (or any name you prefer) and reference it in `secrets.token`.

#### What the audit checks

`scripts/audit-readiness.sh` reads the secrets the job that calls this workflow passes.

- **App secrets.** Each one must exist as an Actions secret, at repo or organisation level. A caller that passes only one of the two fails.
- **Token.** It confirms an Actions secret by that name exists, at repo or organisation level.
- **Neither.** The workflow falls back to `GITHUB_TOKEN`. On github.com the check passes when the calling job is granted `vulnerability-alerts: read`, and fails otherwise. The job's own permissions block decides, or the workflow-level block when the job has none. On GitHub Enterprise Server it fails.

On github.com a secret that does not exist reaches the workflow empty, so the grant still lets `GITHUB_TOKEN` read alerts, and the check passes.

Values are never readable, only names, and listing repository secrets needs admin, so without it the check reports `unknown` rather than a failure.

## Troubleshooting

### A PR was routed for review with "advisory metadata (CVSS) was unavailable"

GitHub sometimes returns `0.0` as the CVSS score for a matched advisory. That is not a severity rating — it means the advisory carries no CVSS v3 vector, usually because it was published recently and has not been scored yet. Branch rewrites can also rematch a PR against a newer, unscored advisory.

The workflow treats as missing metadata every zero-like score (empty, `0`, `0.0`, `00`, `.00`), every value it cannot parse as a number, and anything above `10`. From v1.6 it first tries to recover a real score. An unscored advisory in PR metadata sends the PR through the Dependabot alerts API, which often holds a score for the same advisory before it reaches PR metadata. Only that advisory counts, never another open alert on the same package. Only when that finds nothing better, because no applicable open alert exists for the advisory or the call failed (expect one warning annotation per such PR), does the PR fail closed. It gets `review-label` and a comment naming the score GitHub reported, where there was one. It never reads `0.0` as "below the threshold", because that would describe an unscored advisory as a safe one. Failing closed ships from v1.5 (v1.4 and earlier described an unscored advisory as below-threshold); the recovery attempt ships from v1.6.

What to do: check the advisory yourself. If it is a real high-severity fix, enable auto-merge on the PR; the workflow records who did so in an audit comment. Nothing re-evaluates a PR when an advisory is scored later — the gates only re-run on a new PR event, so a stalled PR needs either auto-merge enabled by hand or a push.

### I enabled auto-merge but no audit comment appeared

The workflow posts the comment when it next runs on the PR. It runs at once only if the caller workflow lists `auto_merge_enabled` under the `pull_request_target` types, as the template above does. Without it, the comment and the marker label arrive on the PR's next event, such as a Dependabot rebase. The auto-merge itself is GitHub's and does not wait for the workflow.

If a run did happen and its evaluation job reports "Cannot read the auto-merge state", it stopped before acting on anything. Re-run it once the API is reachable.

### The scheduled job skips a PR labelled `auto-merge-pending`

The run shows a warning naming the PR and its head commit. The scheduled merge needs a `success` status in the `dependabot-auto-merge/eligibility` context on the PR's current head, and the label alone is not enough. Common causes:

- The pending label was applied by hand. That is expected to be refused.
- Dependabot pushed a new commit and that commit's evaluation has not passed, or failed before it finished. Check the evaluation run for that push.
- The PR was labelled pending before you upgraded to a version that records evidence, so no status exists yet.

What to do: trigger a fresh evaluation. Any new PR event does it, such as applying a label or asking Dependabot to rebase. If the gates pass, the status is written and the next scheduled run merges the PR.

### A PR was routed for review with "the PR includes a major version update"

From v1.10 a security PR that takes any dependency across a major version goes to review, even when its CVSS and compatibility score pass. Before v1.10 the workflow never read Dependabot's `update-type`, so such a PR could merge unattended.

What to do: read the dependency's changelog for breaking changes and check the PR's CI. If it is safe to merge, enable auto-merge on the PR with the button or `gh pr merge --auto`.

### A PR was routed for review with "the compatibility score for ... was unavailable"

Dependabot publishes a compatibility score only for updates it has enough CI data on, and fetch-metadata reports a missing score as `0`. It also reports `0` when it cannot reach `dependabot-badges.githubapp.com`, which is what happens on github.a8c.com when the caller's `SECEX_EGRESS_RULES` does not list that host. The audit reports this as the `compat_score_unreachable` risk. The workflow treats `0`, and anything that is not a whole number from 1 to 100, as no score, so the PR goes to review rather than reading as a 0% score. In a grouped update every direct dependency needs a score, and the comment names the first one without.

Before v1.7 the compatibility lookup was never enabled and Gate 3 never ran, so direct-dependency PRs went to `pending-label` with no compatibility check. Expect more reviews of this kind after upgrading.

What to do: check the update yourself, and if it is safe to merge, enable auto-merge on the PR with the button or `gh pr merge --auto`.

### A security PR got no label at all

The workflow found no open Dependabot alert that applies to the update, so it treated the PR as a routine version update. An alert applies only when all of these match an updated dependency:

- **Package name**, exactly.
- **Ecosystem.** Dependabot's package manager (`npm_and_yarn`, `go_modules`, `gradle`) is mapped to the alerts API ecosystem (`npm`, `go`, `maven`). Managers with no advisory database ecosystem, such as `docker` or `terraform`, never match.
- **Manifest directory.** The alert's manifest sits in the directory Dependabot updated or anywhere below it. An alert in an unrelated subfolder can send a routine PR to review, which is the safe error. For GitHub Actions, workflow files under that directory's `.github/workflows` count too.
- **Version.** The new version is at or above the advisory's first patched version. Only plain dotted numbers such as `4.17.21` are compared. A pre-release or qualified version (`4.18.0-beta.1`, `32.1.0-jre`, `1.0.post1`), or an advisory with no patched release, cannot be compared across ecosystems reliably, so it does not match.

The Gate 1 fallback step log says how many open alerts named an updated package without applying to it. Review those PRs by hand.

### A PR carries both `auto-merge-pending` and `sirt-review-required`

The labels are mutually exclusive states, and from v1.6 the workflow enforces that: routing to review removes the pending label, marking pending removes the review label, and the scheduled merge skips any PR carrying the review label even if a stale pending label survives. Callers pinned at the v1.5 SHA or earlier get none of this — a PR that passed the gates and later failed them (a branch rewrite rematching different advisories, typically) keeps both labels, and their scheduled job treats it as an auto-merge candidate. Remove the stale pending label by hand and re-pin.

## How it works

### `preflight` job (runs first on both triggers)

Verifies the repo is actually configured for auto-merge before either merge path runs, and fails fast with actionable errors instead of letting `gh pr merge --auto` fail late (or silently never queue). Two checks:

1. **"Allow auto-merge" is enabled** on the repo. Disabled → the job fails with an error pointing at the setting.
2. **The default branch has named required status checks** — ruleset-based checks are verified first; if none, the job falls back to classic branch protection. A ruleset or protection rule that turns status checks on but names none does not count. No named check anywhere → the job fails.

Two cases warn and continue instead of failing, because the condition is unverifiable rather than known-bad:

- The token cannot see the "Allow auto-merge" setting (it's only returned to tokens with push access).
- The branch has classic protection, the host's branch endpoint carries no protection summary, and the token cannot read the details (the endpoint requires admin — the standard `GITHUB_TOKEN` limitation). Migrating to rulesets makes this fully verifiable.

In `human-only` mode both checks warn instead of failing, since the workflow merges nothing and a failed preflight would also stop the gates and the review routing. A scheduled run in that mode skips preflight and the scheduled merge altogether. A `merge-mode` other than `unattended` or `human-only` fails preflight on every run.

A red preflight is intentional: it surfaces a repo where auto-merge could never have worked. It adds roughly 10–20 seconds of runner spin-up per Dependabot event.

### `evaluate-pr` job (triggers on `pull_request_target`)

Runs on every opened/updated/labelled Dependabot PR, and when a person enables auto-merge on one, after preflight passes. Evaluations of the same PR run one at a time. A newer event waits for the running one rather than cancelling it part-way.

1. **Fast-track check** — read the PR's auto-merge state. If a person (any login other than `github-actions[bot]`) has enabled auto-merge, GitHub has already checked that they can merge, so the workflow posts a one-time audit comment (who enabled it, UTC timestamp, workflow-run link), applies the `fast-track-label` as a marker, and exits. The comment is deduplicated via a hidden HTML marker, so repeated PR events never re-post it. An auto-merge the scheduled job queued, or one with no readable enabler, goes through the gates below. A failed read fails the run rather than guessing.
2. **Gate 1.** `dependabot/fetch-metadata` runs first, with `compat-lookup` on and its alert lookup off. On github.a8c.com it runs from the `third-party-actions` mirror. The path is chosen at run time through a small local action, because github.a8c.com refuses to start a workflow that names an action it does not mirror, even in a job that would be skipped. The Dependabot alerts API supplies the advisory. If PR metadata names a GHSA ID with an unusable CVSS, the API is consulted again for a real score. Open alerts count only when they apply to an updated dependency, by package name, ecosystem, manifest directory and patched version (see [A security PR got no label at all](#a-security-pr-got-no-label-at-all)). When PR metadata named an advisory, only that advisory counts, so a package with several open alerts cannot lend a score from a vulnerability this PR leaves in place.
3. **Resolve the effective CVSS** — prefer the fetch-metadata score, then the alerts-API score. A score that is empty, non-numeric, numerically zero (`0`, `0.0`, `00`, `.00`), or above `10` is treated as missing metadata: the PR skips Gate 2 and goes straight to `review-label`, and the comment names the score GitHub reported.
4. **Gate 2** — require CVSS ≥ `cvss-threshold`.
5. **Gate 3.** Require compatibility score ≥ `compatibility-threshold`% for every direct dependency in the PR. Whether a PR has any is read from fetch-metadata's `dependency-type`, never from which Gate 1 path found the advisory. A PR of only indirect dependencies passes this gate, since fetch-metadata cannot score them, unless it also changes a `package.json` or `composer.json`. Gate 3 reads the PR's diff of those manifests, because Dependabot sometimes bumps direct dependencies to fix an indirect one and fetch-metadata does not list them. Such an unlisted change, a manifest diff GitHub does not send, or a missing score routes the PR to `review-label`.
6. **Gate 4.** Require that no updated dependency crosses a major version. Read from fetch-metadata's `update-type` and from each entry's `updateType` in `updated-dependencies-json`, so a grouped PR with one `version-update:semver-major` entry routes to `review-label`, and the comment names each major bump with its versions. When both Gate 3 and Gate 4 fail, the comment names the major bump. Metadata that cannot be read routes the PR to review too.
7. Apply `review-label` and remove `pending-label` if any gate fails; apply `pending-label` and remove `review-label` if all pass. The two labels are mutually exclusive states — a re-evaluated PR always ends up with exactly one.
8. **Record the verdict on the head commit.** A pass writes a `success` commit status with the context `dependabot-auto-merge/eligibility` on the commit just evaluated. Any other outcome, including a run that errored before Gate 2 reported, writes `failure` over an earlier `success` on the same commit. A commit with no earlier `success` gets no status at all, so routine updates do not show a red status.

### `scheduled-merge` job (triggers on `schedule`)

Runs on the cron you define in the caller, after preflight passes, and only when `merge-mode` is `unattended`. Finds open PRs labelled `pending-label` that are older than `age-days` days and merges each one GitHub would merge now — excluding any that also carry `review-label`, so a stale pending label can never put a human-review PR back in the merge set. That exclusion ignores case, matching how Actions, `gh pr edit` and `gh pr list --label` compare labels, so a `review-label` input whose casing differs from the repository label still excludes the PR.

The labels only choose candidates. They are not proof a PR passed, because a triage user can apply `pending-label` or remove `review-label`, and evaluation never touches the labels of a routine version update. Each candidate merges only when the latest `dependabot-auto-merge/eligibility` status from `github-actions[bot]` on its current head commit is `success`. That status comes from evaluate-pr alone. Creating one takes `statuses: write`, which triage users do not have, and it belongs to one commit, so evidence for an earlier head does not carry over to a new one. A candidate with no evidence, or withdrawn evidence, is skipped with a warning. A failed status lookup skips the PR and fails the job, as a failed merge does.

The job merges directly rather than enabling auto-merge, so nothing it starts can outlive the evidence it checked. It reads the PR's merge state from the pulls API and merges only a PR that is `clean`, `has_hooks` or `unstable`, the states `gh` itself treats as mergeable at once. Any other state, such as `blocked` while a required check runs or a required review is missing, skips the PR until the next run. The merge is pinned to the head commit whose evidence was just checked with `--match-head-commit`, so a commit pushed in between makes GitHub refuse it. A PR whose auto-merge a person already enabled is skipped, since GitHub merges it on its own.

Two other designs were considered. A check run from a dedicated job would need `checks: read` to read back on private repos, a new permission all the same, and its name carries the caller's job name as a prefix that this workflow cannot know. Re-running the gates in the scheduled job is not possible, because `dependabot/fetch-metadata` only runs on a pull request event.

A merge made with `GITHUB_TOKEN` does not start other workflows, so a workflow that runs `on: push` to the default branch, such as a dev build, does not run after this job merges a PR. GitHub does this to stop workflows triggering each other in a loop. To run one after a scheduled merge, add a `workflow_run` trigger for this workflow to it:

```yaml
on:
    push:
        branches: [trunk]
    workflow_run:
        workflows: ['Dependabot auto-merge']
        types: [completed]
```

`workflow_run` runs on the default branch, so it builds what the merge just landed. It also fires after runs that merged nothing, so check `github.event.workflow_run.conclusion` or the commit if that matters. A PR a person merges, or one GitHub merges after a person enabled auto-merge, starts `push` workflows as usual.

Limits of the evidence: any other workflow in your repo that holds `statuses: write` and uses `GITHUB_TOKEN` also writes as `github-actions[bot]`, so it could write this context. Only people who can already change workflows can set that up.

### `notify-failing` job (triggers on `schedule` in `human-only` mode)

Runs on the caller's cron, only when `merge-mode` is `human-only`, where nothing merges on a schedule and a security fix that fails CI can otherwise sit open with nobody told. From v1.10.

1. List the open Dependabot PRs and read the checks on each one's head commit. A check counts when the default branch requires it, by ruleset or classic protection. When no check is named, every failing check counts. The workflow's own `dependabot-auto-merge/eligibility` status never counts.
2. Read the open Dependabot alerts, with the same App, `token` secret or `GITHUB_TOKEN` as the Gate 1 fallback. An alert counts for a PR when the PR's title or body names its package and its ecosystem matches the PR's branch. fetch-metadata, which the gates read first, only runs on a pull request event. A failed read fails the job.
3. Comment on each failing PR that would fix a high or critical alert, mentioning `review-team` and `review-users`. The comment names the failing checks and the alerts, and the other open Dependabot PRs that fail the same check, since one check failing everywhere points at the repository rather than at the update. A hidden marker holds the head commit, so each head gets one comment, and a later run at the same head posts nothing. The job summary lists every failing PR, grouped by check.

The job reads checks with `GITHUB_TOKEN`, which has no `checks` permission, so no caller needs a new one. Commit statuses, which TeamCity and most external CI write, come back with their names. A GitHub Actions check run comes back unreadable, but the commit's combined state still counts it. So a failing check run is still caught, and the comment names the required checks it could be. When a readable check that is not required also fails, either could be the cause, so the comment says the PR may fail a required check.

## Telemetry

Each job except `notify-failing` and `reconcile-prs` ends with a "Record telemetry" step. It builds one event per job, or one per PR from the scheduled merge, to the contract in [`docs/telemetry/`](docs/telemetry/schema.md), and writes it to the job log, on a line starting `telemetry: `, and to the job summary.

From v1.12 an event is sent when the caller grants `id-token: write`, as the README callers do, and does not set `telemetry: false`. The step asks GitHub for an OIDC token with the audience `wpcom-dependabot-auto-merge-telemetry` and sends it as a Bearer token to `telemetry-url`. Its default, `https://public-api.wordpress.com/wpcom/v2/dependabot-auto-merge/telemetry`, is a wpcom REST route that writes each event to Logstash under `feature:dependabot_auto_merge`. No secret is involved. The endpoint checks GitHub's signature, that the token was issued to this workflow at a release commit in an Automattic or WooCommerce organisation, and that the event's `repo`, `github_host` and `event_id` match the repository and run the token names. A token lasts about five minutes, so a step that sends for longer asks for a new one.

v1.10 and v1.11 sent events with the `telemetry-endpoint` and `telemetry-token` secrets instead. v1.12 still declares them, so a caller that passes them does not fail, but it ignores them.

Each event is posted with `curl --max-time 10 --retry 2`. The log shows the HTTP status of each send and nothing else, never the response body or a token. When GitHub gives no token, the log says so and the event is not sent. Every event carries an `event_id`, and the endpoint drops one it has already written, so a retried send is counted once. A re-run has a new run attempt, so its events count.

The step runs whatever the job's result, so a failed run is still counted, and it can never fail the job, even when the endpoint is down or rejects the event.

On github.a8c.com, SecEx runners send nothing to a host the caller does not list in `SECEX_EGRESS_RULES`, so the caller lists `public-api.wordpress.com`, or the host of its `telemetry-url`. The audit reports a caller that grants `id-token: write` without that host as the `telemetry_unreachable` risk.

To turn telemetry off for one repo, pass `telemetry: false`. Leaving out `id-token: write` also sends nothing, and the audit reports it as the `telemetry_off` risk.

Every event carries the caller's `merge-mode` as `merge_mode`. In `human-only` mode a preflight finding is a `preflight_warn` with the same reason, `auto_merge_disabled` or `no_required_checks`, that fails preflight in `unattended` mode. A mode other than the two is a `preflight_fail` with `invalid_merge_mode`, and its event carries no `merge_mode`. A scheduled run in `human-only` mode skips preflight and the scheduled merge, so it records nothing. The `notify-failing` job sends no event either.

To check an event against the contract, copy it from the log into a file as `{"name": <event>}` and run `node docs/telemetry/validate.mjs <file>`.

## Security notes

- The workflow only acts on PRs authored by `app/dependabot`.
- The fast-track label never enables auto-merge. A person bypasses the gates by enabling auto-merge themselves, which GitHub allows only for write, maintain, or admin and records on the PR timeline.
- Every fast-track leaves an audit comment on the PR as well, so gate bypasses are attributable after the fact.
- The scheduled merge trusts a commit status on the PR's current head, not its labels. Triage users can change labels but cannot write statuses.
- The scheduled merge never enables auto-merge, and it refuses a head commit that was not the one evaluated.
- The `pull_request_target` trigger gives the workflow write access to the base repo; acting on trusted bot authors only is the standard mitigation.
- The workflow has no permissions block, so its jobs hold exactly what the caller grants. The Gate 1 alerts lookup and the failing-PR notice read alerts with a token minted from the caller's GitHub App, with `secrets.token`, or with `GITHUB_TOKEN` when a github.com caller grants `vulnerability-alerts: read`.
- The minted App token is scoped to the calling repository and to Dependabot alerts read, expires within the hour, and reaches only the alerts lookup. The App's private key reaches only the pinned `actions/create-github-app-token` step.
- The `token` secret reaches only the workflow's own `gh` calls, not `dependabot/fetch-metadata`, which gets `GITHUB_TOKEN`. Scope it to Dependabot alerts, read only.

## Development

Development happens on github.a8c.com, where branches, pull requests, reviews and CI run. This repo on github.com is a mirror. Its `main` and tags change only when a release is published, and each release is a copy of the github.a8c.com one. Pull requests opened on github.com are moved to github.a8c.com. [docs/releasing.md](docs/releasing.md) has the release steps.
