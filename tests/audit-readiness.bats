#!/usr/bin/env bats
# Tests for scripts/audit-readiness.sh, run against the gh stub in tests/stubs/.
#
# The contract these tests exist to defend: a check the caller's token cannot
# see is reported `unknown`, never `fail`. Calling a repo broken when we simply
# could not look is the failure mode that costs trust with the teams who own
# these repos, so most of what follows is about that distinction.

setup() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    SCRIPT="$REPO_ROOT/scripts/audit-readiness.sh"
    export GH_STUB_DIR="$BATS_TEST_TMPDIR/fixtures"
    export GH_STUB_LOG="$BATS_TEST_TMPDIR/gh-calls.log"
    OUT="$BATS_TEST_TMPDIR/out"
    mkdir -p "$GH_STUB_DIR"
    : >"$GH_STUB_LOG"
    PATH="$REPO_ROOT/tests/stubs:$PATH"
    # The script reads GH_HOST, so a value from the developer's shell would
    # change what the tests see. Tests that need a host set it per call.
    unset GH_HOST
}

fixture() {
    cat >"$GH_STUB_DIR/$1"
}

mutation_count() {
    grep -cE -- '-X (POST|PATCH|PUT|DELETE)' "$GH_STUB_LOG" || true
}

log_count() {
    grep -cF -- "$1" "$GH_STUB_LOG" || true
}

# A v1.7 caller as onboarded repos ship it, still granting the
# security-events: read that v1.6 needed.
good_caller() {
    cat <<'EOF'
name: Dependabot auto-merge
on:
  pull_request_target:
    types: [opened, synchronize, reopened, labeled]
  schedule:
    - cron: '0 9 * * *'
permissions:
  pull-requests: write
  contents: write
  security-events: read
  statuses: write
jobs:
  dependabot-auto-merge:
    uses: Automattic/dependabot-auto-merge-action/.github/workflows/dependabot-auto-merge.yml@8143c95d871e96dc12cb448aa1dde9c2abae694e # v1.5
    permissions:
      pull-requests: write
      contents: write
      security-events: read
      statuses: write
    with:
      event-name: ${{ github.event_name }}
    secrets:
      token: ${{ secrets.QUALITYOPS_DEPENDABOT_ALERTS_TOKEN }}
EOF
}

# Repo and organisation secret listings for repo $2, acme/widgets by default.
# Values are never readable through the API; names are, which is all the check
# needs.
secrets_fixture() {
    # ${1-...}, not ${1:-...}: an explicit "" means no repository secrets.
    local names=${1-QUALITYOPS_DEPENDABOT_ALERTS_TOKEN} key
    key=${2:-acme/widgets}
    key=${key//\//_}
    jq -cn --arg n "$names" '{secrets: ($n | split(",") | map(select(length > 0) | {name: .}))}' \
        | fixture "GET_repos_${key}_actions_secrets_per_page_100"
    fixture "GET_repos_${key}_actions_organization_secrets_per_page_100" <<<'{"secrets":[]}'
}

# The Dependabot security updates setting for repo $2, acme/widgets by
# default. Readable with an admin token only, so tests that want a pass
# write one. $1 is the response body.
security_updates_fixture() {
    local body='{"enabled":true,"paused":false}' key=${2:-acme/widgets}
    [[ -z ${1:-} ]] || body=$1
    key=${key//\//_}
    fixture "GET_repos_${key}_automated_security_fixes" <<<"$body"
}

# A repo where every check passes. Tests patch this with a jq expression to
# break exactly one thing, so a failure names its own cause.
base_node() {
    jq -n --arg caller "$(good_caller)" '{
      nameWithOwner: "acme/widgets",
      isArchived: false, isFork: false, isPrivate: false, isDisabled: false, isEmpty: false,
      pushedAt: "2026-09-01T00:00:00Z",
      autoMergeAllowed: true, squashMergeAllowed: true,
      mergeCommitAllowed: true, rebaseMergeAllowed: true,
      viewerPermission: "ADMIN", hasVulnerabilityAlertsEnabled: true,
      openAlerts: {totalCount: 0}, everAlerts: {totalCount: 5},
      latestRelease: null,
      defaultBranchRef: {
        name: "main",
        target: {committedDate: "2026-09-01T00:00:00Z", history: {totalCount: 100}},
        branchProtectionRule: null,
        rules: {totalCount: 1, nodes: [{
          type: "REQUIRED_STATUS_CHECKS",
          parameters: {
            __typename: "RequiredStatusChecksParameters",
            strictRequiredStatusChecksPolicy: false,
            requiredStatusChecks: [{context: "ci"}]
          },
          repositoryRuleset: {name: "Main rules", enforcement: "ACTIVE"}
        }]}
      },
      ft:   {nodes: [{name: "security-fast-track",  color: "0075ca", description: "x"}]},
      pend: {nodes: [{name: "auto-merge-pending",   color: "e4e669", description: "x"}]},
      sirt: {nodes: [{name: "sirt-review-required", color: "d93f0b", description: "x"}]},
      depYml: {byteSize: 100}, depYaml: null,
      caller: {byteSize: 559, isTruncated: false, text: $caller},
      root: {entries: [{name: "composer.json", type: "blob"}, {name: "package.json", type: "blob"}]}
    }'
}

# Always needed: the script probes GraphQL reachability before anything else.
viewer_fixture() {
    fixture graphql_Viewer <<<'{"data":{"viewer":{"login":"tester"},"rateLimit":{"remaining":4999}}}'
}

# Write a RepoSet response (the --repo path) from base_node patched by $1.
repo_set() {
    local patch=${1:-.}
    viewer_fixture
    secrets_fixture
    security_updates_fixture
    base_node | jq --argjson rl '{"cost":1,"remaining":4999,"resetAt":null}' \
        "{data: {rateLimit: \$rl, r_0: ($patch)}}" | fixture graphql_RepoSet
}

# Write a RepoSet response holding several nodes; each argument is a jq patch.
repo_set_many() {
    viewer_fixture
    secrets_fixture
    security_updates_fixture
    local out i=0 patch
    out=$(jq -n '{data: {rateLimit: {cost: 1, remaining: 4999, resetAt: null}}}')
    for patch in "$@"; do
        out=$(base_node | jq --argjson acc "$out" \
            "\$acc * {data: {r_$i: ($patch)}}")
        i=$((i + 1))
    done
    printf '%s' "$out" | fixture graphql_RepoSet
}

run_audit() {
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl "$@"
}

# Read a jq path out of the single record the run produced.
rec() {
    jq -r "$1" "$OUT/repos.jsonl"
}

# --- argument validation ------------------------------------------------------

@test "no arguments exits 2 with usage" {
    run "$SCRIPT"
    [ "$status" -eq 2 ]
    [[ $output == *"missing required argument"* ]]
    [[ $output == *"Usage:"* ]]
}

@test "no arguments makes no API call" {
    run "$SCRIPT"
    [ "$status" -eq 2 ]
    [ ! -s "$GH_STUB_LOG" ]
}

@test "invalid repository is refused" {
    run "$SCRIPT" --repo widgets
    [ "$status" -eq 2 ]
    [[ $output == *"invalid repository"* ]]
}

@test "a literal placeholder repo never reaches gh" {
    run "$SCRIPT" --repo '{owner}/{repo}'
    [ "$status" -eq 2 ]
    [ ! -s "$GH_STUB_LOG" ]
}

@test "--org and --repo together are refused" {
    run "$SCRIPT" --org acme --repo acme/widgets
    [ "$status" -eq 2 ]
    [[ $output == *"mutually exclusive"* ]]
}

@test "unknown option names itself" {
    run "$SCRIPT" --repo acme/widgets --frobnicate
    [ "$status" -eq 2 ]
    [[ $output == *"unknown option: --frobnicate"* ]]
}

@test "an option swallowing the next flag is refused before anything runs" {
    run "$SCRIPT" --repo acme/widgets --team --format
    [ "$status" -eq 2 ]
    [ ! -s "$GH_STUB_LOG" ]
}

@test "invalid --format, --status, --wave, --jobs and --merge-method are each refused" {
    run "$SCRIPT" --repo acme/widgets --format bogus
    [ "$status" -eq 2 ]
    run "$SCRIPT" --repo acme/widgets --status bogus
    [ "$status" -eq 2 ]
    run "$SCRIPT" --repo acme/widgets --wave 9
    [ "$status" -eq 2 ]
    run "$SCRIPT" --repo acme/widgets --jobs 0
    [ "$status" -eq 2 ]
    run "$SCRIPT" --repo acme/widgets --merge-method bogus
    [ "$status" -eq 2 ]
}

@test "the equals form of an option is accepted" {
    repo_set
    run "$SCRIPT" --repo=acme/widgets --out-dir="$OUT" --format=jsonl --merge-method=squash
    [ "$status" -eq 0 ]
    [ "$(rec .checks.merge_method.status)" = "pass" ]
}

# --- read-only discipline -----------------------------------------------------

@test "a full run issues no mutation" {
    repo_set
    run_audit
    [ "$status" -eq 0 ]
    [ "$(mutation_count)" -eq 0 ]
    [ "$(log_count 'gh pr')" -eq 0 ]
}

@test "without --out-dir the report goes to the state dir, not the current directory" {
    repo_set
    mkdir -p "$BATS_TEST_TMPDIR/target-checkout"
    cd "$BATS_TEST_TMPDIR/target-checkout"
    XDG_STATE_HOME="$BATS_TEST_TMPDIR/state" run "$SCRIPT" --repo acme/widgets --format jsonl
    [ "$status" -eq 0 ]
    [ -s "$BATS_TEST_TMPDIR/state/dependabot-auto-merge/audit/repos.jsonl" ]
    [ -z "$(ls -A "$BATS_TEST_TMPDIR/target-checkout")" ]
}

@test "--from-jsonl re-renders with no API call at all" {
    repo_set
    run_audit
    [ "$status" -eq 0 ]
    : >"$GH_STUB_LOG"
    run "$SCRIPT" --from-jsonl "$OUT/repos.jsonl" --format summary
    [ "$status" -eq 0 ]
    [ ! -s "$GH_STUB_LOG" ]
    [[ $output == *"Repositories audited: 1"* ]]
}

# --- the taxonomy -------------------------------------------------------------

@test "a fully configured repo is ready" {
    repo_set
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .verdict)" = "ready" ]
    [ "$(rec '.blockers | length')" -eq 0 ]
    [ "$(rec '.unknowns | length')" -eq 0 ]
}

@test "auto-merge off blocks, and --exit-code turns that into exit 1" {
    repo_set '. * {autoMergeAllowed: false}'
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .verdict)" = "blocked" ]
    [ "$(rec '.blockers | index("auto_merge") != null')" = "true" ]
    repo_set '. * {autoMergeAllowed: false}'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --exit-code
    [ "$status" -eq 1 ]
}

@test "a GraphQL error on one field reports unknown, not fail" {
    viewer_fixture
    secrets_fixture
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            r_0: (. * {hasVulnerabilityAlertsEnabled: null})},
                     errors: [{message: "Resource not accessible",
                               path: ["r_0", "hasVulnerabilityAlertsEnabled"]}]}' \
        | fixture graphql_RepoSet
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .checks.vuln_alerts.status)" = "unknown" ]
    [ "$(rec .verdict)" = "unknown" ]
    [ "$(rec '.blockers | length')" -eq 0 ]
}

@test "a fail outranks an unknown in the verdict" {
    viewer_fixture
    secrets_fixture
    security_updates_fixture
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            r_0: (. * {autoMergeAllowed: false,
                                       hasVulnerabilityAlertsEnabled: null})},
                     errors: [{message: "nope", path: ["r_0", "hasVulnerabilityAlertsEnabled"]}]}' \
        | fixture graphql_RepoSet
    run_audit
    [ "$(rec .verdict)" = "blocked" ]
    [ "$(rec '.blockers | length')" -eq 1 ]
    [ "$(rec '.unknowns | length')" -eq 1 ]
}

@test "a partial GraphQL response keeps every repo and matches errors by name" {
    # gh exits 1 when any alias errors but still prints the rest. acme/gone
    # cannot be read at all, and acme/two has one field it cannot read. By
    # position that error would land on acme/three once acme/gone is dropped.
    viewer_fixture
    local r
    for r in acme/gone acme/two acme/three; do secrets_fixture "" "$r"; done
    for r in acme/two acme/three; do security_updates_fixture "" "$r"; done
    for r in acme/two acme/three; do
        fixture "GET_repos_${r//\//_}_actions_organization_secrets_per_page_100" \
            <<<'{"secrets":[{"name":"QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"}]}'
    done
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            r_0: null,
                            r_1: (. * {nameWithOwner: "acme/two", hasVulnerabilityAlertsEnabled: null}),
                            r_2: (. * {nameWithOwner: "acme/three"})},
                     errors: [{message: "Could not resolve to a Repository", path: ["r_0"]},
                              {message: "Resource not accessible",
                               path: ["r_1", "hasVulnerabilityAlertsEnabled"]}]}' \
        | fixture graphql_RepoSet
    echo 1 >"$GH_STUB_DIR/graphql_RepoSet.exit"
    run "$SCRIPT" --repo acme/gone --repo acme/two --repo acme/three --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 3 ]
    run jq -r '"\(.repo) \(.verdict) \(.checks.vuln_alerts.status)"' "$OUT/repos.jsonl"
    grep -qx 'acme/gone unknown unknown' <<<"$output"
    grep -qx 'acme/two unknown unknown' <<<"$output"
    grep -qx 'acme/three ready pass' <<<"$output"
}

@test "a --repo the host does not have is reported as not found there and counted" {
    # A github.com repo audited against GitHub Enterprise: GraphQL nulls its
    # alias with a NOT_FOUND error. It must say so, not just read unknown.
    viewer_fixture
    secrets_fixture "" acme/locked
    secrets_fixture QUALITYOPS_DEPENDABOT_ALERTS_TOKEN acme/two
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            r_0: null, r_1: null,
                            r_2: (. * {nameWithOwner: "acme/two"})},
                     errors: [{type: "NOT_FOUND", path: ["r_0"],
                               message: "Could not resolve to a Repository with the name 'acme/gone'."},
                              {type: "FORBIDDEN", path: ["r_1"], message: "Resource not accessible"}]}' \
        | fixture graphql_RepoSet
    echo 1 >"$GH_STUB_DIR/graphql_RepoSet.exit"
    GH_HOST=github.a8c.com run "$SCRIPT" --repo acme/gone --repo acme/locked --repo acme/two --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [[ $output == *"2 repositories could not be read"* ]]
    [ "$(jq -r 'select(.repo=="acme/gone")|.checks.vuln_alerts.detail' "$OUT/repos.jsonl")" = "not found on github.a8c.com, or not visible to this token, so nothing could be read" ]
    [ "$(jq -r 'select(.repo=="acme/gone")|.checks.alerts_token.status' "$OUT/repos.jsonl")" = "unknown" ]
    [ "$(jq -r 'select(.repo=="acme/locked")|.checks.vuln_alerts.detail' "$OUT/repos.jsonl")" = "the sweep never returned this repository, so nothing could be read" ]
    [ "$(jq -r .sweep_missing "$OUT/run.json")" = "2" ]
}

@test "a --repo the host does not have is never probed over REST" {
    # No REST fixtures for acme/gone: every call for it could only 404 and
    # spend the quota the brake guards, so the probe must not make one.
    viewer_fixture
    secrets_fixture QUALITYOPS_DEPENDABOT_ALERTS_TOKEN acme/two
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            r_0: null,
                            r_1: (. * {nameWithOwner: "acme/two"})},
                     errors: [{type: "NOT_FOUND", path: ["r_0"],
                               message: "Could not resolve to a Repository with the name 'acme/gone'."}]}' \
        | fixture graphql_RepoSet
    echo 1 >"$GH_STUB_DIR/graphql_RepoSet.exit"
    GH_HOST=github.a8c.com run "$SCRIPT" --repo acme/gone --repo acme/two --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(log_count 'repos/acme/gone')" -eq 0 ]
    [ "$(log_count 'repos/acme/two/actions/secrets')" -ge 1 ]
    [ "$(rec 'select(.repo=="acme/gone")|.verdict')" = "unknown" ]
    [ "$(jq -r 'select(.repo=="acme/gone")|.checks.vuln_alerts.detail' "$OUT/repos.jsonl")" = "not found on github.a8c.com, or not visible to this token, so nothing could be read" ]
    [ "$(jq -r .unprobed "$OUT/run.json")" = "0" ]
    [ "$(jq -r .sweep_missing "$OUT/run.json")" = "1" ]
}

@test "repos the rate limit brake left unqueried are kept and counted" {
    viewer_fixture
    local i repos=()
    for i in $(seq 0 15); do repos+=(--repo "acme/r$i"); secrets_fixture "" "acme/r$i"; done
    base_node | jq '{data: ({rateLimit: {cost: 1, remaining: 10}}
        + ([range(0; 15)] | map({key: "r_\(.)", value: {nameWithOwner: "acme/r\(.)"}}) | from_entries))}' \
        | fixture graphql_RepoSet
    run "$SCRIPT" "${repos[@]}" --out-dir "$OUT" --format jsonl
    [ "$status" -eq 1 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 16 ]
    [ "$(jq -r 'select(.repo=="acme/r15")|.checks.vuln_alerts.detail' "$OUT/repos.jsonl")" = "not queried before the rate limit floor, so nothing could be read" ]
    [ "$(jq -r .sweep_missing "$OUT/run.json")" = "1" ]
}

@test "an org page with one unreadable repo is kept rather than shrunk" {
    viewer_fixture
    local r
    for r in acme/two acme/three acme/gone; do
        secrets_fixture QUALITYOPS_DEPENDABOT_ALERTS_TOKEN "$r"
    done
    fixture graphql_OrgProbe <<<'{"data":{"organization":{"login":"acme"}}}'
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            organization: {repositories: {
                              pageInfo: {hasNextPage: false, endCursor: null},
                              totalCount: 3,
                              nodes: [null,
                                      (. * {nameWithOwner: "acme/two", hasVulnerabilityAlertsEnabled: null}),
                                      (. * {nameWithOwner: "acme/three"})]}}},
                     errors: [{message: "Resource not accessible",
                               path: ["organization", "repositories", "nodes", 0, "autoMergeAllowed"]},
                              {message: "Resource not accessible",
                               path: ["organization", "repositories", "nodes", 1, "hasVulnerabilityAlertsEnabled"]}]}' \
        | fixture graphql_RepoPage
    echo 1 >"$GH_STUB_DIR/graphql_RepoPage.exit"
    fixture graphql_RepoNames <<'EOF'
{"data":{"rateLimit":{"cost":1,"remaining":4999},"organization":{"repositories":{
  "pageInfo":{"hasNextPage":false,"endCursor":null},
  "nodes":[{"nameWithOwner":"acme/gone"},{"nameWithOwner":"acme/two"},{"nameWithOwner":"acme/three"}]}}}}
EOF
    fixture graphql_DependabotPRs <<<'{"data":{"rateLimit":{"cost":1,"remaining":4999},"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(log_count 'graphql')" -ge 1 ]
    [ "$(log_count 'RepoPage')" -eq 1 ]
    run jq -r '"\(.repo) \(.checks.vuln_alerts.status)"' "$OUT/repos.jsonl"
    grep -qx 'acme/gone unknown' <<<"$output"
    grep -qx 'acme/two unknown' <<<"$output"
    grep -qx 'acme/three pass' <<<"$output"
}

@test "--repo mode queries in chunks rather than all at once" {
    # One query over every repo is refused with a 502 at around 16.
    local patches=() args=() i
    for i in $(seq 0 15); do
        patches+=(". * {nameWithOwner: \"acme/r$i\"}")
        args+=(--repo "acme/r$i")
    done
    repo_set_many "${patches[@]}"
    run "$SCRIPT" "${args[@]}" --out-dir "$OUT" --format jsonl
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 16 ]
    [ "$(log_count 'RepoSet')" -eq 2 ]
}

@test "a repo the probe never reached is unknown, not n/a" {
    # The first probe's REST headers trip the rate brake, so acme/two is never
    # probed. No root manifest says nothing about its subdirectories.
    repo_set_many '. * {nameWithOwner: "acme/one", depYml: null, depYaml: null, caller: null,
                        root: {entries: [{name: "README.md", type: "blob"}]}}' \
                  '. * {nameWithOwner: "acme/two", depYml: null, depYaml: null, caller: null,
                        root: {entries: [{name: "README.md", type: "blob"}]}}'
    secrets_fixture QUALITYOPS_DEPENDABOT_ALERTS_TOKEN acme/one
    fixture GET_repos_acme_one_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"README.md"}]}
EOF
    GH_STUB_RATELIMIT=10 run "$SCRIPT" --repo acme/one --repo acme/two --out-dir "$OUT" \
        --format jsonl --rate-floor 100 --jobs 1
    [ "$status" -ne 0 ]
    [ "$(jq -r 'select(.repo == "acme/two") | .verdict' "$OUT/repos.jsonl")" = "unknown" ]
    [ "$(jq -r 'select(.repo == "acme/two") | .checks.dependabot_config.status' "$OUT/repos.jsonl")" = "unknown" ]
    [ "$(jq -r .unprobed "$OUT/run.json")" = "1" ]
}

@test "--include-archived probes the archived repos it brings in" {
    repo_set '. * {isArchived: true, depYml: null, depYaml: null}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"package.json"}]}
EOF
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --include-archived
    [ "$(log_count 'git/trees')" -eq 1 ]
    [ "$(rec .checks.dependabot_config.status)" = "pass" ]
}

@test "the workers run when the script is called by a bare name" {
    # xargs cannot exec "audit-readiness.sh" from the current directory.
    repo_set '. * {depYml: null, depYaml: null}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"package.json"}]}
EOF
    cd "$(dirname "$SCRIPT")"
    run bash "$(basename "$SCRIPT")" --repo acme/widgets --out-dir "$OUT" --format jsonl --jobs 2
    [ "$status" -eq 0 ]
    [ "$(log_count 'git/trees')" -eq 1 ]
    [ "$(jq -r .unprobed "$OUT/run.json")" = "0" ]
}

@test "a run stopped part-way leaves the previous artifact intact" {
    # The tree call takes two seconds, long enough to signal the run while
    # it is probing.
    repo_set '. * {depYml: null, depYaml: null}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<<'{"truncated":false,"tree":[]}'
    echo 2 >"$GH_STUB_DIR/GET_repos_acme_widgets_git_trees_main_recursive_1.delay"
    mkdir -p "$OUT"
    echo '{"repo":"acme/previous"}' >"$OUT/repos.jsonl"
    "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --jobs 1 >/dev/null 2>&1 &
    local pid=$! i status=0
    for i in $(seq 1 50); do
        grep -qF 'git/trees' "$GH_STUB_LOG" 2>/dev/null && break
        sleep 0.1
    done
    kill -TERM "$pid"
    wait "$pid" || status=$?
    [ "$status" -eq 143 ]
    [ "$(cat "$OUT/repos.jsonl")" = '{"repo":"acme/previous"}' ]
}

@test "one broken node does not lose the others in the same page" {
    repo_set_many '. * {nameWithOwner: "acme/one"}' \
                  '. * {nameWithOwner: "acme/two", autoMergeAllowed: false}' \
                  '. * {nameWithOwner: "acme/three"}'
    run "$SCRIPT" --repo acme/one --repo acme/two --repo acme/three \
        --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 3 ]
}

# --- required checks: parity with the workflow's preflight job ----------------

@test "a ruleset with checks passes without any REST call" {
    repo_set
    run_audit
    [ "$(rec .checks.required_checks.status)" = "pass" ]
    [ "$(rec .checks.required_checks.path)" = "ruleset" ]
    [ "$(log_count 'branches')" -eq 0 ]
}

@test "classic protection visible in the bulk sweep passes without a REST call" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []},
                                      branchProtectionRule: {requiresStatusChecks: true,
                                                             requiredStatusCheckContexts: ["ci"],
                                                             requiredApprovingReviewCount: 0}}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "pass" ]
    [ "$(rec .checks.required_checks.path)" = "classic" ]
    [ "$(log_count 'branches')" -eq 0 ]
}

@test "classic protection that turns on status checks but names none fails" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []},
                                      branchProtectionRule: {requiresStatusChecks: true,
                                                             requiredStatusCheckContexts: [],
                                                             requiredApprovingReviewCount: 0}}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "fail" ]
    [[ "$(rec .checks.required_checks.detail)" == *"name no check"* ]]
}

@test "classic protection with no status checks fails without a REST call" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []},
                                      branchProtectionRule: {requiresStatusChecks: false,
                                                             requiredStatusCheckContexts: [],
                                                             requiredApprovingReviewCount: 0}}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "fail" ]
    [ "$(log_count 'branches')" -eq 0 ]
}

@test "an empty classic list beside a ruleset check passes on the ruleset" {
    repo_set '. * {defaultBranchRef: {branchProtectionRule: {requiresStatusChecks: true,
                                                             requiredStatusCheckContexts: [],
                                                             requiredApprovingReviewCount: 0}}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "pass" ]
    [ "$(rec .checks.required_checks.path)" = "ruleset" ]
}

@test "protected with an empty required-checks list fails via the classic fallback" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":true}'
    fixture GET_repos_acme_widgets_branches_main_protection <<<'{"required_status_checks":{"contexts":[],"checks":[]}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "fail" ]
}

@test "an unprotected default branch fails" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":false}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "fail" ]
    [ "$(rec .verdict)" = "blocked" ]
}

@test "protected with required checks passes via the classic fallback" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":true}'
    fixture GET_repos_acme_widgets_branches_main_protection <<<'{"required_status_checks":{"contexts":["ci"]}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "pass" ]
}

@test "protected with no required checks fails" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":true}'
    fixture GET_repos_acme_widgets_branches_main_protection <<<'{"required_status_checks":null}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "fail" ]
}

@test "protected but unreadable protection is unknown, matching preflight's warn" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":true}'
    # No protection fixture: the stub 404s, exactly as the admin-only endpoint
    # does for a token without admin.
    run_audit
    [ "$(rec .checks.required_checks.status)" = "unknown" ]
    [ "$(rec .verdict)" = "unknown" ]
    [[ "$(rec .checks.required_checks.detail)" == *"admin token"* ]]
}

@test "a branch protected only by a ruleset fails, even though .protected is true" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    # github.com reports .protected for a ruleset too. The .protection
    # summary is classic protection only.
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":true,"protection":{"enabled":false,"required_status_checks":{"contexts":[],"checks":[]}}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "fail" ]
    [[ "$(rec .checks.required_checks.detail)" == *"no classic branch protection"* ]]
}

@test "classic protection's checks are read from the branch summary, without admin" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":true,"protection":{"enabled":true,"required_status_checks":{"contexts":["ci"],"checks":[{"context":"ci","app_id":null}]}}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "pass" ]
    [ "$(log_count 'branches/main/protection')" -eq 0 ]
}

@test "classic protection whose summary names no check fails" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":true,"protection":{"enabled":true,"required_status_checks":{"contexts":[],"checks":[]}}}'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "fail" ]
    [ "$(log_count 'branches/main/protection')" -eq 0 ]
}

@test "an unreadable branch is unknown, never fail" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main.err <<<'gh: Not Found (HTTP 404)'
    run_audit
    [ "$(rec .checks.required_checks.status)" = "unknown" ]
}

@test "a branch name with URL-significant characters is encoded" {
    repo_set '. * {defaultBranchRef: {name: "feature/x#1",
                                      rules: {totalCount: 0, nodes: []},
                                      branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_feature_2Fx_231 <<<'{"protected":false}'
    run_audit
    [ "$(log_count 'feature%2Fx%231')" -ge 1 ]
}

# --- labels -------------------------------------------------------------------

@test "all three labels present passes" {
    repo_set
    run_audit
    [ "$(rec .checks.labels.status)" = "pass" ]
}

@test "a missing label fails and names itself" {
    repo_set '. * {pend: {nodes: []}}'
    run_audit
    [ "$(rec .checks.labels.status)" = "fail" ]
    [[ "$(rec .checks.labels.detail)" == *"auto-merge-pending"* ]]
}

@test "labels differing only in case pass, because the runtime is case-insensitive" {
    repo_set '. * {ft: {nodes: [{name: "Security-Fast-Track", color: "0075ca", description: "x"}]}}'
    run_audit
    [ "$(rec .checks.labels.status)" = "pass" ]
}

@test "fuzzy label search results are not counted as a match" {
    # labels(query:) is a substring search that returns junk; only an exact
    # (case-insensitive) name may satisfy the check.
    repo_set '. * {sirt: {nodes: [{name: "forge", color: "ffffff", description: "x"}]}}'
    run_audit
    [ "$(rec .checks.labels.status)" = "fail" ]
    [[ "$(rec .checks.labels.detail)" == *"sirt-review-required"* ]]
}

@test "a custom label name is sent in the query and checked" {
    repo_set '. * {ft: {nodes: [{name: "fast-track", color: "0075ca", description: "x"}]}}'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --fast-track-label fast-track
    [ "$status" -eq 0 ]
    [ "$(rec .checks.labels.status)" = "pass" ]
}

@test "a label whose colour drifted still passes, as a risk" {
    repo_set '. * {ft: {nodes: [{name: "security-fast-track", color: "123456", description: "x"}]}}'
    run_audit
    [ "$(rec .checks.labels.status)" = "pass" ]
    [ "$(rec '.risks | map(.id) | index("label_drift") != null')" = "true" ]
}

# --- dependabot config --------------------------------------------------------

@test "a .yaml config fails, because Dependabot only reads .yml" {
    repo_set '. * {depYml: null, depYaml: {byteSize: 50}}'
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "fail" ]
    [[ "$(rec .checks.dependabot_config.detail)" == *".yml"* ]]
}

@test "no manifest anywhere is n/a, not a failure" {
    repo_set '. * {depYml: null, depYaml: null, caller: null,
                   root: {entries: [{name: "README.md", type: "blob"}]}}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"README.md"},{"type":"blob","path":"src/thing.php"}]}
EOF
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "na" ]
    [ "$(rec .verdict)" = "na" ]
    [ "$(rec .wave.band)" = "null" ]
}

@test "manifests only in subdirectories are found, not read as no dependencies" {
    # Keying manifest detection on the root tree alone dropped these repos out
    # of the rollout entirely while reporting them as having nothing to scan.
    repo_set '. * {depYml: null, depYaml: null,
                   root: {entries: [{name: "README.md", type: "blob"}]}}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"README.md"},{"type":"blob","path":"packages/a/package.json"},{"type":"blob","path":"packages/b/composer.json"}]}
EOF
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "fail" ]
    [ "$(rec .verdict)" != "na" ]
    [[ "$(rec .checks.dependabot_config.detail)" == *"packages/a/package.json"* ]]
}

@test "no config passes when every manifest is at the root" {
    # Dependabot's security updates cover default paths without a config, so
    # requiring one here would fail a repo that is actually fine.
    repo_set '. * {depYml: null, depYaml: null}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"composer.json"},{"type":"blob","path":"package.json"},{"type":"blob","path":"src/Thing.php"}]}
EOF
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "pass" ]
    [ "$(rec .verdict)" = "ready" ]
}

@test "no config fails when a manifest sits outside the root" {
    repo_set '. * {depYml: null, depYaml: null}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"package.json"},{"type":"blob","path":"packages/thing/package.json"}]}
EOF
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "fail" ]
    [[ "$(rec .checks.dependabot_config.detail)" == *"packages/thing/package.json"* ]]
}

@test "vendored and fixture manifests do not count as needing a mapping" {
    # Matches the hard and soft exclusion lists in docs/directory-mapping.md.
    repo_set '. * {depYml: null, depYaml: null}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"composer.json"},{"type":"blob","path":"vendor/acme/lib/composer.json"},{"type":"blob","path":"node_modules/x/package.json"},{"type":"blob","path":"utils/__tests__/fixtures/test-package/package.json"},{"type":"blob","path":"dist/package.json"}]}
EOF
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "pass" ]
}

@test "an unreadable file tree is not reported as having no dependencies" {
    # "no manifest found" and "could not look" are different answers, and
    # calling the second one not-applicable drops the repo from the rollout.
    repo_set '. * {depYml: null, depYaml: null, caller: null,
                   root: {entries: [{name: "README.md", type: "blob"}]}}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":true,"tree":[]}
EOF
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "unknown" ]
    [ "$(rec .verdict)" = "unknown" ]
}

@test "a truncated file tree is unknown, never a verdict" {
    # Deciding on an incomplete list is the exact failure this check exists to
    # catch, so it refuses rather than guessing.
    repo_set '. * {depYml: null, depYaml: null}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":true,"tree":[{"type":"blob","path":"package.json"}]}
EOF
    run_audit
    [ "$(rec .checks.dependabot_config.status)" = "unknown" ]
    [[ "$(rec .checks.dependabot_config.detail)" == *"truncated"* ]]
}

# --- caller workflow ----------------------------------------------------------

@test "the shipped caller shape passes and reports its pin" {
    repo_set
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec .caller.ref_kind)" = "sha" ]
    [ "$(rec .caller.version_comment)" = "v1.5" ]
}

@test "a tag pin fails, because the org requires SHA pinning" {
    repo_set '.caller.text |= sub("@8143c95d871e96dc12cb448aa1dde9c2abae694e"; "@v1.5")'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "fail" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"commit SHA"* ]]
}

@test "types without labeled fails, because fast-track cannot work" {
    repo_set '.caller.text |= sub("\\[opened, synchronize, reopened, labeled\\]"; "[opened, synchronize]")'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "fail" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"labeled"* ]]
}

# --- merge mode (QAO-697) ---------------------------------------------------

NO_SCHEDULE='.caller.text |= sub("  schedule:\n    - cron: .0 9 \\* \\* \\*.\n"; "")'

# Set input $1 to $2 in the caller's with: block.
with_input() {
    printf '.caller.text |= sub("      event-name: "; "      %s: %s\n      event-name: ")' "$1" "$2"
}

@test "a caller that passes no merge-mode is unattended" {
    repo_set
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "unattended" ]
    [ "$(rec .caller.merge_mode.source)" = "default" ]
}

@test "merge-mode human-only is read from the caller" {
    repo_set "$(with_input merge-mode "'human-only'")"
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "human-only" ]
    [ "$(rec .caller.merge_mode.source)" = "input" ]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
}

# Before the input, dropping the schedule trigger was the only way to keep
# merges human, so a caller that did it is reported as human-only.
@test "a caller with no schedule trigger and no merge-mode is human-only" {
    repo_set "$NO_SCHEDULE"
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "human-only" ]
    [ "$(rec .caller.merge_mode.source)" = "no schedule trigger" ]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
}

@test "an explicit unattended mode with no schedule trigger fails, because nothing merges" {
    repo_set "$NO_SCHEDULE | $(with_input merge-mode unattended)"
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "fail" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"no schedule trigger, so nothing merges"* ]]
}

@test "a human-only caller with no schedule trigger reports a high risk for missing reviewer mentions" {
    repo_set "$NO_SCHEDULE | $(with_input merge-mode "'human-only'")"
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec '.risks[] | select(.id == "failing_pr_notice_off") | .severity')" = "high" ]
    detail=$(rec '.risks[] | select(.id == "failing_pr_notice_off") | .detail')
    [[ $detail == *"never mentions reviewers; add the README schedule trigger" ]]
}

@test "a caller made human-only by dropping its schedule is told to add the mode with the trigger" {
    repo_set "$NO_SCHEDULE"
    run_audit
    [[ "$(rec '.risks[] | select(.id == "failing_pr_notice_off") | .detail')" == *"schedule trigger with merge-mode: human-only" ]]
}

@test "a human-only caller with a schedule trigger, or an unattended one, reports no notice risk" {
    repo_set "$(with_input merge-mode "'human-only'")"
    run_audit
    [ "$(rec '.risks | map(.id) | index("failing_pr_notice_off")')" = "null" ]
    repo_set
    run_audit
    [ "$(rec '.risks | map(.id) | index("failing_pr_notice_off")')" = "null" ]
}

@test "an unrecognised merge-mode fails, because preflight fails every run" {
    repo_set "$(with_input merge-mode human_only)"
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "fail" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"merge-mode human_only is neither unattended nor human-only"* ]]
}

@test "a commented-out merge-mode does not count" {
    repo_set "$(with_input "# merge-mode" human-only)"
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "unattended" ]
}

# Found on the QAO-697 fixture: a workflow_dispatch input of the same name
# came first, and the mode was read from the line after it as "type:".
@test "a workflow_dispatch input named merge-mode is not read as the mode" {
    local dispatch='  workflow_dispatch:\n    inputs:\n      merge-mode:\n        type: string\n        default: human-only\n'
    repo_set "$(printf '.caller.text |= sub("permissions:"; "%spermissions:")' "$dispatch") | $(with_input merge-mode human-only)"
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "human-only" ]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
}

@test "a merge-mode set by an expression is unknown, not invalid" {
    repo_set "$(with_input merge-mode "\${{ vars.MERGE_MODE }}")"
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "unknown" ]
    [ "$(rec .caller.merge_mode.source)" = "expression" ]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
}

# The workflow makes no merge in human-only mode, so the settings that only
# its own merge needs cannot block the repo. Preflight warns on them there.
@test "human-only does not block on the settings only the scheduled merge needs" {
    repo_set ". * {autoMergeAllowed: false, squashMergeAllowed: false} | $(with_input merge-mode human-only)"
    run_audit
    [ "$(rec .verdict)" = "ready" ]
    [ "$(rec .checks.auto_merge.status)" = "na" ]
    [ "$(rec .checks.merge_method.status)" = "na" ]
    [[ "$(rec .checks.auto_merge.detail)" == "human-only, so this does not block: "* ]]
}

@test "the same settings still block an unattended repo" {
    repo_set ". * {autoMergeAllowed: false, squashMergeAllowed: false}"
    run_audit
    [ "$(rec .verdict)" = "blocked" ]
    [ "$(rec .checks.auto_merge.status)" = "fail" ]
    [ "$(rec .checks.merge_method.status)" = "fail" ]
}

@test "human-only drops the approval risk, since a person merges anyway" {
    local rule='{type: "PULL_REQUEST", parameters: {__typename: "PullRequestParameters", requiredApprovingReviewCount: 1}, repositoryRuleset: {name: "Main rules", enforcement: "ACTIVE"}}'
    repo_set ".defaultBranchRef.rules.nodes += [$rule]"
    run_audit
    [ "$(rec '.risks | map(.id) | index("approval_rule") != null')" = "true" ]
    repo_set ".defaultBranchRef.rules.nodes += [$rule] | $(with_input merge-mode human-only)"
    run_audit
    [ "$(rec '.risks | map(.id) | index("approval_rule")')" = "null" ]
}

# Found in review of #15: a flow-style dispatch input was read as the mode,
# and any key of the same name elsewhere in the file could be. Inputs are
# read from the with: block of the job that calls the workflow only.
@test "a flow-style workflow_dispatch input named merge-mode is not read as the mode" {
    local dispatch='  workflow_dispatch:\n    inputs:\n      merge-mode: {type: string, default: human-only}\n'
    repo_set "$(printf '.caller.text |= sub("permissions:"; "%spermissions:")' "$dispatch")"
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "unattended" ]
    [ "$(rec .caller.merge_mode.source)" = "default" ]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
}

@test "a review-team outside the with: block does not count as set" {
    repo_set '.caller.text |= sub("permissions:"; "env:\n  review-team: acme/security\npermissions:")'
    run_audit
    [ "$(rec .caller.review_team)" = "null" ]
    [ "$(rec '.risks | map(.id) | index("review_team_unset") != null')" = "true" ]
}

@test "an input under secrets: is not read as a with: input" {
    repo_set '.caller.text |= sub("      token: "; "      merge-mode: human-only\n      token: ")'
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "unattended" ]
}

# Found in the second review of #15. A job is a mapping, so with: can come
# before uses:, and a with: the audit cannot read must not pass as defaults.
@test "a with: block above uses: is still read" {
    repo_set '.caller.text |= (sub("    with:\n      event-name: [^\n]*\n"; "")
                               | sub("    uses: "; "    with:\n      event-name: ${{ github.event_name }}\n      merge-mode: human-only\n      review-team: acme/security\n    uses: "))'
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "human-only" ]
    [ "$(rec .caller.review_team)" = "acme/security" ]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
}

@test "a with: on one line is unrecognized, not read as defaults" {
    repo_set '.caller.text |= sub("    with:\n      event-name: [^\n]*\n"; "    with: {event-name: \"${{ github.event_name }}\", merge-mode: human-only}\n")'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "unknown" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"with: on one line"* ]]
    [ "$(rec .caller.merge_mode.mode)" = "unknown" ]
    [ "$(rec '.risks | map(.id) | index("review_team_unset")')" = "null" ]
    [ "$(rec .verdict)" = "unknown" ]
}

@test "another job with its own with: block is not read" {
    repo_set '.caller.text |= sub("jobs:\n"; "jobs:\n  other:\n    runs-on: ubuntu-latest\n    with:\n      merge-mode: human-only\n      review-team: acme/other\n    steps:\n      - run: echo\n")'
    run_audit
    [ "$(rec .caller.merge_mode.mode)" = "unattended" ]
    [ "$(rec .caller.review_team)" = "null" ]
}

# Every check and risk human-only converts, each pinned on its own.
@test "human-only turns each scheduled-merge check from fail to na" {
    local broken='. * {autoMergeAllowed: false, squashMergeAllowed: false}
        | .defaultBranchRef.rules.nodes = []
        | .defaultBranchRef.branchProtectionRule = {requiresStatusChecks: false, requiredStatusCheckContexts: [],
            restrictsPushes: true, pushAllowances: {totalCount: 0, nodes: []}}'
    repo_set "$broken"
    run_audit
    for c in auto_merge required_checks merge_method push_restrictions; do
        [ "$(rec ".checks.$c.status")" = "fail" ]
    done
    repo_set "$broken | $(with_input merge-mode human-only)"
    run_audit
    for c in auto_merge required_checks merge_method push_restrictions; do
        [ "$(rec ".checks.$c.status")" = "na" ]
        [[ "$(rec ".checks.$c.detail")" == "human-only, so this does not block: "* ]]
    done
    [ "$(rec .verdict)" = "ready" ]
}

@test "human-only drops the restricted-update risk" {
    local rule='{type: "UPDATE", parameters: null, repositoryRuleset: {name: "Main rules", enforcement: "ACTIVE"}}'
    repo_set ".defaultBranchRef.rules.nodes += [$rule]"
    run_audit
    [ "$(rec '.risks | map(.id) | index("update_restricted") != null')" = "true" ]
    repo_set ".defaultBranchRef.rules.nodes += [$rule] | $(with_input merge-mode human-only)"
    run_audit
    [ "$(rec '.risks | map(.id) | index("update_restricted")')" = "null" ]
}

@test "human-only keeps the checks and risks a person still needs" {
    repo_set ". * {hasVulnerabilityAlertsEnabled: false} | $(with_input merge-mode human-only)"
    run_audit
    [ "$(rec .checks.vuln_alerts.status)" = "fail" ]
    [ "$(rec .verdict)" = "blocked" ]
}

@test "the table, csv and summary report the merge mode" {
    repo_set "$(with_input merge-mode human-only)"
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format table --format csv --format summary
    [ "$status" -eq 0 ]
    [[ $output == *"MODE"* ]]
    grep -qE '^acme/widgets +ready +human-only ' <<<"$output"
    [[ $output == *"merge_method,merge_mode,blockers"* ]]
    [[ $output == *'"pass","human-only",'* ]]
    grep -qE '^  1 +human-only$' <<<"$(sed -n '/^Merge mode:/,/^$/p' <<<"$output")"
}

# --- review routing (QAO-697) -----------------------------------------------

@test "a caller with no review-team is a risk" {
    repo_set
    run_audit
    [ "$(rec '.risks | map(.id) | index("review_team_unset") != null')" = "true" ]
    [ "$(rec .verdict)" = "ready" ]
}

@test "a caller with a review-team is not" {
    repo_set "$(with_input review-team "'acme/security'")"
    run_audit
    [ "$(rec .caller.review_team)" = "acme/security" ]
    [ "$(rec '.risks | map(.id) | index("review_team_unset")')" = "null" ]
}

# review-users mentions people as review-team does (QAO-849), so either
# one clears the risk.
@test "a caller with review-users alone is not" {
    repo_set "$(with_input review-users "'alice, bob'")"
    run_audit
    [ "$(rec .caller.review_team)" = "null" ]
    [ "$(rec .caller.review_users)" = "alice, bob" ]
    [ "$(rec '.risks | map(.id) | index("review_team_unset")')" = "null" ]
}

@test "a caller with both records both" {
    repo_set "$(with_input review-team "'acme/security acme/web'") | $(with_input review-users "'@alice'")"
    run_audit
    [ "$(rec .caller.review_team)" = "acme/security acme/web" ]
    [ "$(rec .caller.review_users)" = "@alice" ]
    [ "$(rec '.risks | map(.id) | index("review_team_unset")')" = "null" ]
}

@test "the review risk names both inputs" {
    repo_set
    run_audit
    [ "$(rec .caller.review_users)" = "null" ]
    rec '.risks[] | select(.id == "review_team_unset") | .detail' | grep -qF 'no review-team or review-users'
}

@test "permissions present in only one block fails" {
    repo_set '.caller.text |= sub("    permissions:\n      pull-requests: write\n      contents: write\n      security-events: read\n      statuses: write\n"; "")'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "fail" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"permissions"* ]]
}

# The README's callers are what people copy, so the audit must pass them as
# written: the workflow shape and the secrets they name. The github.com
# caller grants vulnerability-alerts: read and needs no alerts secret.
@test "the github.com caller from the README passes as written, with no secrets" {
    local readme_caller
    readme_caller=$(awk '/^# \.github\/workflows\/dependabot-auto-merge\.yml$/{on=1} on&&/^```$/{exit} on' "$REPO_ROOT/README.md" \
        | sed 's/@<sha>/@8143c95d871e96dc12cb448aa1dde9c2abae694e/')
    [[ $readme_caller == *"statuses: write"* ]]
    [ "$(grep -c '^ *vulnerability-alerts: read$' <<<"$readme_caller")" -eq 2 ]
    [ "$(grep -c '^ *id-token: write$' <<<"$readme_caller")" -eq 2 ]
    [[ $readme_caller != *"app-client-id"* ]]
    [[ $readme_caller != *"telemetry-"* ]]
    repo_set ".caller.text = $(jq -n --arg t "$readme_caller" '$t')"
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [[ "$(rec .checks.alerts_token.detail)" == *"GITHUB_TOKEN"* ]]
    [ "$(rec '.risks | map(.id) | index("extra_permissions")')" = "null" ]
    [ "$(rec '[.risks[].id | select(startswith("telemetry_"))]')" = "[]" ]
    [ "$(rec '.risks | map(.id) | index("failing_pr_notice_off")')" = "null" ]
}

# The github.a8c.com caller passes the App, from organisation Actions
# secrets, where the README says to put them.
@test "the github.a8c.com caller from the README passes as written" {
    local readme_caller
    readme_caller=$(awk '/^# \.github\/workflows\/dependabot-auto-merge\.yml on github\.a8c\.com$/{on=1} on&&/^```$/{exit} on' "$REPO_ROOT/README.md" \
        | sed 's/@<sha>/@8143c95d871e96dc12cb448aa1dde9c2abae694e/')
    [[ $readme_caller == *"statuses: write"* ]]
    [[ $readme_caller != *"vulnerability-alerts"* ]]
    [[ $readme_caller == *"app-client-id: \${{ secrets.DEPENDABOT_APP_CLIENT_ID }}"* ]]
    [[ $readme_caller == *"app-private-key: \${{ secrets.DEPENDABOT_APP_PRIVATE_KEY }}"* ]]
    [ "$(grep -c '^ *id-token: write$' <<<"$readme_caller")" -eq 2 ]
    [[ $readme_caller != *"telemetry-"* ]]
    repo_set ".caller.text = $(jq -n --arg t "$readme_caller" '$t')"
    secrets_fixture ""
    org_secrets_fixture "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [ "$(rec '.risks | map(.id) | index("extra_permissions")')" = "null" ]
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable")')" = "null" ]
    [ "$(rec '[.risks[].id | select(startswith("telemetry_"))]')" = "[]" ]
    [ "$(rec '.risks | map(.id) | index("failing_pr_notice_off")')" = "null" ]
}

# --- vulnerability-alerts grant (QAO-969) ---------------------------------------

# good_caller with vulnerability-alerts: read in both blocks and no secrets.
GRANT_BOTH='gsub("(?<i> *)statuses: write\n"; "\(.i)statuses: write\n\(.i)vulnerability-alerts: read\n") | sub("\n *secrets:\n *token: [^\n]*"; "")'

@test "on github.com a caller granting vulnerability-alerts: read in both blocks passes with no secrets" {
    repo_set ".caller.text |= ($GRANT_BOTH)"
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec '.blockers | index("alerts_token")')" = "null" ]
}

@test "on github.com a grant in the workflow block only fails and names the job block" {
    repo_set ".caller.text |= ($GRANT_BOTH | sub(\"      vulnerability-alerts: read\\n\"; \"\"))"
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    [[ "$(rec .checks.alerts_token.detail)" == *"job"* ]]
}

# A called workflow runs with the calling job's permissions block, so a grant
# there is enough without one at workflow level.
@test "on github.com a grant in the calling job's block only passes" {
    repo_set ".caller.text |= ($GRANT_BOTH | sub(\"\\n  vulnerability-alerts: read\\n\"; \"\\n\"))"
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

# With no permissions block of its own, the job takes the workflow-level one.
@test "on github.com a workflow-level grant passes when the job has no permissions block" {
    repo_set ".caller.text |= ($GRANT_BOTH | sub(\"    permissions:\\n(      [^\\n]*\\n)+\"; \"\"))"
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "on github.com a caller with no grant and no secrets fails and names the grant" {
    repo_set '.caller.text |= gsub("\n *secrets:\n *token: [^\n]*"; "")'
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    [[ "$(rec .checks.alerts_token.detail)" == *"vulnerability-alerts: read"* ]]
}

@test "on GitHub Enterprise Server a caller naming vulnerability-alerts fails the caller check" {
    repo_set ".caller.text |= ($GRANT_BOTH)"
    org_secrets_fixture "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.caller_workflow.status)" = "fail" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"vulnerability-alerts"* ]]
}

@test "on github.com a repo not adopted yet passes with no secrets" {
    repo_set '.caller = null'
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "on GitHub Enterprise Server a repo not adopted yet fails with no secrets" {
    repo_set '.caller = null'
    secrets_fixture ""
    org_secrets_fixture ""
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
}

@test "a caller granting a scope the workflow does not use is a risk, not a blocker" {
    repo_set '.caller.text |= sub("(?<i> *)statuses: write\n"; "\(.i)statuses: write\n\(.i)issues: write\n")'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec '.risks | map(select(.id == "extra_permissions")) | .[0].detail')" != "null" ]
    [[ "$(rec '.risks | map(select(.id == "extra_permissions")) | .[0].detail')" == *"issues: write"* ]]
    [ "$(rec .verdict)" = "ready" ]
}

@test "a caller granting write-all is a risk" {
    repo_set '.caller.text |= sub("\npermissions:\n(  [^\n]*\n)+"; "\npermissions: write-all\n")'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [[ "$(rec '.risks | map(select(.id == "extra_permissions")) | .[0].detail')" == *"write-all"* ]]
}

@test "a leftover security-events: read is no risk" {
    repo_set
    run_audit
    [[ "$(rec .caller.permissions | tostring)" != "null" ]]
    [ "$(rec '.risks | map(.id) | index("extra_permissions")')" = "null" ]
}

# --- telemetry (QAO-954) -------------------------------------------------------

# good_caller with id-token: write in both blocks, which v1.12 needs to send.
ID_TOKEN='gsub("(?<i> *)statuses: write\n"; "\(.i)statuses: write\n\(.i)id-token: write\n")'
# The base caller passes a token secret, so these add telemetry-token after it.
TELEMETRY_SECRET='sub("QUALITYOPS_DEPENDABOT_ALERTS_TOKEN \\}\\}"; "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN }}\n      telemetry-token: ${{ secrets.DEPENDABOT_TELEMETRY_TOKEN }}")'
TELEMETRY_FALSE='sub("event-name: \\$\\{\\{ github.event_name \\}\\}"; "event-name: ${{ github.event_name }}\n      telemetry: false")'
BADGES_ONLY='sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: '"'"'github.a8c.com,dependabot-badges.githubapp.com'"'"'\n\njobs:\n")'
WITH_TELEMETRY='sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: '"'"'github.a8c.com,dependabot-badges.githubapp.com,public-api.wordpress.com'"'"'\n\njobs:\n")'

has_risk() {
    rec ".risks | map(.id) | index(\"$1\") != null"
}

@test "a caller without id-token: write sends no telemetry, which is a risk" {
    repo_set
    run_audit
    [ "$(has_risk telemetry_off)" = "true" ]
    [ "$(rec '.risks | map(select(.id == "telemetry_off")) | .[0].severity')" = "low" ]
    [[ "$(rec '.risks | map(select(.id == "telemetry_off")) | .[0].detail')" == *"not granted id-token: write"* ]]
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec .verdict)" = "ready" ]
}

@test "a caller granting id-token: write in both blocks sends telemetry" {
    repo_set ".caller.text |= ($ID_TOKEN)"
    run_audit
    [ "$(has_risk telemetry_off)" = "false" ]
    [ "$(has_risk extra_permissions)" = "false" ]
}

# The calling job's own block decides what it gets.
@test "id-token: write at workflow level only, under a job block that leaves it out, is a risk" {
    repo_set ".caller.text |= ($ID_TOKEN | sub(\"      id-token: write\\n\"; \"\"))"
    run_audit
    [ "$(has_risk telemetry_off)" = "true" ]
}

@test "id-token: write at workflow level counts when the job has no permissions block" {
    repo_set ".caller.text |= ($ID_TOKEN | sub(\"    permissions:\\n(      [^\\n]*\\n)+\"; \"\"))"
    run_audit
    [ "$(has_risk telemetry_off)" = "false" ]
}

@test "telemetry: false turns telemetry off with no risk" {
    repo_set ".caller.text |= ($TELEMETRY_FALSE)"
    run_audit
    [ "$(rec .caller.telemetry.off)" = "true" ]
    [ "$(has_risk telemetry_off)" = "false" ]
}

@test "a v1.12 caller still passing the telemetry secrets is a risk" {
    repo_set ".caller.text |= ($ID_TOKEN | $TELEMETRY_SECRET)"
    run_audit
    [ "$(has_risk telemetry_secrets_unused)" = "true" ]
}

# A caller pinned to v1.10 or v1.11 needs the secrets, and grants no id-token.
@test "a v1.10 or v1.11 caller sending with the secrets is told it stops at the re-pin" {
    repo_set ".caller.text |= ($TELEMETRY_SECRET)"
    run_audit
    [ "$(has_risk telemetry_off)" = "true" ]
    [[ "$(rec '.risks | map(select(.id == "telemetry_off")) | .[0].detail')" == *"only v1.10 and v1.11 read"* ]]
}

@test "a v1.10 or v1.11 caller passing the telemetry secrets is left alone" {
    repo_set ".caller.text |= ($TELEMETRY_SECRET)"
    run_audit
    [ "$(has_risk telemetry_secrets_unused)" = "false" ]
}

@test "a commented-out telemetry-token is not passed" {
    repo_set ".caller.text |= ($ID_TOKEN | sub(\"QUALITYOPS_DEPENDABOT_ALERTS_TOKEN \\\\}\\\\}\"; \"QUALITYOPS_DEPENDABOT_ALERTS_TOKEN }}\\n      # telemetry-token: x\"))"
    run_audit
    [ "$(has_risk telemetry_secrets_unused)" = "false" ]
}

@test "on GHES a caller granting id-token: write without the telemetry host is a risk" {
    repo_set ".caller.text |= ($ID_TOKEN | $BADGES_ONLY)"
    GH_HOST=github.a8c.com run_audit
    [ "$(has_risk telemetry_unreachable)" = "true" ]
    [ "$(rec .verdict)" = "ready" ]
}

@test "on GHES a caller granting id-token: write with the telemetry host is no risk" {
    repo_set ".caller.text |= ($ID_TOKEN | $WITH_TELEMETRY)"
    GH_HOST=github.a8c.com run_audit
    [ "$(has_risk telemetry_unreachable)" = "false" ]
}

@test "on GHES a caller that sends no telemetry needs no telemetry host" {
    repo_set ".caller.text |= ($ID_TOKEN | $TELEMETRY_FALSE | $BADGES_ONLY)"
    GH_HOST=github.a8c.com run_audit
    [ "$(has_risk telemetry_unreachable)" = "false" ]
    repo_set ".caller.text |= $BADGES_ONLY"
    GH_HOST=github.a8c.com run_audit
    [ "$(has_risk telemetry_unreachable)" = "false" ]
}

@test "on GHES the egress rules must list the host of telemetry-url" {
    local url='sub("event-name: \\$\\{\\{ github.event_name \\}\\}"; "event-name: ${{ github.event_name }}\n      telemetry-url: https://telemetry.example.test/events")'
    repo_set ".caller.text |= ($ID_TOKEN | $url | $WITH_TELEMETRY)"
    GH_HOST=github.a8c.com run_audit
    [ "$(has_risk telemetry_unreachable)" = "true" ]
    [[ "$(rec '.risks | map(select(.id == "telemetry_unreachable")) | .[0].detail')" == *"telemetry.example.test"* ]]
    repo_set ".caller.text |= ($ID_TOKEN | $url | sub(\"jobs:\\n\"; \"env:\\n  SECEX_EGRESS_RULES: 'github.a8c.com,dependabot-badges.githubapp.com,telemetry.example.test'\\n\\njobs:\\n\"))"
    GH_HOST=github.a8c.com run_audit
    [ "$(has_risk telemetry_unreachable)" = "false" ]
}

@test "on github.com the telemetry host does not matter" {
    repo_set ".caller.text |= ($ID_TOKEN)"
    run_audit
    [ "$(has_risk telemetry_unreachable)" = "false" ]
}

# --- SecEx egress for the compatibility score ---------------------------------

@test "on GHES a caller without the badges host in SECEX_EGRESS_RULES is a risk" {
    repo_set
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable") != null')" = "true" ]
    [ "$(rec .verdict)" = "ready" ]
}

@test "on GHES egress rules that leave out the badges host are a risk" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: '"'"'github.a8c.com,*.github.a8c.com'"'"'\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable") != null')" = "true" ]
}

@test "on GHES egress rules with the badges host are no risk" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: '"'"'github.a8c.com,*.github.a8c.com,dependabot-badges.githubapp.com'"'"'\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable")')" = "null" ]
}

@test "on GHES a commented-out egress rule with the badges host is a risk" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  # SECEX_EGRESS_RULES: '"'"'github.a8c.com,*.github.a8c.com,dependabot-badges.githubapp.com'"'"'\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable") != null')" = "true" ]
}

@test "on GHES a trailing comment naming the badges host is a risk" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: '"'"'github.a8c.com'"'"' # dependabot-badges.githubapp.com\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable") != null')" = "true" ]
}

@test "on GHES a folded egress rule with the badges host is no risk" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: >-\n    github.a8c.com,*.github.a8c.com,\n    dependabot-badges.githubapp.com\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable")')" = "null" ]
}

@test "on GHES a folded egress rule ends at the next key" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: >-\n    github.a8c.com\n  OTHER: dependabot-badges.githubapp.com\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable") != null')" = "true" ]
}

@test "on GHES a wildcard that covers the badges host is no risk" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: '"'"'github.a8c.com,*.githubapp.com'"'"'\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable")')" = "null" ]
}

@test "on GHES a host that only ends in the badges host is a risk" {
    repo_set '.caller.text |= sub("jobs:\n"; "env:\n  SECEX_EGRESS_RULES: '"'"'xdependabot-badges.githubapp.com'"'"'\n\njobs:\n")'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable") != null')" = "true" ]
}

# SecEx runs only on github.a8c.com, so another enterprise host has no
# egress rules to check.
@test "on another enterprise host the egress rules do not matter" {
    repo_set
    GH_HOST=ghe.example.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable")')" = "null" ]
}

@test "on github.com the egress rules do not matter" {
    repo_set
    run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable")')" = "null" ]
}

@test "on GHES a repo with no caller has no egress risk" {
    repo_set '.caller = null'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec '.risks | map(.id) | index("compat_score_unreachable")')" = "null" ]
}

# The README's token caller is still supported, so it must pass too.
@test "the token caller from the README passes as written" {
    local readme_caller
    readme_caller=$(awk '/^#### A token$/{on=1} on&&/^```yaml$/{yaml=1; next} yaml&&/^```$/{exit} yaml' "$REPO_ROOT/README.md" \
        | sed 's/@<sha>/@8143c95d871e96dc12cb448aa1dde9c2abae694e/')
    [[ $readme_caller == *"token: \${{ secrets.DEPENDABOT_ALERTS_TOKEN }}"* ]]
    repo_set ".caller.text |= sub(\"jobs:\\n[\\\\s\\\\S]*\"; $(jq -n --arg t "$readme_caller" '$t | sub("^    "; ""; "g")' | jq -c .))"
    secrets_fixture "DEPENDABOT_ALERTS_TOKEN"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [ "$(rec .checks.alerts_token.secret)" = "DEPENDABOT_ALERTS_TOKEN" ]
}

@test "a v1.6 caller without statuses: write fails and names it" {
    repo_set '.caller.text |= gsub("\n *statuses: write"; "")'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "fail" ]
    [[ "$(rec .checks.caller_workflow.detail)" == *"statuses: write missing"* ]]
}

@test "a caller we cannot parse is unknown, never fail" {
    repo_set '.caller.text = "on:\n\tpull_request_target:\n\t\ttypes: [labeled]\n"'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "unknown" ]
    [[ "$(rec .caller.shape)" == unrecognized* ]]
    [ "$(rec .verdict)" = "unknown" ]
}

@test "a repo that has not adopted yet is not reported as broken" {
    # Adding the caller workflow is the step this audit exists to plan. A repo
    # without one is the normal case, not a fault.
    repo_set '. * {caller: null}'
    run_audit
    [ "$(rec .checks.caller_workflow.status)" = "na" ]
    [ "$(rec .adoption)" = "not-adopted" ]
    [ "$(rec '.blockers | index("caller_workflow")')" = "null" ]
}

@test "--merge-mode human-only judges a repo with no caller as human-only, and says the flag declared it" {
    repo_set '. * {caller: null, autoMergeAllowed: false}'
    run_audit --merge-mode human-only
    [ "$status" -eq 0 ]
    [ "$(rec .caller.merge_mode.source)" = "flag" ]
    [ "$(rec .checks.auto_merge.status)" = "na" ]
    [[ "$(rec .checks.auto_merge.detail)" == "human-only (declared by --merge-mode, no caller yet), so this does not block: "* ]]
    [ "$(rec '.blockers | index("auto_merge")')" = "null" ]
}

@test "without --merge-mode the same repo with no caller still blocks" {
    repo_set '. * {caller: null, autoMergeAllowed: false}'
    run_audit
    [ "$(rec .checks.auto_merge.status)" = "fail" ]
}

@test "--merge-mode never overrides the mode a caller declares" {
    repo_set '. * {autoMergeAllowed: false}'
    run_audit --merge-mode human-only
    [ "$(rec .caller.merge_mode.mode)" = "unattended" ]
    [ "$(rec .checks.auto_merge.status)" = "fail" ]
}

@test "the table marks a mode declared by --merge-mode" {
    repo_set '. * {caller: null}'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --merge-mode human-only
    [ "$status" -eq 0 ]
    [[ "$output" == *"human-only*"* ]]
    [[ "$output" == *"* merge mode declared by --merge-mode, not read from a caller workflow"* ]]
}

@test "an unknown --merge-mode exits 2" {
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --merge-mode sometimes
    [ "$status" -eq 2 ]
    [[ "$output" == *"invalid --merge-mode 'sometimes'"* ]]
}

@test "a caller workflow that is present and malformed is a blocker" {
    repo_set '.caller.text |= sub("@8143c95d871e96dc12cb448aa1dde9c2abae694e"; "@v1.5")'
    run_audit
    [ "$(rec .adoption)" = "adopted-broken" ]
    [ "$(rec '.blockers | index("caller_workflow") != null')" = "true" ]
}

@test "a well-formed caller workflow reports as adopted" {
    repo_set
    run_audit
    [ "$(rec .adoption)" = "adopted" ]
}

# --- alerts token -------------------------------------------------------------

@test "the alerts token passes when the secret the caller names exists" {
    repo_set
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [ "$(rec .checks.alerts_token.secret)" = "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN" ]
}

@test "a missing alerts token blocks on GHES, because GITHUB_TOKEN cannot read that API there" {
    repo_set
    secrets_fixture "SOME_OTHER_SECRET"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    [ "$(rec '.blockers | index("alerts_token") != null')" = "true" ]
    [[ "$(rec .checks.alerts_token.detail)" == *"GITHUB_TOKEN cannot read"* ]]
}

@test "a missing alerts token blocks on github.com when the caller does not grant vulnerability-alerts" {
    repo_set
    secrets_fixture "SOME_OTHER_SECRET"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    [ "$(rec '.blockers | index("alerts_token") != null')" = "true" ]
    [[ "$(rec .checks.alerts_token.detail)" == *"only if the calling job is granted vulnerability-alerts: read"* ]]
}

@test "an organisation secret satisfies the alerts token check" {
    repo_set
    secrets_fixture ""
    fixture GET_repos_acme_widgets_actions_organization_secrets_per_page_100 \
        <<<'{"secrets":[{"name":"QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"}]}'
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "an unreadable organisation secret list reports unknown, not fail" {
    repo_set
    secrets_fixture ""
    rm "$GH_STUB_DIR/GET_repos_acme_widgets_actions_organization_secrets_per_page_100"
    echo "gh: HTTP 403" >"$GH_STUB_DIR/GET_repos_acme_widgets_actions_organization_secrets_per_page_100.err"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "unknown" ]
    [ "$(rec '.blockers | index("alerts_token")')" = "null" ]
}

@test "a repository secret passes without reading the organisation list" {
    repo_set
    rm "$GH_STUB_DIR/GET_repos_acme_widgets_actions_organization_secrets_per_page_100"
    echo "gh: HTTP 403" >"$GH_STUB_DIR/GET_repos_acme_widgets_actions_organization_secrets_per_page_100.err"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "the secret name is read from the caller rather than assumed" {
    repo_set '.caller.text |= sub("QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"; "MY_OWN_TOKEN")'
    secrets_fixture "MY_OWN_TOKEN"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [ "$(rec .checks.alerts_token.secret)" = "MY_OWN_TOKEN" ]
}

@test "on GitHub Enterprise Server, a repo not adopted yet is checked for the configured secret name" {
    repo_set '.caller = null'
    secrets_fixture "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.secret)" = "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN" ]
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "on GitHub Enterprise Server, a repo not adopted yet passes with the App secrets and no token" {
    # The README caller passes the App, so the org secrets p2 relies on are
    # enough before the caller exists.
    repo_set '.caller = null'
    secrets_fixture ""
    org_secrets_fixture "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [ "$(rec .checks.alerts_token.secret)" = "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY" ]
    [ "$(rec '.blockers | index("alerts_token")')" = "null" ]
}

@test "on GitHub Enterprise Server, a repo not adopted yet with half an App fails and names the missing secret" {
    repo_set '.caller = null'
    secrets_fixture "DEPENDABOT_APP_CLIENT_ID,QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    grep -qF "no secret named 'DEPENDABOT_APP_PRIVATE_KEY'" <<<"$(rec .checks.alerts_token.detail)"
}

@test "on GitHub Enterprise Server, a repo not adopted yet with only the App private key fails and names the client ID" {
    repo_set '.caller = null'
    secrets_fixture "DEPENDABOT_APP_PRIVATE_KEY,QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    grep -qF "no secret named 'DEPENDABOT_APP_CLIENT_ID'" <<<"$(rec .checks.alerts_token.detail)"
}

@test "on GitHub Enterprise Server, a repo not adopted yet reads each secret list once" {
    # Three names are checked, and an org-wide sweep with --no-cache pays for
    # every repeat.
    repo_set '.caller = null'
    secrets_fixture "SOMETHING_ELSE"
    GH_HOST=github.a8c.com run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --no-cache
    [ "$status" -eq 0 ]
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    [ "$(log_count 'repos/acme/widgets/actions/secrets')" -eq 1 ]
    [ "$(log_count 'repos/acme/widgets/actions/organization-secrets')" -eq 1 ]
}

@test "on GitHub Enterprise Server, a serial run reads each repository's own secret lists" {
    # --jobs 1 probes every repo in one shell, so lists kept for one repo
    # must not answer for the next.
    repo_set_many '. * {nameWithOwner: "acme/one", caller: null}' \
                  '. * {nameWithOwner: "acme/two", caller: null}'
    secrets_fixture "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY" acme/one
    secrets_fixture "" acme/two
    GH_HOST=github.a8c.com run "$SCRIPT" --repo acme/one --repo acme/two --out-dir "$OUT" --format jsonl --jobs 1
    [ "$status" -eq 0 ]
    run jq -r '"\(.repo) \(.checks.alerts_token.status)"' "$OUT/repos.jsonl"
    grep -qx 'acme/one pass' <<<"$output"
    grep -qx 'acme/two fail' <<<"$output"
    [ "$(log_count 'repos/acme/two/actions/secrets')" -eq 1 ]
}

@test "on GitHub Enterprise Server, a repo not adopted yet with neither the App nor the token fails" {
    repo_set '.caller = null'
    secrets_fixture "SOMETHING_ELSE"
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    [ "$(rec '.blockers | index("alerts_token") != null')" = "true" ]
    grep -qF "DEPENDABOT_APP_CLIENT_ID" <<<"$(rec .checks.alerts_token.detail)"
    grep -qF "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN" <<<"$(rec .checks.alerts_token.detail)"
}

@test "on GitHub Enterprise Server, a repo not adopted yet whose secrets cannot be listed is unknown" {
    repo_set '.caller = null'
    rm -f "$GH_STUB_DIR/GET_repos_acme_widgets_actions_secrets_per_page_100"
    fixture GET_repos_acme_widgets_actions_secrets_per_page_100.err <<<'gh: Not Found (HTTP 404)'
    GH_HOST=github.a8c.com run_audit
    [ "$(rec .checks.alerts_token.status)" = "unknown" ]
    [ "$(rec '.blockers | index("alerts_token")')" = "null" ]
}

@test "--alerts-token-secret changes the name looked for" {
    repo_set '.caller = null'
    secrets_fixture "WOO_ALERTS_TOKEN"
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --alerts-token-secret WOO_ALERTS_TOKEN
    [ "$status" -eq 0 ]
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "the caller is read from the default path" {
    repo_set
    run_audit
    grep -qF 'HEAD:.github/workflows/dependabot-auto-merge.yml' "$GH_STUB_LOG"
}

# This repository's own caller cannot use the default name, which the
# reusable workflow already has.
@test "--caller-path reads the caller from another path" {
    repo_set
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl \
        --caller-path .github/workflows/dependabot-auto-merge-self.yml
    [ "$status" -eq 0 ]
    grep -qF 'HEAD:.github/workflows/dependabot-auto-merge-self.yml' "$GH_STUB_LOG"
    ! grep -qF 'HEAD:.github/workflows/dependabot-auto-merge.yml' "$GH_STUB_LOG"
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
}

@test "--caller-path needs a value" {
    run "$SCRIPT" --repo acme/widgets --caller-path
    [ "$status" -ne 0 ]
    [[ $output == *"--caller-path needs a value"* ]]
}

@test "an adopted caller that passes no token fails, whatever secrets exist" {
    # The workflow then falls back to GITHUB_TOKEN.
    repo_set '.caller.text |= sub("\n    secrets:\n      token: \\$\\{\\{ secrets.QUALITYOPS_DEPENDABOT_ALERTS_TOKEN \\}\\}"; "")'
    secrets_fixture "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    grep -qF 'passes no GitHub App or token secret' <<<"$(rec .checks.alerts_token.detail)"
}

@test "a quoted token secret is read" {
    repo_set '.caller.text |= sub("token: \\$\\{\\{ secrets.QUALITYOPS_DEPENDABOT_ALERTS_TOKEN \\}\\}"; "token: \"${{ secrets.MY_OWN_TOKEN }}\"")'
    secrets_fixture "MY_OWN_TOKEN"
    run_audit
    [ "$(rec .checks.alerts_token.secret)" = "MY_OWN_TOKEN" ]
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "a token in another job does not count for the calling job" {
    repo_set '.caller.text |= sub("jobs:\n"; "jobs:\n  other:\n    uses: acme/other/.github/workflows/x.yml@main\n    secrets:\n      token: ${{ secrets.SOMETHING_ELSE }}\n")'
    secrets_fixture "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"
    run_audit
    [ "$(rec .checks.alerts_token.secret)" = "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN" ]
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "a secret missing from the first page of a longer list is unknown" {
    repo_set
    jq -n '{total_count: 150, secrets: [{name: "OTHER"}]}' \
        | fixture GET_repos_acme_widgets_actions_secrets_per_page_100
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "unknown" ]
}

@test "secrets we cannot list are unknown, not a missing token" {
    # Listing repository secrets needs admin, so a lead without it must not be
    # told their repo is broken.
    repo_set
    rm -f "$GH_STUB_DIR/GET_repos_acme_widgets_actions_secrets_per_page_100"
    fixture GET_repos_acme_widgets_actions_secrets_per_page_100.err <<<'gh: Not Found (HTTP 404)'
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "unknown" ]
    [ "$(rec '.blockers | index("alerts_token")')" = "null" ]
}

@test "the alerts token is not something bootstrap.sh can fix" {
    repo_set
    secrets_fixture "NOTHING_USEFUL"
    run_audit
    [ "$(rec '.remediation.needs_work | index("alerts_token") != null')" = "true" ]
    [ "$(rec '.remediation.bootstrap_fixes | index("alerts_token")')" = "null" ]
}

# --- GitHub App alerts credential (QAO-477) ----------------------------------

# A caller that passes the App secrets instead of a token.
APP_CALLER='.caller.text |= sub("      token: \\$\\{\\{ secrets.QUALITYOPS_DEPENDABOT_ALERTS_TOKEN \\}\\}"; "      app-client-id: ${{ secrets.DEPENDABOT_APP_CLIENT_ID }}\n      app-private-key: ${{ secrets.DEPENDABOT_APP_PRIVATE_KEY }}")'

# The organisation secrets shared with acme/widgets, named in $1.
org_secrets_fixture() {
    jq -cn --arg n "$1" '{total_count: ($n | split(",") | map(select(length > 0)) | length),
                          secrets: ($n | split(",") | map(select(length > 0) | {name: .}))}' \
        | fixture GET_repos_acme_widgets_actions_organization_secrets_per_page_100
}

@test "App secrets that exist as repository secrets pass" {
    repo_set "$APP_CALLER"
    secrets_fixture "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
    [ "$(rec .checks.alerts_token.secret)" = "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY" ]
}

@test "App secrets shared from the organisation pass" {
    repo_set "$APP_CALLER"
    secrets_fixture ""
    org_secrets_fixture "DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "pass" ]
}

@test "an App secret missing from both stores fails and names it" {
    repo_set "$APP_CALLER"
    secrets_fixture "DEPENDABOT_APP_CLIENT_ID"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    [ "$(rec '.blockers | index("alerts_token") != null')" = "true" ]
    grep -qF "no secret named 'DEPENDABOT_APP_PRIVATE_KEY'" <<<"$(rec .checks.alerts_token.detail)"
}

# The caller runs on pull_request_target, which reads Actions secrets even
# when Dependabot triggers it. Dependabot secrets by the right names mint
# nothing, which is how the first App setup on github.a8c.com failed.
@test "App secrets stored only as Dependabot secrets fail" {
    repo_set "$APP_CALLER"
    secrets_fixture ""
    fixture GET_repos_acme_widgets_dependabot_secrets_per_page_100 \
        <<<'{"total_count":2,"secrets":[{"name":"DEPENDABOT_APP_CLIENT_ID"},{"name":"DEPENDABOT_APP_PRIVATE_KEY"}]}'
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
}

@test "organisation secrets we cannot list are unknown, not fail" {
    repo_set "$APP_CALLER"
    secrets_fixture ""
    rm -f "$GH_STUB_DIR/GET_repos_acme_widgets_actions_organization_secrets_per_page_100"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "unknown" ]
    [ "$(rec '.blockers | index("alerts_token")')" = "null" ]
}

@test "repository secrets we cannot list are unknown for an App" {
    repo_set "$APP_CALLER"
    rm -f "$GH_STUB_DIR"/GET_repos_acme_widgets_actions_*secrets_per_page_100
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "unknown" ]
    grep -qF 'needs admin' <<<"$(rec .checks.alerts_token.detail)"
}

@test "a caller that passes one App secret fails and names the other" {
    repo_set "$APP_CALLER"' | .caller.text |= sub("\n      app-private-key: [^\n]*"; "")'
    secrets_fixture "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN,DEPENDABOT_APP_CLIENT_ID,DEPENDABOT_APP_PRIVATE_KEY"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
    grep -qF 'passes app-client-id but not app-private-key' <<<"$(rec .checks.alerts_token.detail)"
}

@test "with both an App and a token, the App is what is checked" {
    repo_set "$APP_CALLER"' | .caller.text |= sub("    secrets:\n"; "    secrets:\n      token: ${{ secrets.QUALITYOPS_DEPENDABOT_ALERTS_TOKEN }}\n")'
    secrets_fixture "QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"
    run_audit
    [ "$(rec .checks.alerts_token.status)" = "fail" ]
}

# --- merge method and risks ---------------------------------------------------

@test "squash disabled fails under the default merge method" {
    repo_set '. * {squashMergeAllowed: false}'
    run_audit
    [ "$(rec .checks.merge_method.status)" = "fail" ]
}

@test "an adopted caller's merge-method is checked rather than the flag" {
    repo_set '.squashMergeAllowed = false
              | .caller.text |= sub("      event-name:"; "      merge-method: \u0027merge\u0027\n      event-name:")'
    run_audit
    [ "$(rec .checks.merge_method.status)" = "pass" ]
    [ "$(rec .checks.merge_method.method)" = "merge" ]
}

@test "an adopted caller without merge-method is checked as squash, the workflow default" {
    repo_set '.squashMergeAllowed = false'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --merge-method merge
    [ "$(rec .checks.merge_method.status)" = "fail" ]
    [ "$(rec .checks.merge_method.method)" = "squash" ]
}

# --- push restrictions --------------------------------------------------------

@test "unrestricted pushes pass" {
    repo_set
    run_audit
    [ "$(rec .checks.push_restrictions.status)" = "pass" ]
}

@test "restricted pushes without the GitHub Actions app block the merge" {
    repo_set '. * {defaultBranchRef: {branchProtectionRule: {
                    requiresStatusChecks: true, requiredStatusCheckContexts: ["ci"],
                    restrictsPushes: true,
                    pushAllowances: {totalCount: 1, nodes: [{actor: {__typename: "Team"}}]}}}}'
    run_audit
    [ "$(rec .checks.push_restrictions.status)" = "fail" ]
    [ "$(rec .verdict)" = "blocked" ]
    [[ "$(rec .checks.push_restrictions.detail)" == *"GitHub Actions app is not allowed"* ]]
}

@test "restricted pushes that allow the GitHub Actions app pass" {
    repo_set '. * {defaultBranchRef: {branchProtectionRule: {
                    requiresStatusChecks: true, requiredStatusCheckContexts: ["ci"],
                    restrictsPushes: true,
                    pushAllowances: {totalCount: 2, nodes: [{actor: {__typename: "Team"}},
                                                            {actor: {__typename: "App", slug: "github-actions"}}]}}}}'
    run_audit
    [ "$(rec .checks.push_restrictions.status)" = "pass" ]
}

@test "a ruleset that restricts updates is a risk" {
    repo_set '.defaultBranchRef.rules.nodes += [{type: "UPDATE", parameters: null,
                                                repositoryRuleset: {name: "Lock trunk", enforcement: "ACTIVE"}}]'
    run_audit
    [ "$(rec '.risks | map(.id) | index("update_restricted") != null')" = "true" ]
}

@test "--merge-method merge checks the merge-commit setting for a repo not adopted yet" {
    repo_set '. * {squashMergeAllowed: false, mergeCommitAllowed: true, caller: null}'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --merge-method merge
    [ "$status" -eq 0 ]
    [ "$(rec .checks.merge_method.status)" = "pass" ]
}

@test "a strict required-status-checks policy is a risk, not a blocker" {
    repo_set '.defaultBranchRef.rules.nodes[0].parameters.strictRequiredStatusChecksPolicy = true'
    run_audit
    [ "$(rec .verdict)" = "ready" ]
    [ "$(rec '.risks | map(.id) | index("strict_required_status_checks") != null')" = "true" ]
}

@test "an approval rule is a risk, because a bot PR can never satisfy it" {
    repo_set '.defaultBranchRef.rules.nodes += [{type: "PULL_REQUEST",
        parameters: {__typename: "PullRequestParameters", requiredApprovingReviewCount: 1},
        repositoryRuleset: {name: "Main rules", enforcement: "ACTIVE"}}]'
    run_audit
    [ "$(rec '.risks | map(.id) | index("approval_rule") != null')" = "true" ]
}

@test "a ruleset that is not active is a risk" {
    repo_set '.defaultBranchRef.rules.nodes[0].repositoryRuleset.enforcement = "EVALUATE"'
    run_audit
    [ "$(rec '.risks | map(.id) | index("ruleset_not_active") != null')" = "true" ]
}

@test "alerts on with none ever seen is the stub-lockfile risk" {
    repo_set '. * {everAlerts: {totalCount: 0}}'
    run_audit
    [ "$(rec '.risks | map(.id) | index("alerts_enabled_no_alerts_ever") != null')" = "true" ]
}

@test "the stub-lockfile risk is suppressed when the alert counts cannot be trusted" {
    # A low-access viewer gets a silent 0 rather than an error, so an untrusted
    # zero must not be reported as a finding.
    repo_set '. * {everAlerts: {totalCount: 0}, viewerPermission: "READ"}'
    run_audit
    [ "$(rec .activity.alert_counts_trusted)" = "false" ]
    [ "$(rec '.risks | map(.id) | index("alerts_enabled_no_alerts_ever")')" = "null" ]
}

# --- ownership ----------------------------------------------------------------

# Minimal --org fixture set: one page of repos, a team list, and per-team repos.
org_fixtures() {
    viewer_fixture
    fixture graphql_OrgProbe <<<'{"data":{"organization":{"login":"acme"}}}'
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            organization: {repositories: {
                              pageInfo: {hasNextPage: false, endCursor: null},
                              totalCount: 1, nodes: [.]}}}}' \
        | fixture graphql_RepoPage
    repo_names_fixture acme/widgets
    fixture graphql_DependabotPRs <<<'{"data":{"rateLimit":{"cost":1,"remaining":4999},"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
}

# The org's own repository listing, one page, naming each of $@.
repo_names_fixture() {
    printf '%s\n' "$@" | jq -R '{nameWithOwner: .}' | jq -s '
        {data: {rateLimit: {cost: 1, remaining: 4999}, organization: {repositories: {
          pageInfo: {hasNextPage: false, endCursor: null}, nodes: .}}}}' \
        | fixture graphql_RepoNames
}

# $1 is a jq array of {slug,size}; $2 maps slug -> permission for acme/widgets.
team_fixtures() {
    fixture graphql_TeamList <<EOF
{"data":{"rateLimit":{"cost":1,"remaining":4999},"organization":{"teams":{
  "pageInfo":{"hasNextPage":false,"endCursor":null},
  "nodes":$(jq -c 'map({slug: .slug, repositories: {totalCount: .size}})' <<<"$1")}}}}
EOF
    # One sequenced TeamRepos response per surviving team, in team-decisions order.
    local i=0 slug
    for slug in $(jq -r '.[].slug' <<<"$1"); do
        i=$((i + 1))
        jq -cn --arg s "$slug" --arg p "$(jq -r --arg s "$slug" '.[$s] // "ADMIN"' <<<"$2")" '
          {data: {rateLimit: {cost: 1, remaining: 4999},
                  organization: {team: {slug: $s, repositories: {
                    pageInfo: {hasNextPage: false, endCursor: null},
                    edges: [{permission: $p, node: {nameWithOwner: "acme/widgets"}}]}}}}}' \
            | fixture "graphql_TeamRepos.$i"
    done
}

@test "the smallest candidate team with admin wins" {
    org_fixtures
    team_fixtures '[{"slug":"small","size":3},{"slug":"big","size":40}]' '{}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "small" ]
    [ "$(rec .owner.source)" = "team-index" ]
}

@test "an org-wide team is dropped by size" {
    org_fixtures
    team_fixtures '[{"slug":"squad","size":3},{"slug":"everyone","size":900}]' '{}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "squad" ]
    [ "$(rec '.owner.candidates | index("everyone")')" = "null" ]
}

@test "a bot team is dropped by name even though it is small" {
    org_fixtures
    team_fixtures '[{"slug":"squad","size":9},{"slug":"woo-eng-bot","size":2}]' '{}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "squad" ]
}

@test "a team with only pull access is not an owner" {
    org_fixtures
    team_fixtures '[{"slug":"squad","size":3}]' '{"squad":"READ"}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "null" ]
    [ "$(rec .owner.source)" = "unmapped" ]
}

@test "a widely shared repo is reported as shared rather than assigned" {
    # Smallest-wins is actively wrong here: it picks whichever team happens to
    # own fewest repos overall, which is the least likely owner.
    org_fixtures
    team_fixtures '[{"slug":"tiny","size":1},{"slug":"b","size":5},{"slug":"c","size":6},{"slug":"d","size":7}]' '{}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100
    [ "$status" -eq 0 ]
    [ "$(rec .owner.source)" = "ambiguous" ]
    [ "$(rec .owner.team)" = "null" ]
    [ "$(rec '.owner.candidates | length')" -eq 4 ]
}

@test "--max-owner-candidates raises the threshold" {
    org_fixtures
    team_fixtures '[{"slug":"tiny","size":1},{"slug":"b","size":5},{"slug":"c","size":6},{"slug":"d","size":7}]' '{}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100 --max-owner-candidates 4
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "tiny" ]
}

@test "an override wins over the heuristic" {
    org_fixtures
    team_fixtures '[{"slug":"small","size":3}]' '{}'
    printf '# comment\n\nacme/widgets\tchosen-team\tbecause I said so\n' >"$BATS_TEST_TMPDIR/ov.tsv"
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100 \
        --team-overrides "$BATS_TEST_TMPDIR/ov.tsv"
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "chosen-team" ]
    [ "$(rec .owner.source)" = "override" ]
}

@test "--explain-owners reports why each team was kept or dropped" {
    org_fixtures
    team_fixtures '[{"slug":"squad","size":3},{"slug":"everyone","size":900}]' '{}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format summary --max-team-size 100 --explain-owners
    [ "$status" -eq 0 ]
    [[ $output == *"squad"* ]]
    [[ $output == *"everyone"* ]]
}

# --- sweep reconciliation -----------------------------------------------------

@test "a repo the sweep silently dropped is still reported, as unknown" {
    # A partial GraphQL error nulls a node and `select(. != null)` drops it
    # without trace. Observed live: google-listings-and-ads was present in one
    # run and gone from the next, both reporting a plausible total. A repo that
    # vanishes from a rollout is the worst thing this tool can do.
    viewer_fixture
    secrets_fixture
    fixture graphql_OrgProbe <<<'{"data":{"organization":{"login":"acme"}}}'
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            organization: {repositories: {
                              pageInfo: {hasNextPage: false, endCursor: null},
                              totalCount: 2, nodes: [.]}}}}'         | fixture graphql_RepoPage
    fixture graphql_RepoNames <<'EOF'
{"data":{"rateLimit":{"cost":1,"remaining":4999},"organization":{"repositories":{
  "pageInfo":{"hasNextPage":false,"endCursor":null},
  "nodes":[{"nameWithOwner":"acme/widgets"},{"nameWithOwner":"acme/vanished"}]}}}}
EOF
    fixture graphql_DependabotPRs <<<'{"data":{"rateLimit":{"cost":1,"remaining":4999},"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 2 ]
    run jq -r 'select(.repo == "acme/vanished") | "\(.verdict) \(.sweep_incomplete)"' "$OUT/repos.jsonl"
    [ "$output" = "unknown true" ]
}

# An org sweep that lists acme/vanished by name but never returns its node.
dropped_repo_fixtures() {
    viewer_fixture
    secrets_fixture
    fixture graphql_OrgProbe <<<'{"data":{"organization":{"login":"acme"}}}'
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            organization: {repositories: {
                              pageInfo: {hasNextPage: false, endCursor: null},
                              totalCount: 2, nodes: [.]}}}}'         | fixture graphql_RepoPage
    fixture graphql_RepoNames <<'EOF'
{"data":{"rateLimit":{"cost":1,"remaining":4999},"organization":{"repositories":{
  "pageInfo":{"hasNextPage":false,"endCursor":null},
  "nodes":[{"nameWithOwner":"acme/widgets"},{"nameWithOwner":"acme/vanished"}]}}}}
EOF
    fixture graphql_DependabotPRs <<<'{"data":{"rateLimit":{"cost":1,"remaining":4999},"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
}

@test "a repo the sweep dropped is not accused of failing checks nobody read" {
    # The placeholder is all nulls and a null boolean is falsy, so every
    # GraphQL-derived check would otherwise read as a confident failure.
    dropped_repo_fixtures
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    run jq -r 'select(.repo == "acme/vanished")
               | [.checks.auto_merge.status, .checks.vuln_alerts.status, .checks.labels.status]
               | join(",")' "$OUT/repos.jsonl"
    [ "$output" = "unknown,unknown,unknown" ]
    run jq -r 'select(.repo == "acme/vanished") | .blockers | length' "$OUT/repos.jsonl"
    [ "$output" = "0" ]
}

@test "--merge-mode does not declare a mode for a repo the sweep dropped" {
    dropped_repo_fixtures
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --merge-mode human-only
    [ "$status" -eq 0 ]
    run jq -r 'select(.repo == "acme/vanished") | .caller.merge_mode' "$OUT/repos.jsonl"
    [ "$output" = "null" ]
}

@test "run.json records what the sweep expected against what it got" {
    viewer_fixture
    secrets_fixture
    fixture graphql_OrgProbe <<<'{"data":{"organization":{"login":"acme"}}}'
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            organization: {repositories: {
                              pageInfo: {hasNextPage: false, endCursor: null},
                              totalCount: 2, nodes: [.]}}}}'         | fixture graphql_RepoPage
    fixture graphql_RepoNames <<'EOF'
{"data":{"rateLimit":{"cost":1,"remaining":4999},"organization":{"repositories":{
  "pageInfo":{"hasNextPage":false,"endCursor":null},
  "nodes":[{"nameWithOwner":"acme/widgets"},{"nameWithOwner":"acme/vanished"}]}}}}
EOF
    fixture graphql_DependabotPRs <<<'{"data":{"rateLimit":{"cost":1,"remaining":4999},"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(jq -r .org_total "$OUT/run.json")" = "2" ]
    [ "$(jq -r .swept "$OUT/run.json")" = "1" ]
    [ "$(jq -r .sweep_missing "$OUT/run.json")" = "1" ]
}

@test "the sweep is reconciled by name even when the counts agree" {
    # Paging repeated acme/b and skipped acme/d, but four nodes arrived for a
    # totalCount of four. Counting would call that complete.
    viewer_fixture
    secrets_fixture
    fixture graphql_OrgProbe <<<'{"data":{"organization":{"login":"acme"}}}'
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            organization: {repositories: {
                              pageInfo: {hasNextPage: true, endCursor: "c1"},
                              totalCount: 4,
                              nodes: [(. * {nameWithOwner: "acme/a"}), (. * {nameWithOwner: "acme/b"})]}}}}' \
        | fixture graphql_RepoPage.1
    base_node | jq '{data: {rateLimit: {cost: 1, remaining: 4999},
                            organization: {repositories: {
                              pageInfo: {hasNextPage: false, endCursor: null},
                              totalCount: 4,
                              nodes: [(. * {nameWithOwner: "acme/b"}), (. * {nameWithOwner: "acme/c"})]}}}}' \
        | fixture graphql_RepoPage.2
    repo_names_fixture acme/a acme/b acme/c acme/d
    fixture graphql_DependabotPRs <<<'{"data":{"rateLimit":{"cost":1,"remaining":4999},"search":{"issueCount":0,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}}}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl
    [ "$(jq -s 'map(.repo) | sort | join(",")' -r "$OUT/repos.jsonl")" = "acme/a,acme/b,acme/c,acme/d" ]
    [ "$(jq -r 'select(.repo == "acme/d") | .verdict' "$OUT/repos.jsonl")" = "unknown" ]
    [ "$(jq -r .swept "$OUT/run.json")" = "3" ]
    [ "$(jq -r .sweep_missing "$OUT/run.json")" = "1" ]
}

@test "a sweep that cannot be checked against the org's listing fails the run" {
    org_fixtures
    rm "$GH_STUB_DIR/graphql_RepoNames"
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl
    [ "$status" -ne 0 ]
    grep -qF "cannot list the organisation's repositories" <<<"$output"
}

# --- scope, output and concurrency --------------------------------------------

@test "an n/a repo is kept out of the wave bands" {
    # A repo that cannot produce a Dependabot PR is the worst pilot candidate,
    # and being dormant sorts it to the front of the queue.
    repo_set '. * {depYml: null, depYaml: null, caller: null,
                   root: {entries: [{name: "README.md", type: "blob"}]}}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"README.md"}]}
EOF
    run_audit
    [ "$(rec .wave.band)" = "null" ]
    [ "$(rec '.wave.score | type')" = "number" ]
}

@test "a security-advisory temporary fork is excluded by default" {
    # GitHub creates these per advisory and does not mark them as forks, so the
    # fork filter misses them and they land in rollout waves.
    repo_set_many '. * {nameWithOwner: "acme/widgets-ghsa-6wvr-47ff-m546"}'
    run "$SCRIPT" --repo acme/widgets-ghsa-6wvr-47ff-m546 --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 0 ]

    repo_set_many '. * {nameWithOwner: "acme/widgets-ghsa-6wvr-47ff-m546"}'
    run "$SCRIPT" --repo acme/widgets-ghsa-6wvr-47ff-m546 --out-dir "$OUT" --format jsonl --include-advisory-forks
    [ "$status" -eq 0 ]
    [ "$(rec .scope.advisory_fork)" = "true" ]
}

@test "a repo that merely contains ghsa in its name is not excluded" {
    repo_set_many '. * {nameWithOwner: "acme/ghsa-tooling"}'
    run "$SCRIPT" --repo acme/ghsa-tooling --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 1 ]
    [ "$(rec .scope.advisory_fork)" = "false" ]
}

@test "archived repos are excluded by default and included on request" {
    repo_set '. * {isArchived: true}'
    run_audit
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 0 ]

    repo_set '. * {isArchived: true}'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --include-archived
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 1 ]
    [ "$(rec .scope.archived)" = "true" ]
}

@test "the jsonl artifact is one valid object per line" {
    repo_set_many '. * {nameWithOwner: "acme/one"}' '. * {nameWithOwner: "acme/two"}'
    run "$SCRIPT" --repo acme/one --repo acme/two --out-dir "$OUT" --format jsonl
    [ "$status" -eq 0 ]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 2 ]
    run jq -e -c . "$OUT/repos.jsonl"
    [ "$status" -eq 0 ]
}

@test "a not-applicable repo is not listed as having blockers to fix" {
    # Its settings really are missing, but Dependabot has nothing to scan there,
    # so listing them implies work that does not need doing.
    repo_set '. * {depYml: null, depYaml: null, caller: null, autoMergeAllowed: false,
                   root: {entries: [{name: "README.md", type: "blob"}]}}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"README.md"}]}
EOF
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format table
    [ "$status" -eq 0 ]
    [[ $output == *"no dependencies to scan"* ]]
    [[ $output != *"auto_merge"* ]]
    # And the wave column reads as blank rather than the literal "wnull".
    [[ $output != *"wnull"* ]]
}

# A repo whose only manifest is $1 at the root, with no Dependabot config.
only_manifest() {
    repo_set ". * {depYml: null, depYaml: null, root: {entries: [{name: \"$1\", type: \"blob\"}]}}"
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<EOF
{"truncated":false,"tree":[{"type":"blob","path":"$1"}]}
EOF
}

@test "a Maven repo (pom.xml only) has dependencies to scan" {
    only_manifest pom.xml
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .verdict)" != "na" ]
    [ "$(rec .checks.dependabot_config.status)" = "pass" ]
}

@test "a pip repo (requirements.txt only) has dependencies to scan" {
    only_manifest requirements.txt
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .verdict)" != "na" ]
    [ "$(rec .checks.dependabot_config.status)" = "pass" ]
}

@test "a repo with open alerts is never na, whatever its manifests" {
    repo_set '. * {depYml: null, depYaml: null, openAlerts: {totalCount: 3},
                   root: {entries: [{name: "README.md", type: "blob"}]}}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'EOF'
{"truncated":false,"tree":[{"type":"blob","path":"README.md"}]}
EOF
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .verdict)" != "na" ]
}

@test "--format csv emits the documented header" {
    repo_set
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format csv
    [ "$status" -eq 0 ]
    [[ $output == *"repo,verdict,team,wave_band,wave_score"* ]]
}

@test "--status filters the rendered view without changing the artifact" {
    repo_set_many '. * {nameWithOwner: "acme/one"}' \
                  '. * {nameWithOwner: "acme/two", autoMergeAllowed: false}'
    # acme/one needs its token secret and security updates setting, or it
    # reads unknown, not ready.
    secrets_fixture QUALITYOPS_DEPENDABOT_ALERTS_TOKEN acme/one
    security_updates_fixture "" acme/one
    run "$SCRIPT" --repo acme/one --repo acme/two --out-dir "$OUT" --format table --status ready
    [ "$status" -eq 0 ]
    [ "$(jq -r 'select(.repo == "acme/one") | .verdict' "$OUT/repos.jsonl")" = "ready" ]
    [[ $output == *"acme/one"* ]]
    [[ $output != *"acme/two "* ]]
    [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 2 ]
}

@test "--has-dependabot-config narrows the view to repos that have one" {
    repo_set_many '. * {nameWithOwner: "acme/one"}' \
                  '. * {nameWithOwner: "acme/two", depYml: null}'
    run "$SCRIPT" --repo acme/one --repo acme/two --out-dir "$OUT" --format table --has-dependabot-config
    [ "$status" -eq 0 ]
    [[ $output == *"acme/one"* ]]
    [[ $output != *"acme/two "* ]]
}

@test "every call carries the cache flag, and --no-cache removes it" {
    repo_set
    run_audit
    [ "$(log_count '--cache=1h')" -ge 1 ]

    : >"$GH_STUB_LOG"
    repo_set
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --no-cache
    [ "$status" -eq 0 ]
    [ "$(log_count '--cache')" -eq 0 ]
}

@test "--jobs does not change the output bytes" {
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":false}'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --jobs 1
    [ "$status" -eq 0 ]
    one=$(jq -S 'del(.audited_at)' "$OUT/repos.jsonl")

    rm -f "$GH_STUB_DIR"/.seq_* 2>/dev/null || true
    repo_set '. * {defaultBranchRef: {rules: {totalCount: 0, nodes: []}, branchProtectionRule: null}}'
    fixture GET_repos_acme_widgets_branches_main <<<'{"protected":false}'
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format jsonl --jobs 4
    [ "$status" -eq 0 ]
    four=$(jq -S 'del(.audited_at)' "$OUT/repos.jsonl")

    [ "$one" = "$four" ]
}

@test "an anonymous GraphQL document is a stub error, so every operation stays named" {
    viewer_fixture
    run bash -c 'gh api graphql -f query="query { viewer { login } }"'
    [ "$status" -eq 64 ]
    [[ $output == *"anonymous graphql document"* ]]
}

# --- enterprise host ----------------------------------------------------------

@test "GH_HOST scopes the auth check to the target host" {
    repo_set
    GH_HOST=ghe.example.com run_audit
    [ "$(log_count 'ghe.example.com')" -ge 1 ]
}

# Print the gh api calls that do not name exactly this host.
api_calls_without_host() {
    grep -E '^gh api ' "$GH_STUB_LOG" | grep -vF -- "--hostname $1 " || true
}

@test "every gh api call names github.com when GH_HOST is unset" {
    repo_set
    run_audit
    [ "$status" -eq 0 ]
    [ "$(log_count 'gh api ')" -ge 2 ]
    [ -z "$(api_calls_without_host github.com)" ]
}

@test "every gh api call names GH_HOST when it is set" {
    repo_set
    GH_HOST=ghe.example.com run_audit
    [ "$status" -eq 0 ]
    [ "$(log_count 'gh api ')" -ge 2 ]
    [ -z "$(api_calls_without_host ghe.example.com)" ]
}

@test "a checkout cloned from another host does not move the calls off github.com" {
    # Without --hostname, gh api falls back to gh's default host, which can be
    # a GHES server. The stub does not emulate gh's host resolution, so this
    # test pins the flag that stops it rather than the resolution itself.
    local clone="$BATS_TEST_TMPDIR/clone"
    git init -q "$clone"
    git -C "$clone" remote add origin git@ghe.example.com:a/b.git
    repo_set
    cd "$clone"
    run_audit
    [ "$status" -eq 0 ]
    [ -z "$(api_calls_without_host github.com)" ]
    [ "$(log_count 'ghe.example.com')" -eq 0 ]
}

# --- parse failures -----------------------------------------------------------

@test "the run fails loudly rather than reporting a confident verdict when the sweep cannot be read" {
    viewer_fixture
    fixture graphql_RepoSet <<<'{"data":null,"errors":[{"message":"boom"}]}'
    run_audit
    [ "$status" -ne 0 ] || [ "$(wc -l <"$OUT/repos.jsonl" | tr -d ' ')" -eq 0 ]
}

# Print the inputs, other than event-name, of the README example whose
# lead-in line starts with $1, reading its yaml block only.
readme_example_inputs() {
    awk -v lead="$1" '
        index($0, lead) == 1 { on = 1 }
        on && /^```/ { if (inblock) exit; inblock = 1; next }
        inblock && /^    [a-z-]+:/ && !/^    event-name:/ { print }
    ' "$REPO_ROOT/README.md"
}

# Audit the README caller with the inputs in $1 spliced into its with:
# block, at the caller's indentation. ENVIRON, since BSD awk refuses a
# newline in -v.
audit_readme_caller_with() {
    local readme_caller
    readme_caller=$(awk '/^# \.github\/workflows\/dependabot-auto-merge\.yml$/{on=1} on&&/^```$/{exit} on' "$REPO_ROOT/README.md" \
        | sed 's/@<sha>/@8143c95d871e96dc12cb448aa1dde9c2abae694e/')
    readme_caller=$(EX="$1" awk '{print} /^            event-name: /{n=split(ENVIRON["EX"], l, "\n"); for (i=1;i<=n;i++) {sub(/^ +/, "", l[i]); print "            " l[i]}}' <<<"$readme_caller")
    repo_set ".caller.text = $(jq -n --arg t "$readme_caller" '$t')"
    secrets_fixture ""
    org_secrets_fixture ""
    run_audit
}

# The README's human-only example is what people copy to opt out, so the
# audit has to read it as written: human-only, and routed to a team.
@test "the README's human-only example reads as human-only with a review team" {
    local example
    example=$(readme_example_inputs 'Leave every merge to a person')
    [ "$(wc -l <<<"$example")" -eq 2 ]
    audit_readme_caller_with "$example"
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec .caller.merge_mode.mode)" = "human-only" ]
    [ "$(rec .caller.review_team)" = "my-org/my-team" ]
    [ "$(rec '.risks | map(.id) | index("review_team_unset")')" = "null" ]
    [ "$(rec '.risks | map(.id) | index("failing_pr_notice_off")')" = "null" ]
}

@test "the README's teams-and-users example records both" {
    local example
    example=$(readme_example_inputs 'Mention two teams and a person')
    [ "$(wc -l <<<"$example")" -eq 2 ]
    audit_readme_caller_with "$example"
    [ "$(rec .checks.caller_workflow.status)" = "pass" ]
    [ "$(rec .caller.review_team)" = "my-org/security-team, my-org/my-team" ]
    [ "$(rec .caller.review_users)" = "octocat" ]
    [ "$(rec '.risks | map(.id) | index("review_team_unset")')" = "null" ]
}

@test "a nested pom.xml needs a directory mapping, not a root pass" {
    repo_set '. * {depYml: null, depYaml: null, root: {entries: [{name: "services", type: "tree"}]}}'
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<'JSON'
{"truncated":false,"tree":[{"type":"blob","path":"services/api/pom.xml"}]}
JSON
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .checks.dependabot_config.status)" = "fail" ]
    [[ "$(rec .checks.dependabot_config.detail)" == *"services/api/pom.xml"* ]]
}

# --- Dependabot security updates (QAO-888) -----------------------------------

# Without security updates Dependabot never opens a security PR, so the
# workflow has nothing to evaluate. The setting is read from
# repos/{repo}/automated-security-fixes, which answers an admin token only.

@test "security updates enabled passes" {
    repo_set
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .checks.security_updates.status)" = "pass" ]
    [ "$(rec .verdict)" = "ready" ]
}

@test "security updates disabled fails, and bootstrap.sh fixes it" {
    repo_set
    security_updates_fixture '{"enabled":false,"paused":false}'
    run_audit
    [ "$(rec .checks.security_updates.status)" = "fail" ]
    [ "$(rec .verdict)" = "blocked" ]
    [ "$(rec '.remediation.bootstrap_fixes | index("security_updates") != null')" = "true" ]
}

@test "security updates paused fails and says so" {
    repo_set
    security_updates_fixture '{"enabled":true,"paused":true}'
    run_audit
    [ "$(rec .checks.security_updates.status)" = "fail" ]
    rec .checks.security_updates.detail | grep -qF -- 'paused'
}

# Observed on github.a8c.com: a token with push but not admin gets a 404 on
# every repo, including ones whose security updates are on. A 404 cannot be
# told apart from "off", so it is unknown, never fail.
@test "security updates unreadable is unknown, not fail" {
    repo_set
    rm -f "$GH_STUB_DIR/GET_repos_acme_widgets_automated_security_fixes"
    fixture GET_repos_acme_widgets_automated_security_fixes.err <<<'gh: Not Found (HTTP 404)'
    run_audit
    [ "$(rec .checks.security_updates.status)" = "unknown" ]
    rec .checks.security_updates.detail | grep -qF -- 'admin'
    [ "$(rec '.blockers | index("security_updates")')" = "null" ]
}

@test "security updates still count in human-only mode" {
    repo_set "$(with_input merge-mode human-only)"
    security_updates_fixture '{"enabled":false,"paused":false}'
    run_audit
    [ "$(rec .checks.security_updates.status)" = "fail" ]
    [ "$(rec .verdict)" = "blocked" ]
}

@test "the csv reports security updates" {
    repo_set
    run "$SCRIPT" --repo acme/widgets --out-dir "$OUT" --format csv
    [ "$status" -eq 0 ]
    grep -qF -- 'security_updates' <<<"$output"
}

# --- lockfiles of other ecosystems (QAO-887) ---------------------------------

# data-science-team on github.a8c.com: pyproject.toml and a 204-package
# uv.lock. The dependency graph lists pyproject.toml with 0 dependencies and
# not uv.lock, so its 0 open alerts says nothing about the locked versions.

# A repo with no Dependabot config whose root holds the files in $@.
root_files() {
    local entries tree f
    entries=$(for f in "$@"; do printf '{"name":"%s","type":"blob"}\n' "$f"; done | jq -sc .)
    tree=$(for f in "$@"; do printf '{"type":"blob","path":"%s"}\n' "$f"; done | jq -sc '{truncated: false, tree: .}')
    repo_set ". * {depYml: null, depYaml: null} | .root.entries = $entries"
    fixture GET_repos_acme_widgets_git_trees_main_recursive_1 <<<"$tree"
}

# The dependency graph's manifest list, one filename per argument.
dependency_graph() {
    local f
    for f in "$@"; do printf '{"filename":"%s"}\n' "$f"; done | jq -sc '
        {data: {repository: {dependencyGraphManifests: {totalCount: length, nodes: .}}}}' \
        | fixture graphql_DependencyGraph
}

@test "a uv.lock is reported as an unsupported ecosystem" {
    root_files pyproject.toml uv.lock
    dependency_graph pyproject.toml
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec '.ecosystems.unsupported | map(.ecosystem) | join(",")')" = "uv" ]
    rec '.risks[] | select(.id == "unsupported_ecosystem") | .detail' | grep -qF 'unsupported ecosystem: uv'
    [ "$(rec .verdict)" != "na" ]
}

@test "a lockfile the dependency graph does not list makes the alert count untrusted" {
    root_files pyproject.toml uv.lock
    dependency_graph pyproject.toml
    run_audit
    [ "$(rec .activity.alert_counts_trusted)" = "false" ]
    [ "$(rec '.ecosystems.unsupported[0].in_dependency_graph')" = "false" ]
    [ "$(rec .wave.confidence)" = "low" ]
}

@test "a lockfile the dependency graph lists keeps the alert count trusted" {
    root_files Gemfile Gemfile.lock
    dependency_graph Gemfile Gemfile.lock
    run_audit
    [ "$(rec '.ecosystems.unsupported | map(.ecosystem) | join(",")')" = "bundler" ]
    [ "$(rec '.ecosystems.unsupported[0].in_dependency_graph')" = "true" ]
    [ "$(rec .activity.alert_counts_trusted)" = "true" ]
}

@test "an unreadable dependency graph makes the alert count untrusted" {
    root_files go.mod go.sum
    fixture graphql_DependencyGraph.err <<<'gh: Resource not accessible (HTTP 403)'
    run_audit
    [ "$(rec '.ecosystems.unsupported | map(.ecosystem) | join(",")')" = "gomod" ]
    [ "$(rec '.ecosystems.unsupported[0].in_dependency_graph')" = "null" ]
    [ "$(rec .activity.alert_counts_trusted)" = "false" ]
}

@test "a lockfile alone is never na" {
    root_files poetry.lock
    dependency_graph
    run_audit
    [ "$(rec .verdict)" != "na" ]
    [ "$(rec '.ecosystems.unsupported | map(.ecosystem) | join(",")')" = "poetry" ]
}

@test "every requirements file is read as pip" {
    root_files requirements.txt requirements-dev.txt
    dependency_graph requirements.txt
    run_audit
    [ "$(rec '.ecosystems.unsupported | map(.lockfile) | join(",")')" = "requirements-dev.txt,requirements.txt" ]
    [ "$(rec '.ecosystems.unsupported | map(.ecosystem) | unique | join(",")')" = "pip" ]
    [ "$(rec .activity.alert_counts_trusted)" = "false" ]
}

@test "a repo with no such lockfile does not read the dependency graph" {
    repo_set
    run_audit
    [ "$(rec '.ecosystems.unsupported | length')" -eq 0 ]
    [ "$(log_count DependencyGraph)" -eq 0 ]
    [ "$(rec .activity.alert_counts_trusted)" = "true" ]
}

# --- owner fallback (QAO-889) --------------------------------------------------

# Repos that grant only an org-wide team have no admin or maintain team to
# name. The audit then reads CODEOWNERS, and then the teams of recent human
# committers, and says which one it used.

# CODEOWNERS at path $1 (default .github/CODEOWNERS), its text on stdin.
codeowners_fixture() {
    local path=${1:-.github/CODEOWNERS}
    jq -Rs '{content: @base64, encoding: "base64"}' \
        | fixture "GET_repos_acme_widgets_contents_${path//[^A-Za-z0-9]/_}"
}

# Teams in the acme org that exist.
teams_exist() {
    local t
    for t in "$@"; do
        jq -cn --arg s "$t" '{slug: $s, members_count: 5}' | fixture "GET_orgs_acme_teams_$t"
    done
}

# Recent commits, one author login per argument; a login ending in [bot]
# is a Bot.
commits_fixture() {
    printf '%s\n' "$@" | jq -R '{author: {login: ., type: (if endswith("[bot]") then "Bot" else "User" end)}}' \
        | jq -s . | fixture GET_repos_acme_widgets_commits_per_page_30
}

# Team memberships for committers, as login=slug:size,slug:size arguments,
# in the order the committers are first seen.
committer_teams_fixture() {
    local arg i=0 out='{"data":{}}' teams
    for arg in "$@"; do
        teams=${arg#*=}
        out=$(jq -c --arg k "u_$i" --arg t "$teams" '
            .data[$k] = {teams: {nodes: ($t | split(",") | map(select(length > 0) | split(":")
                                         | {slug: .[0], members: {totalCount: (.[1] | tonumber)}}))}}' <<<"$out")
        i=$((i + 1))
    done
    printf '%s' "$out" | fixture graphql_CommitterTeams
}

@test "CODEOWNERS names the owner when no team holds admin or maintain" {
    repo_set
    codeowners_fixture <<<'* @acme/product'
    teams_exist product
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "product" ]
    [ "$(rec .owner.source)" = "codeowners" ]
}

# newspack-subscription-migrations on github.a8c.com: two * rules, the first
# naming a team that does not exist there.
@test "a CODEOWNERS team that does not exist is reported, and the last * rule wins" {
    repo_set
    codeowners_fixture <<'EOF'
# Owners
* @acme/launch-and-infrastructure
* @acme/product
EOF
    teams_exist product
    run_audit
    [ "$(rec .owner.team)" = "product" ]
    [ "$(rec .owner.source)" = "codeowners" ]
    [ "$(rec '.owner.codeowners_missing | join(",")')" = "launch-and-infrastructure" ]
    rec '.risks[] | select(.id == "codeowners_team_missing") | .detail' | grep -qF '@acme/launch-and-infrastructure'
}

@test "without a * rule the team owning the most paths wins" {
    repo_set
    codeowners_fixture <<'EOF'
/src/ @acme/core
/docs/ @acme/writers
/tests/ @acme/core @someone
EOF
    teams_exist core writers
    run_audit
    [ "$(rec .owner.team)" = "core" ]
    [ "$(rec .owner.source)" = "codeowners" ]
}

@test "CODEOWNERS at the root is read when .github has none" {
    repo_set
    codeowners_fixture CODEOWNERS <<<'* @acme/product'
    teams_exist product
    run_audit
    [ "$(rec .owner.team)" = "product" ]
}

# cmp on github.a8c.com: no CODEOWNERS, and recent commits come from
# members of a small team, plus org-wide teams everyone belongs to.
@test "recent committers' team is a lower-confidence candidate" {
    repo_set
    commits_fixture alice alice bob 'dependabot[bot]' carol
    committer_teams_fixture 'alice=ads:8,developer:480' 'bob=ads:8,developer:480' 'carol=developer:480,web:12'
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec .owner.team)" = "ads" ]
    [ "$(rec .owner.source)" = "committers" ]
    [ "$(rec '.owner.candidates | index("developer")')" = "null" ]
    [ "$(rec '.owner.candidates | index("web") != null')" = "true" ]
}

@test "a bot is never counted as a committer" {
    repo_set
    commits_fixture 'dependabot[bot]' 'dependabot[bot]' alice
    committer_teams_fixture 'alice=web:12'
    run_audit
    [ "$(rec .owner.team)" = "web" ]
    grep -F 'CommitterTeams' "$GH_STUB_LOG" | grep -vqF 'dependabot'
}

@test "CODEOWNERS whose teams all do not exist falls back to committers" {
    repo_set
    codeowners_fixture <<<'* @acme/gone'
    commits_fixture alice
    committer_teams_fixture 'alice=web:12'
    run_audit
    [ "$(rec .owner.team)" = "web" ]
    [ "$(rec .owner.source)" = "committers" ]
    [ "$(rec '.owner.codeowners_missing | join(",")')" = "gone" ]
}

@test "a readable repository team grant wins over CODEOWNERS" {
    repo_set
    fixture GET_repos_acme_widgets_teams_per_page_100 <<<'[{"slug":"everyone","permission":"push"},{"slug":"squad","permission":"maintain"}]'
    codeowners_fixture <<<'* @acme/product'
    teams_exist product
    run_audit
    [ "$(rec .owner.team)" = "squad" ]
    [ "$(rec .owner.source)" = "grant" ]
    [ "$(log_count contents)" -eq 0 ]
}

@test "with no grant, CODEOWNERS or committers the owner stays unmapped" {
    repo_set
    run_audit
    [ "$(rec .owner.team)" = "null" ]
    [ "$(rec .owner.source)" = "unmapped" ]
}

@test "an org sweep that found an owner reads no CODEOWNERS" {
    org_fixtures
    team_fixtures '[{"slug":"small","size":3}]' '{}'
    run "$SCRIPT" --org acme --out-dir "$OUT" --format jsonl --max-team-size 100
    [ "$(rec .owner.source)" = "team-index" ]
    [ "$(log_count contents)" -eq 0 ]
    [ "$(log_count commits)" -eq 0 ]
}

# --- failing Dependabot PRs (QAO-934) -----------------------------------------

# On github-enterprise-mcp three grouped Dependabot PRs failed the same test
# for days, one carrying fixes for two critical alerts, and nobody was told.
# The audit lists open Dependabot PRs whose required checks fail, the alerts
# each would fix, and groups them by the failing check.

# The activity search, reporting $1 open Dependabot PRs on acme/widgets.
open_dependabot_prs() {
    jq -cn --argjson n "$1" '{data: {rateLimit: {cost: 1, remaining: 4999},
        search: {issueCount: $n, pageInfo: {hasNextPage: false, endCursor: null},
                 nodes: [range(0; $n) | {repository: {nameWithOwner: "acme/widgets"}}]}}}' \
        | fixture graphql_DependabotPRs
}

# One open PR: number, title, body, then failing check names (comma-separated).
pr_node() {
    jq -cn --argjson n "$1" --arg t "$2" --arg b "$3" --arg f "$4" '{
        number: $n, title: $t, url: "https://example.test/pull/\($n)", body: $b,
        commits: {nodes: [{commit: {statusCheckRollup: {contexts: {nodes: (
            ($f | split(",") | map(select(length > 0)
                 | {__typename: "CheckRun", name: ., conclusion: "FAILURE", status: "COMPLETED"}))
            + [{__typename: "CheckRun", name: "build", conclusion: "SUCCESS", status: "COMPLETED"},
               {__typename: "StatusContext", context: "ok-status", state: "SUCCESS"}])}}}}]}}'
}

# One open alert: package, severity, GHSA, and optionally the PR it links to.
alert_node() {
    jq -cn --arg p "$1" --arg s "$2" --arg g "$3" --arg pr "${4:-}" '{
        securityVulnerability: {severity: $s, advisory: {ghsaId: $g}, package: {name: $p}},
        dependabotUpdate: (if $pr == "" then null else {pullRequest: {number: ($pr | tonumber)}} end)}'
}

# The DependabotFailures response: PR nodes on line 1 (a JSON array), alert
# nodes on line 2.
failures_fixture() {
    jq -cn --argjson prs "$1" --argjson alerts "$2" '{data: {
        search: {issueCount: ($prs | length), nodes: $prs},
        repository: {vulnerabilityAlerts: {totalCount: ($alerts | length), nodes: $alerts}}}}' \
        | fixture graphql_DependabotFailures
}

@test "an open Dependabot PR failing a required check is listed with the alerts it fixes" {
    repo_set
    open_dependabot_prs 1
    failures_fixture "[$(pr_node 29 'Bump the npm_and_yarn group with 3 updates' 'Updates `vitest` from 3.0.0 to 4.0.0
Updates `zod` from 3.0.0 to 4.0.0' ci)]" \
        "[$(alert_node vitest CRITICAL GHSA-aaaa-bbbb-cccc), $(alert_node lodash HIGH GHSA-dddd-eeee-ffff)]"
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec '.dependabot_prs.failing | map(.number) | join(",")')" = "29" ]
    [ "$(rec '.dependabot_prs.failing[0].failing_checks | join(",")')" = "ci" ]
    [ "$(rec '.dependabot_prs.failing[0].alerts | map(.ghsa) | join(",")')" = "GHSA-aaaa-bbbb-cccc" ]
    [ "$(rec '.risks[] | select(.id == "dependabot_prs_failing") | .severity')" = "high" ]
}

@test "a PR failing only a check that is not required is not listed" {
    repo_set
    open_dependabot_prs 1
    failures_fixture "[$(pr_node 7 'Bump lodash from 4.17.20 to 4.17.21' '' lint)]" '[]'
    run_audit
    [ "$(rec '.dependabot_prs.failing | length')" -eq 0 ]
    [ "$(rec '.risks | map(.id) | index("dependabot_prs_failing")')" = "null" ]
}

@test "failing PRs are grouped by the check they fail" {
    repo_set '.defaultBranchRef.rules.nodes[0].parameters.requiredStatusChecks = [{context: "ci"}, {context: "lint"}]'
    open_dependabot_prs 3
    failures_fixture "[$(pr_node 25 'Bump a from 1 to 2' '' ci), $(pr_node 26 'Bump b from 1 to 2' '' ci,lint), $(pr_node 31 'Bump c from 1 to 2' '' lint)]" '[]'
    run_audit
    [ "$(rec '.dependabot_prs.by_check.ci | join(",")')" = "25,26" ]
    [ "$(rec '.dependabot_prs.by_check.lint | join(",")')" = "26,31" ]
    rec '.risks[] | select(.id == "dependabot_prs_failing") | .detail' | grep -qF 'ci (#25, #26)'
}

@test "an alert linked to the PR by Dependabot counts even when the PR does not name its package" {
    repo_set
    open_dependabot_prs 1
    failures_fixture "[$(pr_node 128 'Bump serialize-javascript from 6.0.2 to 7.1.4 in the npm-security group' 'Updates `serialize-javascript` from 6.0.2 to 7.1.4' ci)]" \
        "[$(alert_node qs MODERATE GHSA-1111-2222-3333 128), $(alert_node serialize-javascript HIGH GHSA-4444-5555-6666 126)]"
    run_audit
    [ "$(rec '.dependabot_prs.failing[0].alerts | map(.package) | sort | join(",")')" = "qs,serialize-javascript" ]
}

@test "a title bumping two packages matches alerts on both" {
    repo_set
    open_dependabot_prs 1
    failures_fixture "[$(pr_node 1450 'Bump basic-ftp and @wordpress/scripts' 'Bumps [basic-ftp](https://example.test) to 5.0.6 and updates ancestor dependency' ci)]" \
        "[$(alert_node basic-ftp CRITICAL GHSA-7777-8888-9999), $(alert_node @wordpress/scripts LOW GHSA-aaaa-1111-bbbb)]"
    run_audit
    [ "$(rec '.dependabot_prs.failing[0].alerts | map(.package) | sort | join(",")')" = "@wordpress/scripts,basic-ftp" ]
}

@test "a failing PR that fixes no high or critical alert is a medium risk" {
    repo_set
    open_dependabot_prs 1
    failures_fixture "[$(pr_node 3 'Bump left-pad from 1 to 2' '' ci)]" "[$(alert_node left-pad LOW GHSA-cccc-dddd-eeee)]"
    run_audit
    [ "$(rec '.risks[] | select(.id == "dependabot_prs_failing") | .severity')" = "medium" ]
}

@test "a repo with no open Dependabot PR is not asked about failures" {
    repo_set
    open_dependabot_prs 0
    run_audit
    [ "$(log_count DependabotFailures)" -eq 0 ]
    [ "$(rec '.dependabot_prs.failing | length')" -eq 0 ]
}

@test "unreadable PR checks never change the verdict" {
    repo_set
    open_dependabot_prs 2
    fixture graphql_DependabotFailures.err <<<'gh: Resource not accessible (HTTP 403)'
    run_audit
    [ "$(rec .dependabot_prs.status)" = "unknown" ]
    [ "$(rec .verdict)" = "ready" ]
}

# videopress has 135 open alerts, and the query reads the first 100.
@test "a repo with more alerts than one page says its failing PR list is incomplete" {
    repo_set
    open_dependabot_prs 1
    failures_fixture "[$(pr_node 3 'Bump left-pad from 1 to 2' '' ci)]" "[$(alert_node left-pad LOW GHSA-cccc-dddd-eeee)]"
    jq '.data.repository.vulnerabilityAlerts.totalCount = 135' "$GH_STUB_DIR/graphql_DependabotFailures" >"$BATS_TEST_TMPDIR/f" &&
        mv "$BATS_TEST_TMPDIR/f" "$GH_STUB_DIR/graphql_DependabotFailures"
    run_audit
    [ "$(rec .dependabot_prs.complete)" = "false" ]
}

# --- failed Dependabot update runs (QAO-935) ----------------------------------

# On github.a8c.com Dependabot runs each update as an Actions run with event
# dynamic and path dynamic/dependabot/dependabot-updates, read from
# repos/{repo}/actions/runs?event=dynamic. adflow's run 194545 is one: its
# Docker update failed because the runner could not reach Docker Hub, so no
# PR ever opened.

# Dynamic runs, each argument name|conclusion|days-ago|id.
update_runs_fixture() {
    printf '%s\n' "$@" | jq -R 'split("|") | {
        id: (.[3] | tonumber), name: .[0], conclusion: .[1], status: "completed",
        event: "dynamic", path: "dynamic/dependabot/dependabot-updates",
        html_url: "https://example.test/actions/runs/\(.[3])",
        created_at: (now - ((.[2] | tonumber) * 86400) | todate)}' \
        | jq -s '{total_count: length, workflow_runs: .}' \
        | fixture GET_repos_acme_widgets_actions_runs_event_dynamic_per_page_100
}

@test "a Dependabot update run that failed in the last 14 days is flagged" {
    repo_set
    update_runs_fixture 'docker in /build - Update #969|failure|1|197299' \
        'github_actions in /. - Update #970|success|1|197300' \
        'docker in /build - Update #935|failure|3|194545'
    run_audit
    [ "$status" -eq 0 ]
    [ "$(rec '.update_runs.failed | map(.job) | join(",")')" = "docker in /build" ]
    [ "$(rec '.update_runs.failed[0].failures')" -eq 2 ]
    [ "$(rec '.update_runs.failed[0].latest_conclusion')" = "failure" ]
    [ "$(rec '.update_runs.failed[0].latest_run')" = "https://example.test/actions/runs/197299" ]
    [ "$(rec '.risks[] | select(.id == "dependabot_update_runs_failing") | .severity')" = "high" ]
    rec '.risks[] | select(.id == "dependabot_update_runs_failing") | .detail' | grep -qF 'docker in /build'
    [ "$(rec .verdict)" = "ready" ]
}

@test "a failure older than 14 days is not flagged" {
    repo_set
    update_runs_fixture 'go_modules in /. - Update #830|failure|20|187289'
    run_audit
    [ "$(rec '.update_runs.failed | length')" -eq 0 ]
    [ "$(rec '.risks | map(.id) | index("dependabot_update_runs_failing")')" = "null" ]
}

@test "a job that failed and then succeeded is flagged at medium" {
    repo_set
    update_runs_fixture 'npm_and_yarn in / - Update #12|success|1|12' 'npm_and_yarn in / - Update #11|failure|4|11'
    run_audit
    [ "$(rec '.update_runs.failed[0].latest_conclusion')" = "success" ]
    [ "$(rec '.risks[] | select(.id == "dependabot_update_runs_failing") | .severity')" = "medium" ]
}

# A security update job names its packages, and on github-enterprise-mcp
# that list changed on every run. Grouped by full name, one failing npm job
# read as seven jobs failing once each.
@test "security update jobs are grouped by ecosystem and directory" {
    repo_set
    update_runs_fixture 'go_modules in /. for golang.org/x/crypto - Update #830|failure|2|1' \
        'go_modules in /. for github.com/go-chi/chi/v5 - Update #831|failure|2|2' \
        'npm_and_yarn in /. for hono, hono, vite - Update #12|failure|1|3' \
        'npm_and_yarn in /. for hono, vite - Update #13|failure|0|4'
    run_audit
    [ "$(rec '.update_runs.failed | map(.job) | join(",")')" = "go_modules in /.,npm_and_yarn in /." ]
    [ "$(rec '.update_runs.failed | map(.failures) | join(",")')" = "2,2" ]
    [ "$(rec '.update_runs.failed[1].latest_run')" = "https://example.test/actions/runs/4" ]
}

@test "other dynamic runs are not Dependabot update runs" {
    repo_set
    jq -n '{total_count: 1, workflow_runs: [{id: 5, name: "CodeQL", conclusion: "failure", event: "dynamic",
             path: "dynamic/github-code-scanning/codeql", html_url: "x", created_at: (now | todate)}]}' \
        | fixture GET_repos_acme_widgets_actions_runs_event_dynamic_per_page_100
    run_audit
    [ "$(rec '.update_runs.failed | length')" -eq 0 ]
}

@test "unreadable update runs are unknown and change nothing" {
    repo_set
    fixture GET_repos_acme_widgets_actions_runs_event_dynamic_per_page_100.err <<<'gh: Not Found (HTTP 404)'
    run_audit
    [ "$(rec .update_runs.status)" = "unknown" ]
    [ "$(rec .verdict)" = "ready" ]
}

# A CODEOWNERS entry becomes part of an API path. gh api expands {owner} and
# {repo} there, and ../ would leave the teams endpoint, so an entry outside
# GitHub's team name characters is never looked up.
@test "a CODEOWNERS team outside GitHub's name characters never reaches an API path" {
    repo_set
    codeowners_fixture <<'EOF'
* @acme/../../repos/acme/secret
* @{owner}/{repo}
* @acme/product
EOF
    teams_exist product
    run_audit
    [ "$(rec .owner.team)" = "product" ]
    [ "$(grep -cF -- 'teams/..' "$GH_STUB_LOG" || true)" -eq 0 ]
    [ "$(grep -cF -- 'orgs/{owner}' "$GH_STUB_LOG" || true)" -eq 0 ]
    [ "$(grep -cF -- 'orgs/acme/teams/product' "$GH_STUB_LOG" || true)" -eq 1 ]
    [ "$(rec '.owner.codeowners_missing | length')" -eq 0 ]
}
