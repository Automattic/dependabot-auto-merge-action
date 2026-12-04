#!/usr/bin/env bats

load helpers

setup_file() {
    WORKFLOW="$BATS_TEST_DIRNAME/../.github/workflows/dependabot-auto-merge.yml"
    export HANDOFF_STEP="$BATS_FILE_TMPDIR/handoff.sh"
    extract_run reconcile-prs >"$HANDOFF_STEP"
    [ -s "$HANDOFF_STEP" ]
}

setup() {
    export GH_STUB_DIR="$BATS_TEST_TMPDIR/stub" GH_STUB_LOG="$BATS_TEST_TMPDIR/gh.log"
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/output" GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary"
    mkdir -p "$GH_STUB_DIR"
    PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
    fixture="$BATS_TEST_DIRNAME/Fixtures/handoff"
    export GITHUB_REPOSITORY=Automattic/p2
    export REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending
    export REVIEW_TEAM=Automattic/security REVIEW_USERS=octocat
    prefix="$GH_STUB_DIR/GET_repos_Automattic_p2"
    pulls="${prefix}_pulls_state_open_per_page_100"
    jq '[.]' "$fixture/p2.json" >"$pulls"
    sha_a=$(jq -r '.[0][0].head.sha' "$pulls")
    sha_b=$(jq -r '.[0][1].head.sha' "$pulls")
    for pair in "6896 $sha_a" "6897 $sha_b"; do
        read -r pr sha <<<"$pair"
        jq -n --arg sha "$sha" --rawfile message "$fixture/$pr.txt" '
            [[{sha: $sha, author: {login: "dependabot[bot]"}, commit: {message: $message}}]]' \
            >"${prefix}_pulls_${pr}_commits_per_page_100"
        jq -n '[[{user: {login: "github-actions[bot]"},
            html_url: "https://github.example/Automattic/p2/pull/6897#issuecomment-1",
            body: "<!-- dependabot-auto-merge:review-routing:1 -->\nThis PR has been routed to the security-review path: CVSS score (6.1) is below the threshold of 7.0."}]]' \
            >"${prefix}_issues_${pr}_comments_per_page_100"
    done
    jq '[.[0:1]]' "$fixture/files.json" >"${prefix}_pulls_6896_files_per_page_100"
    jq '[.]' "$fixture/files.json" >"${prefix}_pulls_6897_files_per_page_100"
    both_green
}

checks() {
    jq -n --arg sha "$2" --arg state "$3" '
        {data: {repository: {pullRequest: {state: "OPEN", commits: {nodes: [
            {commit: {oid: $sha, statusCheckRollup: (if $state == "null" then null else {state: $state} end)}}]}}}}}' \
        >"$GH_STUB_DIR/graphql_ReadyChecks.$1"
}

sweep() {
    rm -f "$GH_STUB_DIR/.seq_graphql_ReadyChecks"
    : >"$GITHUB_STEP_SUMMARY"
    run bash --noprofile --norc -e -o pipefail "$HANDOFF_STEP"
    [ "$status" -eq 0 ]
}

both_green() {
    checks 1 "$sha_a" SUCCESS
    checks 2 "$sha_b" SUCCESS
}

assert_both_ready() {
    sweep
    [ "$(out excluded)" = '[]' ]
    [ "$(log_count 'pr comment')" -eq 2 ]
    grep -qxF -- '- #6896: ready posted' "$GITHUB_STEP_SUMMARY"
    grep -qxF -- '- #6897: ready posted' "$GITHUB_STEP_SUMMARY"
}

@test "the grouped p2 PR covers the subset and gets the only ready comment" {
    sweep
    [ "$(log_count 'pr close')" -eq 0 ]
    [ "$(log_count '/contents/')" -eq 0 ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment 6897' 'ready:' 'Ready for a person' 'Checks pass.' '#issuecomment-1' '#6896' \
        'glob' '14.0.6' 'Major bumps' '@Automattic/security' '@octocat'
    [ "$(out excluded)" = '[6896]' ]
    [ "$(wc -l <"$GITHUB_STEP_SUMMARY")" -eq 2 ]
    grep -qxF -- '- #6896: skipped superseded' "$GITHUB_STEP_SUMMARY"
    grep -qxF -- '- #6897: ready posted' "$GITHUB_STEP_SUMMARY"
}

@test "an unlabelled cover does not hide the subset it covers" {
    jq '.[0][1].labels = []' "$pulls" >"$pulls.tmp" && mv "$pulls.tmp" "$pulls"
    sweep
    [ "$(out excluded)" = '[]' ]
    log_has_call 'pr comment 6896' 'Checks pass.'
    [ "$(log_count 'pr comment 6897')" -eq 0 ]
}

@test "equal PRs with the same lockfiles both get a ready comment" {
    for pr in 6896 6897; do
        printf '[[{"filename":"blocks/package.json"},{"filename":"blocks/package-lock.json"}]]\n' \
            >"${prefix}_pulls_${pr}_files_per_page_100"
    done
    jq --arg sha "$sha_b" '.[0][0].sha = $sha' "${prefix}_pulls_6896_commits_per_page_100" \
        >"${prefix}_pulls_6897_commits_per_page_100"
    both_green
    assert_both_ready
}

@test "PRs for different dependencies both get a ready comment" {
    sed -i.bak 's/dompurify/another-package/g' "${prefix}_pulls_6896_commits_per_page_100"
    both_green
    assert_both_ready
}

@test "a cover must touch every manifest path in the subset" {
    printf '[[{"filename":"blocks/package-lock.json"},{"filename":"other/package.json"}]]\n' \
        >"${prefix}_pulls_6897_files_per_page_100"
    assert_both_ready
}

@test "pending and expected rollups wait for a later sweep" {
    for state in PENDING EXPECTED; do
        checks 2 "$sha_b" "$state"
        sweep
        [ "$(log_count 'pr comment')" -eq 0 ]
        grep -qxF -- '- #6897: skipped (checks unsettled)' "$GITHUB_STEP_SUMMARY"
    done
}

@test "a failing cover gets a handoff without hiding the passing subset" {
    checks 2 "$sha_b" FAILURE
    assert_both_ready
    log_has_call 'pr comment 6896' 'Checks pass.'
    log_has_call 'pr comment 6897' 'Checks fail: a person needs to look at why.'
    remember_comment
    sweep
    [ "$(log_count 'pr comment 6897')" -eq 1 ]
}

@test "an error rollup gets a handoff without hiding the passing subset" {
    checks 2 "$sha_b" ERROR
    assert_both_ready
    log_has_call 'pr comment 6897' 'Checks fail: a person needs to look at why.'
}

@test "a null rollup gets a handoff and can cover the subset" {
    checks 2 "$sha_b" null
    sweep
    [ "$(out excluded)" = '[6896]' ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment 6897' 'No checks.'
}

@test "mutual covers keep the lower PR number regardless of API order" {
    printf '[[{"filename":"blocks/package.json"},{"filename":"blocks/package-lock.json"}]]\n' \
        >"${prefix}_pulls_6896_files_per_page_100"
    printf '[[{"filename":"blocks/package.json"},{"filename":"pnpm-lock.yaml"}]]\n' \
        >"${prefix}_pulls_6897_files_per_page_100"
    jq --arg sha "$sha_b" '.[0][0].sha = $sha' "${prefix}_pulls_6896_commits_per_page_100" \
        >"${prefix}_pulls_6897_commits_per_page_100"
    jq '.[0] |= reverse' "$pulls" >"$BATS_TEST_TMPDIR/reversed"
    mv "$BATS_TEST_TMPDIR/reversed" "$pulls"
    checks 1 "$sha_b" SUCCESS
    checks 2 "$sha_a" SUCCESS
    sweep
    [ "$(out excluded)" = '[6897]' ]
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment 6896' 'Checks pass.'
}

posted_body() {
    local line
    line=$(grep -F 'pr comment 6897' "$GH_STUB_LOG" | tail -1)
    eval "set -- $line"
    printf '%s\n' "${!#}"
}

remember_comment() {
    jq --arg body "$(posted_body)" '.[0] += [{user: {login: "github-actions[bot]"}, body: $body}]' \
        "${prefix}_issues_6897_comments_per_page_100" >"$BATS_TEST_TMPDIR/comments"
    mv "$BATS_TEST_TMPDIR/comments" "${prefix}_issues_6897_comments_per_page_100"
}

@test "a rebase with the same dependency set does not repost" {
    sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    remember_comment
    new_sha=dddddddddddddddddddddddddddddddddddddddd
    sed -i.bak "s/$sha_b/$new_sha/g" "$pulls" "${prefix}_pulls_6897_commits_per_page_100"
    checks 2 "$new_sha" SUCCESS
    sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    grep -qxF -- '- #6897: already posted' "$GITHUB_STEP_SUMMARY"
}

@test "literal dependency markers escape double hyphens and still deduplicate" {
    for pr in 6896 6897; do
        sed -i.bak 's/dompurify/z--dompurify/g' "${prefix}_pulls_${pr}_commits_per_page_100"
    done
    sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    first_line=$(posted_body | head -1)
    [ "$first_line" = '<!-- dependabot-auto-merge:ready:["glob@14.0.6","z\u002d\u002ddompurify@3.4.18"] -->' ]
    remember_comment
    sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
}

@test "a changed dependency version gets a new ready comment" {
    sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    remember_comment
    sed -i.bak 's/14\.0\.6/14.0.7/g' "${prefix}_pulls_6897_commits_per_page_100"
    sweep
    [ "$(log_count 'pr comment')" -eq 2 ]
    log_has_call 'pr comment 6897' '14.0.7'
}

@test "the pending label waits for green and gets the same one-time mention" {
    sed -i.bak "s/$REVIEW_LABEL/$PENDING_LABEL/g" "$pulls"
    checks 2 "$sha_b" PENDING
    sweep
    [ "$(log_count 'pr comment')" -eq 0 ]
    checks 2 "$sha_b" SUCCESS
    sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
    log_has_call 'pr comment 6897' 'passed every gate' '@Automattic/security' '@octocat'
    remember_comment
    sweep
    [ "$(log_count 'pr comment')" -eq 1 ]
}

@test "missing dependency metadata still gets a handoff keyed on the head" {
    commits="${prefix}_pulls_6897_commits_per_page_100"
    jq '.[0][0].commit.message |= sub("  dependency-version: 14.0.6\n"; "")' "$commits" >"$commits.tmp"
    mv "$commits.tmp" "$commits"
    assert_both_ready
    log_has_call 'pr comment 6897' "ready:$sha_b" 'Checks pass.'
    grep -qF '::warning::Cannot read dependency metadata on PR #6897.' <<<"$output"
    remember_comment
    sweep
    [ "$(log_count 'pr comment 6897')" -eq 1 ]
}
