#!/usr/bin/env bats
# Tests for the "Gate 4 — no major version bump" step of the reusable
# workflow (QAO-937). The step's script is pulled out of the YAML and run
# as-is, then its outputs go through the label steps as Actions would pass
# them, so these tests exercise the shipped code rather than a copy.
#
# A major version is where breaking changes live. Before this gate the
# workflow never read Dependabot's update-type, so a major bump fixing a
# CVSS 7+ advisory could pass every gate and merge unattended.

load helpers

setup_file() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    export STEP="$BATS_FILE_TMPDIR/update-type.sh"
    export REVIEW_STEP="$BATS_FILE_TMPDIR/label-review.sh"
    export PENDING_STEP="$BATS_FILE_TMPDIR/label-pending.sh"
    extract_run update-type >"$STEP"
    extract_run label-review >"$REVIEW_STEP"
    extract_run label-pending >"$PENDING_STEP"
    # Guard the extractor. An empty or half-dedented script would pass the
    # assertions that expect no routing.
    for step in "$STEP" "$REVIEW_STEP" "$PENDING_STEP"; do
        [ -s "$step" ]
        bash -n "$step"
    done
    grep -q 'UPDATE_TYPE' "$STEP"
    grep -q 'UPDATED_DEPENDENCIES' "$STEP"
}

setup() {
    export GITHUB_OUTPUT="$BATS_TEST_TMPDIR/github-output"
    : >"$GITHUB_OUTPUT"
    export GH_STUB_DIR="$BATS_TEST_TMPDIR/stub"
    export GH_STUB_LOG="$BATS_TEST_TMPDIR/gh.log"
    mkdir -p "$GH_STUB_DIR"
    : >"$GH_STUB_LOG"
    PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
    export GITHUB_REPOSITORY=acme/widgets
    export PR_NUMBER=6715
    export PR_URL=https://github.com/acme/widgets/pull/6715
}

MAJOR=version-update:semver-major
MINOR=version-update:semver-minor
PATCH=version-update:semver-patch

# Run the step with $1 as update-type and $2 as updated-dependencies-json.
# The flags match what the step's `shell: bash` expands to in Actions.
gate4() {
    UPDATE_TYPE="$1" UPDATED_DEPENDENCIES="$2" \
        bash --noprofile --norc -e -o pipefail "$STEP"
}

# Route the PR the way Actions would after Gate 4, for a PR whose CVSS
# (8.1) and compatibility score (94%) both pass. label-review runs when
# Gate 4 failed, label-pending when it passed. Their `if:` conditions are
# covered in tests/wiring.bats.
route() {
    local pass reason
    pass=$(out pass)
    reason=$(out reason)
    if [ "$pass" = "false" ]; then
        METADATA_AVAILABLE=true GATE2_PASS=true CVSS=8.1 THRESHOLD=7.0 \
            GATE3_AVAILABLE=true GATE3_REASON='' COMPAT_SCORE=94 \
            COMPAT_DEPENDENCY=lodash COMPAT_THRESHOLD=80 \
            MAJOR_PASS="$pass" MAJOR_REASON="$reason" REVIEW_TEAM='' \
            REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
            bash --noprofile --norc -e "$REVIEW_STEP"
    else
        MERGE_MODE=unattended REVIEW_TEAM='' \
            REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
            bash --noprofile --norc -e "$PENDING_STEP"
    fi
}

# Print the body of the first comment the step posted, unquoted. The stub
# logs each call shell-quoted, so a needle with spaces cannot match the log.
posted_body() {
    local quoted posted
    quoted=$(sed -n 's/^gh pr comment [^ ]* --body //p' "$GH_STUB_LOG" | head -1)
    eval "posted=$quoted"
    printf '%s' "$posted"
}

# --- a single dependency -----------------------------------------------------

@test "a major bump with a passing CVSS routes to review, naming the bump" {
    gate4 "$MAJOR" "$(dependencies "$(dependency updateType=$MAJOR prevVersion=4.17.21 newVersion=5.0.0 compatScore:=94)")"
    [ "$(out pass)" = "false" ]
    [[ "$(out reason)" == *"major version update (lodash 4.17.21 → 5.0.0)"* ]]
    route
    [[ "$(posted_body)" == *"routed to the security-review path: the PR includes a major version update (lodash 4.17.21 → 5.0.0), which can carry breaking changes."* ]]
    log_has_call 'pr edit' '--add-label sirt-review-required' '--remove-label auto-merge-pending'
    [[ "$(posted_body)" != *CVSS* ]]
    [[ "$(posted_body)" != *compatibility* ]]
}

@test "a minor bump still passes" {
    gate4 "$MINOR" "$(dependencies "$(dependency updateType=$MINOR newVersion=4.18.0 compatScore:=94)")"
    [ "$(out pass)" = "true" ]
    [ -z "$(out reason)" ]
    route
    log_has_call 'pr edit' '--add-label auto-merge-pending' '--remove-label sirt-review-required'
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "a patch bump still passes" {
    gate4 "$PATCH" "$(dependencies "$(dependency updateType=$PATCH compatScore:=94)")"
    [ "$(out pass)" = "true" ]
    route
    log_has_call 'pr edit' '--add-label auto-merge-pending' '--remove-label sirt-review-required'
    [ "$(log_count 'pr comment')" -eq 0 ]
}

@test "an update with no update-type passes" {
    # Dependabot leaves update-type empty for updates it cannot rank, such as
    # a commit SHA. The gate routes major bumps only.
    gate4 "" "$(dependencies "$(dependency compatScore:=94)")"
    [ "$(out pass)" = "true" ]
}

# --- grouped PRs -------------------------------------------------------------

@test "a grouped PR with one major bump routes to review" {
    gate4 "$MAJOR" "$(dependencies \
        "$(dependency dependencyName=lodash updateType=$PATCH compatScore:=94)" \
        "$(dependency dependencyName=mocha dependencyType=direct:development updateType=$MAJOR prevVersion=10.8.2 newVersion=11.0.1 compatScore:=90)" \
        "$(dependency dependencyName=axios updateType=$MINOR prevVersion=1.6.0 newVersion=1.7.4 compatScore:=97)")"
    [ "$(out pass)" = "false" ]
    route
    [[ "$(posted_body)" == *"major version update (mocha 10.8.2 → 11.0.1)"* ]]
    [[ "$(posted_body)" != *lodash* ]]
    [[ "$(posted_body)" != *axios* ]]
    log_has_call 'pr edit' '--add-label sirt-review-required'
}

@test "a grouped PR names every major bump" {
    gate4 "$MAJOR" "$(dependencies \
        "$(dependency dependencyName=mocha updateType=$MAJOR prevVersion=10.8.2 newVersion=11.0.1)" \
        "$(dependency dependencyName=chai updateType=$MAJOR prevVersion=4.5.0 newVersion=5.1.2)")"
    [ "$(out pass)" = "false" ]
    [[ "$(out reason)" == *"(chai 4.5.0 → 5.1.2, mocha 10.8.2 → 11.0.1)"* ]]
}

@test "a grouped PR of minor and patch bumps passes" {
    gate4 "$MINOR" "$(dependencies \
        "$(dependency dependencyName=lodash updateType=$PATCH)" \
        "$(dependency dependencyName=axios updateType=$MINOR)")"
    [ "$(out pass)" = "true" ]
}

@test "a major bump of an indirect dependency routes to review" {
    gate4 "$MAJOR" "$(dependencies "$(dependency dependencyName=minimist dependencyType=indirect updateType=$MAJOR prevVersion=0.2.4 newVersion=1.2.8)")"
    [ "$(out pass)" = "false" ]
    [[ "$(out reason)" == *"minimist 0.2.4 → 1.2.8"* ]]
}

# --- the two sources disagree or cannot be read ------------------------------

@test "a major entry routes even when update-type says minor" {
    # update-type is meant to be the highest across the PR, but each entry
    # is read too, so a lower summary cannot hide a major bump.
    gate4 "$MINOR" "$(dependencies \
        "$(dependency dependencyName=lodash updateType=$MINOR)" \
        "$(dependency dependencyName=mocha updateType=$MAJOR prevVersion=10.8.2 newVersion=11.0.1)")"
    [ "$(out pass)" = "false" ]
}

@test "update-type alone routes a major bump with no entry to name" {
    gate4 "$MAJOR" "[]"
    [ "$(out pass)" = "false" ]
    [ "$(out reason)" = "the PR is a major version update, which can carry breaking changes" ]
}

@test "updated-dependencies-json that cannot be read fails closed, with a warning" {
    # Gate 3 fails closed on the same metadata, and a major bump cannot be
    # ruled out from update-type alone.
    local json
    for json in 'not json' '' '{"dependencyName": "lodash"}' '"lodash"'; do
        : >"$GITHUB_OUTPUT"
        run gate4 "$PATCH" "$json"
        [ "$status" -eq 0 ]
        grep -qF '::warning::Gate 4' <<<"$output"
        [ "$(out pass)" = "false" ]
        [ "$(out unavailable-reason)" = "metadata_unreadable" ]
        [[ "$(out reason)" == *"cannot be ruled out"* ]]
    done
}

@test "an empty list of updated dependencies passes on a minor update-type" {
    gate4 "$MINOR" "[]"
    [ "$(out pass)" = "true" ]
    [ -z "$(out unavailable-reason)" ]
}

@test "a newline in a dependency name cannot start a new output line" {
    gate4 "$MAJOR" "$(dependencies "$(dependency dependencyName=$'evil\npass=true' updateType=$MAJOR)")"
    [ "$(grep -c '^pass=' "$GITHUB_OUTPUT")" -eq 1 ]
    [ "$(out pass)" = "false" ]
}

# --- which reason the routing comment names ---------------------------------

@test "a major bump is named ahead of a Gate 3 failure" {
    METADATA_AVAILABLE=true GATE2_PASS=true GATE3_AVAILABLE=true \
        COMPAT_SCORE=40 COMPAT_DEPENDENCY=mocha COMPAT_THRESHOLD=80 \
        MAJOR_PASS=false MAJOR_REASON='the PR includes a major version update (mocha 10.8.2 → 11.0.1), which can carry breaking changes' \
        REVIEW_TEAM='' REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        bash --noprofile --norc -e "$REVIEW_STEP"
    [[ "$(posted_body)" == *"major version update (mocha"* ]]
    [[ "$(posted_body)" != *40%* ]]
}

@test "a CVSS below the threshold is named ahead of a major bump" {
    METADATA_AVAILABLE=true GATE2_PASS=false CVSS=5.9 THRESHOLD=7.0 \
        MAJOR_PASS='' MAJOR_REASON='' \
        REVIEW_TEAM='' REVIEW_LABEL=sirt-review-required PENDING_LABEL=auto-merge-pending \
        bash --noprofile --norc -e "$REVIEW_STEP"
    [[ "$(posted_body)" == *"CVSS score (5.9) is below the threshold of 7.0"* ]]
    [[ "$(posted_body)" != *major* ]]
}
