#!/usr/bin/env bats
# Tests for the dark telemetry emitter (QAO-778). Each job has a "Record
# telemetry" step that builds its events to the contract in docs/telemetry/
# and writes them to the log and the job summary. It sends them only when
# the caller grants id-token: write, with an OIDC token (QAO-954).
#
# The steps are pulled out of the YAML and run with the step outputs they
# read set by hand. Every event they print is then checked by the contract's
# own validator, so an event the emitter builds and the contract rejects
# fails here rather than at the endpoint.

load helpers

setup_file() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    export VALIDATE="$REPO_ROOT/docs/telemetry/validate.mjs"
    export SCHEMA="$REPO_ROOT/docs/telemetry/event-schema.json"
    export PREFLIGHT_EMIT="$BATS_FILE_TMPDIR/preflight.sh"
    export EVALUATE_EMIT="$BATS_FILE_TMPDIR/evaluate.sh"
    export SCHEDULED_EMIT="$BATS_FILE_TMPDIR/scheduled.sh"
    extract_run telemetry-preflight >"$PREFLIGHT_EMIT"
    extract_run telemetry-evaluate >"$EVALUATE_EMIT"
    extract_run telemetry-scheduled >"$SCHEDULED_EMIT"
    # Guard the extractor: an empty script prints no event, and a test that
    # checks every printed event would pass on none.
    for f in "$PREFLIGHT_EMIT" "$EVALUATE_EMIT" "$SCHEDULED_EMIT"; do
        [ -s "$f" ]
        bash -n "$f"
        grep -q 'emit ' "$f"
    done
    # Every outcome any test below builds, for the coverage check at the end.
    export BUILT="$BATS_FILE_TMPDIR/built.jsonl"
    : >"$BUILT"
}

setup() {
    export GITHUB_REPOSITORY="acme/widgets"
    export GITHUB_SERVER_URL="https://github.com"
    export GITHUB_RUN_ID=1234567897
    export GITHUB_RUN_ATTEMPT=1
    export MERGE_MODE=unattended
    export GITHUB_STEP_SUMMARY="$BATS_TEST_TMPDIR/summary.md"
    : >"$GITHUB_STEP_SUMMARY"
    # A CI job granted id-token: write would otherwise send for real.
    unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN TELEMETRY_ENABLED TELEMETRY_URL
}

# The flags match what the steps' `shell: bash` expands to in Actions.
step() {
    bash --noprofile --norc -e -o pipefail "$1"
}

# The events the last run printed, one compact JSON object per line. The
# step's other telemetry lines, such as the send status, are not events.
events() {
    sed -n 's/^telemetry: {/{/p' <<<"$output"
}

# Check every event the last run printed against the contract, and keep it
# for the coverage check.
valid() {
    local file="$BATS_TEST_TMPDIR/events.json"
    [ -n "$(events)" ]
    events | jq -s 'to_entries | map({key: "event_\(.key)", value: .value}) | from_entries' >"$file"
    events >>"$BUILT"
    run node "$VALIDATE" "$file"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'No problems found.' <<<"$output"
}

# The value of field $1 in the only event the last run printed.
field() {
    [ "$(events | wc -l)" -eq 1 ]
    events | jq -r --arg k "$1" 'if has($k) then .[$k] | tostring else "<absent>" end'
}

# --- preflight ---------------------------------------------------------------

preflight() {
    export OUTCOME=$1 REASON=${2:-} EVENT_ACTION=${EVENT_ACTION:-opened}
    run step "$PREFLIGHT_EMIT"
    [ "$status" -eq 0 ]
}

@test "a passing preflight reports no reason" {
    preflight preflight_pass
    [ "$(field outcome)" = "preflight_pass" ]
    [ "$(field fail_reason)" = "<absent>" ]
    [ "$(field job)" = "preflight" ]
    [ "$(field build_url)" = "https://github.com/acme/widgets/actions/runs/1234567897" ]
    [ "$(field merge_mode)" = "unattended" ]
    valid
}

@test "a preflight warning carries its reason" {
    preflight preflight_warn classic_protection_unverifiable
    [ "$(field fail_reason)" = "classic_protection_unverifiable" ]
    valid
}

@test "a failed preflight carries its reason" {
    EVENT_ACTION=schedule preflight preflight_fail auto_merge_disabled
    [ "$(field fail_reason)" = "auto_merge_disabled" ]
    [ "$(field event_action)" = "schedule" ]
    valid
}

@test "a human-only preflight warns with the reason unattended mode fails on" {
    MERGE_MODE=human-only preflight preflight_warn no_required_checks
    [ "$(field outcome)" = "preflight_warn" ]
    [ "$(field fail_reason)" = "no_required_checks" ]
    [ "$(field merge_mode)" = "human-only" ]
    valid
}

@test "an unrecognised merge mode fails and reports no mode" {
    MERGE_MODE=human_only preflight preflight_fail invalid_merge_mode
    [ "$(field fail_reason)" = "invalid_merge_mode" ]
    [ "$(field merge_mode)" = "<absent>" ]
    valid
}

@test "a check step that wrote no outcome is reported as a failed preflight" {
    preflight ""
    [ "$(field outcome)" = "preflight_fail" ]
    [ "$(field fail_reason)" = "repo_metadata_unreadable" ]
    valid
}

# --- evaluate-pr -------------------------------------------------------------

# Step outputs for a PR that cleared every gate on the alerts API path. Each
# test overrides what its scenario changes.
evaluation() {
    export JOB_STATUS=success EVENT_ACTION=opened PR=487 MAJOR_UNAVAILABLE_REASON=""
    export HEAD_SHA=5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f7081
    export FAST_TRACK=false FAST_TRACK_ACTOR=""
    export META_GHSA="" DEPENDENCY_NAMES=webpack DEPENDENCY_TYPE=direct:production
    export GATE1_PASS=false FALLBACK_PASS=true FALLBACK_GHSA=GHSA-gggg-hhhh-iiii
    export ALERTS_CREDENTIAL=app
    export CVSS_AVAILABLE=true CVSS_REPORTED=9.8 CVSS_VALUE=9.8 CVSS_THRESHOLD=7.0
    export GATE2_PASS=true MAJOR_PASS=true
    export GATE3_PASS=true GATE3_AVAILABLE=true GATE3_UNAVAILABLE_REASON="" COMPAT_SCORE=94
    export COMPAT_THRESHOLD=80 COMPAT_DEPENDENCY=webpack
    export WITHDRAWN=""
    export O_META=success O_FAST_TRACK=success O_FAST_TRACK_AUDIT=skipped
    export O_GATE1=success O_APP_TOKEN=success O_FALLBACK=success O_CVSS=success
    export O_GATE2=success O_GATE3=success O_MAJOR=success O_LABEL_REVIEW=skipped
    export O_LABEL_PENDING=success O_RECORD=success
}

evaluate() {
    run step "$EVALUATE_EMIT"
    [ "$status" -eq 0 ]
}

@test "a PR that cleared every gate is pending, with every gate field" {
    evaluation
    evaluate
    [ "$(field outcome)" = "pending" ]
    [ "$(field pr)" = "487" ]
    [ "$(field ghsa_id)" = "GHSA-gggg-hhhh-iiii" ]
    [ "$(field gate1_source)" = "alerts_api" ]
    [ "$(field alerts_credential)" = "app" ]
    [ "$(field cvss_effective)" = "9.8" ]
    [ "$(field compat_score)" = "94" ]
    [ "$(field eligibility_withdrawn)" = "false" ]
    [ "$(field merge_mode)" = "unattended" ]
    valid
}

@test "a human-only evaluation runs the same gates and reports its mode" {
    evaluation
    MERGE_MODE=human-only evaluate
    [ "$(field outcome)" = "pending" ]
    [ "$(field merge_mode)" = "human-only" ]
    valid
}

@test "an advisory from PR metadata reports pr_metadata and no credential" {
    evaluation
    export META_GHSA=GHSA-aaaa-bbbb-cccc GATE1_PASS=true FALLBACK_PASS="" FALLBACK_GHSA=""
    export O_APP_TOKEN=skipped O_FALLBACK=skipped
    evaluate
    [ "$(field ghsa_id)" = "GHSA-aaaa-bbbb-cccc" ]
    [ "$(field gate1_source)" = "pr_metadata" ]
    [ "$(field alerts_credential)" = "<absent>" ]
    valid
}

@test "a fast-track carries its actor and no gate field" {
    evaluation
    export FAST_TRACK=true FAST_TRACK_ACTOR=ada EVENT_ACTION=auto_merge_enabled
    export O_FAST_TRACK_AUDIT=success O_GATE1=skipped O_APP_TOKEN=skipped O_FALLBACK=skipped
    export O_CVSS=skipped O_GATE2=skipped O_GATE3=skipped O_LABEL_PENDING=skipped O_RECORD=skipped
    evaluate
    [ "$(field outcome)" = "fast_track" ]
    [ "$(field fast_track_actor)" = "ada" ]
    for f in cvss_reported cvss_effective compat_score alerts_credential eligibility_withdrawn; do
        [ "$(field "$f")" = "<absent>" ]
    done
    valid
}

@test "no advisory from either source is no_advisory" {
    evaluation
    export FALLBACK_PASS=false FALLBACK_GHSA="" ALERTS_CREDENTIAL=github_token
    export O_CVSS=skipped O_GATE2=skipped O_GATE3=skipped O_LABEL_PENDING=skipped
    export CVSS_AVAILABLE="" CVSS_REPORTED="" CVSS_VALUE="" GATE2_PASS="" GATE3_PASS="" GATE3_AVAILABLE=""
    evaluate
    [ "$(field outcome)" = "no_advisory" ]
    [ "$(field alerts_credential)" = "github_token" ]
    [ "$(field cvss_reported)" = "<absent>" ]
    valid
}

@test "an unusable CVSS keeps what GitHub reported and no effective score" {
    evaluation
    export CVSS_AVAILABLE=false CVSS_REPORTED=0.0 CVSS_VALUE=0.0 GATE2_PASS="" O_GATE2=skipped
    export GATE3_PASS="" GATE3_AVAILABLE="" O_GATE3=skipped O_LABEL_REVIEW=success O_LABEL_PENDING=skipped
    evaluate
    [ "$(field outcome)" = "cvss_unavailable" ]
    [ "$(field cvss_reported)" = "0.0" ]
    [ "$(field cvss_effective)" = "<absent>" ]
    valid
}

@test "an empty reported CVSS is kept as an empty string" {
    evaluation
    export CVSS_AVAILABLE=false CVSS_REPORTED="" CVSS_VALUE="" GATE2_PASS="" O_GATE2=skipped
    export GATE3_PASS="" GATE3_AVAILABLE="" O_GATE3=skipped
    evaluate
    [ "$(events | jq -r '.cvss_reported | type')" = "string" ]
    [ "$(field cvss_reported)" = "" ]
    valid
}

@test "a CVSS below the threshold, withdrawing earlier evidence" {
    evaluation
    export CVSS_REPORTED=5.3 CVSS_VALUE=5.3 GATE2_PASS=false WITHDRAWN=true
    export GATE3_PASS="" GATE3_AVAILABLE="" O_GATE3=skipped O_LABEL_REVIEW=success O_LABEL_PENDING=skipped
    evaluate
    [ "$(field outcome)" = "below_cvss_threshold" ]
    [ "$(field eligibility_withdrawn)" = "true" ]
    [ "$(field compat_score)" = "<absent>" ]
    valid
}

@test "no usable compatibility score is compat_unavailable with its reason" {
    evaluation
    export GATE3_PASS=false GATE3_AVAILABLE=false GATE3_UNAVAILABLE_REASON=no_usable_score COMPAT_SCORE=""
    evaluate
    [ "$(field outcome)" = "compat_unavailable" ]
    [ "$(field fail_reason)" = "no_usable_score" ]
    [ "$(field compat_score)" = "<absent>" ]
    [ "$(field compat_threshold)" = "80" ]
    valid
}

@test "an unlisted manifest change is compat_unavailable with its reason" {
    evaluation
    export GATE3_PASS=false GATE3_AVAILABLE=false GATE3_UNAVAILABLE_REASON=unlisted_direct_changes COMPAT_SCORE=""
    evaluate
    [ "$(field outcome)" = "compat_unavailable" ]
    [ "$(field fail_reason)" = "unlisted_direct_changes" ]
    valid
}

@test "a major version bump is major_version_update, with the CVSS that passed" {
    evaluation
    export MAJOR_PASS=false DEPENDENCY_NAMES=mocha
    evaluate
    [ "$(field outcome)" = "major_version_update" ]
    [ "$(field cvss_effective)" = "9.8" ]
    [ "$(field fail_reason)" = "<absent>" ]
    valid
}

@test "unreadable metadata in Gate 4 is major_version_update with its reason" {
    evaluation
    export MAJOR_PASS=false MAJOR_UNAVAILABLE_REASON=metadata_unreadable
    evaluate
    [ "$(field outcome)" = "major_version_update" ]
    [ "$(field fail_reason)" = "metadata_unreadable" ]
    valid
}

@test "a major version bump is counted ahead of a Gate 3 failure" {
    evaluation
    export MAJOR_PASS=false GATE3_PASS=false COMPAT_SCORE=40
    evaluate
    [ "$(field outcome)" = "major_version_update" ]
    valid
}

@test "a skipped Gate 4 is never counted as pending" {
    evaluation
    export MAJOR_PASS="" O_MAJOR=skipped
    evaluate
    [ "$(field outcome)" != "pending" ]
}

@test "a compatibility score below the threshold" {
    evaluation
    export GATE3_PASS=false COMPAT_SCORE=62
    evaluate
    [ "$(field outcome)" = "below_compat_threshold" ]
    [ "$(field compat_score)" = "62" ]
    valid
}

@test "indirect dependencies only pass Gate 3 with no compatibility fields" {
    evaluation
    export DEPENDENCY_TYPE=indirect GATE3_AVAILABLE="" COMPAT_SCORE="" COMPAT_DEPENDENCY=""
    evaluate
    [ "$(field outcome)" = "pending" ]
    [ "$(field compat_threshold)" = "<absent>" ]
    valid
}

@test "an empty dependency type is reported as unknown" {
    evaluation
    export DEPENDENCY_TYPE=""
    evaluate
    [ "$(field dependency_type)" = "unknown" ]
    valid
}

@test "an App that cannot mint is evaluate_error with its reason" {
    evaluation
    export JOB_STATUS=failure O_APP_TOKEN=failure O_FALLBACK=skipped FALLBACK_PASS="" FALLBACK_GHSA=""
    export O_CVSS=skipped O_GATE2=skipped O_GATE3=skipped O_LABEL_PENDING=skipped
    export CVSS_AVAILABLE="" CVSS_REPORTED="" CVSS_VALUE="" GATE2_PASS="" GATE3_PASS="" GATE3_AVAILABLE=""
    evaluate
    [ "$(field outcome)" = "evaluate_error" ]
    [ "$(field fail_reason)" = "app_token_mint_failed" ]
    valid
}

@test "each failed step names its own error reason" {
    local pair step reason
    for pair in O_FAST_TRACK:fast_track_read_failed O_FAST_TRACK_AUDIT:comment_read_failed \
        O_FALLBACK:alerts_api_failed O_META:gate_step_failed O_GATE3:gate_step_failed O_MAJOR:gate_step_failed \
        O_LABEL_PENDING:labeling_failed O_RECORD:eligibility_write_failed; do
        step=${pair%%:*} reason=${pair#*:}
        evaluation
        export JOB_STATUS=failure "$step=failure"
        evaluate
        [ "$(field fail_reason)" = "$reason" ]
        valid
    done
}

@test "a failed job with no failed step is unknown" {
    evaluation
    export JOB_STATUS=cancelled
    evaluate
    [ "$(field fail_reason)" = "unknown" ]
    valid
}

@test "the event names the alerts credential, never the credential" {
    # The env is a label chosen by an expression. Guard the expression too:
    # it reads the App step's outcome, never its token output.
    grep -qF "ALERTS_CREDENTIAL: \${{ steps.app-token.outcome == 'success' && 'app' || (secrets.token != '' && 'token' || 'github_token') }}" "$WORKFLOW"
}

# --- scheduled merge ---------------------------------------------------------

scheduled() {
    export TELEMETRY_FILE="$BATS_TEST_TMPDIR/decisions.jsonl" MERGE_METHOD=squash AGE_DAYS=7
    printf '%s\n' "$@" >"$TELEMETRY_FILE"
    run step "$SCHEDULED_EMIT"
    [ "$status" -eq 0 ]
}

@test "each PR the merge step decided on becomes one event" {
    scheduled \
        '{"outcome":"scheduled_merge_merged","pr":"301","pr_head_sha":"1111111111111111111111111111111111111111","pr_age_days":9.4}' \
        '{"outcome":"scheduled_merge_skipped","pr":"302","pr_head_sha":"2222222222222222222222222222222222222222","fail_reason":"not_mergeable_yet","pr_age_days":8}' \
        '{"outcome":"scheduled_merge_failed","pr":"303","pr_head_sha":"3333333333333333333333333333333333333333","fail_reason":"merge_api_error","pr_age_days":12.1}' \
        '{"outcome":"scheduled_merge_evidence_unreadable","pr":"304","pr_head_sha":"4444444444444444444444444444444444444444","fail_reason":"status_lookup_failed","pr_age_days":7.2}'
    [ "$(events | wc -l)" -eq 4 ]
    [ "$(events | jq -r .job | sort -u)" = "scheduled_merge" ]
    [ "$(events | head -1 | jq -r '.merge_method, .age_days_config, .event_action' | paste -sd' ' -)" = "squash 7 schedule" ]
    [ "$(events | jq -r .merge_mode | sort -u)" = "unattended" ]
    valid
}

@test "a run that decided on no PR prints no event and stays green" {
    export TELEMETRY_FILE="$BATS_TEST_TMPDIR/none.jsonl" MERGE_METHOD=squash AGE_DAYS=7
    run step "$SCHEDULED_EMIT"
    [ "$status" -eq 0 ]
    [ -z "$(events)" ]
    grep -qF 'No PR was decided on this run.' "$GITHUB_STEP_SUMMARY"
}

# --- event_id ------------------------------------------------------------------

@test "each job's event_id names the host, run, attempt and job" {
    preflight preflight_pass
    [ "$(field event_id)" = "github.com-1234567897-1-preflight" ]
    evaluation
    evaluate
    [ "$(field event_id)" = "github.com-1234567897-1-evaluate_pr" ]
}

@test "a re-run gets a new event_id, so the endpoint counts it" {
    GITHUB_RUN_ATTEMPT=2 preflight preflight_pass
    [ "$(field event_id)" = "github.com-1234567897-2-preflight" ]
    valid
}

@test "a run on github.a8c.com names that host in its event_id" {
    GITHUB_SERVER_URL=https://github.a8c.com preflight preflight_pass
    [ "$(field event_id)" = "github.a8c.com-1234567897-1-preflight" ]
    valid
}

@test "each PR in one scheduled run gets its own event_id" {
    # Without the PR every event in the run would share an ID, and the
    # endpoint would keep only the first.
    scheduled \
        '{"outcome":"scheduled_merge_merged","pr":"301","pr_head_sha":"1111111111111111111111111111111111111111","pr_age_days":9.4}' \
        '{"outcome":"scheduled_merge_failed","pr":"302","pr_head_sha":"2222222222222222222222222222222222222222","fail_reason":"merge_api_error","pr_age_days":12.1}'
    [ "$(events | jq -r .event_id | paste -sd' ' -)" = "github.com-1234567897-1-scheduled_merge-301 github.com-1234567897-1-scheduled_merge-302" ]
    valid
}

# --- every step ----------------------------------------------------------------

@test "each event also goes to the job summary as JSON" {
    preflight preflight_pass
    grep -qF '### Telemetry (not sent)' "$GITHUB_STEP_SUMMARY"
    sed -n '/^```json$/,/^```$/p' "$GITHUB_STEP_SUMMARY" | sed '1d;$d' | jq -e '.outcome == "preflight_pass"'
}

@test "telemetry can never fail its job, and records failures too" {
    local id
    for id in telemetry-preflight telemetry-evaluate telemetry-scheduled; do
        [ "$(extract_if "$id")" = "always()" ]
        [ "$(extract_key "$id" continue-on-error)" = "true" ]
    done
}

# A curl on PATH that records each call. A request to the OIDC token URL
# answers with {"value": $OIDC_VALUE}, or fails with $TOKEN_EXIT. Any other
# request answers with status $CURL_CODE, and exits with $CURL_EXIT when set,
# as an unreachable host or a 4xx does. Headers passed as @file are read, so
# the log shows what curl would have sent.
stub_curl() {
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    export CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
    : >"$CURL_LOG"
    cat >"$BATS_TEST_TMPDIR/bin/curl" <<'STUB'
#!/usr/bin/env bash
url=""
{
    echo "--- call"
    while [ $# -gt 0 ]; do
        case $1 in
            -H) shift; if [[ $1 == @* ]]; then echo "header: $(cat "${1#@}")"; else echo "header: $1"; fi ;;
            --data-binary) shift; echo "body: $1" ;;
            https://*) url=$1; echo "url: $1" ;;
            *) echo "arg: $1" ;;
        esac
        shift
    done
} >>"$CURL_LOG"
if [[ $url == "$ACTIONS_ID_TOKEN_REQUEST_URL"* ]]; then
    [ "${TOKEN_EXIT:-0}" -eq 0 ] || exit "$TOKEN_EXIT"
    printf '{"count":1,"value":"%s"}' "${OIDC_VALUE-oidc-jwt-value}"
    exit 0
fi
# curl prints the -w status even when it fails, 000 when nothing answered.
printf '%s' "${CURL_CODE:-200}"
exit "${CURL_EXIT:-0}"
STUB
    chmod +x "$BATS_TEST_TMPDIR/bin/curl"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

# What the runner sets when the caller grants id-token: write.
with_oidc() {
    export ACTIONS_ID_TOKEN_REQUEST_URL='https://token.example.test/idtoken?api-version=2.0'
    export ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-secret
}

ENDPOINT=https://public-api.wordpress.com/wpcom/v2/dependabot-auto-merge/telemetry

token_calls() { grep -c '^url: https://token.example.test/' "$CURL_LOG" || true; }
send_calls() { grep -cxF "url: $ENDPOINT" "$CURL_LOG" || true; }

@test "without id-token: write nothing is sent" {
    stub_curl
    preflight preflight_pass
    [ ! -s "$CURL_LOG" ]
    grep -qF '### Telemetry (not sent)' "$GITHUB_STEP_SUMMARY"
}

@test "with only one of the token request variables nothing is sent" {
    stub_curl
    ACTIONS_ID_TOKEN_REQUEST_URL=https://token.example.test/idtoken preflight preflight_pass
    [ ! -s "$CURL_LOG" ]
    ACTIONS_ID_TOKEN_REQUEST_TOKEN=request-secret preflight preflight_pass
    [ ! -s "$CURL_LOG" ]
}

@test "telemetry: false sends nothing, even with id-token: write" {
    stub_curl
    with_oidc
    export TELEMETRY_ENABLED=false
    preflight preflight_pass
    [ ! -s "$CURL_LOG" ]
    grep -qF '### Telemetry (not sent)' "$GITHUB_STEP_SUMMARY"
    # The event still goes to the log.
    valid
}

@test "the token is requested for the telemetry audience with the request token" {
    stub_curl
    with_oidc
    preflight preflight_pass
    [ "$(token_calls)" -eq 1 ]
    grep -qxF 'url: https://token.example.test/idtoken?api-version=2.0&audience=wpcom-dependabot-auto-merge-telemetry' "$CURL_LOG"
    grep -qxF 'header: Authorization: bearer request-secret' "$CURL_LOG"
}

@test "each event is sent once to the endpoint with the OIDC token" {
    stub_curl
    with_oidc
    export TELEMETRY_ENABLED=true
    preflight preflight_pass
    [ "$(send_calls)" -eq 1 ]
    grep -qxF 'header: Authorization: Bearer oidc-jwt-value' "$CURL_LOG"
    grep -qxF 'header: Content-Type: application/json' "$CURL_LOG"
    ! grep -qF 'X-Dependabot-Auto-Merge-Token' "$CURL_LOG"
    [ "$(sed -n 's/^body: //p' "$CURL_LOG" | jq -r .event_id)" = "github.com-1234567897-1-preflight" ]
    grep -qF '### Telemetry (sent)' "$GITHUB_STEP_SUMMARY"
    grep -qxF 'telemetry: sent, HTTP 200' <<<"$output"
}

@test "telemetry-url sends to another https endpoint" {
    stub_curl
    with_oidc
    export TELEMETRY_URL=https://telemetry.example.test/events
    preflight preflight_pass
    grep -qxF 'url: https://telemetry.example.test/events' "$CURL_LOG"
    [ "$(send_calls)" -eq 0 ]
}

@test "an empty telemetry-url uses the default" {
    stub_curl
    with_oidc
    export TELEMETRY_URL=""
    preflight preflight_pass
    [ "$(send_calls)" -eq 1 ]
}

@test "a telemetry-url that is not https sends nothing and asks for no token" {
    stub_curl
    with_oidc
    export TELEMETRY_URL=http://telemetry.example.test/events
    preflight preflight_pass
    [ ! -s "$CURL_LOG" ]
    grep -qF '::warning::telemetry-url is not an https URL' <<<"$output"
    grep -qF '### Telemetry (not sent)' "$GITHUB_STEP_SUMMARY"
}

@test "the v1.10 and v1.11 telemetry secrets are ignored" {
    stub_curl
    export TELEMETRY_ENDPOINT=https://example.test/telemetry TELEMETRY_TOKEN=secret-value
    preflight preflight_pass
    [ ! -s "$CURL_LOG" ]
    with_oidc
    preflight preflight_pass
    ! grep -qF example.test/telemetry "$CURL_LOG"
    ! grep -qF secret-value "$CURL_LOG"
}

@test "the token request and the send retry a transient failure and cap their wait" {
    stub_curl
    with_oidc
    preflight preflight_pass
    local call
    for call in 1 2; do
        local args
        args=$(awk -v n="$call" '/^--- call/{c++} c==n && /^arg: /{sub(/^arg: /,""); printf "%s ", $0}' "$CURL_LOG")
        [[ $args == *"--max-time 10"* ]]
        [[ $args == *"--retry 2"* ]]
        [[ $args == *"--retry-connrefused"* ]]
    done
}

@test "a scheduled run asks for one token and sends each PR as its own event" {
    stub_curl
    with_oidc
    scheduled \
        '{"outcome":"scheduled_merge_merged","pr":"301","pr_head_sha":"1111111111111111111111111111111111111111","pr_age_days":9.4}' \
        '{"outcome":"scheduled_merge_failed","pr":"302","pr_head_sha":"2222222222222222222222222222222222222222","fail_reason":"merge_api_error","pr_age_days":12.1}'
    [ "$(token_calls)" -eq 1 ]
    [ "$(send_calls)" -eq 2 ]
}

@test "a token older than four minutes is replaced before the next send" {
    stub_curl
    with_oidc
    # The same step with the age limit at 0, so every send finds the token old.
    grep -qF '[ $((SECONDS - OIDC_AT)) -ge 240 ]' "$SCHEDULED_EMIT"
    sed 's/-ge 240 ]/-ge 0 ]/' "$SCHEDULED_EMIT" >"$BATS_TEST_TMPDIR/aged.sh"
    export TELEMETRY_FILE="$BATS_TEST_TMPDIR/decisions.jsonl" MERGE_METHOD=squash AGE_DAYS=7
    printf '%s\n' \
        '{"outcome":"scheduled_merge_merged","pr":"301","pr_head_sha":"1111111111111111111111111111111111111111","pr_age_days":9.4}' \
        '{"outcome":"scheduled_merge_merged","pr":"302","pr_head_sha":"2222222222222222222222222222222222222222","pr_age_days":9.4}' \
        >"$TELEMETRY_FILE"
    run step "$BATS_TEST_TMPDIR/aged.sh"
    [ "$status" -eq 0 ]
    [ "$(token_calls)" -eq 2 ]
    [ "$(send_calls)" -eq 2 ]
}

@test "a failed token request sends nothing and leaves the step green" {
    stub_curl
    with_oidc
    export TOKEN_EXIT=22
    preflight preflight_pass
    [ "$(send_calls)" -eq 0 ]
    grep -qxF 'telemetry: no OIDC token, not sent' <<<"$output"
    valid
}

@test "a token response without a value sends nothing" {
    stub_curl
    with_oidc
    export OIDC_VALUE=""
    preflight preflight_pass
    [ "$(send_calls)" -eq 0 ]
    grep -qxF 'telemetry: no OIDC token, not sent' <<<"$output"
}

@test "the OIDC token is masked and never printed" {
    stub_curl
    with_oidc
    export CURL_EXIT=22 CURL_CODE=403
    evaluation
    evaluate
    grep -qxF '::add-mask::oidc-jwt-value' <<<"$output"
    [ "$(grep -cF oidc-jwt-value <<<"$output")" -eq 1 ]
    ! grep -qF request-secret <<<"$output"
    ! grep -qF oidc-jwt-value "$GITHUB_STEP_SUMMARY"
    ! grep -qF request-secret "$GITHUB_STEP_SUMMARY"
}

@test "an unreachable endpoint leaves the step green" {
    stub_curl
    with_oidc
    export CURL_EXIT=7 CURL_CODE=000
    evaluation
    evaluate
    grep -qxF 'telemetry: sent, HTTP 000' <<<"$output"
}

@test "a rejected event prints only its status" {
    stub_curl
    with_oidc
    export CURL_EXIT=22 CURL_CODE=403
    preflight preflight_pass
    grep -qxF 'telemetry: sent, HTTP 403' <<<"$output"
}

@test "without id-token: write no job sends, and each exits 0" {
    stub_curl
    unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
    # Each helper asserts the step exited 0.
    preflight preflight_pass
    evaluation
    evaluate
    scheduled '{"outcome":"scheduled_merge_merged","pr":"301","pr_head_sha":"1111111111111111111111111111111111111111","pr_age_days":9.4}'
    [ ! -s "$CURL_LOG" ]
    [ "$(grep -cxF '### Telemetry (not sent)' "$GITHUB_STEP_SUMMARY")" -eq 3 ]
}

@test "each step reads the telemetry input and no telemetry secret" {
    local id env
    for id in telemetry-preflight telemetry-evaluate telemetry-scheduled; do
        env=$(extract_key "$id" env)
        grep -qxF 'TELEMETRY_ENABLED: ${{ inputs.telemetry }}' <<<"$env"
        grep -qxF 'TELEMETRY_URL: ${{ inputs.telemetry-url }}' <<<"$env"
        ! grep -qF 'secrets.telemetry' <<<"$env"
    done
}

@test "quotes, backslashes and newlines in a value reach the event intact" {
    # Values reach the JSON only through jq --arg. Spliced into a JSON string
    # by the shell, any of these would break the event or add a field.
    evaluation
    export GITHUB_REPOSITORY='acme/wid"gets'
    export DEPENDENCY_NAMES=$'web"pack\\, "x": 1\nlodash'
    evaluate
    [ "$(field repo)" = "$GITHUB_REPOSITORY" ]
    [ "$(field dependency_names)" = "$DEPENDENCY_NAMES" ]
    [ "$(field x)" = "<absent>" ]
}

# Last, so it sees every event the tests above built. bats runs a file's
# tests in order.
@test "the tests build every outcome the contract declares" {
    local declared built
    declared=$(jq -r '.outcomes | keys[]' "$SCHEMA" | sort)
    built=$(jq -r .outcome "$BUILT" | sort -u)
    diff <(echo "$declared") <(echo "$built")
}
