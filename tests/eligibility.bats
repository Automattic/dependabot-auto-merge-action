#!/usr/bin/env bats
# Tests for the step that records evaluate-pr's verdict as a commit status,
# run against the gh stub in tests/stubs/. The step script is pulled out of
# the YAML and run as-is.
#
# The status is the evidence the scheduled merge requires, because labels
# are not evidence: a triage user can apply the pending label or remove the
# review label. A status is bound to the commit it was written for, and
# creating one takes statuses: write, which a triage user does not have.
# tests/scheduled-merge.bats covers the reading side.

load helpers

setup_file() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    export RECORD_STEP="$BATS_FILE_TMPDIR/record-eligibility.sh"
    extract_run record-eligibility >"$RECORD_STEP"
    # Guard the extractor: an empty script would pass the no-status
    # assertions below for the wrong reason.
    [ -s "$RECORD_STEP" ]
    bash -n "$RECORD_STEP"
    grep -q 'statuses/' "$RECORD_STEP"
}

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github-output"
    export GITHUB_REPOSITORY="acme/widgets"
    export GH_STUB_DIR="$BATS_TEST_TMPDIR/fixtures"
    export GH_STUB_LOG="$BATS_TEST_TMPDIR/gh-calls.log"
    mkdir -p "$GH_STUB_DIR"
    : >"$GH_STUB_LOG"
    : >"$GITHUB_OUTPUT"
    PATH="$REPO_ROOT/tests/stubs:$PATH"
}

HEAD=1111111111111111111111111111111111111111

# Run the record step for $HEAD with Gate 2's pass output as $1, Gate 3's
# as $2 and Gate 4's as $3 (default true). Gates 3 and 4 run for every PR
# that clears Gate 2, so their own passes are the only thing that counts. The job status is $JOB_STATUS, success
# unless a test sets it. The flags match what the step's `shell: bash`
# expands to in Actions.
record() {
    HEAD_SHA=$HEAD RUN_URL=https://example.test/run JOB_STATUS="${JOB_STATUS:-success}" \
        GATE2_PASS="$1" GATE3_PASS="${2:-}" MAJOR_PASS="${3-true}" \
        bash --noprofile --norc -e -o pipefail "$RECORD_STEP"
}

status_post_key() {
    echo "POST_repos_acme_widgets_statuses_$HEAD"
}

@test "a PR that clears the gates records success on its head commit" {
    : >"$GH_STUB_DIR/$(status_post_key)"
    record true true
    log_has_call 'api' '-X POST' "statuses/$HEAD" 'state=success' \
        'context=dependabot-auto-merge/eligibility'
}

@test "a PR that fails the gates withdraws success recorded for the same commit" {
    : >"$GH_STUB_DIR/$(status_post_key)"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    # Gate 2 passed and Gate 3 failed, Gate 2 failed, an errored run that
    # reported neither, and Gate 3 errored before writing a pass.
    for verdict in 'true:false' 'false:' ':' 'true:'; do
        : >"$GH_STUB_LOG"
        : >"$GITHUB_OUTPUT"
        IFS=: read -r gate2 gate3_pass <<<"$verdict"
        record "$gate2" "$gate3_pass"
        log_has_call '-X POST' "statuses/$HEAD" 'state=failure'
        [ "$(log_count 'state=success')" -eq 0 ]
    done
}

@test "a major version bump records no success and withdraws earlier evidence" {
    : >"$GH_STUB_DIR/$(status_post_key)"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    # Gate 4 failed, and Gate 4 errored before writing a pass.
    for major in false ''; do
        : >"$GH_STUB_LOG"
        record true true "$major"
        log_has_call '-X POST' "statuses/$HEAD" 'state=failure'
        [ "$(log_count 'state=success')" -eq 0 ]
    done
}

@test "a cancelled or failed run records no success, even past the gates" {
    : >"$GH_STUB_DIR/$(status_post_key)"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    for job in cancelled failure; do
        : >"$GH_STUB_LOG"
        JOB_STATUS=$job record true true
        [ "$(log_count 'state=success')" -eq 0 ]
        log_has_call '-X POST' "statuses/$HEAD" 'state=failure'
    done
}

@test "withdrawal reads the newest status, not the oldest" {
    # Newest first, as the API returns them. Reading the oldest would see
    # the failure and leave the newer success in place.
    : >"$GH_STUB_DIR/$(status_post_key)"
    statuses_fixture "$HEAD" \
        "$(commit_status success 'github-actions[bot]')" \
        "$(commit_status failure 'github-actions[bot]')"
    record false
    log_has_call '-X POST' "statuses/$HEAD" 'state=failure'
}

@test "a routine update with no evidence gets no status" {
    # Writing failure on every ineligible commit would put a red status on
    # every routine Dependabot PR. There is nothing to withdraw here.
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]' ci/build)"
    record false
    [ "$(log_count '-X POST')" -eq 0 ]
}

@test "withdrawal ignores a success status someone else wrote" {
    statuses_fixture "$HEAD" "$(commit_status success trina)"
    record false
    [ "$(log_count '-X POST')" -eq 0 ]
}

@test "a status lookup failure withdraws anyway" {
    : >"$GH_STUB_DIR/$(status_post_key)"
    echo "gh: HTTP 403" >"$GH_STUB_DIR/GET_repos_acme_widgets_commits_${HEAD}_statuses_per_page_100.err"
    run record false
    [ "$status" -eq 0 ]
    grep -qF '::warning::' <<<"$output"
    log_has_call '-X POST' "statuses/$HEAD" 'state=failure'
}

@test "a status write failure fails the step" {
    # No POST fixture: the stub answers 404.
    run record true true
    [ "$status" -ne 0 ]
}

# --- what telemetry reports (QAO-778) ----------------------------------------

@test "a withdrawal of evidence seen to exist is reported as withdrawn" {
    : >"$GH_STUB_DIR/$(status_post_key)"
    statuses_fixture "$HEAD" "$(commit_status success 'github-actions[bot]')"
    record false
    [ "$(out withdrawn)" = "true" ]
}

@test "a write over an unreadable status list is not reported as withdrawn" {
    : >"$GH_STUB_DIR/$(status_post_key)"
    echo "gh: HTTP 403" >"$GH_STUB_DIR/GET_repos_acme_widgets_commits_${HEAD}_statuses_per_page_100.err"
    run record false
    [ "$status" -eq 0 ]
    [ "$(out withdrawn)" = "" ]
}
