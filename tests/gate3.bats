#!/usr/bin/env bats
# Tests for the "Gate 3 — compatibility score" step of the reusable
# workflow. The step's script is pulled out of the YAML and run as-is, so
# these tests exercise the shipped code rather than a copy that can drift.
#
# Whether the gate applies comes from fetch-metadata's dependency-type, not
# from whether PR metadata named an advisory. With the alert lookup on, an
# indirect dependency can carry a GHSA ID and a direct one can arrive
# without one, so the old inference skipped the check for exactly the direct
# dependencies the alerts fallback recovered.

load helpers

setup_file() {
    REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
    export WORKFLOW="$REPO_ROOT/.github/workflows/dependabot-auto-merge.yml"
    export STEP="$BATS_FILE_TMPDIR/gate3.sh"
    extract_run gate3 >"$STEP"
    # Guard the extractor the same way cvss.bats does. An empty or
    # half-dedented script would pass every assertion below.
    [ -s "$STEP" ]
    bash -n "$STEP"
    grep -q 'THRESHOLD' "$STEP"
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
}

FILES_KEY="GET_repos_acme_widgets_pulls_6715_files_per_page_100"

# Serve $1 as the PR's changed files, as `gh api --paginate` prints them.
files() {
    printf '%s' "$1" >"$GH_STUB_DIR/$FILES_KEY"
}

# One entry of the pull request files API: $1 = filename, $2 = patch. With
# no patch the entry has none, as GitHub sends a diff too large to show.
file() {
    if [ $# -gt 1 ]; then
        jq -nc --arg f "$1" --arg p "$2" '{filename: $f, status: "modified", patch: $p}'
    else
        jq -nc --arg f "$1" '{filename: $f, status: "modified"}'
    fi
}

# Run the step with $1 as dependency-type, $2 as updated-dependencies-json
# and $3 as the threshold (default 80). The flags match what the step's
# `shell: bash` expands to in Actions. A test that serves no files gets a PR
# that changes no manifest, so the score tests see only the scores.
gate3() {
    [ -f "$GH_STUB_DIR/$FILES_KEY" ] || [ -f "$GH_STUB_DIR/$FILES_KEY.err" ] || files '[]'
    DEPENDENCY_TYPE="$1" UPDATED_DEPENDENCIES="$2" THRESHOLD="${3:-80}" \
        bash --noprofile --norc -e -o pipefail "$STEP"
}

# --- which PRs the gate applies to ------------------------------------------

@test "an indirect-only PR that changes only the lockfile passes without a score" {
    # fetch-metadata cannot score transitive dependencies. The age gate is
    # their timing safeguard.
    files "[$(file package-lock.json '@@ -1,3 +1,3 @@
     "node_modules/minimist": {
-      "version": "1.2.5",
+      "version": "1.2.8",')]"
    gate3 indirect "$(dependencies "$(dependency dependencyName=minimist dependencyType=indirect compatScore:=0)")"
    [ "$(out pass)" = "true" ]
    [ -z "$(out reason)" ]
    log_has_call 'gh api' --paginate repos/acme/widgets/pulls/6715/files per_page=100
}

@test "direct dependencies get the check" {
    for type in direct:production direct:development; do
        : >"$GITHUB_OUTPUT"
        gate3 "$type" "$(dependencies "$(dependency dependencyType="$type" compatScore:=0)")"
        [ "$(out pass)" = "false" ]
    done
}

@test "an unknown or missing dependency type still gets the check" {
    # fetch-metadata reports `unknown` when it cannot classify. Failing to
    # classify a PR must not be a way around the gate.
    for type in unknown ''; do
        : >"$GITHUB_OUTPUT"
        gate3 "$type" "$(dependencies "$(dependency dependencyType="$type" compatScore:=0)")"
        [ "$(out pass)" = "false" ]
        [ "$(out available)" = "false" ]
    done
}

# --- direct changes fetch-metadata did not list -----------------------------

# baymax#128: to fix serialize-javascript (indirect, through mocha),
# Dependabot also raised mocha a major and hubot-redis-brain a minor in
# package.json. fetch-metadata listed serialize-javascript only, as indirect,
# so the gate skipped and the PR went pending. The files fixture is the real
# API response, trimmed to the fields the step reads. GitHub sent no patch
# for the lockfile there either.
@test "baymax#128: unlisted direct changes in package.json route to review" {
    files "$(cat "$BATS_TEST_DIRNAME/Fixtures/gate3/baymax-128-files.json")"
    gate3 indirect "$(dependencies "$(dependency dependencyName=serialize-javascript \
        dependencyType=indirect prevVersion=6.0.2 newVersion=7.0.5 compatScore:=0)")"
    [ "$(out pass)" = "false" ]
    [ "$(out available)" = "false" ]
    reason=$(out reason)
    [[ $reason == *"package.json (hubot-redis-brain ^1.0.0 → ^1.1.6, mocha ^10.8.2 → ^12.0.3)"* ]]
    [[ $reason == *"no compatibility score"* ]]
    [[ $reason != *serialize-javascript* ]]
}

@test "a direct PR also fails closed on an unlisted direct change" {
    files "[$(file package.json '@@ -5,8 +5,8 @@
   "dependencies": {
-    "lodash": "4.17.20",
+    "lodash": "4.17.21",
-    "minimist": "1.2.5"
+    "minimist": "1.2.8"
   },')]"
    gate3 direct:production "$(dependencies "$(dependency compatScore:=95)")"
    [ "$(out pass)" = "false" ]
    [[ $(out reason) == *"minimist 1.2.5 → 1.2.8"* ]]
    [[ $(out reason) != *lodash* ]]
}

@test "a listed direct change passes on its score" {
    files "[$(file package.json '@@ -5,7 +5,7 @@
   "dependencies": {
-    "lodash": "4.17.20",
+    "lodash": "4.17.21",
   },')]"
    gate3 direct:production "$(dependencies "$(dependency compatScore:=95)")"
    [ "$(out pass)" = "true" ]
    [ -z "$(out reason)" ]
}

@test "composer.json in a subdirectory is read too" {
    files "[$(file plugins/foo/composer.json '@@ -3,6 +3,6 @@
     "require": {
         "php": ">=8.1",
-        "guzzlehttp/guzzle": "^6.5",
+        "guzzlehttp/guzzle": "^7.8",
         "monolog/monolog": "^2.0"')]"
    gate3 indirect "$(dependencies "$(dependency dependencyName=guzzlehttp/psr7 \
        dependencyType=indirect packageEcosystem=composer compatScore:=0)")"
    [ "$(out pass)" = "false" ]
    [[ $(out reason) == *"plugins/foo/composer.json (guzzlehttp/guzzle ^6.5 → ^7.8)"* ]]
}

@test "a hunk without a block header still counts dependency entries" {
    # Hunks carry three lines of context, so a change deep in a long
    # dependencies block shows no header. baymax#128 is this case.
    files "[$(file package.json '@@ -20,3 +20,3 @@
     "a": "^1.0.0",
-    "b": "^1.0.0",
+    "b": "^2.0.0",')]"
    gate3 direct:production "$(dependencies "$(dependency compatScore:=95)")"
    [ "$(out pass)" = "false" ]
    [[ $(out reason) == *"b ^1.0.0 → ^2.0.0"* ]]
}

@test "added and removed dependencies count as changes" {
    files "[$(file package.json '@@ -5,3 +5,3 @@
   "dependencies": {
-    "left-pad": "^1.0.0",
+    "right-pad": "^1.0.0",')]"
    gate3 direct:production "$(dependencies "$(dependency compatScore:=95)")"
    [ "$(out pass)" = "false" ]
    [[ $(out reason) == *"left-pad ^1.0.0 removed"* ]]
    [[ $(out reason) == *"right-pad added at ^1.0.0"* ]]
}

@test "a nested override counts as a dependency change" {
    files "[$(file package.json '@@ -9,5 +9,5 @@
   "overrides": {
     "mocha": {
-      "minimist": "1.2.5"
+      "minimist": "1.2.8"
     }')]"
    gate3 direct:production "$(dependencies "$(dependency compatScore:=95)")"
    [ "$(out pass)" = "false" ]
    [[ $(out reason) == *"minimist 1.2.5 → 1.2.8"* ]]
}

@test "the package version and scripts are not dependency changes" {
    # A version bump outside any visible block is package metadata, and a
    # line under a visible scripts header is a command, not a dependency.
    files "[$(file package.json '@@ -1,4 +1,4 @@
 {
   "name": "widgets",
-  "version": "1.0.0",
+  "version": "1.0.1",
@@ -8,4 +8,4 @@
   "scripts": {
-    "test": "mocha",
+    "test": "mocha --exit",
   },')]"
    gate3 direct:production "$(dependencies "$(dependency compatScore:=95)")"
    [ "$(out pass)" = "true" ]
    [ -z "$(out reason)" ]
}

@test "an indirect PR that changes a manifest fails closed even when nothing is named" {
    # The patch reading found no dependency in the change, but an
    # indirect-only PR has no reason to touch the manifest, so a miss in the
    # reading must not reopen the shortcut.
    files "[$(file package.json '@@ -1,3 +1,3 @@
-  "version": "1.0.0",
+  "version": "1.0.1",')]"
    gate3 indirect "$(dependencies "$(dependency dependencyType=indirect compatScore:=0)")"
    [ "$(out pass)" = "false" ]
    [[ $(out reason) == *"changes package.json, but fetch-metadata lists only indirect"* ]]
    [ "$(out unavailable-reason)" = "indirect_manifest_change" ]
}

@test "a manifest with no patch fails closed" {
    # GitHub omits the patch for a diff too large to show.
    files "[$(file package-lock.json),$(file package.json)]"
    gate3 indirect "$(dependencies "$(dependency dependencyType=indirect compatScore:=0)")"
    [ "$(out pass)" = "false" ]
    [ "$(out available)" = "false" ]
    [[ $(out reason) == *"GitHub sent no diff for package.json"* ]]
    [[ $(out reason) != *package-lock.json* ]]
    [ "$(out unavailable-reason)" = "manifest_diff_missing" ]
}

@test "a failed files lookup fails closed" {
    echo "HTTP 502: Bad Gateway" >"$GH_STUB_DIR/$FILES_KEY.err"
    run gate3 indirect "$(dependencies "$(dependency dependencyType=indirect compatScore:=0)")"
    [ "$status" -eq 0 ]
    [ "$(out pass)" = "false" ]
    [ "$(out available)" = "false" ]
    [[ $(out reason) == *"changed files in the PR could not be read"* ]]
    [ "$(out unavailable-reason)" = "pr_files_unreadable" ]
}

@test "an unreadable files response fails closed" {
    for body in 'not json' '{"message": "Not Found"}'; do
        : >"$GITHUB_OUTPUT"
        files "$body"
        run gate3 indirect "$(dependencies "$(dependency dependencyType=indirect compatScore:=0)")"
        [ "$status" -eq 0 ]
        [ "$(out pass)" = "false" ]
        [[ $(out reason) == *"could not be read"* ]]
        [ "$(out unavailable-reason)" = "pr_files_unreadable" ]
    done
}

@test "every page of files is read" {
    # --paginate prints one array per page, back to back.
    files "[$(file README.md '@@ -1 +1 @@')][$(file package.json '@@ -5,3 +5,3 @@
   "dependencies": {
-    "minimist": "1.2.5",
+    "minimist": "1.2.8",')]"
    gate3 direct:production "$(dependencies "$(dependency compatScore:=95)")"
    [ "$(out pass)" = "false" ]
    [[ $(out reason) == *minimist* ]]
    [ "$(out unavailable-reason)" = "unlisted_direct_changes" ]
}

# --- the threshold ----------------------------------------------------------

@test "a direct dependency at or above the threshold passes" {
    for score in 80 95 100; do
        : >"$GITHUB_OUTPUT"
        gate3 direct:production "$(dependencies "$(dependency compatScore:="$score")")"
        [ "$(out pass)" = "true" ]
        [ "$(out available)" = "true" ]
    done
}

@test "a direct dependency below the threshold fails with its score" {
    run gate3 direct:production "$(dependencies "$(dependency compatScore:=79)")"
    [ "$status" -eq 0 ]
    [ "$(out pass)" = "false" ]
    [ "$(out available)" = "true" ]
    [ "$(out score)" = "79" ]
    [ "$(out dependency)" = "lodash" ]
}

@test "the threshold input is honoured" {
    gate3 direct:production "$(dependencies "$(dependency compatScore:=60)")" 50
    [ "$(out pass)" = "true" ]
}

# --- unavailable scores fail closed -----------------------------------------

@test "an unavailable compatibility score fails closed" {
    # fetch-metadata reports 0 both when the lookup is off and when
    # Dependabot has no score, so 0 is missing data, not a 0% score. The
    # rest are values no real score can take.
    for score in 0 null '"80"' 101 85.5 -5; do
        : >"$GITHUB_OUTPUT"
        run gate3 direct:production "$(dependencies "$(dependency compatScore:="$score")")"
        [ "$status" -eq 0 ]
        [ "$(out pass)" = "false" ]
        [ "$(out available)" = "false" ]
        [ "$(out dependency)" = "lodash" ]
    done
}

@test "unreadable updated-dependencies-json fails closed" {
    for deps in '' 'not json' '{}' '[]'; do
        : >"$GITHUB_OUTPUT"
        run gate3 direct:production "$deps"
        [ "$status" -eq 0 ]
        [ "$(out pass)" = "false" ]
        [ "$(out available)" = "false" ]
    done
}

# --- grouped updates --------------------------------------------------------

@test "grouped: the lowest direct score gates the PR" {
    # The top-level compatibility-score output describes the first dependency
    # only, so a later low score would slip through on it.
    gate3 direct:production "$(dependencies \
        "$(dependency compatScore:=95)" \
        "$(dependency dependencyName=minimist compatScore:=60)")"
    [ "$(out pass)" = "false" ]
    [ "$(out score)" = "60" ]
    [ "$(out dependency)" = "minimist" ]
}

@test "grouped: an unscored direct member fails closed behind a scored first" {
    gate3 direct:production "$(dependencies \
        "$(dependency compatScore:=95)" \
        "$(dependency dependencyName=minimist compatScore:=0)")"
    [ "$(out pass)" = "false" ]
    [ "$(out available)" = "false" ]
    [ "$(out dependency)" = "minimist" ]
}

@test "grouped: indirect members do not need a score" {
    gate3 direct:production "$(dependencies \
        "$(dependency compatScore:=90)" \
        "$(dependency dependencyName=minimist dependencyType=indirect compatScore:=0)")"
    [ "$(out pass)" = "true" ]
    [ "$(out score)" = "90" ]
}

# --- wiring -----------------------------------------------------------------

@test "Gate 3 runs for every PR that clears Gate 2" {
    # Keyed on gate1.pass, the gate skipped a direct dependency whose
    # advisory came from the alerts fallback. Keyed on a non-empty score, it
    # skipped exactly the PRs with no score, and a skipped Gate 3 counts as
    # passed for the pending label.
    cond=$(extract_key gate3 if)
    grep -qF "steps.gate2.outputs.pass == 'true'" <<<"$cond"
    [ "$(grep -cF 'gate1' <<<"$cond")" -eq 0 ]
    [ "$(grep -cF 'compatibility-score' <<<"$cond")" -eq 0 ]
}

@test "a PR goes pending only when Gate 3 actually passed" {
    cond=$(extract_key label-pending if)
    grep -qF "steps.gate3.outputs.pass == 'true'" <<<"$cond"
    [ "$(grep -cF "steps.gate3.conclusion == 'skipped'" <<<"$cond")" -eq 0 ]
}

@test "the review label step takes the score from Gate 3, not the first dependency" {
    env=$(extract_key label-review env)
    grep -qF 'steps.gate3.outputs.score' <<<"$env"
    grep -qF 'steps.gate3.outputs.available' <<<"$env"
    grep -qF 'GATE3_REASON: ${{ steps.gate3.outputs.reason }}' <<<"$env"
    [ "$(grep -cF 'steps.meta.outputs.compatibility-score' <<<"$env")" -eq 0 ]
}

@test "Gate 3 reads the PR files with GITHUB_TOKEN" {
    # The App token is minted for the alerts lookup only. wiring.bats counts
    # its uses.
    env=$(extract_key gate3 env)
    grep -qxF 'GH_TOKEN: ${{ github.token }}' <<<"$env"
    grep -qxF 'GH_ENTERPRISE_TOKEN: ${{ github.token }}' <<<"$env"
    grep -qxF 'PR_NUMBER: ${{ github.event.pull_request.number }}' <<<"$env"
}

# --- the reason telemetry reports (QAO-778) ----------------------------------

@test "an unavailable score says why, and a usable one says nothing" {
    # The code goes to unavailable-reason. reason stays empty, since the
    # routing comment prints it to a person and has its own sentence here.
    run gate3 direct:production "$(dependencies "$(dependency compatScore:=0)")"
    [ "$(out unavailable-reason)" = "no_usable_score" ]
    [ "$(out reason)" = "" ]
    : >"$GITHUB_OUTPUT"
    run gate3 direct:production 'not json'
    [ "$(out unavailable-reason)" = "metadata_unreadable" ]
    [ "$(out reason)" = "" ]
    : >"$GITHUB_OUTPUT"
    run gate3 direct:production '[]'
    [ "$(out unavailable-reason)" = "no_direct_dependencies" ]
    [ "$(out reason)" = "" ]
    : >"$GITHUB_OUTPUT"
    run gate3 direct:production "$(dependencies "$(dependency compatScore:=90)")"
    [ "$(out available)" = "true" ]
    [ "$(out unavailable-reason)" = "" ]
}

@test "every code Gate 3 writes is declared for compat_unavailable" {
    declared=$(jq -r '.fail_reasons.compat_unavailable[]' "$BATS_TEST_DIRNAME/../docs/telemetry/event-schema.json")
    codes=$( { extract_run gate3 | grep -oE 'fail_closed [a-z_]+' | cut -d' ' -f2
               extract_run gate3 | grep -oE 'unavailable-reason=[a-z_]+' | cut -d= -f2; } | sort -u)
    [ "$(wc -l <<<"$codes")" -eq 7 ]
    while read -r code; do
        grep -qxF "$code" <<<"$declared"
    done <<<"$codes"
}
