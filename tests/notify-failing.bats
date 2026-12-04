#!/usr/bin/env bats
# Tests for the notify-failing job (QAO-934). In human-only mode the daily run
# finds the open Dependabot PRs whose head fails a required check, and
# comments on each that would fix a high or critical alert. The step scripts
# are pulled out of the YAML and run in order against the gh stub, as Actions
# would run them, so these tests exercise the shipped code.

load helpers

setup_file() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    export FIND_STEP="$BATS_FILE_TMPDIR/failing-prs.sh"
    export ALERTS_STEP="$BATS_FILE_TMPDIR/failing-alerts.sh"
    export NOTIFY_STEP="$BATS_FILE_TMPDIR/notify-failing.sh"
    extract_run failing-prs >"$FIND_STEP"
    extract_run failing-alerts >"$ALERTS_STEP"
    extract_run notify-failing >"$NOTIFY_STEP"
    # Guard the extractor: an empty script would pass every no-comment
    # assertion below.
    for step in "$FIND_STEP" "$ALERTS_STEP" "$NOTIFY_STEP"; do
        [ -s "$step" ]
        bash -n "$step"
    done
    grep -q 'FailingChecks' "$FIND_STEP"
    grep -q 'dependabot/alerts' "$ALERTS_STEP"
    grep -q 'pr comment' "$NOTIFY_STEP"
}

setup() {
    export GITHUB_REPOSITORY=acme/widgets
    export GH_STUB_DIR="$BATS_TEST_TMPDIR/stub"
    export GH_STUB_LOG="$BATS_TEST_TMPDIR/gh.log"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output"
    export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"
    export FAILING_FILE="$BATS_TEST_TMPDIR/failing.jsonl"
    export ALERTS_FILE="$BATS_TEST_TMPDIR/alerts.json"
    export REVIEW_TEAM=acme/security
    export REVIEW_USERS=octocat
    mkdir -p "$GH_STUB_DIR"
    : >"$GH_STUB_LOG"
    : >"$GITHUB_OUTPUT"
    : >"$GITHUB_STEP_SUMMARY"
    PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
    echo '{"default_branch":"main"}' >"$GH_STUB_DIR/GET_repos_acme_widgets"
    required_checks 'ci/tests'
}

HEAD=1111111111111111111111111111111111111111
NEW_HEAD=2222222222222222222222222222222222222222

# The default branch's ruleset requires the named checks. None leaves the
# required checks unnamed.
required_checks() {
    jq -n '[{type: "required_status_checks",
             parameters: {required_status_checks: ($ARGS.positional | map({context: .}))}}]
           | if .[0].parameters.required_status_checks == [] then [] else . end' \
        --args "$@" >"$GH_STUB_DIR/GET_repos_acme_widgets_rules_branches_main_per_page_100"
}

# Open Dependabot PRs, one per argument, each `number:package`. Its branch
# is an npm one, and its title bumps the package.
open_prs() {
    local spec
    for spec in "$@"; do
        jq -n --argjson n "${spec%%:*}" --arg p "${spec#*:}" \
            '{number: $n, title: "Bump \($p) from 1.0.0 to 1.0.1",
              body: "Bumps [\($p)](https://example.com) from 1.0.0 to 1.0.1.",
              headRefName: "dependabot/npm_and_yarn/\($p)-1.0.1"}'
    done | jq -s . >"$GH_STUB_DIR/pr_list"
}

# One status context, `name=STATE`. A bare `null` is a check run the token
# cannot read.
context() {
    case $1 in
        null) echo null ;;
        *) jq -nc --arg c "${1%%=*}" --arg s "${1#*=}" '{__typename: "StatusContext", context: $c, state: $s}' ;;
    esac
}

# The FailingChecks response for one PR: $1 = head sha, $2 = rollup state,
# the rest are contexts. Served in sequence, one call per PR, in the order
# open_prs listed them. A null context comes with a GraphQL error, as GitHub
# sends it, so gh exits non-zero.
checks_reply() {
    local sha=$1 state=$2 n nodes=() c
    shift 2
    for c in "$@"; do nodes+=("$(context "$c")"); done
    n=$(find "$GH_STUB_DIR" -name 'graphql_FailingChecks.*' ! -name '*.exit' | wc -l | tr -d ' ')
    n=$((n + 1))
    printf '%s\n' ${nodes[@]+"${nodes[@]}"} | jq -s --arg sha "$sha" --arg state "$state" \
        '{data: {repository: {pullRequest: {commits: {nodes: [{commit: {oid: $sha,
            statusCheckRollup: {state: $state, contexts: {nodes: .}}}}]}}}}}' \
        >"$GH_STUB_DIR/graphql_FailingChecks.$n"
    if printf '%s\n' "$@" | grep -qx null; then
        echo 1 >"$GH_STUB_DIR/graphql_FailingChecks.$n.exit"
    fi
}

# Open alerts, one per argument, each `package:severity`.
alerts() {
    local spec i=0
    for spec in "$@"; do
        i=$((i + 1))
        jq -n --arg p "${spec%%:*}" --arg s "${spec#*:}" --arg g "GHSA-aaaa-bbbb-000$i" \
            '{security_advisory: {ghsa_id: $g, severity: $s},
              dependency: {package: {name: $p, ecosystem: "npm"}}}'
    done | jq -s '[.]' >"$GH_STUB_DIR/GET_repos_acme_widgets_dependabot_alerts_state_open_per_page_100"
}

# The comments already on PR $1, as bodies.
comments() {
    local pr=$1
    shift
    jq -n '$ARGS.positional | map({body: .})' --args "$@" \
        >"$GH_STUB_DIR/GET_repos_acme_widgets_issues_${pr}_comments_per_page_100"
}

# Print the body of the last comment posted, decoded from the shell-quoted
# log line.
comment_body() {
    local line
    line=$(grep -F 'pr comment' "$GH_STUB_LOG" | tail -1)
    eval "set -- $line"
    printf '%s\n' "${@: -1}"
}

# Run the job's steps in order, skipping the rest once the find step sets
# any=false, as their `if:` does. The flags match `shell: bash` in Actions.
sweep() {
    bash --noprofile --norc -e -o pipefail "$FIND_STEP" || return
    [ "$(out any)" = true ] || return 0
    bash --noprofile --norc -e -o pipefail "$ALERTS_STEP" || return
    bash --noprofile --norc -e -o pipefail "$NOTIFY_STEP"
}

@test "a failing PR that fixes a critical alert gets one comment naming the check, the alert and the reviewers" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE' 'lint=SUCCESS'
    alerts qs:critical
    comments 29
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment' 29 --repo acme/widgets
    log_has_call 'pr comment' "dependabot-auto-merge:failing-checks:$HEAD" 'ci/tests' 'GHSA-aaaa-bbbb-0001' critical '@acme/security' '@octocat'
    grep -qF '`ci/tests`: #29' "$GITHUB_STEP_SUMMARY"
}

@test "a high alert is enough" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=ERROR'
    alerts qs:high
    comments 29
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
}

@test "a failing PR that fixes only low and medium alerts gets no comment" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:low qs:medium
    comments 29
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 0 ]
    grep -qF 'No failing PR fixes a high or critical alert.' <<<"$output"
}

@test "an alert on a package the PR does not update does not count" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts lodash:critical
    comments 29
    run sweep
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "an alert in another ecosystem does not count" {
    open_prs 29:qs
    jq '.[0].headRefName = "dependabot/composer/qs-1.0.1"' "$GH_STUB_DIR/pr_list" >"$BATS_TEST_TMPDIR/p" &&
        mv "$BATS_TEST_TMPDIR/p" "$GH_STUB_DIR/pr_list"
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    comments 29
    run sweep
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "a grouped PR counts the packages its body lists" {
    jq -n '[{number: 31, title: "Bump the npm_and_yarn group across 1 directory with 2 updates",
             body: "Updates `qs` from 6.1.0 to 6.14.1\nUpdates `vitest` from 3.2.0 to 4.1.12",
             headRefName: "dependabot/npm_and_yarn/npm_and_yarn-1a2b3c"}]' >"$GH_STUB_DIR/pr_list"
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    comments 31
    run sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment' 31 'GHSA-aaaa-bbbb-0001'
}

@test "a passing PR gets no comment and the alerts are never read" {
    open_prs 29:qs
    checks_reply "$HEAD" SUCCESS 'ci/tests=SUCCESS'
    alerts qs:critical
    run sweep
    [ "$status" -eq 0 ]
    [ "$(out any)" = false ]
    [ "$(log_count 'pr comment')" -eq 0 ]
    [ "$(log_count 'dependabot/alerts')" -eq 0 ]
}

@test "a PR whose checks are still running gets no comment" {
    open_prs 29:qs
    checks_reply "$HEAD" PENDING 'ci/tests=PENDING'
    run sweep
    [ "$(out any)" = false ]
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "the failing-checks sweep skips a superseded PR and still notifies on another" {
    export EXCLUDED_PRS='[25]'
    open_prs 25:qs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    comments 29
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment 29' 'GHSA-aaaa-bbbb-0001'
    [ "$(log_count 'number=25')" -eq 0 ]
}

@test "no open Dependabot PR reads nothing else" {
    echo '[]' >"$GH_STUB_DIR/pr_list"
    run sweep
    [ "$status" -eq 0 ]
    [ "$(out any)" = false ]
    [ "$(log_count 'gh api')" -eq 0 ]
}

@test "a rerun at the same head posts no second comment" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    comments 29 "<!-- dependabot-auto-merge:failing-checks:$HEAD -->
This PR would fix a high or critical Dependabot alert, but it fails a required check, so it needs a person."
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 0 ]
    grep -qF "already has a failing-checks comment for $HEAD" <<<"$output"
}

@test "a new head that still fails gets its own comment" {
    open_prs 29:qs
    checks_reply "$NEW_HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    comments 29 "<!-- dependabot-auto-merge:failing-checks:$HEAD -->"
    run sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment' "failing-checks:$NEW_HEAD"
}

@test "unreadable comments still post, with a warning" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    echo "gh: HTTP 502" >"$GH_STUB_DIR/GET_repos_acme_widgets_issues_29_comments_per_page_100.err"
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    grep -q '^::warning::Cannot read the comments on PR #29' <<<"$output"
}

@test "a failing check that is not required does not count" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=SUCCESS' 'coverage=FAILURE'
    alerts qs:critical
    run sweep
    [ "$(out any)" = false ]
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "with no named required check every failing check counts" {
    required_checks
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'coverage=FAILURE'
    alerts qs:critical
    comments 29
    run sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment' coverage
    grep -qF 'every failing check counts' <<<"$output"
}

@test "the workflow's own eligibility status is never a failing check" {
    required_checks
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'dependabot-auto-merge/eligibility=FAILURE' 'ci/tests=SUCCESS'
    alerts qs:critical
    run sweep
    [ "$(out any)" = false ]
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "a failing check run the token cannot read still counts when a required check is unseen" {
    # GitHub Actions writes check runs, and GITHUB_TOKEN without the checks
    # permission reads them as null. The rollup state still counts them.
    required_checks 'unit-tests'
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE null 'ci/other=SUCCESS'
    alerts qs:critical
    comments 29
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment' 'cannot read, likely' 'unit-tests'
}

@test "a failing unreadable check run does not count when every required check passed" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE null 'ci/tests=SUCCESS'
    alerts qs:critical
    run sweep
    [ "$(out any)" = false ]
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "the same check failing on several PRs is named in each comment and grouped in the summary" {
    open_prs 25:vitest 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    checks_reply "$NEW_HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    comments 29
    run sweep
    [ "$status" -eq 0 ]
    # Only #29 fixes a critical alert, but #25 shares its failing check.
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment' 29 'The same check fails on #25'
    grep -qF '`ci/tests`: #25, #29' "$GITHUB_STEP_SUMMARY"
}

@test "a PR whose checks cannot be read is left out with a warning" {
    open_prs 29:qs
    echo 'gh: HTTP 502' >"$GH_STUB_DIR/graphql_FailingChecks.err"
    run sweep
    [ "$status" -eq 0 ]
    [ "$(out any)" = false ]
    grep -q '^::warning::Cannot read the checks on PR #29' <<<"$output"
}

@test "unreadable alerts fail the job and post nothing" {
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    echo 'gh: HTTP 403: Resource not accessible by integration' \
        >"$GH_STUB_DIR/GET_repos_acme_widgets_dependabot_alerts_state_open_per_page_100.err"
    run sweep
    [ "$status" -ne 0 ]
    grep -q '^::error::Cannot read the open Dependabot alerts' <<<"$output"
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "a failed comment fails the job after trying every PR" {
    open_prs 25:vitest 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    checks_reply "$NEW_HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical vitest:high
    comments 25
    comments 29
    echo 'gh: HTTP 502' >"$GH_STUB_DIR/pr_comment.err"
    run sweep
    [ "$status" -eq 1 ]
    [ "$(log_count 'pr comment')" -eq 2 ]
    grep -q '^::error::Failed to comment on PR #25' <<<"$output"
    grep -q '^::error::Failed to comment on PR #29' <<<"$output"
}

@test "without review-team or review-users the comment carries no cc line" {
    REVIEW_TEAM='' REVIEW_USERS=''
    export REVIEW_TEAM REVIEW_USERS
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts qs:critical
    comments 29
    run sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    ! log_has_call 'pr comment' 'cc '
}

@test "a backtick in a check name cannot break out of its code span" {
    required_checks
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE 'tests` @everyone=FAILURE'
    alerts qs:critical
    comments 29
    run sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    ! grep -F 'pr comment' "$GH_STUB_LOG" | grep -qF 'tests\` @everyone'
}

@test "a failing optional status does not hide a required check run the token cannot read" {
    # ci/lint is readable and failing but not required. The required
    # unit-tests is an Actions check run, which comes back as null. Either
    # may be why the rollup failed, so the comment says the PR may fail.
    required_checks 'unit-tests'
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE null 'ci/lint=FAILURE'
    alerts qs:critical
    comments 29
    run sweep
    [ "$status" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    body=$(comment_body)
    grep -qF 'but it may fail a required check' <<<"$body"
    grep -qF -- '- Failing: possibly a check run this workflow cannot read (`unit-tests`), since a check that is not required also fails' <<<"$body"
}

@test "a check run the token cannot read is stated as failing when nothing else explains it" {
    required_checks 'unit-tests'
    open_prs 29:qs
    checks_reply "$HEAD" FAILURE null 'ci/lint=SUCCESS'
    alerts qs:critical
    comments 29
    run sweep
    body=$(comment_body)
    grep -qF 'but it fails a required check' <<<"$body"
    grep -qF -- '- Failing: a check run this workflow cannot read, likely `unit-tests`' <<<"$body"
}

@test "a scoped package name sits in a code span, so it mentions nobody" {
    open_prs 29:@babel/core
    checks_reply "$HEAD" FAILURE 'ci/tests=FAILURE'
    alerts @babel/core:critical
    comments 29
    run sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    body=$(comment_body)
    grep -qF -- '- Fixes: GHSA-aaaa-bbbb-0001 (critical, `@babel/core`)' <<<"$body"
    ! grep -qE '(^|[^`])@babel/core' <<<"$body"
}
