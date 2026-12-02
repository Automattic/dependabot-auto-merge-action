#!/usr/bin/env bats
# Tests for the label steps of the reusable workflow. The review and pending
# labels are mutually exclusive states: every transition must add one and
# remove the other in a single `gh pr edit`. The step scripts are pulled out
# of the YAML and run as-is against the gh stub, so these tests exercise the
# shipped code rather than a copy that can drift from it.
#
# One edit is not the same as one atomic call. gh sends the add and the
# remove as two concurrent mutations with no rollback, so these tests assert
# the shape of the call, not that both labels always land together.

load helpers

# Extraction is per-file, not per-test: the scripts under test only change
# when the YAML does.
setup_file() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    export REVIEW_STEP="$BATS_FILE_TMPDIR/label-review.sh"
    export PENDING_STEP="$BATS_FILE_TMPDIR/label-pending.sh"
    export MERGE_STEP="$BATS_FILE_TMPDIR/scheduled-merge.sh"
    export NOTIFY_STEP="$BATS_FILE_TMPDIR/notify-failing.sh"
    extract_run notify-failing >"$NOTIFY_STEP"
    extract_run label-review >"$REVIEW_STEP"
    extract_run label-pending >"$PENDING_STEP"
    extract_run scheduled-merge >"$MERGE_STEP"
    # Guard the extractor: an empty or half-dedented script would pass every
    # assertion below — parse each script and check for a landmark.
    for step in "$REVIEW_STEP" "$PENDING_STEP"; do
        [ -s "$step" ]
        bash -n "$step"
        grep -q -- '--remove-label' "$step"
    done
    grep -q 'pr comment' "$REVIEW_STEP"
    grep -q 'pr comment' "$PENDING_STEP"
    grep -q '^build_mentions() {' "$REVIEW_STEP"
    grep -q '^build_mentions() {' "$PENDING_STEP"
    grep -q '^build_mentions() {' "$NOTIFY_STEP"
    [ -s "$MERGE_STEP" ]
    bash -n "$MERGE_STEP"
    grep -q 'fromdateiso8601' "$MERGE_STEP"
}

setup() {
    export GH_STUB_DIR="$BATS_TEST_TMPDIR/stub"
    export GH_STUB_LOG="$BATS_TEST_TMPDIR/gh.log"
    mkdir -p "$GH_STUB_DIR"
    : >"$GH_STUB_LOG"
    PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
    export PR_URL="https://github.com/acme/widgets/pull/6715"
    export PR_NUMBER=6715
    export GITHUB_REPOSITORY=acme/widgets
}

COMMENTS_KEY="GET_repos_acme_widgets_issues_6715_comments_per_page_100"

# Run the extracted step in $1 with the flags a plain `run:` step expands to
# in Actions: bash --noprofile --norc -e (no pipefail — only steps declaring
# `shell: bash` get that).
run_step() {
    bash --noprofile --norc -e "$1"
}

# Run the scheduled merge step with the flags its `shell: bash` expands to.
run_merge_step() {
    bash --noprofile --norc -e -o pipefail "$MERGE_STEP"
}

# --- pass -> review -------------------------------------------------------

@test "routing to review sheds the pending label in the same edit" {
    METADATA_AVAILABLE=false REPORTED_CVSS='' REVIEW_TEAM='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    # One edit carrying both flags. gh is not atomic about it, but two
    # separate calls widen the window in which a failure on the second leaves
    # the PR in the both-labels state.
    [ "$(log_count 'pr edit')" -eq 1 ]
    log_has_call 'pr edit' "$PR_URL" \
        '--add-label sirt-review-required' '--remove-label auto-merge-pending'
    [ "$(log_count 'pr comment')" -eq 1 ]
}

@test "the review notification posts even when the edit fails" {
    echo "GraphQL: Resource not accessible by integration" >"$GH_STUB_DIR/pr_edit.err"
    METADATA_AVAILABLE=false REPORTED_CVSS='' REVIEW_TEAM=acme/security \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run bash --noprofile --norc -e "$REVIEW_STEP"
    # The step still fails so the labelling failure is not swallowed, but
    # the comment goes out first, so a human sees the PR was routed to review
    # even when the label never lands.
    [ "$status" -eq 1 ]
    # Space-free needles. The stub logs shell-quoted, and how `printf %q`
    # spells a value with spaces depends on the bash version and on what else
    # the value contains: backslash-escaped spaces under bash 5, a $'...'
    # string that keeps them literal under the bash 3.2 on macOS. A
    # multi-word needle matches under one and not the other.
    [ "$(log_count 'pr comment')" -eq 1 ]
    [ "$(log_count 'security-review')" -eq 1 ]
    [ "$(log_count '@acme/security')" -eq 1 ]
}

# Dependabot opens a PR and labels it within a second, so the workflow runs
# once for `opened` and once for each `labeled` event, and every run that
# reaches this step used to post its own comment. PR 983 in
# woocommerce-conditional-shipping-and-payments got three that way.
@test "a repeat run does not post the routing comment again" {
    export METADATA_AVAILABLE=false REPORTED_CVSS='' REVIEW_TEAM='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending
    run_step "$REVIEW_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    # Serve what the first run posted back as the PR's comments.
    quoted=$(sed -n 's/^gh pr comment [^ ]* --body //p' "$GH_STUB_LOG" | head -1)
    eval "posted=$quoted"
    jq -n --arg body "$posted" '[{body: $body}]' >"$GH_STUB_DIR/$COMMENTS_KEY"
    run_step "$REVIEW_STEP"
    run_step "$REVIEW_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    # The labels are still applied each time. Only the comment is once.
    [ "$(log_count 'pr edit')" -eq 3 ]
}

@test "a changed reason still gets its own routing comment" {
    jq -n '[{body: "<!-- dependabot-auto-merge:review-routing:1 -->\nThis PR has been routed to the security-review path: an older reason."}]' \
        >"$GH_STUB_DIR/$COMMENTS_KEY"
    METADATA_AVAILABLE=false REPORTED_CVSS='' REVIEW_TEAM='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
}

@test "the routing comment posts when the existing comments cannot be read" {
    echo "HTTP 502" >"$GH_STUB_DIR/$COMMENTS_KEY.err"
    METADATA_AVAILABLE=false REPORTED_CVSS='' REVIEW_TEAM='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    [ "$(log_count 'pr edit')" -eq 1 ]
}

# In a grouped PR the fallback gates on the lowest-scored of several
# advisories, so the reason names the one that failed. When PR metadata
# supplied the score there is only one advisory, and no ID to add.
@test "a below-threshold CVSS names the advisory the fallback gated on" {
    METADATA_AVAILABLE=true GATE2_PASS=false CVSS=5.9 THRESHOLD=7.0 \
        FALLBACK_GHSA=GHSA-mrwp-f3q8-3g9p REVIEW_TEAM='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    log_has_call 'pr comment' '5.9,' 'GHSA-mrwp-f3q8-3g9p' 'below' '7.0'
}

@test "a below-threshold CVSS from PR metadata keeps the plain reason" {
    METADATA_AVAILABLE=true GATE2_PASS=false CVSS=5.9 THRESHOLD=7.0 \
        FALLBACK_GHSA='' REVIEW_TEAM='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    log_has_call 'pr comment' '5.9' 'below' '7.0'
    [ "$(log_count 'GHSA')" -eq 0 ]
    [ "$(log_count '5.9,')" -eq 0 ]
}

# Gate 3 fails in two ways that need different reviewer action. Either a
# real score is below the threshold, or there is no score at all.
# fetch-metadata spells the second as 0, so without its own reason it read
# as "0% is below 80%".
@test "an unavailable compatibility score is named as unavailable" {
    METADATA_AVAILABLE=true GATE2_PASS=true GATE3_AVAILABLE=false \
        COMPAT_SCORE='' COMPAT_DEPENDENCY=minimist COMPAT_THRESHOLD=80 \
        REVIEW_TEAM='' REVIEW_LABEL=sirt-review-required \
        PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    [ "$(log_count 'unavailable')" -eq 1 ]
    [ "$(log_count 'minimist')" -eq 1 ]
    [ "$(log_count 'below')" -eq 0 ]
}

@test "a below-threshold compatibility score names the dependency and score" {
    METADATA_AVAILABLE=true GATE2_PASS=true GATE3_AVAILABLE=true \
        COMPAT_SCORE=60 COMPAT_DEPENDENCY=minimist COMPAT_THRESHOLD=80 \
        REVIEW_TEAM='' REVIEW_LABEL=sirt-review-required \
        PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    [ "$(log_count 'minimist')" -eq 1 ]
    [ "$(log_count '60%')" -eq 1 ]
    [ "$(log_count '80%')" -eq 1 ]
}

@test "a Gate 3 reason replaces the score text" {
    METADATA_AVAILABLE=true GATE2_PASS=true GATE3_AVAILABLE=false \
        GATE3_REASON='the PR also changes direct dependencies in package.json (mocha ^10.8.2 → ^12.0.3), which have no compatibility score' \
        COMPAT_SCORE='' COMPAT_DEPENDENCY='' COMPAT_THRESHOLD=80 \
        REVIEW_TEAM='' REVIEW_LABEL=sirt-review-required \
        PENDING_LABEL=auto-merge-pending \
        run_step "$REVIEW_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    [ "$(log_count 'mocha')" -eq 1 ]
    [ "$(log_count 'unavailable')" -eq 0 ]
}

# --- mentions (QAO-849) ----------------------------------------------------

# Print the body of the first comment the step posted, unquoted.
posted_body() {
    local quoted posted
    quoted=$(sed -n 's/^gh pr comment [^ ]* --body //p' "$GH_STUB_LOG" | head -1)
    eval "posted=$quoted"
    printf '%s' "$posted"
}

# Route a PR to review with REVIEW_TEAM=$1 and REVIEW_USERS=$2, under `run`
# so the warnings on stderr land in $output.
route_with() {
    METADATA_AVAILABLE=false REPORTED_CVSS='' REVIEW_TEAM=$1 REVIEW_USERS=$2 \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run run_step "$REVIEW_STEP"
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
}

# The last line of the posted comment, which carries the mentions.
mention_line() {
    posted_body | tail -1 | sed -n 's/.* cc //p'
}

@test "a review team alone is mentioned" {
    route_with 'acme/security' ''
    [ "$(mention_line)" = "@acme/security" ]
}

@test "review users alone are mentioned" {
    route_with '' 'alice'
    [ "$(mention_line)" = "@alice" ]
}

@test "no team and no users mentions nobody" {
    route_with '' ''
    ! posted_body | grep -qF ' cc '
    ! posted_body | grep -qF '@'
}

@test "teams and users mention each entry once, split on commas and spaces" {
    # A leading @ is optional, and a repeat in another case is dropped.
    route_with '@acme/security, acme/web acme/Security' 'alice,@bob  Alice'
    [ "$(mention_line)" = "@acme/security @acme/web @alice @bob" ]
}

@test "entries split across lines are mentioned" {
    route_with $'acme/security\nacme/web' $'alice\n\tbob'
    [ "$(mention_line)" = "@acme/security @acme/web @alice @bob" ]
}

# The value goes into a comment body, so only [A-Za-z0-9_-] and the one /
# of a team slug reach it. Anything else is skipped with a warning rather
# than failing the step: the review notice matters more than one bad entry.
@test "an invalid entry is skipped with a warning" {
    route_with 'acme/sec/ops -acme/x a;b' 'alice <img> a;b $(id) user/x - @'
    [ "$(mention_line)" = "@alice" ]
    [ "$(grep -c '^::warning::Skipping review-team entry' <<<"$output")" -eq 3 ]
    [ "$(grep -c '^::warning::Skipping review-users entry' <<<"$output")" -eq 6 ]
    ! posted_body | grep -qE 'img|a;b|[$][(]id|user/x|sec/ops'
}

# Before review-users existed, the only way to mention a person was a bare
# username in review-team, and the five github.a8c.com callers that set it
# on 12 Nov all do that. It keeps its mention, with a warning that points
# at review-users.
@test "a username in review-team still gets a mention, with a warning" {
    route_with 'lance' ''
    [ "$(mention_line)" = "@lance" ]
    grep -q "^::warning::review-team entry 'lance' is a username" <<<"$output"
}

# Steps cannot share functions, so build_mentions is written out in both
# label steps and in notify-failing. The copies drifting would mention
# different people for the same inputs depending on which comment it is.
@test "the build_mentions copies in label-review, label-pending and notify-failing are identical" {
    slice() {
        sed -n '/^build_mentions() {/,/^}/p' "$1"
    }
    review_copy=$(slice "$REVIEW_STEP")
    pending_copy=$(slice "$PENDING_STEP")
    notify_copy=$(slice "$NOTIFY_STEP")
    [ -n "$review_copy" ]
    [ "$review_copy" = "$pending_copy" ]
    [ "$review_copy" = "$notify_copy" ]
}

# --- review -> pass -------------------------------------------------------

@test "marking pending sheds the review label in the same edit" {
    REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$PENDING_STEP"
    [ "$(log_count 'pr edit')" -eq 1 ]
    log_has_call 'pr edit' "$PR_URL" \
        '--add-label auto-merge-pending' '--remove-label sirt-review-required'
}

# A human-only PR that clears every gate used to get the pending label and
# nothing else, so nobody knew it was waiting on them (QAO-842).
@test "a human-only pass posts one ready comment with the mentions, then labels" {
    MERGE_MODE=human-only REVIEW_TEAM=acme/security REVIEW_USERS='alice bob' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$PENDING_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    posted_body | grep -qxF '<!-- dependabot-auto-merge:ready-for-review -->'
    posted_body | tail -1 | grep -qF 'passed every gate'
    [ "$(mention_line)" = "@acme/security @alice @bob" ]
    log_has_call 'pr edit' '--add-label auto-merge-pending' '--remove-label sirt-review-required'
    # The comment comes first, so a failed edit still leaves the notice.
    [ "$(grep -n 'pr comment' "$GH_STUB_LOG" | cut -d: -f1)" -lt "$(grep -n 'pr edit' "$GH_STUB_LOG" | cut -d: -f1)" ]
}

@test "a human-only pass with no one to mention still posts the ready comment" {
    MERGE_MODE=human-only REVIEW_TEAM='' REVIEW_USERS='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run_step "$PENDING_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    ! posted_body | grep -qF ' cc '
}

@test "an unattended pass posts no comment" {
    for mode in unattended ''; do
        : >"$GH_STUB_LOG"
        MERGE_MODE=$mode REVIEW_TEAM=acme/security REVIEW_USERS=alice \
            REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
            run_step "$PENDING_STEP"
        [ "$(log_count 'pr comment')" -eq 0 ]
        [ "$(log_count 'issues/6715/comments')" -eq 0 ]
        [ "$(log_count 'pr edit')" -eq 1 ]
    done
}

@test "a repeat human-only pass does not post the ready comment again" {
    export MERGE_MODE=human-only REVIEW_TEAM=acme/security REVIEW_USERS='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending
    run_step "$PENDING_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    jq -n --arg body "$(posted_body)" '[{body: $body}]' >"$GH_STUB_DIR/$COMMENTS_KEY"
    run_step "$PENDING_STEP"
    [ "$(log_count 'pr comment')" -eq 1 ]
    [ "$(log_count 'pr edit')" -eq 2 ]
}

@test "the ready comment posts when the existing comments cannot be read" {
    echo "HTTP 502" >"$GH_STUB_DIR/$COMMENTS_KEY.err"
    MERGE_MODE=human-only REVIEW_TEAM='' REVIEW_USERS=alice \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run run_step "$PENDING_STEP"
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    [ "$(log_count 'pr edit')" -eq 1 ]
    grep -qF '::warning::Cannot read the comments on PR #6715' <<<"$output"
}

@test "the ready comment posts even when the edit fails" {
    echo "GraphQL: Resource not accessible by integration" >"$GH_STUB_DIR/pr_edit.err"
    MERGE_MODE=human-only REVIEW_TEAM=acme/security REVIEW_USERS='' \
        REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        run run_step "$PENDING_STEP"
    [ "$status" -eq 1 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
}

# --- custom label names ---------------------------------------------------

@test "custom label names pass through to the edit" {
    REVIEW_LABEL=needs-security-review PENDING_LABEL=dependabot-approved \
        run_step "$PENDING_STEP"
    log_has_call 'pr edit' '--add-label dependabot-approved' \
        '--remove-label needs-security-review'
}

# --- scheduled merge ------------------------------------------------------

# Env the merge step reads. The pr_list fixture uses fixed 2020 dates for
# PRs meant to be past the age gate and `date -u` now for the one that
# isn't — no date arithmetic, which does not spell the same on BSD and GNU.
merge_env() {
    export GITHUB_REPOSITORY=acme/widgets
    export PENDING_LABEL=auto-merge-pending
    export REVIEW_LABEL=sirt-review-required
    export AGE_DAYS=7
    export MERGE_METHOD=squash
    export MERGE_STATE_RETRY_SECONDS=0
}

mixed_pr_list_fixture() {
    NOW="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    cat >"$GH_STUB_DIR/pr_list" <<EOF
[
  {"number": 101, "createdAt": "2020-01-01T00:00:00Z", "headRefOid": "a101",
   "labels": [{"name": "auto-merge-pending"}]},
  {"number": 102, "createdAt": "2020-01-01T00:00:00Z", "headRefOid": "a102",
   "labels": [{"name": "auto-merge-pending"}, {"name": "sirt-review-required"}]},
  {"number": 103, "createdAt": "$NOW", "headRefOid": "a103",
   "labels": [{"name": "auto-merge-pending"}]}
]
EOF
    # Every PR carries passing evidence and is ready to merge, so only the
    # label and age selection under test decides what merges.
    # tests/scheduled-merge.bats covers the evidence and merge state checks.
    local sha n
    for sha in a101 a102 a103; do
        statuses_fixture "$sha" "$(commit_status success 'github-actions[bot]')"
    done
    for n in 101 102 103; do
        echo '{"mergeable_state":"clean"}' >"$GH_STUB_DIR/GET_repos_acme_widgets_pulls_$n"
    done
}

@test "scheduled merge skips PRs that also carry the review label" {
    merge_env
    mixed_pr_list_fixture
    run_merge_step
    # 101 (pending only, old) merges; 102 is the ticket case — past the age
    # gate and still carrying a stale pending label, but routed to review —
    # and 103 is too young.
    [ "$(log_count 'pr merge 101')" -eq 1 ]
    [ "$(log_count 'pr merge 102')" -eq 0 ]
    [ "$(log_count 'pr merge 103')" -eq 0 ]
    [ "$(log_count 'pr merge')" -eq 1 ]
    [ "$(log_count '--label auto-merge-pending')" -eq 1 ]
}

# One old, pending-labelled PR that also carries $1 as its review label.
review_labelled_pr_fixture() {
    jq -n --arg review "$1" \
        '[{number: 201, createdAt: "2020-01-01T00:00:00Z", headRefOid: "a201",
           labels: [{name: "auto-merge-pending"}, {name: $review}]}]' \
        >"$GH_STUB_DIR/pr_list"
    statuses_fixture a201 "$(commit_status success 'github-actions[bot]')"
}

# Every other label comparison in the chain ignores case, so a caller whose
# `review-label` input differs in case from the repository label must not
# find the cron merging a PR that was routed to review. Both directions,
# because either half of the comparison can be the one carrying the casing.

@test "scheduled merge skips a review label whose casing differs on the PR" {
    merge_env
    review_labelled_pr_fixture SIRT-Review-Required
    run_merge_step
    [ "$(log_count 'pr merge')" -eq 0 ]
}

@test "scheduled merge skips a review label whose casing differs in the input" {
    merge_env
    export REVIEW_LABEL=SIRT-Review-Required
    review_labelled_pr_fixture sirt-review-required
    run_merge_step
    [ "$(log_count 'pr merge')" -eq 0 ]
}

@test "a merge failure still fails the step" {
    merge_env
    mixed_pr_list_fixture
    echo "GraphQL: Head branch was modified. Review and try the merge again." >"$GH_STUB_DIR/pr_merge.err"
    run run_merge_step
    [ "$status" -eq 1 ]
    # grep rather than [[ ]]: under macOS bash 3.2 a failed [[ ]] mid-test
    # cannot fail a bats test (errexit/ERR fire only for simple commands).
    grep -qF '::error::Failed to merge PR #101' <<<"$output"
}
