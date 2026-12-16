#!/usr/bin/env bash
# Audit repositories for dependabot-auto-merge readiness.
# Read-only: this script never issues a non-GET request. It is the inverse of
# scripts/bootstrap.sh — bootstrap changes a repo, this one only reports.
#
# A check the caller's token cannot see is reported `unknown`, never `fail`.
# Calling a repo broken when we simply could not look is the one failure mode
# that costs trust with the teams who own these repos.
set -euo pipefail

# Absolute, because the probe workers are exec'd by xargs, which cannot run a
# bare name like "audit-readiness.sh" from the current directory.
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

# Teams that exist to hold automation, not to own repositories. Size-based
# exclusion catches the org-wide teams on its own; these are small enough to
# survive it, so they need naming.
DEFAULT_EXCLUDE_TEAMS="woo-eng-bot canonical-extensions-testing-bot fueledbotaccess mailpoet-ci scrutinizer-auto-fixer wordpress-deploy-script-push bot"

usage() {
    cat <<'EOF'
Usage: scripts/audit-readiness.sh (--org <org> | --repo <owner/repo>...) [options]

Report which repositories are ready for the dependabot-auto-merge reusable
workflow, and what each one is missing.

Read-only. This script never issues a non-GET request, so it is safe to hand
to anyone who wants to check their own repositories. Its only local writes are
the report files in --out-dir, which defaults to a per-user directory outside
any checkout.

Every check reports one of four states:
  pass      configured
  fail      positively observed as not configured
  unknown   your token cannot see it — NOT the same as fail
  na        the repo has no dependency manifest Dependabot reads, no lockfile
            of another ecosystem and no open alert, so the check cannot apply

A repo is `ready` only when nothing failed and nothing is unknown.

Scope:
  --org <login>              Audit every repository in the organisation.
  --repo <owner/repo>        Audit one repository. Repeatable, and usable
                             without organisation read access — this is the
                             form a team lead runs.
  --include-archived         Include archived repositories.
  --include-forks            Include forks.
  --include-advisory-forks   Include the private <repo>-ghsa-xxxx-xxxx-xxxx
                             repositories GitHub creates for security
                             advisories. They are not marked as forks, so they
                             are excluded by name instead.
  --has-dependabot-config    Only repositories that already have
                             .github/dependabot.yml.
  --team <slug>              Only repositories owned by this team. Repeatable.
  --status <s>               Filter output: ready|blocked|unknown|na. Repeatable.
  --wave <n>                 Filter output to wave band n (1-4). Repeatable.
                             Bands are quantiles of the current run, so they
                             only mean something relative to the other repos
                             audited alongside. wave.score is the stable
                             number.

Expectations:
  --merge-method <m>         squash|merge|rebase (default squash). Which repo
                             merge setting the audit requires.
  --merge-mode <m>           unattended|human-only. The merge mode planned for
                             a repo with no caller workflow yet, so it is
                             judged as it will be once adopted. A repo with a
                             caller always uses the caller's mode.
  --fast-track-label <name>  Default security-fast-track.
  --pending-label <name>     Default auto-merge-pending.
  --review-label <name>      Default sirt-review-required.
  --alerts-token-secret <n>  Token secret to look for in a repository with no
                             caller workflow. Default
                             QUALITYOPS_DEPENDABOT_ALERTS_TOKEN, the name
                             already in use in the Automattic org. Such a
                             repository also passes with the README's App
                             secrets, DEPENDABOT_APP_CLIENT_ID and
                             DEPENDABOT_APP_PRIVATE_KEY, and one without the
                             other fails.
  --caller-path <path>       Where the caller workflow lives in each repository.
                             Default .github/workflows/dependabot-auto-merge.yml.
                             Every repository in the run is read at this path,
                             so audit a repository with a differently named
                             caller on its own.
  --expect-ref <sha>         Caller workflows are compared against this ref.
                             Unresolvable means unknown, never fail.
  --team-overrides <file>    Default scripts/audit-team-overrides.tsv.
  --exclude-team <slug>      Repeatable; adds to the bot-team defaults.
  --max-team-size <n|pct>    Teams larger than this are treated as org-wide and
                             ignored for ownership. Default 25%.
  --max-owner-candidates <n> A repo with more than this many candidate teams is
                             reported as shared rather than assigned to one.
                             Default 3.

Output:
  --format <f>               jsonl|table|team|summary|csv (default table).
                             Repeatable. jsonl is always written to --out-dir.
  --out-dir <dir>            Default $XDG_STATE_HOME/dependabot-auto-merge/audit
  --from-jsonl <file>        Re-render from a previous run. Issues no API call.
  --explain-owners           Show why each team was kept or dropped.
  --exit-code                Exit 1 when any repository is blocked.

Fetching:
  --jobs <n>                 Concurrency for the per-repo phase (default 8).
  --cache-ttl <dur>          Passed to gh as --cache=<dur> (default 1h).
  --no-cache                 Bypass the gh response cache.
  --rate-floor <n>           Stop when remaining core quota drops below this
                             (default 200). The run still writes everything it
                             already gathered.
  -h, --help                 Show this help.

Authentication:
  Uses the gh CLI's credentials (gh auth login, or the GH_TOKEN env var).
  GH_TOKEN/GITHUB_TOKEN apply to github.com and ghe.com; for GitHub Enterprise
  Server set GH_HOST and GH_ENTERPRISE_TOKEN (or GITHUB_ENTERPRISE_TOKEN).
  Without GH_HOST the audit targets github.com, whatever gh's default host is.
  Read access is enough. Checks you cannot see report `unknown`, so a run with
  a low-privilege token is still useful — it just answers less.

Exit codes:
  0  the audit ran
  1  the audit could not complete (rate limit, org unreadable), or --exit-code
     was given and at least one repository is blocked
  2  usage or authentication refusal
EOF
}

die() {
    local code=$1
    shift
    printf 'error: %s\n' "$*" >&2
    exit "$code"
}

die_usage() {
    printf 'error: %s\n\n' "$*" >&2
    usage >&2
    exit 2
}

API_ERR_FILE=$(mktemp)
WORK=""
WORK_OWNED=false
cleanup() {
    rm -f "$API_ERR_FILE"
    # Workers share $WORK with the parent, so only its creator removes it.
    [[ $WORK_OWNED == true && -n $WORK ]] && rm -rf "$WORK"
    return 0
}
trap cleanup EXIT
# Stop on a signal. A cleanup that returns lets the run carry on into
# assembly with whatever was probed so far, and overwrite the last good
# repos.jsonl with it.
trap 'exit 130' INT
trap 'exit 143' TERM

# --- output helpers -----------------------------------------------------------

COUNT_OK=0
COUNT_FAILED=0
COUNT_UNKNOWN=0
COUNT_NOTES=0

ok()      { printf '\342\234\223  %s\n' "$1"; COUNT_OK=$((COUNT_OK + 1)); }
note()    { printf '!  %s\n' "$1"; COUNT_NOTES=$((COUNT_NOTES + 1)); }
unknown() { printf '?  %s\n' "$1"; COUNT_UNKNOWN=$((COUNT_UNKNOWN + 1)); }
fail()    { printf '\342\234\227  %s\n' "$1" >&2; COUNT_FAILED=$((COUNT_FAILED + 1)); }

# --- read-only api funnel -----------------------------------------------------

# api <api-path-or-graphql> [extra gh args...]
# The ONLY place that invokes gh. It can issue GET and graphql and nothing
# else, which is what makes "this script never writes" a one-line assertion in
# the test suite — the same role --dry-run plays in bootstrap.sh.
#
# On failure it returns 1 and leaves the error in $API_ERR_FILE, which
# api_err reads. A plain variable cannot be used: every caller wraps this in a
# command substitution, and that subshell would discard the assignment.
# Callers decide whether a failure means `fail` or `unknown`; this funnel never
# decides that for them.
api() {
    local path=$1
    shift
    local -a args
    args=("$path" --hostname "$HOST" "$@")
    [[ $NO_CACHE == true ]] || args+=("--cache=$CACHE_TTL")

    : >"$API_ERR_FILE"
    gh api "${args[@]}" 2>"$API_ERR_FILE"
}

# REST variant. Reads the rate-limit headers in band, because `gh api
# rate_limit` reports a stale snapshot: it said 5000 remaining / 0 used in the
# same second a real response header said 4848 / 152.
api_rest() {
    local path=$1
    shift
    local -a args
    args=("$path" --hostname "$HOST" "-i" "$@")
    [[ $NO_CACHE == true ]] || args+=("--cache=$CACHE_TTL")

    : >"$API_ERR_FILE"
    local raw remaining
    raw=$(gh api "${args[@]}" 2>"$API_ERR_FILE") || return 1

    remaining=$(printf '%s\n' "$raw" | grep -i '^x-ratelimit-remaining:' | head -1 | tr -d '\r' | awk '{print $2}')
    if [[ -n $remaining ]]; then
        check_brake "$remaining" || true
    fi

    # Drop the header block: everything up to and including the first blank
    # line. A CRLF-only line counts as blank.
    printf '%s\n' "$raw" | awk 'seen { print; next } /^[[:space:]]*$/ { seen = 1 }'
}

api_err() { head -c 300 "$API_ERR_FILE" 2>/dev/null || true; }
api_err_matches() { grep -qE "$1" "$API_ERR_FILE" 2>/dev/null; }

# Trip the brake when the remaining quota runs low. Reads the rateLimit block
# GraphQL returns in-band; `gh api rate_limit` cannot be used here because it
# reports a stale snapshot (observed 5000/used 0 in the same second a real
# response header reported 4848/used 152).
check_brake() {
    local remaining=$1
    [[ -n $remaining && $remaining != null ]] || return 0
    if [[ $remaining -lt $RATE_FLOOR ]]; then
        : >"$WORK/brake"
        return 1
    fi
    return 0
}

braked() { [[ -f $WORK/brake ]]; }

# --- graphql documents --------------------------------------------------------
#
# Every operation is named. The test stub keys its fixtures on the operation
# name, so an anonymous document is untestable.

# JSON-escape a value for interpolation into a GraphQL document.
gql_str() { jq -n --arg s "$1" '$s' 2>/dev/null || printf '""'; }

repo_fields() {
    cat <<EOF
    nameWithOwner isArchived isFork isPrivate isDisabled isEmpty pushedAt
    autoMergeAllowed squashMergeAllowed mergeCommitAllowed rebaseMergeAllowed
    viewerPermission hasVulnerabilityAlertsEnabled
    openAlerts: vulnerabilityAlerts(first: 0, states: OPEN) { totalCount }
    everAlerts: vulnerabilityAlerts(first: 0) { totalCount }
    latestRelease { publishedAt }
    defaultBranchRef {
      name
      target { ... on Commit { committedDate history(first: 0) { totalCount } } }
      branchProtectionRule {
        requiresStatusChecks
        requiredStatusCheckContexts
        requiredApprovingReviewCount
        restrictsPushes
        pushAllowances(first: 100) {
          totalCount
          nodes { actor { __typename ... on App { slug } } }
        }
      }
      rules(first: 25) {
        totalCount
        nodes {
          type
          parameters {
            __typename
            ... on RequiredStatusChecksParameters {
              strictRequiredStatusChecksPolicy
              requiredStatusChecks { context }
            }
            ... on PullRequestParameters { requiredApprovingReviewCount }
          }
          repositoryRuleset { name enforcement }
        }
      }
    }
    ft:   labels(first: 20, query: $(gql_str "$FAST_TRACK_LABEL")) { nodes { name color description } }
    pend: labels(first: 20, query: $(gql_str "$PENDING_LABEL"))    { nodes { name color description } }
    sirt: labels(first: 20, query: $(gql_str "$REVIEW_LABEL"))     { nodes { name color description } }
    depYml:  object(expression: "HEAD:.github/dependabot.yml")  { ... on Blob { byteSize } }
    depYaml: object(expression: "HEAD:.github/dependabot.yaml") { ... on Blob { byteSize } }
    caller:  object(expression: $(gql_str "HEAD:$CALLER_PATH")) {
      ... on Blob { byteSize isTruncated text }
    }
    root: object(expression: "HEAD:") { ... on Tree { entries { name type } } }
EOF
}

query_repo_page() {
    cat <<EOF
query RepoPage(\$org: String!, \$endCursor: String) {
  rateLimit { cost remaining resetAt }
  organization(login: \$org) {
    repositories(first: $PAGE_SIZE, after: \$endCursor, orderBy: {field: PUSHED_AT, direction: DESC}) {
      pageInfo { hasNextPage endCursor }
      totalCount
      nodes {
$(repo_fields)
      }
    }
  }
}
EOF
}

# One aliased selection per repo, so --repo mode touches no organization node
# and works for a caller with no org read at all.
# REPOS[$1] up to but not including REPOS[$2]. The alias carries the index
# into REPOS, so an error on r_N always names REPOS[N].
query_repo_set() {
    local i=$1 end=$2 r owner name
    printf 'query RepoSet {\n  rateLimit { cost remaining resetAt }\n'
    while [[ $i -lt $end ]]; do
        r=${REPOS[$i]}
        owner=${r%%/*}
        name=${r#*/}
        printf '  r_%d: repository(owner: %s, name: %s) {\n%s\n  }\n' \
            "$i" "$(gql_str "$owner")" "$(gql_str "$name")" "$(repo_fields)"
        i=$((i + 1))
    done
    printf '}\n'
}

query_repo_names() {
    cat <<'EOF'
query RepoNames($org: String!, $endCursor: String) {
  rateLimit { cost remaining }
  organization(login: $org) {
    repositories(first: 100, after: $endCursor) {
      pageInfo { hasNextPage endCursor }
      nodes { nameWithOwner }
    }
  }
}
EOF
}

query_team_list() {
    cat <<'EOF'
query TeamList($org: String!, $endCursor: String) {
  rateLimit { cost remaining resetAt }
  organization(login: $org) {
    teams(first: 100, after: $endCursor) {
      pageInfo { hasNextPage endCursor }
      nodes { slug repositories { totalCount } }
    }
  }
}
EOF
}

query_team_repos() {
    cat <<'EOF'
query TeamRepos($org: String!, $slug: String!, $endCursor: String) {
  rateLimit { cost remaining resetAt }
  organization(login: $org) {
    team(slug: $slug) {
      slug
      repositories(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        edges { permission node { nameWithOwner } }
      }
    }
  }
}
EOF
}

# The manifests the dependency graph has indexed. A lockfile missing from it
# raises no alerts, so an alert count of 0 says nothing about it.
query_dependency_graph() {
    cat <<'EOF'
query DependencyGraph($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) {
    dependencyGraphManifests(first: 100) { totalCount nodes { filename } }
  }
}
EOF
}

# A repo's open Dependabot PRs with the checks on each head commit, and its
# open alerts with the PR Dependabot linked to each, if any.
query_dependabot_failures() {
    cat <<'EOF'
query DependabotFailures($q: String!, $owner: String!, $name: String!) {
  search(query: $q, type: ISSUE, first: 50) {
    issueCount
    nodes {
      ... on PullRequest {
        number title url body
        commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
          __typename
          ... on CheckRun { name conclusion status }
          ... on StatusContext { context state }
        } } } } } }
      }
    }
  }
  repository(owner: $owner, name: $name) {
    vulnerabilityAlerts(states: OPEN, first: 100) {
      totalCount
      nodes {
        securityVulnerability { severity advisory { ghsaId } package { name } }
        dependabotUpdate { pullRequest { number } }
      }
    }
  }
}
EOF
}

query_dependabot_prs() {
    cat <<'EOF'
query DependabotPRs($q: String!, $endCursor: String) {
  rateLimit { cost remaining resetAt }
  search(query: $q, type: ISSUE, first: 100, after: $endCursor) {
    issueCount
    pageInfo { hasNextPage endCursor }
    nodes { ... on PullRequest { repository { nameWithOwner } } }
  }
}
EOF
}

# --- preflight ----------------------------------------------------------------

preflight() {
    command -v gh >/dev/null 2>&1 || die 2 "gh not found — install it from https://cli.github.com"
    command -v jq >/dev/null 2>&1 || die 2 "jq not found — install it from https://jqlang.org"
    # Scope to the target host: plain 'gh auth status' fails if ANY configured
    # host is unreachable, even when the relevant one is fine.
    gh auth status --hostname "$HOST" >/dev/null 2>&1 ||
        die 2 "gh is not authenticated to $HOST — run 'gh auth login' or set GH_TOKEN"

    local probe
    probe=$(api graphql -f query='query Viewer { viewer { login } rateLimit { remaining } }') ||
        die 2 "cannot reach the GraphQL API: $(api_err)"
    jq -e '.data.viewer.login' >/dev/null 2>&1 <<<"$probe" ||
        die 2 "GraphQL returned no viewer — check the token's scopes"

    if [[ -n $ORG ]]; then
        api graphql -f query='query OrgProbe($org: String!) { organization(login: $org) { login } }' -f org="$ORG" >/dev/null ||
            die 2 "cannot read organisation '$ORG': $(api_err)"
    fi
}

# --- phase 1: bulk repository sweep -------------------------------------------

# Attribute a GraphQL error to the repo and field it came from. A settings
# boolean is Boolean!, so a permission failure cannot arrive as null — it
# arrives here, nulling its node. Unattributed, one repo in a page of 25 would
# vanish silently.
#
# Errors are matched to repos by name, never by position: nulled nodes are
# dropped before the records are built, so a position would land on the next
# repo. In --repo mode the alias r_N names REPOS[N], passed as $2. In an org
# page the error names a node index, and the name is read from that node. A
# nulled node has no name to read, and the reconcile phase reports it as
# unknown instead.
record_graphql_errors() {
    local body=$1 names=${2:-[]}
    jq -c --argjson names "$names" '
        . as $body
        | (.errors // [])[]
        | select(.path != null)
        | . as $e
        | ($e.path | map(select(type == "string") | capture("^r_(?<n>[0-9]+)$") | .n | tonumber) | first) as $alias
        | ($e.path | map(select(type == "number")) | first) as $pos
        | (if $alias != null then $names[$alias]
           elif $pos != null then ($body.data.organization.repositories.nodes[$pos].nameWithOwner // null)
           else null end) as $repo
        | ($e.path | map(select(type == "string")) | last) as $field
        | select($repo != null)
        | {repo: $repo, field: $field, reason: ($e.message // "graphql error")}
    ' <<<"$body" >>"$WORK/errors.jsonl" 2>/dev/null || true
}

# Print the secret the caller passes to the reusable workflow as $1 (token,
# app-client-id or app-private-key), nothing when the calling job passes
# none, or "?" when that job cannot be found. Only the job that calls
# dependabot-auto-merge.yml counts, since a secret in another job does not
# reach it, and the value may be quoted. The job is the nearest line above
# `uses:` indented less than it, and runs until the next line indented no
# more than the job key.
caller_secret() {
    awk -v key="$1" '
        { line[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) if (line[i] ~ /dependabot-auto-merge\.yml@/) { u = i; break }
            if (!u) { print "?"; exit }
            ui = match(line[u], /[^ ]/) - 1
            for (i = u - 1; i >= 1; i--) {
                if (line[i] ~ /^[ ]*(#|$)/) continue
                ji = match(line[i], /[^ ]/) - 1
                if (ji < ui) { j = i; break }
            }
            if (!j) { print "?"; exit }
            for (i = j + 1; i <= NR; i++) {
                if (line[i] ~ /^[ ]*(#|$)/) continue
                if (match(line[i], /[^ ]/) - 1 <= ji) break
                if (line[i] ~ "^[ ]*" key "[ ]*:[ ]*[\"\047]?[$][{][{][ ]*secrets[.][A-Za-z0-9_]+") {
                    s = line[i]
                    sub(/.*secrets\./, "", s)
                    sub(/[^A-Za-z0-9_].*/, "", s)
                    print s
                    exit
                }
            }
        }'
}

# Whether the job that calls dependabot-auto-merge.yml grants
# vulnerability-alerts: read. A called workflow runs with the calling job's
# permissions block, or with the top-level block when the job has none.
# Prints "grants"; "workflow" when only the top-level block grants it and the
# job's own block drops it; "none"; or "?" when the calling job cannot be
# found. The job-level block is the permissions key directly under the
# calling job, found as caller_secret finds it. read-all and write-all grant it too. Comments are
# skipped, and a flow mapping on the line of the key itself is read as written.
caller_grants_alerts() {
    awk '
        function grants(s) {
            return s ~ /(^|[{,[:space:]])vulnerability-alerts[ ]*:[ ]*["\047]?(read|write)/ ||
                   s ~ /^[ ]*permissions[ ]*:[ ]*["\047]?(read|write)-all/
        }
        function indent(s) { return match(s, /[^ ]/) - 1 }
        function blank(s) { return s ~ /^[ ]*(#|$)/ }
        # Whether the permissions key at line k, indented ki, grants the scope.
        function block(k, ki,    i) {
            if (grants(line[k])) return 1
            for (i = k + 1; i <= NR; i++) {
                if (blank(line[i])) continue
                if (indent(line[i]) <= ki) return 0
                if (grants(line[i])) return 1
            }
            return 0
        }
        { line[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) if (line[i] ~ /^permissions[ ]*:/) { w = block(i, 0); break }
            for (i = 1; i <= NR; i++) if (line[i] ~ /dependabot-auto-merge\.yml@/) { u = i; break }
            if (!u) { print "?"; exit }
            ui = indent(line[u])
            for (i = u - 1; i >= 1; i--) {
                if (blank(line[i])) continue
                ji = indent(line[i])
                if (ji < ui) { j = i; break }
            }
            if (!j) { print "?"; exit }
            ci = -1
            for (i = j + 1; i <= NR; i++) {
                if (blank(line[i])) continue
                ii = indent(line[i])
                if (ii <= ji) break
                if (ci < 0) ci = ii
                if (ii == ci && line[i] ~ /^[ ]*permissions[ ]*:/) { hb = 1; b = block(i, ci); break }
            }
            print (hb ? b : w) ? "grants" : w ? "workflow" : "none"
        }'
}

# Whether the secrets list on stdin names $1.
secret_listed() { jq -e --arg n "$1" '(.secrets // []) | any(.name == $n)' >/dev/null 2>&1; }

# Whether the secrets list on stdin is one page of a longer list.
secret_list_partial() { jq -e '(.total_count // 0) > ((.secrets // []) | length)' >/dev/null 2>&1; }

# The repository and organisation secret lists for one repository, read at
# most once each. The org list is read only when a name is not in the repo
# list. Keyed by repository, so a serial run never reuses another's lists.
SL_REPO="" SL_REPO_STATE="" SL_REPO_JSON="" SL_ORG_STATE="" SL_ORG_JSON=""

# Whether the Actions secret $2 reaches repository $1, as a repository
# secret or an organisation secret shared with it. Sets SECRET_RESULT to
# status<TAB>detail. It runs in the calling shell, not in $(...), so the
# lists it reads are kept for the next name.
# The caller runs on pull_request_target, which reads Actions secrets even
# when Dependabot triggers it. Listing repository secrets needs admin, and
# not knowing is unknown, not fail.
actions_secret_status() {
    local repo=$1 name=$2
    if [[ $SL_REPO != "$repo" ]]; then
        SL_REPO=$repo SL_ORG_STATE="" SL_ORG_JSON=""
        if SL_REPO_JSON=$(api_rest "repos/$repo/actions/secrets?per_page=100"); then
            SL_REPO_STATE=ok
        else
            SL_REPO_STATE=err
        fi
    fi

    if [[ $SL_REPO_STATE == err ]]; then
        SECRET_RESULT=$(printf 'unknown\t%s' "cannot list repository secrets (needs admin); could not confirm '$name'")
        return
    elif secret_listed "$name" <<<"$SL_REPO_JSON"; then
        SECRET_RESULT=$(printf 'pass\t%s' "secret '$name' exists")
        return
    elif secret_list_partial <<<"$SL_REPO_JSON"; then
        SECRET_RESULT=$(printf 'unknown\t%s' "the repository has more than 100 secrets and only the first 100 were read; could not confirm '$name'")
        return
    fi

    if [[ -z $SL_ORG_STATE ]]; then
        if SL_ORG_JSON=$(api_rest "repos/$repo/actions/organization-secrets?per_page=100"); then
            SL_ORG_STATE=ok
        else
            SL_ORG_STATE=err
        fi
    fi

    if [[ $SL_ORG_STATE == err ]]; then
        SECRET_RESULT=$(printf 'unknown\t%s' "no repository secret named '$name', and cannot list the organisation secrets shared with it; could not confirm one")
    elif secret_listed "$name" <<<"$SL_ORG_JSON"; then
        SECRET_RESULT=$(printf 'pass\t%s' "organisation secret '$name' is shared with this repository")
    elif secret_list_partial <<<"$SL_ORG_JSON"; then
        SECRET_RESULT=$(printf 'unknown\t%s' "more than 100 organisation secrets are shared with this repository and only the first 100 were read; could not confirm '$name'")
    else
        SECRET_RESULT=$(printf 'fail\t%s' "no secret named '$name'")
    fi
}

# The alerts credential for repository $1, which has no caller yet. Sets
# want_secret, token_status and token_detail in the caller's scope.
#
# On github.com it passes outright: the README caller grants
# vulnerability-alerts: read, and GITHUB_TOKEN then reads the alerts. Elsewhere
# both App secrets pass, since the GHES README caller passes them. Otherwise
# the configured token passes. One App secret without the other fails and
# names the missing one, because the caller would then fall back to
# GITHUB_TOKEN, which cannot read alerts on GitHub Enterprise Server.
no_caller_alerts_status() {
    local repo=$1 id_result key_result tok_result id_status key_status tok_status
    if [[ $HOST == github.com ]]; then
        want_secret=""
        token_status=pass
        token_detail="the README caller grants vulnerability-alerts: read, so GITHUB_TOKEN reads the Dependabot alerts"
        return
    fi
    actions_secret_status "$repo" "$APP_CLIENT_ID_SECRET"; id_result=$SECRET_RESULT
    actions_secret_status "$repo" "$APP_PRIVATE_KEY_SECRET"; key_result=$SECRET_RESULT
    id_status=${id_result%%$'\t'*}
    key_status=${key_result%%$'\t'*}

    if [[ $id_status == pass && $key_status == pass ]]; then
        want_secret="$APP_CLIENT_ID_SECRET,$APP_PRIVATE_KEY_SECRET"
        token_status=pass
        token_detail="GitHub App secrets '$APP_CLIENT_ID_SECRET' and '$APP_PRIVATE_KEY_SECRET' reach this repository"
        return
    fi
    if [[ $id_status == pass && $key_status == fail ]]; then
        want_secret="$APP_CLIENT_ID_SECRET,$APP_PRIVATE_KEY_SECRET"
        token_status=fail
        token_detail="${key_result#*$'\t'}, though '$APP_CLIENT_ID_SECRET' exists; the App token cannot be minted"
        return
    fi
    if [[ $id_status == fail && $key_status == pass ]]; then
        want_secret="$APP_CLIENT_ID_SECRET,$APP_PRIVATE_KEY_SECRET"
        token_status=fail
        token_detail="${id_result#*$'\t'}, though '$APP_PRIVATE_KEY_SECRET' exists; the App token cannot be minted"
        return
    fi

    actions_secret_status "$repo" "$ALERTS_TOKEN_SECRET"; tok_result=$SECRET_RESULT
    tok_status=${tok_result%%$'\t'*}
    want_secret=$ALERTS_TOKEN_SECRET
    if [[ $tok_status == pass ]]; then
        token_status=pass
        token_detail=${tok_result#*$'\t'}
    elif [[ $tok_status == unknown || $id_status == unknown || $key_status == unknown ]]; then
        token_status=unknown
        token_detail="could not confirm the GitHub App secrets '$APP_CLIENT_ID_SECRET' and '$APP_PRIVATE_KEY_SECRET' or the token '$ALERTS_TOKEN_SECRET'"
    else
        want_secret="$APP_CLIENT_ID_SECRET,$APP_PRIVATE_KEY_SECRET,$ALERTS_TOKEN_SECRET"
        token_status=fail
        token_detail="no GitHub App secrets '$APP_CLIENT_ID_SECRET' and '$APP_PRIVATE_KEY_SECRET' and no token '$ALERTS_TOKEN_SECRET'; GITHUB_TOKEN cannot read the Dependabot alerts API on $HOST, so every indirect-dependency security PR will fail"
    fi
}

# A node for a repository nothing could be read from. It keeps the repo visible
# and lets every check resolve to unknown, which is the honest answer.
# $2 is the reason to report, and $3 is "not_found" when the host said the repo
# does not exist, so phase_narrow spends no REST calls on it.
placeholder_node() {
    jq -cn --arg r "$1" --arg why "${2:-}" --arg kind "${3:-}" '{
        nameWithOwner: $r,
        isArchived: false, isFork: false, isDisabled: false, isEmpty: null,
        isPrivate: null, pushedAt: null,
        autoMergeAllowed: null, squashMergeAllowed: null,
        mergeCommitAllowed: null, rebaseMergeAllowed: null,
        viewerPermission: null, hasVulnerabilityAlertsEnabled: null,
        sweep_incomplete: true,
        sweep_reason: (if $why == "" then null else $why end),
        sweep_not_found: ($kind == "not_found")
    }'
}

phase_repos() {
    local body cursor="" page=0 has_next=true remaining degraded

    if [[ ${#REPOS[@]} -gt 0 ]]; then
        local doc names i start=0 end missing=0
        names=$(printf '%s\n' "${REPOS[@]}" | jq -R . | jq -sc .)
        # In chunks of PAGE_SIZE, because one query over every repo is refused
        # with a 502 at around 16 repositories, the same limit the org sweep
        # pages around.
        while [[ $start -lt ${#REPOS[@]} ]]; do
            end=$((start + PAGE_SIZE))
            [[ $end -le ${#REPOS[@]} ]] || end=${#REPOS[@]}
            doc=$(query_repo_set "$start" "$end")
            # gh exits non-zero when any alias errors, but still prints the
            # data for the rest, so the body is kept and judged on its own.
            body=$(api graphql -f query="$doc") || true
            if ! jq -e '.data | type == "object"' >/dev/null 2>&1 <<<"$body"; then
                if [[ $PAGE_SIZE -gt 3 ]]; then
                    PAGE_SIZE=$((PAGE_SIZE / 2))
                    note "GraphQL query was refused; retrying with $PAGE_SIZE repositories per query"
                    continue
                fi
                die 1 "repository sweep failed: $(api_err)"
            fi
            record_graphql_errors "$body" "$names"
            # A repo that does not exist or cannot be read nulls its alias. It
            # is reported as unknown rather than dropped from the report.
            i=$start
            while [[ $i -lt $end ]]; do
                if jq -e --arg k "r_$i" '.data[$k] != null' >/dev/null 2>&1 <<<"$body"; then
                    jq -c --arg k "r_$i" '.data[$k]' <<<"$body" >>"$WORK/nodes.jsonl"
                elif jq -e --arg k "r_$i" 'any(.errors[]?; .type == "NOT_FOUND" and .path == [$k])' >/dev/null 2>&1 <<<"$body"; then
                    placeholder_node "${REPOS[$i]}" "not found on $HOST, or not visible to this token" not_found >>"$WORK/nodes.jsonl"
                    missing=$((missing + 1))
                else
                    placeholder_node "${REPOS[$i]}" >>"$WORK/nodes.jsonl"
                    missing=$((missing + 1))
                fi
                i=$((i + 1))
            done
            start=$end
            remaining=$(jq -r '.data.rateLimit.remaining // empty' <<<"$body")
            check_brake "$remaining" || { note "rate limit floor reached during the repository sweep"; break; }
        done
        while [[ $start -lt ${#REPOS[@]} ]]; do
            placeholder_node "${REPOS[$start]}" "not queried before the rate limit floor" >>"$WORK/nodes.jsonl"
            missing=$((missing + 1))
            start=$((start + 1))
        done
        printf '%s' "$missing" >"$WORK/missing-count"
        [[ $missing -eq 0 ]] || note "$missing repositories could not be read and are reported as unknown"
        return 0
    fi

    while [[ $has_next == true ]]; do
        local doc
        doc=$(query_repo_page)
        # gh exits non-zero when any repo in the page cannot be read, but
        # still prints the others. Keep the body and judge it below, or one
        # unreadable repo would shrink the page until the sweep gave up.
        if [[ -z $cursor ]]; then
            body=$(api graphql -f query="$doc" -f org="$ORG") || true
        else
            body=$(api graphql -f query="$doc" -f org="$ORG" -f endCursor="$cursor") || true
        fi

        # Too large a page fails two ways and only one of them is loud. With
        # this field set, first:25 returns 502; first:20 returns HTTP 200 with
        # a null rateLimit and no nodes at all. Treating the quiet one as
        # success would drop a whole page of repositories without saying so.
        degraded=false
        if [[ -z $body ]]; then
            degraded=true
        elif ! jq -e '.data.organization.repositories.nodes | type == "array"' >/dev/null 2>&1 <<<"$body"; then
            degraded=true
        fi

        if [[ $degraded == true ]]; then
            if [[ $PAGE_SIZE -gt 3 ]]; then
                PAGE_SIZE=$((PAGE_SIZE / 2))
                note "GraphQL page was refused or truncated; retrying with page size $PAGE_SIZE"
                continue
            fi
            die 1 "repository sweep failed even at page size $PAGE_SIZE: $(api_err)"
        fi

        record_graphql_errors "$body"
        jq -c '.data.organization.repositories.nodes[] | select(. != null)' <<<"$body" >>"$WORK/nodes.jsonl"

        page=$((page + 1))
        has_next=$(jq -r '.data.organization.repositories.pageInfo.hasNextPage' <<<"$body")
        cursor=$(jq -r '.data.organization.repositories.pageInfo.endCursor' <<<"$body")
        remaining=$(jq -r '.data.rateLimit.remaining // empty' <<<"$body")
        check_brake "$remaining" || { note "rate limit floor reached during the repository sweep"; break; }
    done
}

# --- phase 1b: reconcile the sweep against the org's own list ----------------

# Compares names, not counts. Paging can repeat a repo and skip another while
# the counts still agree, and totalCount can change between pages. So the
# sweep is deduplicated by name, and every name in the org's own listing that
# the sweep did not return becomes a placeholder reported as unknown. If that
# listing cannot be read to the end, the run stops rather than report a sweep
# it cannot vouch for.
phase_reconcile() {
    [[ -n $ORG ]] || return 0

    jq -c -s 'unique_by(.nameWithOwner)[]' "$WORK/nodes.jsonl" >"$WORK/nodes.dedup" &&
        mv "$WORK/nodes.dedup" "$WORK/nodes.jsonl"
    jq -r '.nameWithOwner' "$WORK/nodes.jsonl" | sort -u >"$WORK/have-names"
    wc -l <"$WORK/have-names" | tr -d ' ' >"$WORK/received-count"

    local body cursor="" has_next=true
    : >"$WORK/all-names"
    while [[ $has_next == true ]]; do
        if [[ -z $cursor ]]; then
            body=$(api graphql -f query="$(query_repo_names)" -f org="$ORG") ||
                die 1 "cannot list the organisation's repositories to check the sweep: $(api_err)"
        else
            body=$(api graphql -f query="$(query_repo_names)" -f org="$ORG" -f endCursor="$cursor") ||
                die 1 "cannot list the organisation's repositories to check the sweep: $(api_err)"
        fi
        jq -e '.data.organization.repositories.nodes | type == "array"' >/dev/null 2>&1 <<<"$body" ||
            die 1 "cannot list the organisation's repositories to check the sweep: $(api_err)"
        jq -r '.data.organization.repositories.nodes[]?.nameWithOwner' <<<"$body" >>"$WORK/all-names"
        has_next=$(jq -r '.data.organization.repositories.pageInfo.hasNextPage' <<<"$body")
        cursor=$(jq -r '.data.organization.repositories.pageInfo.endCursor' <<<"$body")
    done

    sort -u "$WORK/all-names" >"$WORK/want-names"
    wc -l <"$WORK/want-names" | tr -d ' ' >"$WORK/total-count"

    local missing=0 r
    while read -r r; do
        [[ -n $r ]] || continue
        placeholder_node "$r" >>"$WORK/nodes.jsonl"
        missing=$((missing + 1))
    done < <(comm -23 "$WORK/want-names" "$WORK/have-names")

    printf '%s' "$missing" >"$WORK/missing-count"
    [[ $missing -eq 0 ]] || note "$missing repositories were not returned by the sweep and are reported as unknown"
}

# --- phase 2: team ownership --------------------------------------------------

phase_teams() {
    printf '{}' >"$WORK/teams.json"
    [[ -n $ORG ]] || return 0

    local body cursor="" has_next=true
    : >"$WORK/team-sizes.tsv"
    while [[ $has_next == true ]]; do
        if [[ -z $cursor ]]; then
            body=$(api graphql -f query="$(query_team_list)" -f org="$ORG") || return 0
        else
            body=$(api graphql -f query="$(query_team_list)" -f org="$ORG" -f endCursor="$cursor") || return 0
        fi
        jq -r '.data.organization.teams.nodes[] | [.slug, .repositories.totalCount] | @tsv' \
            <<<"$body" >>"$WORK/team-sizes.tsv"
        has_next=$(jq -r '.data.organization.teams.pageInfo.hasNextPage' <<<"$body")
        cursor=$(jq -r '.data.organization.teams.pageInfo.endCursor' <<<"$body")
    done

    # Size threshold: a percentage of the in-scope repo count, so a new
    # org-wide team is excluded automatically rather than needing a code change.
    local in_scope threshold
    in_scope=$(wc -l <"$WORK/nodes.jsonl" | tr -d ' ')
    case $MAX_TEAM_SIZE in
        *%) threshold=$(( in_scope * ${MAX_TEAM_SIZE%\%} / 100 )) ;;
        *)  threshold=$MAX_TEAM_SIZE ;;
    esac
    [[ $threshold -gt 0 ]] || threshold=1

    : >"$WORK/team-decisions.tsv"
    local slug size keep
    while IFS=$'\t' read -r slug size; do
        [[ -n $slug ]] || continue
        keep=yes
        case " $EXCLUDE_TEAMS " in *" $slug "*) keep="no (bot team)" ;; esac
        if [[ $keep == yes && $size -gt $threshold ]]; then
            keep="no (size $size > $threshold)"
        fi
        printf '%s\t%s\t%s\n' "$slug" "$size" "$keep" >>"$WORK/team-decisions.tsv"
    done <"$WORK/team-sizes.tsv"

    if [[ $EXPLAIN_OWNERS == true ]]; then
        printf '\nTeam ownership decisions (threshold %d repos):\n' "$threshold"
        sort -t$'\t' -k2 -rn "$WORK/team-decisions.tsv" | while IFS=$'\t' read -r slug size keep; do
            printf '  %-40s %5s  %s\n' "$slug" "$size" "$keep"
        done
        printf '\n'
    fi

    : >"$WORK/team-edges.jsonl"
    while IFS=$'\t' read -r slug size keep; do
        [[ $keep == yes ]] || continue
        cursor=""
        has_next=true
        while [[ $has_next == true ]]; do
            if [[ -z $cursor ]]; then
                body=$(api graphql -f query="$(query_team_repos)" -f org="$ORG" -f slug="$slug") || break
            else
                body=$(api graphql -f query="$(query_team_repos)" -f org="$ORG" -f slug="$slug" -f endCursor="$cursor") || break
            fi
            jq -c --arg slug "$slug" --argjson size "$size" '
                .data.organization.team.repositories.edges[]
                | {repo: .node.nameWithOwner, team: $slug, size: $size, permission: .permission}
            ' <<<"$body" >>"$WORK/team-edges.jsonl"
            has_next=$(jq -r '.data.organization.team.repositories.pageInfo.hasNextPage' <<<"$body")
            cursor=$(jq -r '.data.organization.team.repositories.pageInfo.endCursor' <<<"$body")
        done
    done <"$WORK/team-decisions.tsv"

    # Smallest remaining team holding ADMIN or MAINTAIN wins; ties break on
    # slug so the result is deterministic across runs.
    #
    # Except when a repo has many candidate teams, where "smallest" is
    # actively wrong: a widely shared repo picks up whichever team happens to
    # own fewest repos overall, which is the least likely owner rather than
    # the most. The WooCommerce monorepo has 19 candidates and this rule chose
    # a one-repo payments team. Above the threshold the audit reports the repo
    # as shared and names the candidates instead of guessing, which is the
    # same refusal it makes everywhere else it cannot see clearly.
    jq -s --argjson max_candidates "$MAX_OWNER_CANDIDATES" '
        map(select(.permission == "ADMIN" or .permission == "MAINTAIN"))
        | group_by(.repo)
        | map({
            key: .[0].repo,
            value: (sort_by(.size, .team) as $ranked
              | (map(.team) | unique) as $candidates
              | if ($candidates | length) > $max_candidates then
                  {team: null, permission: null, candidates: $candidates, source: "ambiguous"}
                else
                  {team: $ranked[0].team, permission: $ranked[0].permission,
                   candidates: $candidates, source: "team-index"}
                end)
          })
        | from_entries
    ' "$WORK/team-edges.jsonl" >"$WORK/teams.json" 2>/dev/null || printf '{}' >"$WORK/teams.json"

    # Overrides win over everything the heuristic decided.
    if [[ -n $TEAM_OVERRIDES && -f $TEAM_OVERRIDES ]]; then
        jq -R -s --slurpfile base <(cat "$WORK/teams.json") '
            split("\n")
            | map(select(length > 0 and (startswith("#") | not)))
            | map(split("\t"))
            | map(select(length >= 2))
            | map({key: .[0], value: {team: .[1], permission: null, candidates: [.[1]], source: "override"}})
            | from_entries
            | ($base[0] // {}) + .
        ' "$TEAM_OVERRIDES" >"$WORK/teams.override.json" 2>/dev/null &&
            mv "$WORK/teams.override.json" "$WORK/teams.json"
    fi
}

# --- phase 3: activity --------------------------------------------------------

phase_activity() {
    printf '{}' >"$WORK/activity.json"
    local q body cursor="" has_next=true
    if [[ -n $ORG ]]; then
        q="org:$ORG is:pr is:open author:app/dependabot"
    else
        q="is:pr is:open author:app/dependabot"
        local r
        for r in "${REPOS[@]}"; do q="$q repo:$r"; done
    fi

    : >"$WORK/prs.jsonl"
    while [[ $has_next == true ]]; do
        if [[ -z $cursor ]]; then
            body=$(api graphql -f query="$(query_dependabot_prs)" -f q="$q") || break
        else
            body=$(api graphql -f query="$(query_dependabot_prs)" -f q="$q" -f endCursor="$cursor") || break
        fi
        jq -r '.data.search.nodes[]? | select(.repository != null) | .repository.nameWithOwner' \
            <<<"$body" >>"$WORK/prs.jsonl"
        has_next=$(jq -r '.data.search.pageInfo.hasNextPage' <<<"$body")
        cursor=$(jq -r '.data.search.pageInfo.endCursor' <<<"$body")
    done

    jq -R -s 'split("\n") | map(select(length > 0)) | group_by(.) | map({key: .[0], value: length}) | from_entries' \
        "$WORK/prs.jsonl" >"$WORK/activity.json" 2>/dev/null || printf '{}' >"$WORK/activity.json"
}

# --- phase 4: classic branch protection, per repo -----------------------------
#
# Only reached for repos the bulk sweep leaves undecided. Follows preflight's
# chain exactly (branches/{b} -> its .protection summary, or .protected and
# branches/{b}/protection when there is none -> named checks), not
# bootstrap's, so the audit's verdict can never contradict the job it exists
# to predict.

# The teams of the committers on stdin, one "login<TAB>commits" per line,
# as a GraphQL document. userLogins narrows to teams holding every login
# given, so each committer gets an alias of its own.
query_committer_teams() {
    local org=$1 i=0 login="" count=""
    printf 'query CommitterTeams {\n'
    while IFS=$'\t' read -r login count; do
        [[ -n $login ]] || continue
        printf '  u_%d: organization(login: %s) { teams(first: 100, userLogins: [%s]) { nodes { slug members { totalCount } } } }\n' \
            "$i" "$(gql_str "$org")" "$(gql_str "$login")"
        i=$((i + 1))
    done
    printf '}\n'
}

# An owner for repository $1 when the team index named none, as a JSON
# object, or nothing. Tried in order, each labelled in .source:
#   grant       a team with admin or maintain on the repo (--repo mode only;
#               an org run already read every grant from the team index)
#   codeowners  the team owning * in CODEOWNERS (the last * rule, as GitHub
#               reads it), or else the team owning the most rules
#   committers  the small team whose members wrote most of the last 30
#               commits, a guess rather than a grant
# A CODEOWNERS team the org does not have is listed in codeowners_missing
# whatever the outcome, since it silently drops review requests.
owner_fallback() {
    # Every local starts set. Bash 4 and later treat a bare `local x` as
    # unbound under set -u, though the bash 3.2 that macOS ships does not.
    local repo=$1 out="" text="" path="" pick="" missing="[]" exists="[]" ref="" slug="" org=""
    if [[ -z $ORG ]] && out=$(api_rest "repos/$repo/teams?per_page=100"); then
        pick=$(jq -c --arg ex " $EXCLUDE_TEAMS " '
            [.[] | select(.permission == "admin" or .permission == "maintain")
                 | select(.slug as $s | $ex | contains(" " + $s + " ") | not)]
            | sort_by((if .permission == "admin" then 0 else 1 end), .slug)
            | select(length > 0)
            | {team: .[0].slug, permission: (.[0].permission | ascii_upcase),
               candidates: map(.slug), source: "grant"}' <<<"$out" 2>/dev/null)
        if [[ -n $pick ]]; then
            printf '%s\n' "$pick"
            return 0
        fi
    fi

    # GitHub reads the first of these that exists.
    for path in .github/CODEOWNERS CODEOWNERS docs/CODEOWNERS; do
        if out=$(api_rest "repos/$repo/contents/$path"); then
            text=$(jq -r '.content | gsub("\\s"; "") | @base64d' <<<"$out" 2>/dev/null) || text=""
            break
        fi
    done

    if [[ -n $text ]]; then
        local rules=""
        # One {pattern, teams} per rule, comments dropped, teams as org/slug.
        # A team becomes part of an API path, so only GitHub's own name
        # characters pass: gh api expands {owner} and {repo} in a path, and
        # ../ would leave the teams endpoint.
        rules=$(jq -Rsc '
            split("\n")
            | map(sub("(^|\\s)#.*$"; "") | [splits("\\s+")] | map(select(length > 0)))
            | map(select(length > 1)
                  | {pattern: .[0],
                     teams: (.[1:] | map(select(test("^@[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$"))
                                         | select(test("/\\.\\.?$") | not)
                                         | ltrimstr("@")))})' <<<"$text")
        while read -r ref; do
            [[ -n $ref ]] || continue
            org=${ref%%/*}
            slug=${ref#*/}
            if api_rest "orgs/$org/teams/$slug" >/dev/null; then
                exists=$(jq -c --arg t "$ref" '. + [$t]' <<<"$exists")
            elif api_err_matches 'HTTP 404'; then
                missing=$(jq -c --arg t "$ref" '. + [$t]' <<<"$missing")
            fi
        done < <(jq -r '[.[].teams[]] | unique | .[]' <<<"$rules")

        pick=$(jq -c --argjson ok "$exists" --argjson missing "$missing" --arg path "$path" '
            map(.teams |= map(select(. as $t | $ok | index($t))))
            | (map(select(.pattern == "*" and (.teams | length) > 0)) | last | .teams[0]) as $star
            | ([.[].teams[]] | group_by(.) | map({t: .[0], n: length}) | sort_by(-.n, .t)) as $ranked
            | ($star // $ranked[0].t) as $team
            | select($team != null)
            | {team: ($team | sub("^[^/]+/"; "")), permission: null,
               candidates: ($ranked | map(.t | sub("^[^/]+/"; ""))),
               source: "codeowners", codeowners_path: $path,
               codeowners_missing: ($missing | map(sub("^[^/]+/"; "")))}' <<<"$rules" 2>/dev/null)
        if [[ -n $pick ]]; then
            printf '%s\n' "$pick"
            return 0
        fi
    fi

    local committers="" doc=""
    if out=$(api_rest "repos/$repo/commits?per_page=30") &&
        committers=$(jq -r '
            [.[] | .author | select(. != null and .type == "User" and (.login | endswith("[bot]") | not)) | .login]
            | reduce .[] as $l ([]; if any(.[0] == $l) then map(if .[0] == $l then [.[0], .[1] + 1] else . end) else . + [[$l, 1]] end)
            | .[] | @tsv' <<<"$out" 2>/dev/null) &&
        [[ -n $committers ]]; then
        doc=$(query_committer_teams "${repo%%/*}" <<<"$committers")
        if out=$(api graphql -f query="$doc"); then
            pick=$(jq -c --arg counts "$committers" --arg ex " $EXCLUDE_TEAMS " --argjson max "$COMMITTER_TEAM_MAX_MEMBERS" '
                ($counts | split("\n") | map(select(length > 0) | split("\t") | .[1] | tonumber)) as $c
                | [range(0; $c | length) as $i
                   | (.data["u_\($i)"].teams.nodes // [])[]
                   | select(.members.totalCount <= $max)
                   | select(.slug as $s | $ex | contains(" " + $s + " ") | not)
                   | {slug, size: .members.totalCount, n: $c[$i]}]
                | group_by(.slug)
                | map({slug: .[0].slug, size: .[0].size, score: (map(.n) | add)})
                | sort_by(-.score, .size, .slug)
                | select(length > 0)
                | {team: .[0].slug, permission: null, candidates: (.[0:3] | map(.slug)),
                   source: "committers"}' <<<"$out" 2>/dev/null)
        fi
    fi

    if [[ -n $pick ]]; then
        jq -c --argjson missing "$missing" '. + {codeowners_missing: ($missing | map(sub("^[^/]+/"; "")))}' <<<"$pick"
    elif [[ $missing != "[]" ]]; then
        jq -cn --argjson missing "$missing" '{team: null, source: "unmapped", candidates: [],
                                              codeowners_missing: ($missing | map(sub("^[^/]+/"; "")))}'
    fi
}

probe_repo() {
    local repo=$1 node branch enc out summary
    local checks_status="" checks_detail="" config_status="" config_detail="" manifest_count=""
    local token_status="" token_detail=""
    local sec_status="" sec_detail="" graph="" owner="" prs="" runs=""

    node=$(jq -c --arg r "$repo" 'select(.nameWithOwner == $r)' "$AUDIT_WORK/nodes.jsonl" | head -1)
    if [[ -z $node ]]; then
        jq -cn --arg r "$repo" '{repo: $r}'
        return 0
    fi
    branch=$(jq -r '.defaultBranchRef.name // empty' <<<"$node")

    # --- required status checks, classic fallback -----------------------------
    #
    # Only for repos the bulk sweep could not answer. Follows preflight's chain
    # so the audit can never contradict the job it exists to predict.
    if [[ $(jq -r 'if ((.defaultBranchRef.rules.nodes // []) | map(select(.type == "REQUIRED_STATUS_CHECKS")) | length) == 0
                      and (.defaultBranchRef.branchProtectionRule // null) == null
                      and .defaultBranchRef != null
                   then "yes" else "no" end' <<<"$node") == yes ]]; then
        if [[ -z $branch ]]; then
            checks_status=unknown
            checks_detail="no default branch"
        else
            # Branch names may contain URL-significant characters ('#' starts a
            # fragment); encode exactly as preflight does.
            enc=$(printf '%s' "$branch" | jq -sRr '@uri')
            if ! out=$(api_rest "repos/$repo/branches/$enc"); then
                checks_status=unknown
                checks_detail="cannot read branch '$branch': $(api_err)"
            elif [[ $(jq -r 'if (.protection.enabled | type) == "boolean" then .protection.enabled else .protected end' <<<"$out" 2>/dev/null) != true ]]; then
                # .protected is also true for a ruleset alone; the
                # .protection summary is classic protection only.
                checks_status=fail
                checks_detail="default branch '$branch' has no classic branch protection and no ruleset checks"
            elif summary=$(jq -e '.protection | select(.enabled == true)' <<<"$out" 2>/dev/null); then
                # Classic protection's checks, readable without admin.
                out=$summary
                if [[ $(jq -r '.required_status_checks | if ((.contexts // []) + (.checks // []) | length) > 0 then "set" else "none" end' <<<"$out" 2>/dev/null) == set ]]; then
                    checks_status=pass
                    checks_detail="classic branch protection requires status checks on '$branch'"
                else
                    checks_status=fail
                    checks_detail="branch '$branch' is protected but requires no status checks"
                fi
            elif ! out=$(api_rest "repos/$repo/branches/$enc/protection"); then
                # Admin-only endpoint. Preflight warns and continues here; so do we.
                checks_status=unknown
                checks_detail="branch '$branch' is protected but its protection details need an admin token"
            elif [[ $(jq -r '.required_status_checks | if ((.contexts // []) + (.checks // []) | length) > 0 then "set" else "none" end' <<<"$out" 2>/dev/null) == set ]]; then
                checks_status=pass
                checks_detail="classic branch protection requires status checks on '$branch'"
            else
                checks_status=fail
                checks_detail="branch '$branch' is protected but requires no status checks"
            fi
        fi
    fi

    # --- does this repo actually need a dependabot.yml? -----------------------
    #
    # Exclusions match docs/directory-mapping.md: the hard list that is never
    # mapped, and the soft list that is skipped with a warning. A repo whose
    # only nested manifests are fixtures or build output needs no mapping, so
    # counting them would fail a repo that is fine.
    #
    # Security updates do not require a config when every manifest sits at
    # Dependabot's default path. A config is needed when one does not, which is
    # the failure mode docs/directory-mapping.md exists for: the repo passes
    # preflight, its security PRs ship without lockfile updates, CI stays red
    # and auto-merge never fires. So the question is not "is there a config"
    # but "is there a manifest the defaults would miss".
    # Runs for any repo without a config, not just ones with a root manifest.
    # Keying it on the root tree missed repos whose manifests live only in
    # subdirectories: they read as having no dependencies at all and dropped out
    # of the rollout silently, which is the exact shape of failure this audit
    # exists to surface.
    if [[ $(jq -r 'if .depYml == null and .depYaml == null then "yes" else "no" end' <<<"$node") == yes ]]; then
        if [[ -z $branch ]]; then
            config_status=unknown
            config_detail="no default branch"
        elif ! out=$(api_rest "repos/$repo/git/trees/$branch?recursive=1"); then
            config_status=unknown
            config_detail="cannot read the file tree: $(api_err)"
        elif [[ $(jq -r '.truncated' <<<"$out" 2>/dev/null) == true ]]; then
            # Never decide on a truncated list. A silently incomplete file list
            # is exactly the failure this check exists to catch.
            config_status=unknown
            config_detail="the file tree is truncated; run bin/dependabot-directories to map this repo"
        else
            local manifests nested
            manifests=$(jq -r --arg re "$MANIFEST_RE" '
                [.tree[]
                 | select(.type == "blob")
                 | select(.path | test("(^|/)(" + $re + ")$"))
                 | select(.path | test("(^|/)(node_modules|vendor|bower_components|\\.git)/") | not)
                 | select(.path | test("(^|/)(fixtures|__fixtures__|testdata|examples|example|dist|build|\\.next|coverage)/") | not)
                 | .path]
                | length' <<<"$out" 2>/dev/null)
            nested=$(jq -r --arg re "$MANIFEST_RE" '
                [.tree[]
                 | select(.type == "blob")
                 | select(.path | test("/(" + $re + ")$"))
                 | select(.path | test("(^|/)(node_modules|vendor|bower_components|\\.git)/") | not)
                 | select(.path | test("(^|/)(fixtures|__fixtures__|testdata|examples|example|dist|build|\\.next|coverage)/") | not)
                 | .path]
                | .[0:3] | join(", ")' <<<"$out" 2>/dev/null)
            manifest_count=${manifests:-0}
            if [[ ${manifests:-0} -eq 0 ]]; then
                config_status=na
                config_detail="no dependency manifest Dependabot reads anywhere in the repository"
            elif [[ -n $nested ]]; then
                config_status=fail
                config_detail="manifests outside the root need explicit directory mappings (e.g. $nested); run bin/dependabot-directories for npm and Composer, and add the others to dependabot.yml by hand"
            else
                config_status=pass
                config_detail="no config needed; every manifest is at the root, which Dependabot covers by default"
            fi
        fi
    fi

    # --- who owns it, when no team index named anyone? -----------------------
    if ! jq -e --arg r "$repo" 'has($r)' "$WORK/teams.json" >/dev/null 2>&1; then
        owner=$(owner_fallback "$repo")
    fi

    # --- open Dependabot PRs that fail their checks ---------------------------
    #
    # Only for a repo the activity search found open Dependabot PRs on. Each
    # PR keeps the checks failing on its head commit and the open alerts it
    # would fix: the ones Dependabot linked to it, and the ones on a package
    # its title or body says it updates. A grouped version update fixes
    # alerts without being linked to them. Which failing checks are required
    # is decided in assemble, where the required contexts are known.
    if [[ $(jq -r --arg r "$repo" '.[$r] // 0' "$WORK/activity.json" 2>/dev/null) != 0 ]]; then
        if out=$(api graphql -f query="$(query_dependabot_failures)" \
                -f q="repo:$repo is:pr is:open author:app/dependabot" \
                -f owner="${repo%%/*}" -f name="${repo#*/}") &&
            prs=$(jq -c '
                def updated_packages:
                    [ (.title | capture("[Bb]ump (?<p>.+?)( from | in |$)")? | .p
                         | select(startswith("the ") | not) | splits(", | and ")),
                      (.body // "" | scan("Bumps \\[([^\\]]+)\\]") | .[0]),
                      (.body // "" | scan("Updates `([^`]+)`") | .[0]) ]
                    | map(select(length > 0)) | unique;
                (.data.repository.vulnerabilityAlerts) as $va
                | {status: "ok",
                   complete: ((.data.search.issueCount <= (.data.search.nodes | length))
                              and ($va.totalCount <= ($va.nodes | length))),
                   prs: [.data.search.nodes[]
                         | select(.number != null)
                         | . as $pr
                         | updated_packages as $pkgs
                         | {number, title, url,
                            failing: ([.commits.nodes[0].commit.statusCheckRollup.contexts.nodes // [] | .[]
                                       | select((.conclusion // .state // "")
                                                | IN("FAILURE", "ERROR", "TIMED_OUT", "CANCELLED", "STARTUP_FAILURE", "ACTION_REQUIRED"))
                                       | .name // .context] | unique),
                            alerts: ([$va.nodes[]
                                      | select(.dependabotUpdate.pullRequest.number == $pr.number
                                               or (.securityVulnerability.package.name as $n | $pkgs | index($n)))
                                      | {ghsa: .securityVulnerability.advisory.ghsaId,
                                         severity: .securityVulnerability.severity,
                                         package: .securityVulnerability.package.name}]
                                     | unique_by(.ghsa, .package))}
                         | select((.failing | length) > 0)]}' <<<"$out" 2>/dev/null) &&
            [[ -n $prs ]]; then
            :
        else
            prs='{"status":"unknown"}'
        fi
    fi

    # --- did Dependabot's own update runs fail? -------------------------------
    #
    # Dependabot runs each update job as an Actions run with event dynamic
    # and path dynamic/dependabot/dependabot-updates. A job that fails opens
    # no PR, so an ecosystem whose registry the runner cannot reach gets
    # alerts and never a fix. adflow's Docker and Go jobs on github.a8c.com
    # failed that way. Runs are grouped by ecosystem and directory, the run
    # name without its " - Update #N" suffix or the " for <packages>" a
    # security update adds, over the last UPDATE_RUN_DAYS days.
    if out=$(api_rest "repos/$repo/actions/runs?event=dynamic&per_page=100"); then
        runs=$(jq -c --argjson days "$UPDATE_RUN_DAYS" '
            (now - $days * 86400) as $since
            # The page holds every dynamic run, so it is complete only when it
            # is short or reaches back past the window.
            | ((.workflow_runs | length) < 100
               or (.workflow_runs | last | .created_at | fromdateiso8601) < $since) as $complete
            | [.workflow_runs[]
               | select(.path == "dynamic/dependabot/dependabot-updates")
               | select((.created_at | fromdateiso8601) >= $since)
               | . + {job: (.name | sub(" - Update #[0-9]+$"; "") | sub(" for .*$"; ""))}]
            | {status: "ok", days: $days,
               complete: $complete,
               failed: (group_by(.job)
                        | map(sort_by(.created_at) | reverse
                              | {job: .[0].job,
                                 failures: (map(select(.conclusion == "failure")) | length),
                                 latest_conclusion: .[0].conclusion,
                                 latest_run: .[0].html_url})
                        | map(select(.failures > 0))
                        | sort_by(.job))}' <<<"$out" 2>/dev/null) || runs=""
    fi
    [[ -n $runs ]] || runs='{"status":"unknown"}'

    # --- does the dependency graph see the lockfiles? -------------------------
    #
    # Only asked when the root holds a lockfile of an ecosystem the workflow
    # does not cover (see LOCKFILE_RE), so most repos cost nothing here.
    if jq -e --arg re "$LOCKFILE_RE" '(.root.entries // []) | any(.type == "blob" and (.name | test("^(" + $re + ")$")))' >/dev/null 2>&1 <<<"$node"; then
        if out=$(api graphql -H 'Accept: application/vnd.github.hawkgirl-preview+json' \
                -f query="$(query_dependency_graph)" -f owner="${repo%%/*}" -f name="${repo#*/}") &&
            graph=$(jq -c '.data.repository.dependencyGraphManifests
                           | select(type == "object")
                           | {status: "ok", manifests: [.nodes[].filename],
                              complete: (.totalCount <= (.nodes | length))}' <<<"$out" 2>/dev/null) &&
            [[ -n $graph ]]; then
            :
        else
            graph='{"status":"unknown"}'
        fi
    fi

    # --- will Dependabot open security PRs at all? -----------------------------
    #
    # Security updates are what open a security PR. Turning alerts on does
    # not turn them on, and with them off the workflow never has a PR to
    # evaluate. The endpoint answers an admin token only: on github.a8c.com
    # a token with push gets a 404 on every repo, including ones where the
    # setting is on, so any error is unknown, never fail.
    if ! out=$(api_rest "repos/$repo/automated-security-fixes"); then
        sec_status=unknown
        sec_detail="cannot read the security updates setting; it needs an admin token, and without one a 404 does not mean off"
    else
        case $(jq -r 'if .enabled != true then "off" elif .paused == true then "paused" else "on" end' <<<"$out" 2>/dev/null) in
            on)
                sec_status=pass
                sec_detail="Dependabot security updates are enabled"
                ;;
            paused)
                sec_status=fail
                sec_detail="Dependabot security updates are paused, so no security PR opens (Settings > Advanced Security)"
                ;;
            off)
                sec_status=fail
                sec_detail="Dependabot security updates are disabled, so no security PR opens (Settings > Advanced Security)"
                ;;
            *)
                sec_status=unknown
                sec_detail="cannot parse the security updates setting"
                ;;
        esac
    fi

    # --- is an alerts credential actually wired up? ---------------------------
    #
    # A repo whose workflow cannot read the Dependabot alerts API loses every
    # indirect-dependency security PR. A caller passes either a GitHub App
    # (app-client-id and app-private-key) or a token, both as Actions secrets.
    # Secret *values* are never readable; names are, which is enough to tell
    # "wired" from "not wired". With neither, the workflow uses GITHUB_TOKEN,
    # which reads alerts only on github.com, and only when the caller grants
    # vulnerability-alerts: read in both of its permissions blocks.
    local want_secret caller_text app_id="" app_key="" result grant
    local id_result key_result id_status key_status
    caller_text=$(jq -r '.caller.text // empty' <<<"$node" 2>/dev/null)
    if [[ -n $caller_text ]]; then
        want_secret=$(caller_secret token <<<"$caller_text")
        app_id=$(caller_secret app-client-id <<<"$caller_text")
        app_key=$(caller_secret app-private-key <<<"$caller_text")
    fi
    [[ $app_id == "?" ]] && app_id=""
    [[ $app_key == "?" ]] && app_key=""

    if [[ -z $caller_text ]]; then
        # Not adopted yet. On github.com the README caller grants
        # vulnerability-alerts: read. Elsewhere the GHES README caller passes
        # the App, and the token caller passes the configured token.
        no_caller_alerts_status "$repo"
    elif [[ -n $app_id && -n $app_key ]]; then
        # The workflow mints from the App ahead of any token, so the token
        # does not matter here.
        want_secret="$app_id,$app_key"
        actions_secret_status "$repo" "$app_id"; id_result=$SECRET_RESULT
        actions_secret_status "$repo" "$app_key"; key_result=$SECRET_RESULT
        id_status=${id_result%%$'\t'*}
        key_status=${key_result%%$'\t'*}
        if [[ $id_status == fail ]]; then
            token_status=fail
            token_detail="${id_result#*$'\t'}; the App token cannot be minted"
        elif [[ $key_status == fail ]]; then
            token_status=fail
            token_detail="${key_result#*$'\t'}; the App token cannot be minted"
        elif [[ $id_status == unknown ]]; then
            token_status=unknown
            token_detail=${id_result#*$'\t'}
        elif [[ $key_status == unknown ]]; then
            token_status=unknown
            token_detail=${key_result#*$'\t'}
        else
            token_status=pass
            token_detail="GitHub App secrets '$app_id' and '$app_key' reach this repository"
        fi
    elif [[ -n $app_id || -n $app_key ]]; then
        # One App secret alone mints nothing, and the workflow falls back to
        # the token. Passing half an App is a mistake worth naming.
        want_secret="$app_id$app_key"
        token_status=fail
        if [[ -n $app_id ]]; then
            token_detail="the caller passes app-client-id but not app-private-key, so the workflow cannot mint the App token"
        else
            token_detail="the caller passes app-private-key but not app-client-id, so the workflow cannot mint the App token"
        fi
    elif [[ $want_secret == "?" ]]; then
        token_status=unknown
        token_detail="cannot find the job that calls the workflow in the caller, so cannot tell which secret it passes"
    elif [[ -z $want_secret && $HOST == github.com ]]; then
        grant=$(caller_grants_alerts <<<"$caller_text")
        case $grant in
            grants)
                token_status=pass
                token_detail="the caller grants vulnerability-alerts: read, so GITHUB_TOKEN reads the Dependabot alerts" ;;
            workflow)
                token_status=fail
                token_detail="the caller grants vulnerability-alerts: read at workflow level, but the calling job's own permissions block leaves it out, so GITHUB_TOKEN cannot read the Dependabot alerts API; add it to the job's block" ;;
            none)
                token_status=fail
                token_detail="the caller passes no GitHub App or token secret and does not grant vulnerability-alerts: read, so GITHUB_TOKEN cannot read the Dependabot alerts API; add vulnerability-alerts: read to both permissions blocks" ;;
            *)
                token_status=unknown
                token_detail="cannot find the job that calls the workflow in the caller, so cannot tell whether it grants vulnerability-alerts: read" ;;
        esac
    elif [[ -z $want_secret ]]; then
        token_status=fail
        token_detail="the caller passes no GitHub App or token secret, so the workflow falls back to GITHUB_TOKEN, which cannot read the Dependabot alerts API on $HOST"
    else
        actions_secret_status "$repo" "$want_secret"; result=$SECRET_RESULT
        token_status=${result%%$'\t'*}
        token_detail=${result#*$'\t'}
        if [[ $token_status == fail && $HOST != github.com ]]; then
            token_detail="$token_detail; GITHUB_TOKEN cannot read the Dependabot alerts API on $HOST, so every indirect-dependency security PR will fail"
        fi
    fi

    # A missing secret reaches the workflow empty, and half an App mints
    # nothing, so either way it falls back to GITHUB_TOKEN. On github.com that
    # still reads alerts when the caller grants vulnerability-alerts: read.
    if [[ -n $caller_text && $token_status == fail && $HOST == github.com && -n $want_secret ]]; then
        if [[ $(caller_grants_alerts <<<"$caller_text") == grants ]]; then
            token_status=pass
            token_detail="$token_detail, but the caller grants vulnerability-alerts: read, so the workflow falls back to GITHUB_TOKEN, which reads the Dependabot alerts"
        else
            token_detail="$token_detail; the workflow falls back to GITHUB_TOKEN, which reads alerts only if the calling job is granted vulnerability-alerts: read"
        fi
    fi

    jq -cn --arg r "$repo" \
        --arg ts "$token_status" --arg td "$token_detail" --arg tn "$want_secret" \
        --arg cs "$checks_status" --arg cd "$checks_detail" \
        --arg gs "$config_status" --arg gd "$config_detail" --arg mc "$manifest_count" \
        --arg ss "$sec_status" --arg sd "$sec_detail" --arg graph "$graph" --arg owner "$owner" --arg prs "$prs" \
        --arg runs "$runs" \
        '{repo: $r}
         + (if $cs == "" then {} else {required_checks: {status: $cs, detail: $cd, source: "rest"}} end)
         + (if $gs == "" then {} else
              {dependabot_config: {status: $gs, detail: $gd, source: "rest",
                                   manifest_count: (if $mc == "" then null else ($mc | tonumber) end)}}
            end)
         + (if $ts == "" then {} else
              {alerts_token: {status: $ts, detail: $td, source: "rest", secret: $tn}}
            end)
         + (if $ss == "" then {} else {security_updates: {status: $ss, detail: $sd, source: "rest"}} end)
         + (if $graph == "" then {} else {dependency_graph: ($graph | fromjson)} end)
         + (if $owner == "" then {} else {owner: ($owner | fromjson)} end)
         + (if $prs == "" then {} else {dependabot_prs: ($prs | fromjson)} end)
         + (if $runs == "" then {} else {update_runs: ($runs | fromjson)} end)'
}

phase_narrow() {
    : >"$WORK/narrow.jsonl"

    # Undecided means: no ruleset status-check rule, and no classic rule
    # visible in the bulk sweep. Everything else was already answered for free.
    # Every in-scope repo is probed, because the alerts-token check applies to
    # all of them. The probe decides which of its three REST questions a given
    # repo actually needs, so one the bulk sweep already answered stays cheap.
    #
    # The scope matches the in_scope rule in assemble, so a repo brought in by
    # --include-archived or --include-forks is probed like any other.
    #
    # A repo the host reported as not found is left out. Every REST call for it
    # can only 404, each one spends the quota the brake guards, and its verdict
    # is unknown whatever the probe says.
    jq -r --argjson ia "$INCLUDE_ARCHIVED" --argjson ifk "$INCLUDE_FORKS" --argjson iaf "$INCLUDE_ADVISORY_FORKS" '
        select(.sweep_not_found != true)
        | select(.isDisabled != true)
        | select($ia or .isArchived != true)
        | select($ifk or .isFork != true)
        | select($iaf or (.nameWithOwner | test("-ghsa-[0-9a-z]{4}-[0-9a-z]{4}-[0-9a-z]{4}$") | not))
        | .nameWithOwner
    ' "$WORK/nodes.jsonl" | sort -u >"$WORK/todo"

    local count
    count=$(wc -l <"$WORK/todo" | tr -d ' ')
    [[ $count -gt 0 ]] || return 0

    mkdir -p "$WORK/probes"
    # The worker is a fresh process that only receives --probe-repo, so every
    # setting its REST calls depend on has to travel by environment.
    export AUDIT_WORK="$WORK"
    export AUDIT_CACHE_TTL="$CACHE_TTL"
    export AUDIT_NO_CACHE="$NO_CACHE"
    export AUDIT_RATE_FLOOR="$RATE_FLOOR"
    export AUDIT_ALERTS_TOKEN_SECRET="$ALERTS_TOKEN_SECRET"
    export AUDIT_ORG="$ORG"
    export AUDIT_EXCLUDE_TEAMS="$EXCLUDE_TEAMS"

    if [[ $JOBS -le 1 ]]; then
        local r
        while read -r r; do
            braked && break
            probe_repo "$r" >>"$WORK/narrow.jsonl"
        done <"$WORK/todo"
    else
        # Each worker writes its own file rather than stdout: a record can
        # exceed PIPE_BUF, and interleaved stdout writes are not atomic.
        # The parent concatenates in sorted order, so --jobs never changes
        # the output bytes.
        # A worker that fails leaves no record. The summary counts those as
        # unprobed and the run fails, so its stderr is kept for diagnosis.
        xargs -P "$JOBS" -n 1 "$SELF" --probe-repo <"$WORK/todo" >/dev/null 2>>"$WORK/probe-errors.log" || true
        cat "$WORK"/probes/*.json 2>/dev/null >>"$WORK/narrow.jsonl" || true
    fi
}

# --- assembly -----------------------------------------------------------------

assemble() {
    local expect_ref=$ASSEMBLE_EXPECT_REF
    jq -c -n \
        --slurpfile nodes "$WORK/nodes.jsonl" \
        --slurpfile narrow "$WORK/narrow.jsonl" \
        --slurpfile errs "$WORK/errors.jsonl" \
        --slurpfile teams_in "$WORK/teams.json" \
        --slurpfile activity_in "$WORK/activity.json" \
        --arg merge_method "$MERGE_METHOD" \
        --arg planned_mode "$MERGE_MODE" \
        --arg manifest_re "$MANIFEST_RE" \
        --arg lockfile_re "$LOCKFILE_RE" \
        --arg ft "$FAST_TRACK_LABEL" \
        --arg pend "$PENDING_LABEL" \
        --arg sirt "$REVIEW_LABEL" \
        --arg expect_ref "$expect_ref" \
        --argjson include_archived "$INCLUDE_ARCHIVED" \
        --argjson include_forks "$INCLUDE_FORKS" \
        --argjson include_advisory_forks "$INCLUDE_ADVISORY_FORKS" \
        --arg audited_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        --arg host "$HOST" \
        '
        # Read from files rather than passed as arguments: on a large org
        # either one outgrows the 128 KB Linux allows a single argument.
        $teams_in[0] as $teams
        | $activity_in[0] as $activity
        | def narrow_for($repo): ($narrow | map(select(.repo == $repo)) | first);
        def err_fields($repo): ($errs | map(select(.repo == $repo) | .field) | unique);

        def has_label($set; $want):
            (($set.nodes // []) | map(.name | ascii_downcase) | index($want | ascii_downcase)) != null;

        def label_entry($set; $want):
            (($set.nodes // []) | map(select((.name | ascii_downcase) == ($want | ascii_downcase))) | first);

        # Merge method the repo must allow. An adopted caller says which one
        # the workflow will use; --merge-method plans the rest.
        def merge_allowed($n; $method):
            if   $method == "squash" then $n.squashMergeAllowed
            elif $method == "merge"  then $n.mergeCommitAllowed
            else $n.rebaseMergeAllowed end;

        def manifests($n):
            (($n.root.entries // []) | map(select(.type == "blob") | .name));

        # Root lockfiles of ecosystems the workflow does not cover, each with
        # whether the dependency graph lists it: true, false, or null when
        # the graph could not be read in full.
        def unsupported($n; $nr):
            [manifests($n)[]
             | select(test("^(" + $lockfile_re + ")$"))
             | . as $f
             | {ecosystem: (if $f == "uv.lock" then "uv"
                            elif $f == "poetry.lock" then "poetry"
                            elif $f == "Gemfile.lock" then "bundler"
                            elif $f == "go.sum" then "gomod"
                            else "pip" end),
                lockfile: $f,
                in_dependency_graph: (
                  if ($nr.dependency_graph.status // "") != "ok" then null
                  elif ($nr.dependency_graph.manifests | index($f)) != null then true
                  elif $nr.dependency_graph.complete then false
                  else null end)}]
            | sort_by(.lockfile);

        def has_manifest($n):
            (manifests($n) | any(test("^(" + $manifest_re + ")$")));

        # Caller workflow. Refuse to reason about a shape we cannot see, and
        # name the refusal, rather than calling an unparsed file broken.
        def caller_shape($t):
            if   ($t | test("\\t"))            then "unrecognized: tab indentation"
            elif ($t | test("(^|\\n)\\s*\\S+\\s*:\\s*&\\S"))  then "unrecognized: yaml anchor"
            elif ($t | test("(^|\\n)\\s*<<\\s*:"))            then "unrecognized: merge key"
            elif (($t | [match("(^|\\n)---"; "g")] | length) > 1) then "unrecognized: multiple documents"
            else "recognized" end;

        def indent: capture("^(?<s>[ \\t]*)").s | length;

        # The job that calls this workflow, in caller text $tc with comments
        # dropped: its lines, its key indentation and the range of line
        # indices it spans. A job is a mapping, so its keys can come in any
        # order, and with: may sit above uses: as well as below it. Null
        # when no job calls the workflow.
        def calling_job($tc):
            ($tc | split("\n")) as $l
            | [range(0; $l | length) | select(($l[.] | test("^[ \\t]*$")) | not)] as $lines
            | ([$lines[] | select($l[.] | test("^[ \\t]*uses[ \\t]*:[ \\t]*\\S*dependabot-auto-merge\\.yml@"))] | first) as $u
            | if $u == null then null
              else
                ($l[$u] | indent) as $ui
                # The job key is the last line above uses: indented less
                # than its keys, and the job ends at the next such line.
                | {l: $l, lines: $lines, ui: $ui,
                   start: ([$lines[] | select(. < $u and ($l[.] | indent) < $ui)] | last // -1),
                   end: ([$lines[] | select(. > $u and ($l[.] | indent) < $ui)] | first // ($l | length))}
              end;

        # The line index of the calling job key $key, or null.
        def job_key($job; $key):
            [$job.lines[] | select(. > $job.start and . < $job.end
                                   and ($job.l[.] | indent) == $job.ui
                                   and ($job.l[.] | test("^[ \\t]*" + $key + "[ \\t]*:")))] | first;

        # True when the calling job writes with: with its value on the same
        # line, such as a one-line flow mapping. The audit does not parse
        # that, so it reports the caller as unrecognized rather than read
        # every input as its default.
        def with_inline($tc):
            calling_job($tc) as $job
            | if $job == null then false
              else job_key($job; "with") as $w
                | $w != null and ($job.l[$w] | test("^[ \\t]*with[ \\t]*:[ \\t]*\\S"))
              end;

        # The lines of the with: block in the calling job, from caller text $tc
        # with comments dropped. Inputs are read from here only, so a
        # workflow_dispatch input or any other key of the same name
        # elsewhere in the file is never taken for one.
        def with_block($tc):
            calling_job($tc) as $job
            | if $job == null then ""
              else job_key($job; "with") as $w
                | if $w == null or ($job.l[$w] | test("^[ \\t]*with[ \\t]*:[ \\t]*\\S")) then ""
                  else
                    ([$job.lines[] | select(. > $w and ($job.l[.] | indent) <= $job.ui)] | first // ($job.l | length)) as $wend
                    | $job.l[$w + 1:$wend] | join("\n")
                  end
              end;

        # The value of input $name in the with: block of caller text $tc, or
        # null. Only a value on the same line as the key counts.
        def input_value($tc; $name):
            [with_block($tc) | match("(^|\\n)[ \\t]*" + $name + "[ \\t]*:[ \\t]*([^\\n]*)"; "g")
             | .captures[1].string
             | sub("[ \\t]+$"; "") | sub("^[\"\\x27]"; "") | sub("[\"\\x27]$"; "")
             | select(length > 0)]
            | first // null;

        # The scopes a permissions key grants, as {scope: access}, from the
        # key at line index $k of lines $l, indented $ki. The shorthand
        # read-all or write-all becomes {"*": "read-all"} or {"*": "write-all"},
        # and a flow mapping on the line of the key itself is read as written.
        def perm_block($l; $k; $ki):
            ($l[$k] | capture("^[ \\t]*permissions[ \\t]*:[ \\t]*(?<v>.*)$").v | sub("[ \\t]+$"; "")) as $v
            | def pair: capture("^[ \\t]*(?<k>[a-z-]+)[ \\t]*:[ \\t]*[\"\\x27]?(?<a>[a-z-]+)") | {(.k): .a};
            if ($v | test("^[\"\\x27]?(read|write)-all")) then {"*": ($v | capture("(?<a>(read|write)-all)").a)}
            elif ($v | startswith("{")) then
              [$v | ltrimstr("{") | rtrimstr("}") | split(",")[] | pair?] | add // {}
            else
              ([range($k + 1; $l | length) | select(($l[.] | test("^[ \\t]*$")) | not)]) as $after
              | ([$after[] | select(($l[.] | indent) <= $ki)] | first // ($l | length)) as $end
              | [$after[] | select(. < $end) | $l[.] | pair?] | add // {}
            end;

        # The workflow-level and calling-job permissions blocks of the caller, from
        # caller text $tc with comments dropped. Each is null when absent.
        def caller_perms($tc):
            ($tc | split("\n")) as $l
            | ([range(0; $l | length) | select($l[.] | test("^permissions[ \\t]*:"))] | first) as $w
            | calling_job($tc) as $job
            | (if $job == null then null else job_key($job; "permissions") end) as $jk
            | {workflow: (if $w == null then null else perm_block($l; $w; 0) end),
               job: (if $jk == null then null else perm_block($l; $jk; $job.ui) end)};

        # Whether permissions block $b grants $scope at $access or more.
        def grants($b; $scope; $access):
            $b != null and (
              ($b["*"] // "") == "write-all"
              or (($b["*"] // "") == "read-all" and $access == "read")
              or ($b[$scope] // "") == $access
              or (($b[$scope] // "") == "write" and $access == "read"));

        def caller_info($n):
            ($n.caller.text // "") as $t
            | if ($n.caller == null) then {present: false}
              else
                ($t | split("\n") | map(sub("(^|\\s)#.*$"; "")) | join("\n")) as $tc
                | (caller_shape($t)
                   | if . == "recognized" and with_inline($tc) then "unrecognized: with: on one line" else . end) as $shape
                | ($t | capture("dependabot-auto-merge\\.yml@(?<ref>[0-9A-Za-z._-]+)") // {}) as $m
                | ($t | capture("dependabot-auto-merge\\.yml@[0-9A-Za-z._-]+\\s*#\\s*(?<v>[A-Za-z0-9._-]+)") // {}) as $vc
                | ($t | capture("(^|\\n)\\s*merge-method\\s*:\\s*[^a-z\\s]?(?<mm>[a-z]+)") // {}) as $mm
                # Inputs whose value matters are read from $tc, which has
                # comments dropped, so a commented-out example does not count.
                | {v: input_value($tc; "merge-mode")} as $mmode
                | {v: input_value($tc; "review-team")} as $rteam
                | {v: input_value($tc; "review-users")} as $rusers
                | ($t | test("(^|\\n)\\s*schedule\\s*:")) as $has_schedule
                # Both the workflow-level and job-level blocks must carry
                # every permission. From v1.12 the workflow has no block of
                # its own, so the jobs get exactly what the caller grants.
                | caller_perms($tc) as $perms
                | (["pull-requests", "contents", "statuses"]
                   | map(select(. as $p | (grants($perms.workflow; $p; "write") and grants($perms.job; $p; "write")) | not)
                         | "\(.): write")) as $missing_perms
                # Scopes beyond what the workflow uses. It inherits them all.
                # A leftover security-events: read from a v1.6 caller is
                # harmless, and vulnerability-alerts is judged by host below.
                | ([[$perms.workflow, $perms.job][] | select(. != null) | to_entries[]
                    | select(.value != "none")
                    | select((.key | IN("pull-requests", "contents", "statuses", "id-token", "vulnerability-alerts")) | not)
                    | select((.key == "security-events" and .value == "read") | not)
                    | if .key == "*" then .value else "\(.key): \(.value)" end]
                   | unique) as $extra_perms
                | ([$perms.workflow, $perms.job] | map(select(. != null) | has("vulnerability-alerts")) | any) as $names_alerts
                # Telemetry is sent with an OIDC token from v1.12, so it needs
                # id-token: write where the calling job gets its permissions:
                # its own block, or the workflow-level one when it has none.
                | (if $perms.job != null then $perms.job else $perms.workflow end) as $job_perms
                | {v: input_value($tc; "telemetry")} as $tel
                | {v: input_value($tc; "telemetry-url")} as $tel_url
                | ($tc | test("(^|\\n)[ \\t]*telemetry-(token|endpoint)[ \\t]*:")) as $tel_secrets
                | {
                    present: true,
                    shape: $shape,
                    ref: ($m.ref // null),
                    ref_kind: (if ($m.ref // "") | test("^[0-9a-f]{40}$") then "sha" else "tag" end),
                    version_comment: ($vc.v // null),
                    ref_is_expected: (if $expect_ref == "" then null else ($m.ref == $expect_ref) end),
                    triggers: {
                      pull_request_target: ($t | test("(^|\\n)\\s*pull_request_target\\s*:")),
                      schedule: ($t | test("(^|\\n)\\s*schedule\\s*:")),
                      has_labeled: ($t | test("types\\s*:\\s*\\[[^\\]]*labeled"))
                    },
                    # The workflow defaults to squash when the caller passes none.
                    merge_method: ($mm.mm // "squash"),
                    # Who merges a PR that clears the gates. Before the
                    # merge-mode input, a caller made a repo human-only by
                    # dropping its schedule trigger, so that still counts.
                    merge_mode: (
                      # An expression is decided at run time, so the
                      # audit cannot say which mode it picks.
                      # A caller the audit cannot parse gets no guessed mode.
                      if $shape != "recognized" then {mode: "unknown", source: "unparsed"}
                      elif ($mmode.v // "") | startswith("${{") then {mode: "unknown", source: "expression"}
                      elif ($mmode.v // "") == "human-only" then {mode: "human-only", source: "input"}
                      elif ($mmode.v // "unattended") != "unattended" then {mode: $mmode.v, source: "input", invalid: true}
                      elif ($has_schedule | not) and ($mmode.v == null) then {mode: "human-only", source: "no schedule trigger"}
                      else {mode: "unattended", source: (if $mmode.v then "input" else "default" end)} end),
                    review_team: ($rteam.v // null),
                    review_users: ($rusers.v // null),
                    permissions: {
                      complete: ($missing_perms | length == 0),
                      missing: $missing_perms,
                      extra: $extra_perms,
                      names_vulnerability_alerts: $names_alerts
                    },
                    telemetry: {
                      off: (($tel.v // "") == "false"),
                      id_token: grants($job_perms; "id-token"; "write"),
                      passes_secrets: $tel_secrets,
                      # The host events go to, from telemetry-url or its default.
                      # An expression is decided at run time, so it is null.
                      host: (($tel_url.v // "https://public-api.wordpress.com/")
                             | if startswith("${{") then null
                               elif . == "" then "public-api.wordpress.com"
                               else (capture("^https://(?<h>[^/:?#]+)").h // null) end)
                    }
                  }
              end;

        # Every host a caller lists in SECEX_EGRESS_RULES, from each place the
        # key is set. Comments are dropped first. The value may sit on the key
        # line or, as a block scalar (>-, |) or plain multi-line scalar, on
        # the more-indented lines below it. Entries split on commas and
        # whitespace, with quotes removed.
        def egress_hosts($t):
            ($t // "" | split("\n") | map(sub("(^|\\s)#.*$"; ""))) as $l
            | ($l | length) as $len
            | range(0; $len) as $i
            | ($l[$i] | capture("^(?<ind>\\s*)SECEX_EGRESS_RULES\\s*:\\s*(?<v>.*?)\\s*$")) as $m
            | (if ($m.v | test("^([|>][-+0-9]*)?$")) then
                 (first(range($i + 1; $len) as $j
                        | select(($l[$j] | test("^\\s*$") | not)
                                 and (($l[$j] | capture("^(?<s>\\s*)").s | length) <= ($m.ind | length)))
                        | $j) // $len) as $end
                 | $l[$i + 1:$end] | join(" ")
               else $m.v end)
            | gsub("[\"\\x27]"; "")
            | splits("[,\\s]+")
            | select(. != "");

        # True when an egress host entry admits $host, either exactly or
        # through a leading *. wildcard.
        def egress_allows($t; $host):
            any(egress_hosts($t);
                . as $e | $e == $host or (($e | startswith("*.")) and ($host | endswith($e[1:]))));

        def check($status; $detail; $source): {status: $status, detail: $detail, source: $source};

        def days_since($ts):
            if $ts == null then null
            else ((now - ($ts | fromdateiso8601)) / 86400 | floor) end;

        [ $nodes
          | to_entries[]
          | .value as $n
          | select($n != null)
          | ($n.nameWithOwner) as $repo
          | err_fields($repo) as $errfields
          | ($n.viewerPermission // "READ") as $perm
          | (["ADMIN","MAINTAIN","WRITE"] | index($perm)) as $write_access
          | ($write_access != null) as $trusted
          | narrow_for($repo) as $nr_early
          | unsupported($n; $nr_early) as $unsupported
          | (has_manifest($n)
             or (($unsupported | length) > 0)
             or (($nr_early.dependabot_config.manifest_count // 0) > 0)
             or (($n.openAlerts.totalCount // 0) > 0)) as $manifest
          | (($n.depYml != null) or ($n.depYaml != null)) as $any_config
          | ($manifest or $any_config) as $applicable
          | (($n.defaultBranchRef.rules.nodes // [])
              | map(select(.type == "REQUIRED_STATUS_CHECKS"))) as $rsc
          | ($rsc | map(.parameters.requiredStatusChecks // [] | .[].context)) as $rsc_ctx
          | ($n.defaultBranchRef.branchProtectionRule) as $bpr
          | narrow_for($repo) as $nr
          | caller_info($n) as $caller
          | (if $caller.present then $caller.merge_method else $merge_method end) as $method

          # GitHub creates a private repo per security advisory when a
          # temporary private fork is opened, named <repo>-ghsa-xxxx-xxxx-xxxx.
          # The API does not mark them as forks, so they survive the fork
          # filter and land in rollout waves as if they were real repos.
          | ($repo | test("-ghsa-[0-9a-z]{4}-[0-9a-z]{4}-[0-9a-z]{4}$")) as $advisory_fork

          | {
              schema_version: 1,
              audited_at: $audited_at,
              repo: $repo,
              default_branch: ($n.defaultBranchRef.name // null),
              scope: {
                in_scope: ((($include_archived or ($n.isArchived | not)))
                           and (($include_forks or ($n.isFork | not)))
                           and ($include_advisory_forks or ($advisory_fork | not))
                           and ($n.isDisabled | not)),
                advisory_fork: $advisory_fork,
                archived: $n.isArchived, fork: $n.isFork, disabled: $n.isDisabled,
                empty: $n.isEmpty, visibility: (if $n.isPrivate then "PRIVATE" else "PUBLIC" end)
              },
              access: {viewer_permission: $perm, write_access: $trusted},
              sweep_incomplete: (($n.sweep_incomplete // false) == true),
              sweep_reason: ($n.sweep_reason // null),
              owner: ($teams[$repo] // $nr.owner // {team: null, source: "unmapped", candidates: []}),
              ecosystems: {
                unsupported: $unsupported,
                npm: (manifests($n) | any(. == "package.json")),
                composer: (manifests($n) | any(. == "composer.json")),
                manifests: (manifests($n) | map(select(
                    . == "package.json" or . == "composer.json" or
                    . == "package-lock.json" or . == "yarn.lock" or
                    . == "pnpm-lock.yaml" or . == "composer.lock")))
              },
              checks: {
                auto_merge: (
                  if ($errfields | index("autoMergeAllowed")) then
                    check("unknown"; "your token cannot see the auto-merge setting"; "graphql_error")
                  elif $n.autoMergeAllowed then check("pass"; "Allow auto-merge is enabled"; "graphql")
                  else check("fail"; "Allow auto-merge is disabled (Settings > General > Pull Requests)"; "graphql")
                  end),

                required_checks: (
                  # A rule that names no check holds nothing back, so it
                  # counts as none, as it does for bootstrap.sh and preflight.
                  (if $bpr.requiresStatusChecks == true then ($bpr.requiredStatusCheckContexts // []) else [] end) as $bpr_ctx
                  | if ($rsc_ctx | length) > 0 then
                    ($rsc | first) as $r
                    | check("pass";
                        "ruleset \($r.repositoryRuleset.name // "?") requires \($rsc_ctx | length) check(s)";
                        "graphql")
                      + {contexts: ($rsc_ctx + $bpr_ctx | unique), path: "ruleset"}
                  elif ($bpr_ctx | length) > 0 then
                    check("pass"; "classic branch protection requires \($bpr_ctx | length) check(s)"; "graphql")
                      + {contexts: $bpr_ctx, path: "classic"}
                  elif ($rsc | length) > 0 or $bpr.requiresStatusChecks == true then
                    check("fail"; "required status checks are turned on for \($n.defaultBranchRef.name) but name no check, so nothing holds a merge back"; "graphql")
                      + {contexts: [], path: (if ($rsc | length) > 0 then "ruleset" else "classic" end)}
                  elif $bpr != null then
                    check("fail"; "classic branch protection on \($n.defaultBranchRef.name) does not require status checks"; "graphql")
                      + {contexts: [], path: "classic"}
                  elif ($nr.required_checks != null) then
                    check($nr.required_checks.status; $nr.required_checks.detail; "rest") + {path: "classic"}
                  elif ($n.defaultBranchRef == null) then
                    check("unknown"; "repository has no default branch"; "graphql")
                  else
                    check("unknown"; "required status checks could not be determined"; "graphql")
                  end),

                labels: (
                  [{want: $ft, set: $n.ft}, {want: $pend, set: $n.pend}, {want: $sirt, set: $n.sirt}] as $wanted
                  | ($wanted | map(select(has_label(.set; .want) | not) | .want)) as $missing
                  | if ($n.ft == null and $n.pend == null and $n.sirt == null) then
                      check("unknown"; "labels could not be read"; "graphql_error")
                    elif ($missing | length) == 0 then
                      check("pass"; "all three labels exist"; "graphql")
                    else
                      check("fail"; "missing label(s): \($missing | join(", "))"; "graphql")
                        + {missing: $missing}
                    end),

                vuln_alerts: (
                  if ($errfields | index("hasVulnerabilityAlertsEnabled")) then
                    check("unknown"; "your token cannot see the vulnerability alerts setting"; "graphql_error")
                  elif $n.hasVulnerabilityAlertsEnabled then
                    check("pass"; "Dependabot vulnerability alerts are enabled"; "graphql")
                  else
                    check("fail"; "Dependabot vulnerability alerts are disabled (Settings > Advanced Security)"; "graphql")
                  end),

                security_updates: (
                  if ($nr.security_updates == null) then
                    check("unknown"; "this repository was not probed, so the security updates setting was not read"; "rest")
                  else
                    check($nr.security_updates.status; $nr.security_updates.detail; "rest")
                  end),

                dependabot_config: (
                  if ($n.depYml != null) then
                    check("pass"; ".github/dependabot.yml present (\($n.depYml.byteSize) bytes)"; "graphql")
                  elif ($n.depYaml != null) then
                    check("fail"; ".github/dependabot.yaml present but Dependabot only reads .yml — rename it"; "graphql")
                  elif ($nr.dependabot_config != null) then
                    check($nr.dependabot_config.status; $nr.dependabot_config.detail; "rest")
                  else
                    # The probe answers this for every repo without a config,
                    # so no answer means it never ran here: the rate brake,
                    # a failed worker, or a repo outside the probe scope. Not
                    # finding a manifest in the root says nothing about the
                    # subdirectories, so this is unknown, never na.
                    check("unknown"; "this repository was not probed, so nested manifests were not looked for"; "graphql")
                  end),

                caller_workflow: (
                  $caller as $c
                  | if ($c.present | not) then
                      check("na"; "not adopted yet; this is the step the audit exists to plan"; "graphql")
                    elif ($c.shape != "recognized") then
                      check("unknown"; "caller workflow \($c.shape) — not parsed, check it by hand"; "graphql")
                    else
                      ([ (if $c.ref_kind != "sha" then "pinned to \($c.ref) rather than a commit SHA" else empty end),
                         (if ($c.triggers.pull_request_target | not) then "no pull_request_target trigger" else empty end),
                         (if $c.merge_mode.invalid then "merge-mode \($c.merge_mode.mode) is neither unattended nor human-only, so preflight fails every run" else empty end),
                         (if ($c.triggers.schedule | not) and $c.merge_mode.mode == "unattended" then "merge-mode is unattended but there is no schedule trigger, so nothing merges" else empty end),
                         (if ($c.triggers.has_labeled | not) then "types: is missing `labeled`, so fast-track cannot work" else empty end),
                         (if ($c.permissions.complete | not) then "\($c.permissions.missing | join(", ")) missing from the workflow-level or job-level permissions block" else empty end),
                         (if $host != "github.com" and $c.permissions.names_vulnerability_alerts then "names vulnerability-alerts, which \($host) does not support, so the caller will not parse; pass the GitHub App instead" else empty end)
                       ]) as $problems
                      | if ($problems | length) == 0 then
                          check("pass"; "pinned \($c.ref) \(if $c.version_comment then "(# \($c.version_comment))" else "" end)"; "graphql")
                        else
                          check("fail"; ($problems | join("; ")); "graphql")
                        end
                    end),

                alerts_token: (
                  if ($nr.alerts_token == null) then
                    check("unknown"; "the alerts credential was not checked"; "rest")
                  else
                    check($nr.alerts_token.status; $nr.alerts_token.detail; "rest")
                      + {secret: $nr.alerts_token.secret}
                  end),

                merge_method: ((
                  if (merge_allowed($n; $method) == null) then
                    check("unknown"; "your token cannot see the merge settings"; "graphql_error")
                  elif merge_allowed($n; $method) then
                    check("pass"; "the repo allows `gh pr merge --\($method)`"; "graphql")
                  else
                    check("fail"; "the repo does not allow `gh pr merge --\($method)`, so the scheduled merge will fail"; "graphql")
                  end)
                  + {method: $method}),

                # The scheduled merge pushes to the default branch as the
                # GitHub Actions app. "Restrict who can push" refuses it
                # unless that app is on the list.
                push_restrictions: (
                  if ($bpr == null) or ($bpr.restrictsPushes != true) then
                    check("pass"; "no classic branch protection rule restricts who can push"; "graphql")
                  elif ($bpr.pushAllowances.nodes // [] | any(.actor.__typename == "App" and .actor.slug == "github-actions")) then
                    check("pass"; "pushes are restricted, and the GitHub Actions app is allowed"; "graphql")
                  elif (($bpr.pushAllowances.totalCount // 0) > ($bpr.pushAllowances.nodes // [] | length)) then
                    check("unknown"; "pushes are restricted and only part of the allow list was read; check that the GitHub Actions app is on it"; "graphql")
                  else
                    check("fail"; "classic branch protection restricts who can push to \($n.defaultBranchRef.name) and the GitHub Actions app is not allowed, so GitHub will refuse the scheduled merge (Settings > Branches > Restrict who can push)"; "graphql")
                  end)
              },

              caller: $caller,

              risks: ([
                ($rsc | first | select(. != null) | select(.parameters.strictRequiredStatusChecksPolicy == true)
                  | {id: "strict_required_status_checks", severity: "high",
                     detail: "ruleset \(.repositoryRuleset.name // "?") sets strict required status checks; queued Dependabot PRs will loop on update-branch"}),
                ($rsc | first | select(. != null) | select((.parameters.requiredStatusChecks // []) | length == 0)
                  | {id: "checks_rule_enforces_nothing", severity: "medium",
                     detail: "a required-status-checks rule exists with no contexts, so it enforces nothing"}),
                ($rsc | first | select(. != null) | select(.repositoryRuleset.enforcement != null and .repositoryRuleset.enforcement != "ACTIVE")
                  | {id: "ruleset_not_active", severity: "high",
                     detail: "ruleset \(.repositoryRuleset.name // "?") is in \(.repositoryRuleset.enforcement) mode and enforces nothing"}),
                # Bypass lists need an admin token to read, so this stays a
                # risk to check by hand rather than a verdict.
                (($n.defaultBranchRef.rules.nodes // [])[]
                  | select(.type == "UPDATE")
                  | {id: "update_restricted", severity: "high",
                     detail: "ruleset \(.repositoryRuleset.name // "?") restricts updates to the default branch; the scheduled merge is refused unless GitHub Actions can bypass it"}),
                (($n.defaultBranchRef.rules.nodes // [])[]
                  | select(.type == "PULL_REQUEST")
                  | select((.parameters.requiredApprovingReviewCount // 0) > 0)
                  | {id: "approval_rule", severity: "high",
                     detail: "the default branch requires \(.parameters.requiredApprovingReviewCount) approval(s); a queued bot PR will wait indefinitely"}),
                ($bpr | select(. != null) | select((.requiredApprovingReviewCount // 0) > 0)
                  | {id: "approval_rule", severity: "high",
                     detail: "classic protection requires \(.requiredApprovingReviewCount) approval(s); a queued bot PR will wait indefinitely"}),
                (($nr.owner.codeowners_missing // []) | select(length > 0)
                  | {id: "codeowners_team_missing", severity: "medium",
                     detail: "CODEOWNERS names \(map("@\($repo | split("/")[0])/\(.)") | join(", ")), which this host does not have or you cannot see; GitHub requests no review from a team it cannot find"}),
                ($unsupported | select(length > 0)
                  | {id: "unsupported_ecosystem", severity: "medium",
                     detail: ((map("unsupported ecosystem: \(.ecosystem) (\(.lockfile)\(
                                    if .in_dependency_graph == false then ", not in the dependency graph"
                                    elif .in_dependency_graph == null then ", dependency graph unreadable"
                                    else "" end))") | join("; "))
                             + (if any(.in_dependency_graph != true) then
                                  "; the alert count does not cover a lockfile the dependency graph has not indexed"
                                else "" end))}),
                (select($trusted and $n.hasVulnerabilityAlertsEnabled == true and ($n.everAlerts.totalCount // 0) == 0 and $manifest)
                  | {id: "alerts_enabled_no_alerts_ever", severity: "medium",
                     detail: "alerts are on but none have ever been raised; a stub or unresolvable lockfile silences Dependabot exactly like this"}),
                # SecEx runners on github.a8c.com read egress rules from the
                # caller only. Without the badges host, fetch-metadata reads
                # every compatibility score as 0 and Gate 3 sends each
                # direct-dependency PR to review. Safe, so a risk, not a fail.
                # SecEx is specific to github.a8c.com, so other enterprise
                # hosts are left alone.
                (select($host == "github.a8c.com" and $caller.present == true
                        and (egress_allows($n.caller.text; "dependabot-badges.githubapp.com") | not))
                  | {id: "compat_score_unreachable", severity: "medium",
                     detail: "the caller does not list dependabot-badges.githubapp.com in SECEX_EGRESS_RULES; SecEx runners read egress rules from the caller only, so every compatibility score reads as 0 and Gate 3 sends each direct-dependency PR to review"}),
                # Telemetry risks. Each is low, since telemetry never changes
                # a verdict. From v1.12 an event is sent only when the calling
                # job gets id-token: write and telemetry is not set to false.
                # A caller that turns telemetry off has none of these. A v1.10
                # or v1.11 caller that passes the secrets still sends, so its
                # telemetry_off says it stops at the re-pin.
                (select($caller.present == true and $caller.shape == "recognized"
                        and ($caller.telemetry.off | not) and ($caller.telemetry.id_token | not))
                  | {id: "telemetry_off", severity: "low",
                     detail: (if $caller.telemetry.passes_secrets then
                                "the caller sends telemetry with the telemetry secrets, which only v1.10 and v1.11 read; from v1.12 it sends nothing unless the calling job is granted id-token: write, so add it to both permissions blocks when re-pinning"
                              else
                                "the calling job is not granted id-token: write, so from v1.12 the workflow sends no telemetry; add it to both permissions blocks, or set telemetry: false to turn telemetry off on purpose"
                              end)}),
                # Telemetry leaves the runner only through the telemetry-url
                # host, public-api.wordpress.com by default, so on
                # github.a8c.com a caller that grants id-token: write but does
                # not list that host sends nothing.
                (select($host == "github.a8c.com" and $caller.present == true and $caller.shape == "recognized"
                        and ($caller.telemetry.off | not) and $caller.telemetry.id_token
                        and $caller.telemetry.host != null
                        and (egress_allows($n.caller.text; $caller.telemetry.host) | not))
                  | {id: "telemetry_unreachable", severity: "low",
                     detail: "the caller grants id-token: write but does not list \($caller.telemetry.host) in SECEX_EGRESS_RULES; SecEx runners read egress rules from the caller only, so no telemetry event is sent"}),
                # A caller that grants id-token: write has moved to v1.12,
                # which ignores the telemetry secrets. A caller pinned to v1.10
                # or v1.11 still needs them, so it is left alone.
                (select($caller.present == true and $caller.shape == "recognized"
                        and $caller.telemetry.id_token and $caller.telemetry.passes_secrets)
                  | {id: "telemetry_secrets_unused", severity: "low",
                     detail: "the caller passes telemetry-endpoint or telemetry-token, which the workflow no longer uses from v1.12; remove them"}),
                # The workflow has no permissions block from v1.12, so every
                # scope the caller grants reaches its jobs. A risk, since the
                # workflow still works.
                (select($caller.present == true and $caller.shape == "recognized"
                        and (($caller.permissions.extra // []) | length) > 0)
                  | {id: "extra_permissions", severity: "low",
                     detail: "the caller grants \($caller.permissions.extra | join(", ")), which the workflow does not use; it has no permissions block of its own, so its jobs get them too"}),
                # review-team and review-users are the only inputs that
                # mention a person when a PR needs one. Without either, the
                # review comment, and the ready comment in human-only mode,
                # reach nobody. The id keeps its name for existing readers.
                (select($caller.present == true and $caller.shape == "recognized"
                        and $caller.review_team == null and $caller.review_users == null)
                  | {id: "review_team_unset", severity: "medium",
                     detail: "the caller sets no review-team or review-users, so a PR that needs a person mentions nobody"}),
                (select($caller.present == true and $caller.shape == "recognized"
                        and $caller.merge_mode.mode == "human-only" and ($caller.triggers.schedule | not))
                  | {id: "failing_pr_notice_off", severity: "high",
                     detail: "the caller is human-only with no schedule trigger, so the workflow never mentions reviewers; add the README schedule trigger\(if $caller.merge_mode.source == "no schedule trigger" then " with merge-mode: human-only" else "" end)"}),
                # Colours must stay in sync with the LABELS array in scripts/bootstrap.sh.
                ([{want: $ft, set: $n.ft, color: "0075ca"},
                  {want: $pend, set: $n.pend, color: "e4e669"},
                  {want: $sirt, set: $n.sirt, color: "d93f0b"}]
                  | map(label_entry(.set; .want) as $e | select($e != null and $e.color != .color) | .want)
                  | select(length > 0)
                  | {id: "label_drift", severity: "low",
                     detail: "label colour differs from the documented default: \(join(", "))"})
              ] | map(select(. != null))),

              activity: {
                pushed_at: $n.pushedAt,
                days_since_push: days_since($n.pushedAt),
                commits: ($n.defaultBranchRef.target.history.totalCount // null),
                latest_release: ($n.latestRelease.publishedAt // null),
                open_dependabot_prs: ($activity[$repo] // 0),
                open_alerts: ($n.openAlerts.totalCount // 0),
                alerts_ever: ($n.everAlerts.totalCount // 0),
                alert_counts_trusted: ($trusted and ($unsupported | all(.in_dependency_graph == true)))
              }
            }

          # A placeholder node carries nulls, and a null boolean is falsy, so
          # every GraphQL-derived check would read `fail` for a repository the
          # sweep never returned. Only what the REST probe found is real here,
          # so the rest go back to unknown before blockers are derived.
          | (if .sweep_incomplete then
               (.sweep_reason // "the sweep never returned this repository") as $why
               | .checks |= with_entries(
                 if (.value.source // "" | startswith("graphql"))
                 then .value = {status: "unknown",
                                detail: ($why + ", so nothing could be read"),
                                source: "sweep_incomplete"}
                 else . end)
             else . end)

          # --merge-mode applies only where the caller was read and is absent, never over an unread one.
          | (if .checks.caller_workflow.status == "na" and $planned_mode != "" then
               .caller.merge_mode = {mode: $planned_mode, source: "flag"}
             else . end)

          # A human-only repo merges nothing on its own, so a setting that
          # only stops the merge this workflow makes cannot block it. Preflight
          # warns on these in that mode rather than failing. The detail is
          # kept, since a person who enables auto-merge still needs them.
          | (if .caller.merge_mode.mode == "human-only" then
               (if .caller.merge_mode.source == "flag" then "human-only (declared by --merge-mode, no caller yet)"
                else "human-only" end) as $why
               | .checks |= with_entries(
                 if ((.key | IN("auto_merge", "required_checks", "merge_method", "push_restrictions"))
                     and .value.status == "fail")
                 then .value |= (.status = "na" | .detail = "\($why), so this does not block: \(.detail)")
                 else . end)
               | .risks |= map(select(.id | IN("approval_rule", "update_restricted") | not))
             else . end)

          # Open Dependabot PRs held back by a failing required check. With no
          # named required check every failing check counts, and the record
          # says so. A risk, never a verdict, since no setting is at fault.
          | (.checks.required_checks.contexts // []) as $req
          | ($nr.dependabot_prs // {status: "none", prs: []}) as $dp
          | .dependabot_prs = (
              ([($dp.prs // [])[]
                | .failing_checks = (if ($req | length) > 0 then [.failing[] | select(. as $f | $req | index($f))] else .failing end)
                | select((.failing_checks | length) > 0)
                | del(.failing)]) as $failing
              | {status: $dp.status, complete: ($dp.complete != false),
                 required_known: (($req | length) > 0),
                 failing: $failing,
                 by_check: ([$failing[] | .number as $n | .failing_checks[] | {k: ., n: $n}]
                            | group_by(.k) | map({key: .[0].k, value: map(.n)}) | from_entries)})
          | .dependabot_prs as $d
          | ([$d.failing[].alerts[]] | unique_by(.ghsa, .package)) as $fixes
          | .risks += ([$d | select((.failing | length) > 0)
              | {id: "dependabot_prs_failing",
                 severity: (if $fixes | any(.severity | IN("HIGH", "CRITICAL")) then "high" else "medium" end),
                 detail: "\(.failing | length) open Dependabot PR(s) fail \(if .required_known then "required" else "their" end) checks, holding back \($fixes | length) open alert fix(es), \($fixes | map(select(.severity | IN("HIGH", "CRITICAL"))) | length) high or critical: \(.by_check | to_entries | map("\(.key) (\(.value | map("#\(.)") | join(", ")))") | join("; "))"}])

          # Dependabot update jobs that failed. High while a job still fails,
          # since that ecosystem gets no PR at all.
          | .update_runs = ($nr.update_runs // {status: "unknown"}) + {failed: ($nr.update_runs.failed // [])}
          | .update_runs as $u
          | .risks += ([$u | select((.failed | length) > 0)
              | {id: "dependabot_update_runs_failing",
                 severity: (if .failed | any(.latest_conclusion == "failure") then "high" else "medium" end),
                 detail: "Dependabot update runs failed in the last \(.days) days, so these updates opened no PR: \(.failed | map("\(.job) (\(.failures) failed, latest \(.latest_conclusion), \(.latest_run))") | join("; "))"}])

          # Verdict, in this order so `unknown` can never be laundered into `fail`.
          | . as $rec
          | ([$rec.checks | to_entries[] | select(.value.status == "fail") | .key]) as $blockers
          | ([$rec.checks | to_entries[] | select(.value.status == "unknown") | .key]) as $unknowns
          # bootstrap.sh fixes these five. The alerts token is deliberately not
          # among them: it is one central secret, not per-repo work.
          | (["auto_merge", "labels", "vuln_alerts", "security_updates", "required_checks"]) as $bootstrappable
          | $rec + {
              adoption: (
                if ($rec.caller.present | not) then "not-adopted"
                elif $rec.checks.caller_workflow.status == "unknown" then "unparsed"
                elif $rec.checks.caller_workflow.status == "fail" then "adopted-broken"
                else "adopted" end),
              blockers: $blockers,
              unknowns: $unknowns,
              remediation: {
                bootstrap_fixes: ($blockers | map(select(. as $b | $bootstrappable | index($b)))),
                needs_work: ($blockers | map(select(. as $b | $bootstrappable | index($b) | not)))
              },
              # Applicability is decided first, because a repo with no
              # dependencies should not be reported as blocked on labels. But
              # "no manifest found" and "could not read the file tree" are not
              # the same answer, and calling the second one not-applicable
              # would quietly drop a repo we never managed to look at.
              verdict: (
                if $rec.sweep_incomplete then "unknown"
                elif (($applicable | not) and ($rec.checks.dependabot_config.status == "unknown")) then "unknown"
                elif ($applicable | not) then "na"
                elif ($blockers | length) > 0 then "blocked"
                elif ($unknowns | length) > 0 then "unknown"
                else "ready" end),
              preflight: {
                verdict: (
                  [$rec.checks.auto_merge.status, $rec.checks.required_checks.status] as $p
                  | if ($p | index("fail")) then "fail"
                    elif ($p | index("unknown")) then "warn"
                    else "pass" end)
              }
            }

          # Wave band. Low score first: quiet repos with few gaps lead the
          # rollout, busy monorepos bring up the rear.
          | . as $rec
          | (
              (if $rec.activity.alert_counts_trusted and $rec.activity.open_alerts > 0 then 12 else 0 end)
              + (if ($rec.risks | map(.id) | index("alerts_enabled_no_alerts_ever")) then 10 else 0 end)
              + (if ($rec.risks | map(.id) | index("strict_required_status_checks")) then 8 else 0 end)
              + (if ($rec.risks | map(.id) | index("approval_rule")) then 6 else 0 end)
              + (if $rec.checks.required_checks.status == "fail" then 10 else 0 end)
            ) as $risk
          | (
              (25 - ((($rec.activity.days_since_push // 365) / 365) | if . > 1 then 1 else . end) * 25 | floor)
              + (if ($rec.activity.commits // 0) > 5000 then 10 else 0 end)
              + (if ($rec.activity.latest_release != null and days_since($rec.activity.latest_release) < 90) then 5 else 0 end)
            ) as $activity_score
          | (($rec.blockers | length) * 4) as $effort
          | ($risk + $activity_score + $effort) as $score
          | $rec + {
              wave: {
                score: $score,
                confidence: (if $rec.activity.alert_counts_trusted then "high" else "low" end),
                inputs: {risk: $risk, activity: $activity_score, effort: $effort}
              }
            }
        ]
        | map(select(.scope.in_scope))

        # Bands are quantiles of this run, not absolute scores. A small pilot
        # first, then widening waves. `score` is the stable number; `band` only
        # means anything relative to the other repos in the same run.
        | . as $recs
        | ($recs | map(select(.verdict != "na") | .wave.score) | sort) as $sorted
        | ($sorted | length) as $n
        | (if $n == 0 then 0 else $sorted[((($n - 1) * 10) / 100) | floor] end) as $t1
        | (if $n == 0 then 0 else $sorted[((($n - 1) * 40) / 100) | floor] end) as $t2
        | (if $n == 0 then 0 else $sorted[((($n - 1) * 75) / 100) | floor] end) as $t3
        | $recs
        | map(.wave.band = (
              if .verdict == "na" then null
              elif .wave.score <= $t1 then 1
              elif .wave.score <= $t2 then 2
              elif .wave.score <= $t3 then 3
              else 4 end))
        | sort_by(.wave.score, .repo)
        | .[]
        '
}

# --- rendering ----------------------------------------------------------------

apply_filters() {
    jq -c \
        --argjson teams "$(printf '%s\n' "$FILTER_TEAMS" | jq -R 'split(" ") | map(select(length > 0))')" \
        --argjson statuses "$(printf '%s\n' "$FILTER_STATUS" | jq -R 'split(" ") | map(select(length > 0))')" \
        --argjson waves "$(printf '%s\n' "$FILTER_WAVE" | jq -R 'split(" ") | map(select(length > 0) | tonumber)')" \
        --argjson need_config "$HAS_DEPENDABOT_CONFIG" \
        '
        . as $r
        | select(($teams | length) == 0 or ($teams | index($r.owner.team // "")) != null)
        | select(($statuses | length) == 0 or ($statuses | index($r.verdict)) != null)
        | select(($waves | length) == 0 or ($waves | index($r.wave.band)) != null)
        | select(($need_config | not) or ($r.checks.dependabot_config.status == "pass"))
        '
}

render_table() {
    # A not-applicable repo still has settings that are technically missing, but
    # listing them implies work that does not need doing: Dependabot has nothing
    # to scan there. Say that instead, or the longest column in the report is
    # made of findings nobody should act on.
    jq -r '
        [.repo,
         .verdict,
         (if .caller.merge_mode.source == "flag" then .caller.merge_mode.mode + "*"
          else .caller.merge_mode.mode // "-" end),
         (.owner.team // "(unassigned)"),
         (if .wave.band == null then "-" else ("w" + (.wave.band | tostring)) end),
         (if .verdict == "na" then "no dependencies to scan"
          elif (.blockers | length) > 0 then (.blockers | join(","))
          elif (.unknowns | length) > 0 then ("?" + (.unknowns | join(",")))
          else "-" end)]
        | @tsv
    ' | {
        printf '%-58s %-8s %-11s %-22s %-4s %s\n' "REPOSITORY" "VERDICT" "MODE" "TEAM" "WAVE" "BLOCKERS"
        declared=false
        while IFS=$'\t' read -r repo verdict mode team wave blockers; do
            printf '%-58s %-8s %-11s %-22s %-4s %s\n' "$repo" "$verdict" "$mode" "$team" "$wave" "$blockers"
            [[ $mode != *'*' ]] || declared=true
        done
        if $declared; then
            printf '\n* merge mode declared by --merge-mode, not read from a caller workflow\n'
        fi
    }
}

render_team() {
    jq -s -r '
        group_by(.owner.team // "(unassigned)")
        | sort_by(.[0].owner.team // "zzz")
        | .[]
        | ("\n## " + (.[0].owner.team // "(unassigned)")
           + "  (" + (length | tostring) + " repos, "
           + (map(select(.verdict == "ready")) | length | tostring) + " ready)"),
          (.[] | "  " + (.verdict | (. + "        ")[0:8]) + "  w" + (.wave.band | tostring) + "  " + .repo
                 + (if (.blockers | length) > 0 then "  [" + (.blockers | join(", ")) + "]" else "" end))
    '
}

render_summary() {
    jq -s -r '
        . as $all
        | "Repositories audited: \($all | length)",
          "",
          "  ready    \($all | map(select(.verdict == "ready")) | length)",
          "  blocked  \($all | map(select(.verdict == "blocked")) | length)",
          "  unknown  \($all | map(select(.verdict == "unknown")) | length)",
          "  n/a      \($all | map(select(.verdict == "na")) | length)",
          "",
          "Ownership:",
          ($all | group_by(.owner.source) | sort_by(-length) | .[]
                | "  \(length | tostring | (. + "    ")[0:4]) \(.[0].owner.source)"),
          "",
          "Adoption:",
          ($all | group_by(.adoption) | sort_by(-length) | .[]
                | "  \(length | tostring | (. + "    ")[0:4]) \(.[0].adoption)"),
          "",
          # Which adopted repos merge on their own.
          "Merge mode:",
          ($all | map(select(.caller.merge_mode != null)) | group_by(.caller.merge_mode.mode) | sort_by(-length) | .[]
                | "  \(length | tostring | (. + "    ")[0:4]) \(.[0].caller.merge_mode.mode)"),
          "",
          # The alerts token is one central secret, not per-repo work, so
          # counting it as work makes this number 0 everywhere and useless.
          # Report both: what a team can finish alone, and what it can finish
          # once the token is in place centrally.
          "  bootstrap.sh finishes           \($all | map(select(.verdict == "blocked" and (.remediation.needs_work | length) == 0)) | length)",
          "  bootstrap.sh plus the token     \($all | map(select(.verdict == "blocked" and ((.remediation.needs_work - ["alerts_token"]) | length) == 0)) | length)",
          "",
          "Most common blockers:",
          ($all | map(.blockers[]) | group_by(.) | map({k: .[0], n: length})
                | sort_by(-.n) | .[] | "  \(.n | tostring | (. + "    ")[0:4]) \(.k)"),
          "",
          "Risks:",
          ($all | map(.risks[].id) | group_by(.) | map({k: .[0], n: length})
                | sort_by(-.n) | .[] | "  \(.n | tostring | (. + "    ")[0:4]) \(.k)"),
          "",
          "Wave bands (roll out lowest first; n/a repos are excluded):",
          ($all | map(select(.wave.band != null)) | group_by(.wave.band) | .[]
                | "  band \(.[0].wave.band)  \(length) repos")
    '
}

render_csv() {
    printf 'repo,verdict,team,wave_band,wave_score,auto_merge,required_checks,labels,vuln_alerts,security_updates,dependabot_config,caller_workflow,merge_method,merge_mode,blockers,risks\n'
    jq -r '
        [.repo, .verdict, (.owner.team // ""), .wave.band, .wave.score,
         .checks.auto_merge.status, .checks.required_checks.status, .checks.labels.status,
         .checks.vuln_alerts.status, .checks.security_updates.status, .checks.dependabot_config.status,
         .checks.caller_workflow.status, .checks.merge_method.status,
         (.caller.merge_mode.mode // ""),
         (.blockers | join(" ")), (.risks | map(.id) | join(" "))]
        | @csv
    '
}

render() {
    local src=$1 fmt
    for fmt in $FORMATS; do
        case $fmt in
            jsonl)   cat "$src" ;;
            table)   apply_filters <"$src" | render_table ;;
            team)    apply_filters <"$src" | render_team ;;
            summary) apply_filters <"$src" | render_summary ;;
            csv)     apply_filters <"$src" | render_csv ;;
        esac
        printf '\n'
    done
}

# --- main ---------------------------------------------------------------------

ORG=""
REPOS=()
INCLUDE_ARCHIVED=false
INCLUDE_FORKS=false
INCLUDE_ADVISORY_FORKS=false
HAS_DEPENDABOT_CONFIG=false
FILTER_TEAMS=""
FILTER_STATUS=""
FILTER_WAVE=""
MERGE_METHOD="squash"
MERGE_MODE=""
# Root lockfiles of ecosystems the workflow does not cover. Their alerts
# exist only once the dependency graph indexes the lockfile, which on
# github.a8c.com it did not for uv.lock or go.sum.
LOCKFILE_RE='uv\.lock|poetry\.lock|requirements[^/]*\.txt|Gemfile\.lock|go\.sum'
# Manifest file names for the Dependabot ecosystems that have an advisory database.
MANIFEST_RE='package\.json|composer\.json|pom\.xml|build\.gradle(\.kts)?|requirements[^/]*\.txt|pyproject\.toml|Pipfile|setup\.py|Gemfile|go\.mod|Cargo\.toml|mix\.exs|pubspec\.yaml|[^/]+\.csproj|packages\.config|Package\.swift'
FAST_TRACK_LABEL="security-fast-track"
PENDING_LABEL="auto-merge-pending"
REVIEW_LABEL="sirt-review-required"
EXPECT_REF=""
ALERTS_TOKEN_SECRET="QUALITYOPS_DEPENDABOT_ALERTS_TOKEN"
# The App secret names the README caller passes.
APP_CLIENT_ID_SECRET="DEPENDABOT_APP_CLIENT_ID"
APP_PRIVATE_KEY_SECRET="DEPENDABOT_APP_PRIVATE_KEY"
# This repository's own caller cannot use the default name, because the
# reusable workflow already has it.
CALLER_PATH=".github/workflows/dependabot-auto-merge.yml"
TEAM_OVERRIDES=""
EXCLUDE_TEAMS="$DEFAULT_EXCLUDE_TEAMS"
MAX_TEAM_SIZE="25%"
MAX_OWNER_CANDIDATES=3
# A committer's team larger than this is an org-wide or access-control team,
# not an owner. On github.a8c.com the teams every cmp committer shares hold
# 250 to 600 members; the owning team holds 8.
COMMITTER_TEAM_MAX_MEMBERS=25
# How far back to look for failed Dependabot update runs.
UPDATE_RUN_DAYS=14
FORMATS=""
OUT_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/dependabot-auto-merge/audit"
FROM_JSONL=""
EXPLAIN_OWNERS=false
EXIT_CODE=false
JOBS=8
CACHE_TTL="1h"
NO_CACHE=false
RATE_FLOOR=200
# Measured against woocommerce with the full field set: first:15 returns
# cleanly, first:20 returns a degraded 200 carrying no nodes, first:25 returns 502.
PAGE_SIZE=15
PROBE_REPO=""

need_value() {
    [[ $2 -ge 2 ]] || die_usage "$1 needs a value"
}

while [[ $# -gt 0 ]]; do
    case $1 in
        -h | --help) usage; exit 0 ;;
        --probe-repo)
            need_value "$1" $#
            PROBE_REPO=$2
            shift 2
            ;;
        --org)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--org needs a value, got option '$2' — use --org=<login>"
            ORG=$2; shift 2 ;;
        --org=*) ORG=${1#--org=}; [[ -n $ORG ]] || die_usage "--org needs a value"; shift ;;
        --repo)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--repo needs a value, got option '$2' — use --repo=<owner/repo>"
            REPOS+=("$2"); shift 2 ;;
        --repo=*) REPOS+=("${1#--repo=}"); shift ;;
        --include-archived) INCLUDE_ARCHIVED=true; shift ;;
        --include-forks) INCLUDE_FORKS=true; shift ;;
        --include-advisory-forks) INCLUDE_ADVISORY_FORKS=true; shift ;;
        --has-dependabot-config) HAS_DEPENDABOT_CONFIG=true; shift ;;
        --team)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--team needs a value, got option '$2' — use --team=<slug>"
            FILTER_TEAMS="$FILTER_TEAMS $2"; shift 2 ;;
        --team=*) FILTER_TEAMS="$FILTER_TEAMS ${1#--team=}"; shift ;;
        --status)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--status needs a value, got option '$2' — use --status=<s>"
            FILTER_STATUS="$FILTER_STATUS $2"; shift 2 ;;
        --status=*) FILTER_STATUS="$FILTER_STATUS ${1#--status=}"; shift ;;
        --wave)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--wave needs a value, got option '$2' — use --wave=<n>"
            FILTER_WAVE="$FILTER_WAVE $2"; shift 2 ;;
        --wave=*) FILTER_WAVE="$FILTER_WAVE ${1#--wave=}"; shift ;;
        --merge-method)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--merge-method needs a value, got option '$2'"
            MERGE_METHOD=$2; shift 2 ;;
        --merge-method=*) MERGE_METHOD=${1#--merge-method=}; shift ;;
        --merge-mode)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--merge-mode needs a value, got option '$2'"
            MERGE_MODE=$2; shift 2 ;;
        --merge-mode=*) MERGE_MODE=${1#--merge-mode=}; shift ;;
        --fast-track-label)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--fast-track-label needs a value, got option '$2' — use --fast-track-label='$2'"
            FAST_TRACK_LABEL=$2; shift 2 ;;
        --fast-track-label=*) FAST_TRACK_LABEL=${1#--fast-track-label=}; shift ;;
        --pending-label)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--pending-label needs a value, got option '$2' — use --pending-label='$2'"
            PENDING_LABEL=$2; shift 2 ;;
        --pending-label=*) PENDING_LABEL=${1#--pending-label=}; shift ;;
        --review-label)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--review-label needs a value, got option '$2' — use --review-label='$2'"
            REVIEW_LABEL=$2; shift 2 ;;
        --review-label=*) REVIEW_LABEL=${1#--review-label=}; shift ;;
        --expect-ref)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--expect-ref needs a value, got option '$2'"
            EXPECT_REF=$2; shift 2 ;;
        --expect-ref=*) EXPECT_REF=${1#--expect-ref=}; shift ;;
        --caller-path)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--caller-path needs a value, got option '$2'"
            CALLER_PATH=$2; shift 2 ;;
        --caller-path=*) CALLER_PATH=${1#--caller-path=}; shift ;;
        --alerts-token-secret)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--alerts-token-secret needs a value, got option '$2'"
            ALERTS_TOKEN_SECRET=$2; shift 2 ;;
        --alerts-token-secret=*) ALERTS_TOKEN_SECRET=${1#--alerts-token-secret=}; shift ;;
        --team-overrides)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--team-overrides needs a value, got option '$2'"
            TEAM_OVERRIDES=$2; shift 2 ;;
        --team-overrides=*) TEAM_OVERRIDES=${1#--team-overrides=}; shift ;;
        --exclude-team)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--exclude-team needs a value, got option '$2'"
            EXCLUDE_TEAMS="$EXCLUDE_TEAMS $2"; shift 2 ;;
        --exclude-team=*) EXCLUDE_TEAMS="$EXCLUDE_TEAMS ${1#--exclude-team=}"; shift ;;
        --max-team-size)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--max-team-size needs a value, got option '$2'"
            MAX_TEAM_SIZE=$2; shift 2 ;;
        --max-team-size=*) MAX_TEAM_SIZE=${1#--max-team-size=}; shift ;;
        --max-owner-candidates)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--max-owner-candidates needs a value, got option '$2'"
            MAX_OWNER_CANDIDATES=$2; shift 2 ;;
        --max-owner-candidates=*) MAX_OWNER_CANDIDATES=${1#--max-owner-candidates=}; shift ;;
        --format)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--format needs a value, got option '$2'"
            FORMATS="$FORMATS $2"; shift 2 ;;
        --format=*) FORMATS="$FORMATS ${1#--format=}"; shift ;;
        --out-dir)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--out-dir needs a value, got option '$2'"
            OUT_DIR=$2; shift 2 ;;
        --out-dir=*) OUT_DIR=${1#--out-dir=}; shift ;;
        --from-jsonl)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--from-jsonl needs a value, got option '$2'"
            FROM_JSONL=$2; shift 2 ;;
        --from-jsonl=*) FROM_JSONL=${1#--from-jsonl=}; shift ;;
        --explain-owners) EXPLAIN_OWNERS=true; shift ;;
        --exit-code) EXIT_CODE=true; shift ;;
        --jobs)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--jobs needs a value, got option '$2'"
            JOBS=$2; shift 2 ;;
        --jobs=*) JOBS=${1#--jobs=}; shift ;;
        --cache-ttl)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--cache-ttl needs a value, got option '$2'"
            CACHE_TTL=$2; shift 2 ;;
        --cache-ttl=*) CACHE_TTL=${1#--cache-ttl=}; shift ;;
        --no-cache) NO_CACHE=true; shift ;;
        --rate-floor)
            need_value "$1" $#
            [[ $2 != -* ]] || die_usage "--rate-floor needs a value, got option '$2'"
            RATE_FLOOR=$2; shift 2 ;;
        --rate-floor=*) RATE_FLOOR=${1#--rate-floor=}; shift ;;
        -*) die_usage "unknown option: $1" ;;
        *)  die_usage "unexpected argument: $1" ;;
    esac
done

# Every call names its host. Without --hostname, gh api uses gh's default
# host, which is the first configured host when github.com is not in the
# config. A user logged in to GHES alone who reaches github.com via GH_TOKEN
# passes the auth check below and then audits the GHES copies of the repos
# under a github.com label. It is set before the worker branch because probe
# workers inherit GH_HOST and need the same answer.
HOST=${GH_HOST:-github.com}

# The concurrent worker. Runs before any other validation so it stays cheap,
# and writes to its own file because a record can exceed PIPE_BUF.
if [[ -n $PROBE_REPO ]]; then
    : "${AUDIT_WORK:?--probe-repo is internal and needs AUDIT_WORK}"
    WORK=$AUDIT_WORK
    CACHE_TTL=${AUDIT_CACHE_TTL:-$CACHE_TTL}
    NO_CACHE=${AUDIT_NO_CACHE:-$NO_CACHE}
    RATE_FLOOR=${AUDIT_RATE_FLOOR:-$RATE_FLOOR}
    ALERTS_TOKEN_SECRET=${AUDIT_ALERTS_TOKEN_SECRET:-$ALERTS_TOKEN_SECRET}
    ORG=${AUDIT_ORG:-}
    EXCLUDE_TEAMS=${AUDIT_EXCLUDE_TEAMS:-$EXCLUDE_TEAMS}
    braked && exit 75
    probe_repo "$PROBE_REPO" >"$WORK/probes/$(printf '%s' "$PROBE_REPO" | tr -c 'A-Za-z0-9' '_').json"
    exit 0
fi

[[ -n $FORMATS ]] || FORMATS="table"
for f in $FORMATS; do
    case $f in
        jsonl | table | team | summary | csv) ;;
        *) die_usage "invalid --format '$f' — expected jsonl, table, team, summary or csv" ;;
    esac
done
for s in $FILTER_STATUS; do
    case $s in
        ready | blocked | unknown | na) ;;
        *) die_usage "invalid --status '$s' — expected ready, blocked, unknown or na" ;;
    esac
done
for w in $FILTER_WAVE; do
    [[ $w =~ ^[1-4]$ ]] || die_usage "invalid --wave '$w' — expected 1, 2, 3 or 4"
done
case $MERGE_METHOD in
    squash | merge | rebase) ;;
    *) die_usage "invalid --merge-method '$MERGE_METHOD' — expected squash, merge or rebase" ;;
esac
case $MERGE_MODE in
    "" | unattended | human-only) ;;
    *) die_usage "invalid --merge-mode '$MERGE_MODE' — expected unattended or human-only" ;;
esac
[[ $JOBS =~ ^[0-9]+$ && $JOBS -ge 1 && $JOBS -le 16 ]] ||
    die_usage "invalid --jobs '$JOBS' — expected an integer between 1 and 16"
[[ $RATE_FLOOR =~ ^[0-9]+$ ]] || die_usage "invalid --rate-floor '$RATE_FLOOR' — expected an integer"
[[ $MAX_TEAM_SIZE =~ ^[0-9]+%?$ ]] || die_usage "invalid --max-team-size '$MAX_TEAM_SIZE' — expected a number or a percentage"
[[ $MAX_OWNER_CANDIDATES =~ ^[0-9]+$ ]] || die_usage "invalid --max-owner-candidates '$MAX_OWNER_CANDIDATES' — expected an integer"

# --- re-render path: issues no API call at all --------------------------------

if [[ -n $FROM_JSONL ]]; then
    [[ -f $FROM_JSONL ]] || die 2 "no such file: $FROM_JSONL"
    render "$FROM_JSONL"
    if [[ $EXIT_CODE == true ]] && jq -e -s 'any(.verdict == "blocked")' <"$FROM_JSONL" >/dev/null; then
        exit 1
    fi
    exit 0
fi

if [[ -n $ORG && ${#REPOS[@]} -gt 0 ]]; then
    die_usage "--org and --repo are mutually exclusive"
fi
if [[ -z $ORG && ${#REPOS[@]} -eq 0 ]]; then
    die_usage "missing required argument: --org <org> or --repo <owner/repo>"
fi
# Strict charsets so gh api can't expand a literal '{owner}/{repo}' (or other
# placeholder text) into a different repository from GH_REPO/the current checkout.
for r in "${REPOS[@]:-}"; do
    [[ -z $r ]] && continue
    [[ $r =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?/[A-Za-z0-9._-]+$ ]] ||
        die_usage "invalid repository '$r' — expected owner/repo"
done
if [[ -n $ORG ]]; then
    [[ $ORG =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] ||
        die_usage "invalid organisation '$ORG'"
fi

if [[ -z $TEAM_OVERRIDES ]]; then
    default_overrides="$(cd "$(dirname "$SELF")" && pwd)/audit-team-overrides.tsv"
    [[ -f $default_overrides ]] && TEAM_OVERRIDES=$default_overrides
fi

preflight

WORK=$(mktemp -d)
WORK_OWNED=true
: >"$WORK/nodes.jsonl"
: >"$WORK/errors.jsonl"
: >"$WORK/narrow.jsonl"
printf '{}' >"$WORK/teams.json"
printf '{}' >"$WORK/activity.json"

if [[ -n $ORG ]]; then
    printf 'Auditing %s\n' "$ORG"
else
    printf 'Auditing %d repositor%s\n' "${#REPOS[@]}" "$([[ ${#REPOS[@]} -eq 1 ]] && printf 'y' || printf 'ies')"
fi

phase_repos
phase_reconcile
phase_teams
phase_activity
phase_narrow

ASSEMBLE_EXPECT_REF=$EXPECT_REF
mkdir -p "$OUT_DIR"
# Written beside the target and moved into place, so the previous run's
# artifact survives anything that stops this one part-way.
assemble >"$OUT_DIR/repos.jsonl.tmp"
mv "$OUT_DIR/repos.jsonl.tmp" "$OUT_DIR/repos.jsonl"

RECORDS=$(wc -l <"$OUT_DIR/repos.jsonl" | tr -d ' ')
# Every repo in todo should have a probe record. Counted whether or not the
# brake tripped, because a worker can also fail without leaving one.
UNPROBED=$(comm -23 <(sort -u "$WORK/todo" 2>/dev/null) \
    <(jq -r '.repo' "$WORK/narrow.jsonl" 2>/dev/null | sort -u) | grep -c . || true)

jq -n \
    --arg org "$ORG" \
    --arg audited_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson records "$RECORDS" \
    --argjson unprobed "$UNPROBED" \
    --argjson expected "$(cat "$WORK/total-count" 2>/dev/null || echo null)" \
    --argjson swept "$(cat "$WORK/received-count" 2>/dev/null || echo null)" \
    --argjson sweep_missing "$(cat "$WORK/missing-count" 2>/dev/null || echo 0)" \
    --argjson braked "$(braked && echo true || echo false)" \
    --arg page_size "$PAGE_SIZE" \
    '{org: $org, audited_at: $audited_at, records: $records,
      rate_limited: $braked, unprobed: $unprobed, page_size: ($page_size | tonumber),
      org_total: $expected, swept: $swept, sweep_missing: $sweep_missing}' \
    >"$OUT_DIR/run.json.tmp"
mv "$OUT_DIR/run.json.tmp" "$OUT_DIR/run.json"

printf '\n'
render "$OUT_DIR/repos.jsonl"
printf 'Wrote %s/repos.jsonl (%s records) and %s/run.json\n' "$OUT_DIR" "$RECORDS" "$OUT_DIR"

if braked; then
    printf 'rate limit floor reached — %d repositories were not probed; re-run to complete them\n' "$UNPROBED" >&2
    exit 1
fi

if [[ $UNPROBED -gt 0 ]]; then
    cp "$WORK/probe-errors.log" "$OUT_DIR/probe-errors.log" 2>/dev/null || : >"$OUT_DIR/probe-errors.log"
    printf '%d repositories could not be probed and are reported unknown; worker errors are in %s/probe-errors.log\n' \
        "$UNPROBED" "$OUT_DIR" >&2
    exit 1
fi

if [[ $EXIT_CODE == true ]] && jq -e -s 'any(.verdict == "blocked")' <"$OUT_DIR/repos.jsonl" >/dev/null; then
    exit 1
fi
exit 0
