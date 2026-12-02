#!/usr/bin/env bats
# Tests for the `if:` wiring of the reusable workflow. Several of its
# security boundaries are step conditions rather than scripts: a step that
# stops checking the output it depends on runs every script test green and
# still merges what it should refuse. These tests read the conditions out of
# the YAML so a change to that wiring has to change a test too.

load helpers

setup_file() {
    export REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    # Guard the extractor against a silent miss. Gate 2's condition is
    # stable and folded, so it exercises the block form.
    grep -qF "steps.cvss.outputs.available == 'true'" <<<"$(extract_if gate2)"
}

# --- permissions (QAO-767) --------------------------------------------------

# Alerts are read with a token minted from the caller's App, or with
# secrets.token, so the workflow requests no alerts permission. A called workflow cannot hold a permission its caller did not
# grant, so requesting either scope would refuse to start some callers.
@test "the workflow requests no Dependabot alerts permission" {
    block=$(awk '/^permissions:/{p=1; next} p && /^[^ #]/{exit} p' "$WORKFLOW" | grep -v '^ *#')
    ! grep -q 'vulnerability-alerts' <<<"$block"
    ! grep -q 'security-events' <<<"$block"
}

# fetch-metadata's alert lookup is off, so it needs the token only to list
# the PR's commits. GITHUB_TOKEN can, and an alerts-only token cannot on a
# private repo. Handing it the secret broke every Dependabot run on private
# repos whose token was scoped to alerts alone.
@test "fetch-metadata gets GITHUB_TOKEN, never the token secret" {
    run extract_key meta with
    [ "$(grep -c '^github-token: \${{ github.token }}$' <<<"$output")" -eq 1 ]
    ! grep -q 'secrets\.' <<<"$output"
}

# --- fetch-metadata on both hosts (QAO-477) ---------------------------------

# github.a8c.com refuses to start a run whose files name an action it does
# not mirror, even in a skipped job or a skipped called workflow. Every v1.7
# run there failed at startup on `dependabot/fetch-metadata`. The path may
# appear only as a string the host-choosing step reads.
@test "no uses line names fetch-metadata directly" {
    ! grep -E '^[[:space:]]*-?[[:space:]]*uses:[[:space:]]+[^.[:space:]].*fetch-metadata' "$WORKFLOW"
}

@test "fetch-metadata runs from the local action the step before writes" {
    run extract_key meta uses
    [ "$output" = "./.dependabot-auto-merge/fetch-metadata" ]
    [ "$(grep -n 'id: meta-action$' "$WORKFLOW" | cut -d: -f1)" -lt "$(grep -n 'id: meta$' "$WORKFLOW" | cut -d: -f1)" ]
}

@test "each host gets its own fetch-metadata path at the same pinned commit" {
    run extract_key meta-action env
    grep -qF "ACTION_REF: \${{ github.server_url == 'https://github.com' && 'dependabot/fetch-metadata' || 'third-party-actions/dependabot-fetch-metadata' }}" <<<"$output"
    grep -qF 'ACTION_SHA: 25dd0e34f4fe68f24cc83900b1fe3fe149efef98 # v3.1.0' <<<"$output"
}

@test "commit verification is skipped on GitHub Enterprise Server only" {
    run extract_key meta with
    grep -qxF "skip-commit-verification: \${{ github.server_url != 'https://github.com' }}" <<<"$output"
}

# Write the local action as the step would for ACTION_REF $1, into a fresh
# workspace, and print the file.
write_meta_action() {
    local ws="$BATS_TEST_TMPDIR/ws"
    rm -rf "$ws" && mkdir -p "$ws"
    GITHUB_WORKSPACE="$ws" ACTION_REF="$1" \
        ACTION_SHA=25dd0e34f4fe68f24cc83900b1fe3fe149efef98 \
        bash -e -o pipefail <(extract_run meta-action)
    cat "$ws/.dependabot-auto-merge/fetch-metadata/action.yml"
}

@test "the local action pins the chosen path and passes the inputs through" {
    run write_meta_action third-party-actions/dependabot-fetch-metadata
    [ "$status" -eq 0 ]
    grep -qxF '        - uses: third-party-actions/dependabot-fetch-metadata@25dd0e34f4fe68f24cc83900b1fe3fe149efef98' <<<"$output"
    grep -qxF '              compat-lookup: true' <<<"$output"
    grep -qxF '              github-token: ${{ inputs.github-token }}' <<<"$output"
    grep -qxF '              skip-commit-verification: ${{ inputs.skip-commit-verification }}' <<<"$output"
    # The alert lookup stays off by omission.
    ! grep -q 'alert-lookup' <<<"$output"
}

@test "the local action exposes every fetch-metadata output the gates read" {
    run write_meta_action dependabot/fetch-metadata
    [ "$status" -eq 0 ]
    grep -qxF '        - uses: dependabot/fetch-metadata@25dd0e34f4fe68f24cc83900b1fe3fe149efef98' <<<"$output"
    used=$(grep -oE 'steps\.meta\.outputs\.[a-z-]+' "$WORKFLOW" | sed 's/.*\.//' | sort -u)
    [ -n "$used" ]
    for out in $used; do
        grep -qxF "    $out:" <<<"$output"
        grep -qxF "        value: \${{ steps.meta.outputs.$out }}" <<<"$output"
    done
}

@test "the PR is evaluated without waiting on a metadata job" {
    run awk '/^    evaluate-pr:/{p=1} p && /^ +needs:/{print; exit}' "$WORKFLOW"
    [ "$output" = "        needs: preflight" ]
    ! grep -qE '^    metadata(-ghes)?:' "$WORKFLOW"
}

# --- GitHub App alerts token (QAO-477) -------------------------------------

# Print the step whose id is $1, from its `- ` line to the next step.
step_block() {
    awk -v id="$1" '
        /^ +- (name|uses|id|run):/ { if (hit) exit; buf = "" }
        { buf = buf $0 "\n" }
        $0 ~ "^ +id: " id "$" { hit = 1 }
        hit && !printed { printf "%s", buf; printed = 1; next }
        hit { print }
    ' "$WORKFLOW"
}

@test "the App token is minted with the pinned action" {
    # Pinned to a full commit SHA with its release in a comment, the shape
    # Dependabot updates. Not one exact SHA, or every bump of the action
    # fails this test until someone edits it.
    run step_block app-token
    grep -qE '^ +uses: actions/create-github-app-token@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$' <<<"$output"
}

@test "the App token reads Dependabot alerts in this repository only" {
    run extract_key app-token with
    [ "$(grep -c 'permission-' <<<"$output")" -eq 1 ]
    grep -qF 'permission-vulnerability-alerts: read' <<<"$output"
    grep -qF 'repositories: ${{ github.event.repository.name }}' <<<"$output"
    grep -qF 'owner: ${{ github.repository_owner }}' <<<"$output"
}

@test "the App token is minted only when both App secrets are passed" {
    grep -qF "APP_CONFIGURED: \${{ secrets.app-client-id != '' && secrets.app-private-key != '' }}" "$WORKFLOW"
    grep -qF "env.APP_CONFIGURED == 'true'" <<<"$(extract_if app-token)"
}

# Minting costs an API call and a token on every evaluation, so it runs only
# when the alerts lookup will.
@test "the App token is minted only when the alerts lookup runs" {
    fallback=$(extract_if gate1-fallback)
    mint=$(extract_if app-token)
    [ -n "$fallback" ] && [ -n "$mint" ]
    while IFS= read -r line; do
        grep -qF "$line" <<<"$mint"
    done <<<"$fallback"
}

@test "the App token is minted before the alerts lookup" {
    mint=$(grep -n '^ *id: app-token$' "$WORKFLOW" | cut -d: -f1)
    fallback=$(grep -n '^ *id: gate1-fallback$' "$WORKFLOW" | cut -d: -f1)
    [ -n "$mint" ] && [ -n "$fallback" ]
    [ "$mint" -lt "$fallback" ]
}

@test "the alerts lookup prefers the App token, then the token secret, then GITHUB_TOKEN" {
    run extract_key gate1-fallback env
    [ "$(grep -cF 'GH_TOKEN: ${{ steps.app-token.outputs.token || secrets.token || github.token }}' <<<"$output")" -eq 1 ]
    [ "$(grep -cF 'GH_ENTERPRISE_TOKEN: ${{ steps.app-token.outputs.token || secrets.token || github.token }}' <<<"$output")" -eq 1 ]
}

@test "only the alerts lookup receives the App token" {
    [ "$(grep -c 'steps.app-token.outputs.token' "$WORKFLOW")" -eq 2 ]
    [ "$(step_block gate1-fallback | grep -c 'steps.app-token.outputs.token')" -eq 2 ]
}

# The token reaches the step as GH_TOKEN, which gh reads without printing.
# A step that echoed it, or wrote it to GITHUB_ENV or GITHUB_OUTPUT, would
# put a live credential in the log or hand it to every later step.
@test "nothing prints or exports the App token" {
    ! grep -qE '(echo|printf).*(GH_TOKEN|GH_ENTERPRISE_TOKEN|app-token)' "$WORKFLOW"
    ! grep -qE '(GH_TOKEN|GH_ENTERPRISE_TOKEN).*>> *"?\$(GITHUB_ENV|GITHUB_OUTPUT)' "$WORKFLOW"
    ! grep -qE 'outputs:.*app-token|: \$\{\{ *steps\.app-token\.outputs\.token *\}\}$' "$WORKFLOW"
}

# --- fast-track detection (QAO-765) ---------------------------------------

@test "the fast-track detection runs on every evaluation" {
    # extract_if prints nothing for a missing id as well as for a missing
    # condition, so check the step exists first.
    grep -q '^ *id: fast-track$' "$WORKFLOW"
    [ -z "$(extract_if fast-track)" ]
}

@test "the audit comment follows a detected fast-track only" {
    run extract_if fast-track-audit
    [ "$status" -eq 0 ]
    [ "$output" = "steps.fast-track.outputs.active == 'true'" ]
}

@test "the gates run unless a person enabled auto-merge" {
    grep -qF "steps.fast-track.outputs.active != 'true'" <<<"$(extract_if gate1)"
}

@test "nothing authorizes the fast-track label any more" {
    # The label is a marker. A condition that keys on it would hand merge
    # power back to anyone who can apply a label.
    ! grep -q 'fast-track-auth' "$WORKFLOW"
    ! grep -qF 'contains(github.event.pull_request.labels.*.name, inputs.fast-track-label)' "$WORKFLOW"
}

@test "the documented caller subscribes to auto-merge being enabled" {
    grep -qF 'types: [opened, synchronize, reopened, labeled, auto_merge_enabled]' "$REPO_ROOT/README.md"
}

# --- eligibility evidence (QAO-766) ---------------------------------------

@test "every evaluation that did not fast-track records its verdict" {
    # always(), so an evaluation that errors part-way still withdraws
    # evidence an earlier run recorded for the same commit.
    run extract_if record-eligibility
    [ "$output" = "always() && steps.fast-track.outputs.active != 'true'" ]
}

@test "a recorded pass depends on the job status" {
    # The script checks JOB_STATUS, so it has to be wired to job.status.
    grep -qF 'JOB_STATUS: ${{ job.status }}' "$WORKFLOW"
}

@test "the scheduled merge runs under pipefail" {
    grep -A4 '^ *id: scheduled-merge$' "$WORKFLOW" | grep -q '^ *shell: bash$'
}

@test "the workflow token can write commit statuses" {
    grep -qx '    statuses: write' "$WORKFLOW"
}

# --- merge boundary (QAO-768) --------------------------------------------

# Print the lines of job $1, from its key up to the next job's key.
job_block() {
    awk -v job="$1" '
        $0 ~ "^    " job ":$" { injob = 1; next }
        injob && /^    [A-Za-z0-9_-]+:$/ { exit }
        injob { print }
    ' "$WORKFLOW"
}

@test "no event is filtered on the label it removes" {
    # The fast-track label is a marker, so its removal means nothing and
    # the jobs must not read the removed label at all.
    for job in preflight evaluate-pr; do
        ! grep -qF "github.event.label" <<<"$(job_block "$job")"
    done
}

@test "evaluations of the same PR never run at the same time" {
    block=$(job_block evaluate-pr)
    grep -qE '^        concurrency:$' <<<"$block"
    grep -qF 'group: ' <<<"$block"
    grep -qF 'github.event.pull_request.number' <<<"$(grep -F 'group: ' <<<"$block")"
    # false: a newer evaluation waits for the running one instead of
    # cancelling it half-way through withdrawing evidence.
    grep -qE '^            cancel-in-progress: false$' <<<"$block"
}

@test "nothing in the workflow enables or disables auto-merge" {
    # The scheduled merge merges directly. Only a person turns auto-merge on.
    # Only real calls count. Preflight's messages still name `--auto`,
    # because a person's fast-track needs the repository setting.
    grep -qE 'gh pr merge "' "$WORKFLOW"
    ! grep -E 'gh pr merge "' "$WORKFLOW" | grep -qE -- '--auto|--disable-auto'
}

# SecEx runners read egress rules from the caller, so the README caller must
# carry the same value as this workflow, including the badges host.
@test "the README caller carries the workflow's SECEX_EGRESS_RULES" {
    local want readme
    want=$(grep -E "^    SECEX_EGRESS_RULES:" "$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml")
    readme=$(awk '/^# \.github\/workflows\/dependabot-auto-merge\.yml$/{on=1} on&&/^```$/{exit} on' "$REPO_ROOT/README.md")
    [[ $want == *"dependabot-badges.githubapp.com"* ]]
    grep -qxF -- "$want" <<<"$readme"
    grep -qxF -- "$want" "$REPO_ROOT/.github/workflows/dependabot-auto-merge-self.yml"
}

# --- merge mode (QAO-697) ---------------------------------------------------

# The scheduled job is the only path that merges without a person, so the
# mode has to gate it. Exactly unattended, so a typo never merges.
@test "the scheduled merge runs in unattended mode only" {
    grep -A6 '^    scheduled-merge:$' "$WORKFLOW" \
        | grep -qxF "        if: inputs.event-name == 'schedule' && inputs.merge-mode == 'unattended'"
}

@test "a human-only schedule run skips preflight, and any other mode reaches it" {
    block=$(job_block preflight)
    grep -qF "(inputs.event-name == 'schedule' && inputs.merge-mode != 'human-only') ||" <<<"$block"
}

# The mode may decide whether label-pending comments (QAO-842), and the
# telemetry step reports it. Nothing else in evaluate-pr reads it. The job,
# every gate, both labels and the recorded verdict run the same in both modes,
# so no `if:` in the job reads the mode.
@test "the gates run whatever the merge mode" {
    block=$(job_block evaluate-pr)
    # Two readers: label-pending, to decide whether to comment, and the
    # telemetry step, to report the mode.
    [ "$(grep -cF 'merge-mode' <<<"$block")" -eq 2 ]
    grep -qxF 'MERGE_MODE: ${{ inputs.merge-mode }}' <<<"$(extract_key label-pending env)"
    grep -qxF 'MERGE_MODE: ${{ inputs.merge-mode }}' <<<"$(extract_key telemetry-evaluate env)"
    # The job condition, and every step condition in the job.
    ! grep -E '^ +if:' <<<"$block" | grep -qiE 'merge-mode|merge_mode'
    ids=$(sed -n 's/^ *id: //p' <<<"$block")
    [ -n "$ids" ]
    for id in $ids; do
        ! extract_if "$id" | grep -qiE 'merge-mode|merge_mode'
    done
}

@test "preflight reads the merge mode" {
    run extract_key preflight-checks env
    grep -qxF 'MERGE_MODE: ${{ inputs.merge-mode }}' <<<"$output"
}

# --- Gate 4, no major version bump (QAO-937) --------------------------------

@test "Gate 4 runs for every PR that clears Gate 2, as Gate 3 does" {
    gate4=$(extract_if update-type)
    [ -n "$gate4" ]
    [ "$gate4" = "$(extract_if gate3)" ]
}

@test "Gate 4 reads fetch-metadata's update-type and every updated dependency" {
    run extract_key update-type env
    grep -qxF 'UPDATE_TYPE: ${{ steps.meta.outputs.update-type }}' <<<"$output"
    grep -qxF 'UPDATED_DEPENDENCIES: ${{ steps.meta.outputs.updated-dependencies-json }}' <<<"$output"
}

@test "a failed Gate 4 routes the PR to review with its reason" {
    grep -qF "steps.update-type.outputs.pass == 'false'" <<<"$(extract_if label-review)"
    run extract_key label-review env
    grep -qxF 'MAJOR_PASS: ${{ steps.update-type.outputs.pass }}' <<<"$output"
    grep -qxF 'MAJOR_REASON: ${{ steps.update-type.outputs.reason }}' <<<"$output"
}

@test "a PR is marked pending only on Gate 4's own pass" {
    # A skipped Gate 4 has no pass output, so `!= 'false'` would fail open.
    grep -qF "steps.update-type.outputs.pass == 'true'" <<<"$(extract_if label-pending)"
}

@test "eligibility and telemetry read Gate 4's pass" {
    grep -qxF 'MAJOR_PASS: ${{ steps.update-type.outputs.pass }}' <<<"$(extract_key record-eligibility env)"
    grep -qxF 'MAJOR_PASS: ${{ steps.update-type.outputs.pass }}' <<<"$(extract_key telemetry-evaluate env)"
    grep -qxF 'O_MAJOR: ${{ steps.update-type.outcome }}' <<<"$(extract_key telemetry-evaluate env)"
}

# --- failing security PR notice (QAO-934) -----------------------------------

# Only human-only mode needs it, since there a security fix that fails CI
# waits on a person who may never look. Unattended mode, preflight and the
# scheduled merge are unchanged.
@test "the failing-PR notice runs on a human-only schedule only" {
    grep -A4 '^    notify-failing:$' "$WORKFLOW" \
        | grep -qxF "        if: inputs.event-name == 'schedule' && inputs.merge-mode == 'human-only'"
    ! grep -qE '^ +needs:' <<<"$(job_block notify-failing)"
}

# The checks are read without a checks permission, so no caller needs a new
# grant. A job-level block could only ask for one the caller may not give.
@test "the failing-PR notice asks for no permission of its own" {
    ! grep -qE '^        permissions:' <<<"$(job_block notify-failing)"
    ! grep -qE '^ +checks:' "$WORKFLOW"
}

@test "only the notice's alerts read receives its App token" {
    [ "$(grep -c 'steps.notify-app-token.outputs.token' "$WORKFLOW")" -eq 2 ]
    [ "$(step_block failing-alerts | grep -c 'steps.notify-app-token.outputs.token')" -eq 2 ]
    run extract_key failing-alerts env
    grep -qxF 'GH_TOKEN: ${{ steps.notify-app-token.outputs.token || secrets.token || github.token }}' <<<"$output"
}

@test "the notice's App token reads Dependabot alerts in this repository only" {
    run extract_key notify-app-token with
    grep -qxF 'permission-vulnerability-alerts: read' <<<"$output"
    grep -qxF 'repositories: ${{ steps.repo-name.outputs.name }}' <<<"$output"
    [ "$(grep -c '^permission-' <<<"$output")" -eq 1 ]
}

@test "the notice reads alerts and comments only when a PR fails" {
    for id in repo-name notify-app-token failing-alerts notify-failing; do
        extract_if "$id" | grep -qF "steps.failing-prs.outputs.any == 'true'"
    done
}
