#!/usr/bin/env bats
# Tests for the evidence check in the scheduled merge, run against the gh
# stub in tests/stubs/. The step script is pulled out of the YAML and run
# as-is. tests/labels.bats covers the label selection this check sits on.
#
# Labels are not evidence. A triage user can apply the pending label or
# remove the review label, and evaluation never touches the labels of a
# routine update. The cron therefore merges only a PR whose current head
# commit carries a success eligibility status from github-actions[bot],
# which evaluate-pr writes and tests/eligibility.bats covers.

load helpers

setup_file() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    export MERGE_STEP="$BATS_FILE_TMPDIR/scheduled-merge.sh"
    extract_run scheduled-merge >"$MERGE_STEP"
    # Guard the extractor: an empty script would pass every no-merge
    # assertion below.
    [ -s "$MERGE_STEP" ]
    bash -n "$MERGE_STEP"
    grep -q 'fromdateiso8601' "$MERGE_STEP"
}

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export GITHUB_REPOSITORY="acme/widgets"
    export GH_STUB_DIR="$BATS_TEST_TMPDIR/fixtures"
    export GH_STUB_LOG="$BATS_TEST_TMPDIR/gh-calls.log"
    export PENDING_LABEL=auto-merge-pending
    export REVIEW_LABEL=sirt-review-required
    export AGE_DAYS=7
    export MERGE_METHOD=squash
    export MERGE_STATE_RETRY_SECONDS=0
    export TELEMETRY_FILE="$BATS_TEST_TMPDIR/telemetry.jsonl"
    : >"$TELEMETRY_FILE"
    mkdir -p "$GH_STUB_DIR"
    : >"$GH_STUB_LOG"
    PATH="$REPO_ROOT/tests/stubs:$PATH"
}

HEAD=1111111111111111111111111111111111111111
OLD_HEAD=0000000000000000000000000000000000000000

# One old, pending-labelled PR 301 whose head is $1, with auto-merge
# already enabled by $2 when given. GitHub reports it clean unless a test
# says otherwise.
pending_pr_fixture() {
    jq -n --arg head "$1" --arg by "${2:-}" \
        '[{number: 301, createdAt: "2020-01-01T00:00:00Z", headRefOid: $head,
           labels: [{name: "auto-merge-pending"}],
           autoMergeRequest: (if $by == "" then null else {enabledBy: {login: $by}} end)}]' \
        >"$GH_STUB_DIR/pr_list"
    merge_state_fixture clean
}

PULL_KEY=GET_repos_acme_widgets_pulls_301

# The merge state the pulls API reports for PR 301.
merge_state_fixture() {
    jq -n --arg state "$1" '{mergeable_state: $state}' >"$GH_STUB_DIR/$PULL_KEY"
}

# The flags match what the step's `shell: bash` expands to in Actions.
merge_step() {
    bash --noprofile --norc -e -o pipefail "$MERGE_STEP"
}

@test "a forged pending label with no evidence does not merge" {
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD"
    run merge_step
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr merge')" -eq 0 ]
    grep -qF '::warning::' <<<"$output"
}

@test "a routine update's pending label does not merge on other passing statuses" {
    # Evaluation never touches the labels of a routine update, so a pending
    # label a triage user applied survives it. CI passing is not evidence,
    # and neither is a context that merely starts with the right name.
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD" \
        "$(commit_status success 'github-actions[bot]' ci/build)" \
        "$(commit_status success 'github-actions[bot]' dependabot-auto-merge/eligibility-extra)"
    run merge_step
    [ "$(log_count 'pr merge')" -eq 0 ]
}

@test "an eligibility status from another creator does not merge" {
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD" "$(commit_status success trina)"
    run merge_step
    [ "$(log_count 'pr merge')" -eq 0 ]
}

@test "evidence for an earlier head commit does not merge the current one" {
    pending_pr_fixture "$HEAD"
    statuses_fixture "$OLD_HEAD" "$(commit_status success 'github-actions[bot]')"
    statuses_fixture "$HEAD"
    run merge_step
    [ "$(log_count 'pr merge')" -eq 0 ]
    [ "$(log_count "commits/$OLD_HEAD")" -eq 0 ]
}

@test "withdrawn evidence does not merge" {
    # Newest first: a later evaluation of the same commit failed.
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD" \
        "$(commit_status failure 'github-actions[bot]')" \
        "$(commit_status success 'github-actions[bot]')"
    run merge_step
    [ "$(log_count 'pr merge')" -eq 0 ]
}

@test "an evidence lookup failure blocks the merge and fails the step" {
    pending_pr_fixture "$HEAD"
    echo "gh: HTTP 403: Resource not accessible by integration" \
        >"$GH_STUB_DIR/GET_repos_acme_widgets_commits_${HEAD}_statuses_per_page_100.err"
    run merge_step
    [ "$status" -eq 1 ]
    [ "$(log_count 'pr merge')" -eq 0 ]
    grep -qF '::error::' <<<"$output"
}

@test "a failed PR list fails the step" {
    # Under pipefail. Without it jq reads nothing, and the job goes green
    # having merged nothing.
    echo "gh: HTTP 502" >"$GH_STUB_DIR/pr_list.err"
    run merge_step
    [ "$status" -ne 0 ]
    [ "$(log_count 'pr merge')" -eq 0 ]
}

@test "a legitimately eligible PR merges" {
    # Newest first: the latest evaluation passed after an earlier failure.
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD" \
        "$(commit_status success 'github-actions[bot]')" \
        "$(commit_status failure 'github-actions[bot]')"
    merge_step
    [ "$(log_count 'pr merge 301')" -eq 1 ]
    log_has_call 'pr list' '--author app/dependabot' '--label auto-merge-pending'
}

@test "a PR whose auto-merge a person already enabled is skipped" {
    # Their fast-track is theirs. GitHub merges it once its requirements
    # are met, so this job has nothing to add.
    pending_pr_fixture "$HEAD" ada
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    run merge_step
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr merge')" -eq 0 ]
    grep -qF 'Skipping PR #301' <<<"$output"
    grep -qF '@ada' <<<"$output" || grep -qF 'enabled by ada' <<<"$output"
}

@test "evidence does not bypass the age gate" {
    jq -n --arg head "$HEAD" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '[{number: 302, createdAt: $now, headRefOid: $head,
           labels: [{name: "auto-merge-pending"}]}]' \
        >"$GH_STUB_DIR/pr_list"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    merge_step
    [ "$(log_count 'pr merge')" -eq 0 ]
}

# --- the merge boundary (QAO-768) -----------------------------------------

@test "the merge is direct and pinned to the head commit whose evidence was checked" {
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    merge_step
    log_has_call 'pr merge 301' '--squash' "--match-head-commit $HEAD"
    # The workflow never leaves auto-merge enabled behind it.
    [ "$(log_count '--auto')" -eq 0 ]
}

@test "the states gh treats as mergeable at once merge" {
    for state in clean has_hooks unstable; do
        : >"$GH_STUB_LOG"
        pending_pr_fixture "$HEAD"
        merge_state_fixture "$state"
        statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
        merge_step
        [ "$(log_count 'pr merge 301')" -eq 1 ]
    done
}

@test "a PR GitHub would not merge yet is skipped and the job stays green" {
    # A required check still running, a required review missing, a branch
    # behind or in conflict. The next run tries again.
    for state in blocked behind dirty draft; do
        : >"$GH_STUB_LOG"
        pending_pr_fixture "$HEAD"
        merge_state_fixture "$state"
        statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
        run merge_step
        [ "$status" -eq 0 ]
        [ "$(log_count 'pr merge')" -eq 0 ]
        grep -qF "Skipping PR #301 for now" <<<"$output"
    done
}

@test "an unknown merge state is read again before it counts" {
    # GitHub answers unknown until it has computed the state.
    pending_pr_fixture "$HEAD"
    merge_state_fixture unknown
    jq -n '{mergeable_state: "clean"}' >"$GH_STUB_DIR/$PULL_KEY.next"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    merge_step
    [ "$(log_count 'pulls/301')" -eq 2 ]
    [ "$(log_count 'pr merge 301')" -eq 1 ]
}

@test "a merge state that stays unknown skips the PR" {
    pending_pr_fixture "$HEAD"
    merge_state_fixture unknown
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    run merge_step
    [ "$status" -eq 0 ]
    [ "$(log_count 'pulls/301')" -eq 4 ]
    [ "$(log_count 'pr merge')" -eq 0 ]
}

@test "a merge state lookup failure blocks the merge and fails the step" {
    pending_pr_fixture "$HEAD"
    rm "$GH_STUB_DIR/$PULL_KEY"
    echo "gh: HTTP 502" >"$GH_STUB_DIR/$PULL_KEY.err"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    run merge_step
    [ "$status" -ne 0 ]
    [ "$(log_count 'pr merge')" -eq 0 ]
    grep -qF '::error::Cannot read the merge state of PR #301' <<<"$output"
}

# --- what telemetry records (QAO-778) -----------------------------------------

# The outcome and reason the step recorded for PR $1.
recorded() {
    jq -r --arg pr "$1" 'select(.pr == $pr) | "\(.outcome) \(.fail_reason // "-")"' "$TELEMETRY_FILE"
}

@test "a merged PR is recorded with its head and age" {
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    merge_step
    [ "$(recorded 301)" = "scheduled_merge_merged -" ]
    jq -e --arg h "$HEAD" '.pr_head_sha == $h and .pr_age_days > 7' "$TELEMETRY_FILE"
}

@test "each skip is recorded with the reason for it" {
    pending_pr_fixture "$HEAD"
    statuses_fixture "$HEAD"
    run merge_step
    [ "$(recorded 301)" = "scheduled_merge_skipped no_eligibility_evidence" ]

    : >"$TELEMETRY_FILE"
    statuses_fixture "$HEAD" "$(commit_status failure 'github-actions[bot]')"
    run merge_step
    [ "$(recorded 301)" = "scheduled_merge_skipped eligibility_withdrawn" ]

    : >"$TELEMETRY_FILE"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    merge_state_fixture blocked
    run merge_step
    [ "$(recorded 301)" = "scheduled_merge_skipped not_mergeable_yet" ]

    : >"$TELEMETRY_FILE"
    pending_pr_fixture "$HEAD" ada
    run merge_step
    [ "$(recorded 301)" = "scheduled_merge_skipped auto_merge_enabled" ]
}

@test "a PR younger than the age gate is not recorded" {
    jq -n --arg head "$HEAD" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '[{number: 302, createdAt: $now, headRefOid: $head,
           labels: [{name: "auto-merge-pending"}]}]' >"$GH_STUB_DIR/pr_list"
    merge_step
    [ ! -s "$TELEMETRY_FILE" ]
}

@test "an auto-merge PR the age gate or review label excludes is not recorded" {
    # Recorded only when it would otherwise be a candidate, so a young PR
    # with auto-merge on does not add a skip on every daily run.
    jq -n --arg head "$HEAD" --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '[{number: 302, createdAt: $now, headRefOid: $head,
           labels: [{name: "auto-merge-pending"}],
           autoMergeRequest: {enabledBy: {login: "ada"}}},
          {number: 303, createdAt: "2020-01-01T00:00:00Z", headRefOid: $head,
           labels: [{name: "auto-merge-pending"}, {name: "SIRT-Review-Required"}],
           autoMergeRequest: {enabledBy: {login: "ada"}}}]' >"$GH_STUB_DIR/pr_list"
    run merge_step
    [ "$status" -eq 0 ]
    [ ! -s "$TELEMETRY_FILE" ]
    # The log still names both, as before.
    grep -qF 'Skipping PR #302' <<<"$output"
    grep -qF 'Skipping PR #303' <<<"$output"
}

@test "unreadable evidence is recorded as such" {
    pending_pr_fixture "$HEAD"
    echo "gh: HTTP 500" >"$GH_STUB_DIR/GET_repos_acme_widgets_commits_${HEAD}_statuses_per_page_100.err"
    run merge_step
    [ "$(recorded 301)" = "scheduled_merge_evidence_unreadable status_lookup_failed" ]
}
