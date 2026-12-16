# Telemetry contract

Machine-checked. `node docs/telemetry/validate.mjs` validates every example in `examples.json` against `event-schema.json`, against the log2logstash whitelist, and against the field types `feature:ai_review` already writes into the same index. The bats suite runs it in both directions, so `bats tests/telemetry-contract.bats` is the shorter command.

```
Checked 20 example payloads against 16 declared outcomes.
Largest body 764 bytes, cap 8192.
No problems found.
```

Sources read rather than assumed, both on github.a8c.com:

- `wpcom` at `wp-content/lib/log2logstash/log2logstash.php` for the allowed parameters and the type casts.
- `wpcom` at `wp-content/rest-api-plugins/endpoints/ai-review-telemetry.php`, added in PR 219949, for the existing field types in the shared index.

The outcomes and fields describe the workflow as of v1.9. The contract was first drafted against v1.6, and the revision is described under "What changed since the first draft" below.

## Request

The RFC settled on a new authenticated wpcom endpoint of our own. The existing `/logstash` endpoint was rejected because it has no auth, sets no retention, and accepts no `success`, `duration` or `url`.

```
POST https://public-api.wordpress.com/wpcom/v2/dependabot-auto-merge/telemetry
Content-Type: application/json
Authorization: Bearer <GitHub Actions OIDC token>
```

From v1.12 the workflow sends a GitHub Actions OIDC token with the audience `wpcom-dependabot-auto-merge-telemetry`, and sends nothing unless the caller grants `id-token: write` and leaves the `telemetry` input on. The URL above is the default of the `telemetry-url` input. The endpoint accepts a token only from the github.com or github.a8c.com issuer, for a repository in an allowed organisation, issued to this repository's `dependabot-auto-merge.yml` at a release commit. The event's `repo`, `github_host`, and the run ID and attempt in `event_id`, must match the token's claims.

v1.10 and v1.11 sent `X-Dependabot-Auto-Merge-Token: <token>` instead, from the `telemetry-endpoint` and `telemetry-token` secrets. The endpoint accepts both until the shared token is retired.

One event per job, and one per PR from the scheduled job. Body cap 8 KiB, and the largest example is 764 bytes. Responses are 200 for an accepted event including one reporting a failure, 400 for a validation error, 403 for a refused token or an event that does not match its claims, 413 over the cap.

A passing example, the case where every gate cleared:

```json
{
  "feature": "dependabot_auto_merge",
  "source": "dependabot-auto-merge",
  "outcome": "pending",
  "job": "evaluate_pr",
  "repo": "Automattic/some-repo",
  "github_host": "github.com",
  "ci_provider": "github_actions",
  "build_url": "https://github.com/Automattic/some-repo/actions/runs/1234567897",
  "event_id": "github.com-1234567897-1-evaluate_pr",
  "event_action": "opened",
  "duration": 15.8,
  "pr": "487",
  "pr_head_sha": "5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f7081",
  "ghsa_id": "GHSA-gggg-hhhh-iiii",
  "gate1_source": "alerts_api",
  "dependency_names": "webpack",
  "dependency_type": "direct:production",
  "alerts_credential": "app",
  "cvss_reported": "9.8",
  "cvss_effective": 9.8,
  "cvss_threshold": 7.0,
  "compat_score": 94,
  "compat_threshold": 80,
  "compat_dependency": "webpack"
}
```

## Outcomes

Sixteen, each pinned to one job.

- Preflight: `preflight_pass`, `preflight_warn`, `preflight_fail`
- Evaluation: `fast_track`, `no_advisory`, `cvss_unavailable`, `below_cvss_threshold`, `major_version_update`, `compat_unavailable`, `below_compat_threshold`, `pending`, `evaluate_error`
- Scheduled merge: `scheduled_merge_merged`, `scheduled_merge_skipped`, `scheduled_merge_failed`, `scheduled_merge_evidence_unreadable`

`major_version_update` is new in v1.10. Gate 4 sends a PR to review when any updated dependency crosses a major version, and the outcome is counted ahead of Gate 3's two, so a major bump with a low compatibility score reports this one. Gate 4 also fails closed when it cannot read `updated-dependencies-json`, and only that case carries a `fail_reason`, `metadata_unreadable`.

`success` is false for four of them, `preflight_fail`, `evaluate_error`, `scheduled_merge_failed` and `scheduled_merge_evidence_unreadable`. A PR routed to human review is the action working correctly, so every gate outcome stays `success: true` and `severity: info`. That keeps a review-routing spike out of any failure alert, and `cvss_unavailable` gets its own panel and its own alert instead.

## event_id

Every event carries an `event_id`, built as `<github_host>-<run_id>-<run_attempt>-<job>`. The scheduled job sends one event per PR, so its events add `-<pr>`.

- `github.com-1234567897-1-evaluate_pr`
- `github.com-1234567898-1-scheduled_merge-487`

The endpoint drops an event whose `event_id` it has already written, and still answers 200. curl retries on a timeout, a refused connection, or a 408, 429 or 5xx response, so without this a retry after a lost response would write the event twice. A retry reuses the ID. A re-run of the workflow gets a new `run_attempt`, so its events are new ones and are counted.

The validator checks that each part matches the field it repeats (`github_host`, the run in `build_url`, `job` and `pr`), and that no two examples share an ID.

## Merge mode

v1.9 added the `merge-mode` input, and every job's event carries it as `merge_mode`, either `unattended` or `human-only`. The field is optional, since a caller older than v1.9 has no mode to report.

The mode changes what preflight reports.

- In `human-only` mode nothing merges unattended, so "Allow auto-merge" being off or the default branch naming no required check is a warning, not a failure. The event is `preflight_warn` with `fail_reason` `auto_merge_disabled` or `no_required_checks`, the same reasons `preflight_fail` uses in `unattended` mode. The `preflight_warn_human_only` example shows one.
- A mode other than the two fails preflight on every run, as `preflight_fail` with `invalid_merge_mode`.
- A scheduled run in `human-only` mode skips preflight and the scheduled merge at the job level, so it sends no event at all. Since v1.10 that run posts the failing-checks notice instead, which also sends no event.

`preflight_warn` reports `preflight_warned` as its message. It was `preflight_unverifiable`, which stopped being true once a warning could mean a known finding in `human-only` mode rather than a setting the token cannot see.

## Four outcomes the gate sequence does not suggest

- **`compat_unavailable`.** Gate 3 fails closed when no direct dependency carries a usable score, which is a different signal from a score below the threshold. fetch-metadata writes `0` both when it cannot reach `dependabot-badges.githubapp.com` and when Dependabot has no score, so `0` is missing data rather than a 0% score. This counts the unscored, exactly as `cvss_unavailable` does for advisories. Since v1.10 Gate 3 also fails closed when the PR changes direct dependencies that fetch-metadata did not list, since those have no score. Four reasons cover that: `pr_files_unreadable` when the changed files could not be read, `manifest_diff_missing` when GitHub sent no diff for a manifest, `unlisted_direct_changes` when a manifest changes a direct dependency fetch-metadata left out, and `indirect_manifest_change` when an indirect-only PR changes a manifest.
- **`evaluate_error`.** The emitter runs under `always()`, so it fires on a run that errored before reaching a verdict. Without its own outcome those runs are either lost or miscounted as a gate decision. Its reasons include `app_token_mint_failed`, since v1.8 fails the job rather than fall back when a caller passes an App that cannot mint.
- **`scheduled_merge_skipped`.** A candidate left for a later run, which is the action working, not a failure. The reason says which: `no_eligibility_evidence`, `eligibility_withdrawn`, `not_mergeable_yet` when GitHub reports branch rules not yet met, or `auto_merge_enabled` when a person already enabled it.
- **`scheduled_merge_evidence_unreadable`.** The job could not read the eligibility status or the merge state, so it did not merge, and the job fails. `success: false`.

## What changed since the first draft

The first draft (github.com #41) was written against v1.6 and the QAO-765 to QAO-768 stack. Three later changes removed decision points it described.

- **Fast-track is a person enabling auto-merge.** Since v1.7 the label no longer triggers anything. A person enables auto-merge, GitHub checks their permission, and the workflow posts an audit comment. There is no authorization check left to refuse, so `fast_track_role`, `fast_track_refused` and `fast_track_refusal_reason` are gone, and `fast_track_actor` is the login that enabled auto-merge. `event_action` gains `auto_merge_enabled`.
- **The scheduled job merges directly.** It calls `gh pr merge --match-head-commit` and never enables auto-merge, so nothing it queues can outlive its evidence. `scheduled_merge_enabled` becomes `scheduled_merge_merged`. `scheduled_merge_revoked`, `scheduled_merge_revoke_failed`, `auto_merge_revoked` and `revoke_reason` are gone. An evaluation that withdraws an earlier success status reports `eligibility_withdrawn: true` instead.
- **Gate 1 reads advisories from the alerts API.** fetch-metadata runs with its alert lookup off, so `gate1_source` is `alerts_api` in practice. The new `alerts_credential` field says which credential read the alerts (`app`, `token` or `github_token`), which counts how far callers have moved off personal tokens.

## What the endpoint sends onward

log2logstash drops any top-level key outside `log2logstash_allowed_parameters()`, with no error. The validator checks the transform against that list, so the event uses only allowed top-level keys and everything else goes into `properties`.

```json
{
  "feature": "dependabot_auto_merge",
  "message": "gates_passed",
  "severity": "info",
  "success": "true",
  "duration": 15.8,
  "commit": "5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f7081",
  "url": "https://github.com/Automattic/some-repo/actions/runs/1234567897",
  "properties": { "...": "everything else", "auth": "oidc" },
  "es_retention": "3m"
}
```

The endpoint adds `properties.auth` to every event. It is `oidc` for a request with a verified Bearer token and `token` for one with the shared `X-Dependabot-Auto-Merge-Token`, and it is never read from the body. QAO-955 removes the shared token once Kibana shows no `token` events.

## Three things validation changed

**`pr` is a string, not an integer.** `ai_review` already maps `properties.pr` as a string in this index. Sending an integer collides with a mapping that exists. The validator fails on it, and there is a negative fixture for it.

**`cvss_reported` is a string, `cvss_effective` is a number.** The reported field exists to carry what GitHub actually sent, which includes `""`, `0.0`, `00`, `.00` and values that are not numbers at all. Typing it as a number destroys the exact signal it exists to capture. The effective field is a number with a minimum of 0.1, and the schema forbids it appearing at all on a `cvss_unavailable` event, because an unusable score never becomes the effective score.

**`success` is the string `"true"` or `"false"`.** log2logstash casts a PHP bool to `"1"` or `""`, but `ai_review` passes it through `wp_json_encode()` first, which yields `"true"` and `"false"`. Matching the strings that are already in the index matters more than matching the cast.

The string rule stops at the top level. `properties` is JSON encoded before it reaches Elasticsearch, and `ai_review` already maps `properties.is_followup` as a boolean, so `eligibility_withdrawn` is a real boolean.

## dependency_type

fetch-metadata emits `direct:production`, `direct:development`, `indirect` or `unknown`, and reports the most direct type across every updated dependency. So `indirect` means nothing in the PR is direct. The enum carries the four real values, and the emitter normalises empty to `unknown`.

## Storage

`es_retention` is `3m`. Confirmed, and the comment in the log2logstash source listing only `1d`, `1w`, `1m` and `6m` is stale. A [three month retention was granted in 2022](https://systemsrequests.wordpress.com/2022/11/24/requesting-3-months-log-retention-for-card-testing-analysis/) and `ai_review` ships `3m` today. The existing `/logstash` endpoint passes no `es_retention`, so choosing it would mean the default instead.

Long term trend data does not live here. Logstash retention caps at six months, so year over year numbers belong in MC Stats or in Hadoop through Tracks events.

## Negative fixtures

`validate.mjs` takes an optional path to an alternative examples file, which is how `tests/telemetry-contract/` is driven. Fourteen fixtures, one deliberate defect each, asserted by `tests/telemetry-contract.bats` on the exact message the validator produces. A fixture that starts failing for a different reason has stopped testing what it was written to test, so the assertion counts the problems as well as matching them.

The coverage check that every declared outcome has an example runs only over `examples.json`. Over a fixture it would report every declared outcome as uncovered, and those errors alone would keep the run red after the defect the fixture exists to catch was fixed.
