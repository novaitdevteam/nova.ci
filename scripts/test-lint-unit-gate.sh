#!/usr/bin/env bash
# Offline checks for the build workflow's `lint-and-unit` job: lint and unit tests run
# in one job (one runner slot, one checkout, one install), yet each keeps its own
# ✅ / ❌ / ⏭️ n/a status. Runs the real `End Lint and Unit Step` script from the
# workflow under every step-outcome combination, then asserts the wiring around it.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WF="$ROOT/.github/workflows/ci-build-ntk-on-push-tags-build.yaml"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
pass=0 failed=0
ok()   { echo "ok   $1"; pass=$((pass + 1)); }
fail() { echo "FAIL $1"; [ -n "${2:-}" ] && echo "     $2"; failed=$((failed + 1)); }

echo "=== lint-and-unit job — $WF ==="

# Pull the job out once, as JSON, so every assertion reads the parsed workflow.
if ! python3 - "$WF" > "$WORK/job.json" <<'PY'
import json, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
jobs = wf["jobs"]
print(json.dumps({"job": jobs.get("lint-and-unit"), "names": list(jobs),
                  "build_needs": jobs["build-image"].get("needs")}))
PY
then
    echo "FAIL could not parse $WF"; exit 1
fi
jq_job() { jq -r "$1" "$WORK/job.json"; }

if [ "$(jq_job '.job != null')" != true ]; then
    fail "job lint-and-unit exists"; echo "1 check(s) FAILED"; exit 1
fi
ok "job lint-and-unit exists"

# --- status mapping, from the workflow's own script -------------------------------
jq_job '.job.steps[] | select(.name == "End Lint and Unit Step") | .run // empty' > "$WORK/end.sh"
if [ ! -s "$WORK/end.sh" ]; then
    fail "End Lint and Unit Step has a run block"
else
    # status <name> <lint_plan> <lint_cmd> <lint> <test_plan> <unit_cmd> <unit> <want LINTER_CHECK> <want UNIT_CHECK>
    status() {
        local name="$1"; : > "$WORK/out"
        LINT_PLAN_OUTCOME="$2" LINT_COMMAND="$3" LINT_OUTCOME="$4" \
        TEST_PLAN_OUTCOME="$5" UNIT_TEST_COMMAND="$6" UNIT_OUTCOME="$7" \
        UNIT_NA_REASON="${10:-}" GITHUB_OUTPUT="$WORK/out" bash "$WORK/end.sh" > /dev/null 2>&1
        local got_l got_u
        got_l="$(sed -n 's/^LINTER_CHECK=//p' "$WORK/out")"
        got_u="$(sed -n 's/^UNIT_CHECK=//p' "$WORK/out")"
        if [ "$got_l" = "$8" ] && [ "$got_u" = "$9" ]; then ok "$name"
        else fail "$name" "LINTER_CHECK [$got_l] want [$8], UNIT_CHECK [$got_u] want [$9]"; fi
    }
    NA_L="⏭️ n/a (no lint configured)" NA_U="⏭️ n/a (no unit tests configured)"
    status "both pass"                                success lint success success unit success  "✅" "✅"
    status "lint red, unit green stay separate"       success lint failure success unit success  "❌" "✅"
    status "lint green, unit red stay separate"       success lint success success unit failure  "✅" "❌"
    # A step timeout is outcome=failure (the case above); a job cancel or an earlier
    # failure leaves a step cancelled or skipped. None of them may read as green or n/a.
    status "a cancelled run is red, not n/a"          success lint cancelled success unit cancelled "❌" "❌"
    status "unit skipped by a failed install is red"  success lint success success unit skipped  "✅" "❌"
    status "no lint command is n/a"                   success ""   skipped success unit success  "$NA_L" "✅"
    status "no unit command is n/a"                   success lint success success ""   skipped  "✅" "$NA_U"
    # An empty command only means "not configured" when the plan step itself succeeded.
    status "a failed lint plan is red, not n/a"       failure ""   skipped success unit success  "❌" "✅"
    status "a failed test plan is red, not n/a"       success lint success failure ""   skipped  "✅" "❌"
    status "a skipped plan (checkout failed) is red"  skipped ""   skipped skipped ""   skipped  "❌" "❌"
    # A target that leaves unit tests to another build says so, instead of "not configured".
    status "a plan's n/a reason reaches the status"   success lint success success ""   skipped  "✅" \
        "⏭️ n/a (unit tests run on the build-engine build)" "unit tests run on the build-engine build"
fi

# --- unit plan per novatalks.core target, from the workflow's own script -------------
# Unit tests are the same for every core image of one commit, and a tag batch
# (build-engine, build-reporting, build-ai-*) runs concurrently, so only the engine
# build runs them. scan*/apiscan* build the engine too.
jq_job '.job.steps[] | select(.name == "Resolve test plan") | .run // empty' > "$WORK/plan.sh"
if [ ! -s "$WORK/plan.sh" ]; then
    fail "Resolve test plan has a run block"
else
    # plan <repo> <target> <want unit_test_command> <want unit_na_reason> [<want jest_cache>]
    plan() {
        : > "$WORK/out"
        REPO_NAME="$1" BUILD_TARGET="$2" GITHUB_OUTPUT="$WORK/out" bash "$WORK/plan.sh" > /dev/null 2>&1
        # Last write wins, as in GitHub: the script writes every key empty first.
        last() { awk -v k="$1<<EOF" '$0==k{f=1;v="";next} /^EOF$/{if(f)r=v;f=0;next} f{v=v (v==""?"":"\n") $0} END{printf "%s",r}' "$WORK/out"; }
        local cmd reason jc
        cmd="$(last unit_test_command)"
        reason="$(last unit_na_reason)"
        jc="$(last jest_cache)"
        if [ "$cmd" = "$3" ] && [ "$reason" = "$4" ] && [ "$jc" = "${5:-}" ]; then ok "$1 $2: unit [${3:-none}] jest cache [${5:-no}]"
        else fail "$1 $2: unit [${3:-none}] jest cache [${5:-no}]" "unit_test_command [$cmd] want [$3], unit_na_reason [$reason] want [$4], jest_cache [$jc] want [${5:-}]"; fi
    }
    ON_ENGINE="unit tests run on the build-engine build"
    for t in build-engine scan-sense_2026r4 apiscan-x; do plan novatalks.core "$t" "npm run test:unit" "" true; done
    for t in build-reporting build-restore-historical build-message-source-id build-ai-token-envelope build-ai-agent-worker; do
        plan novatalks.core "$t" "" "$ON_ENGINE"
    done
    plan nova.botflow build "npm test" ""
    plan novatalks.flowrunner build "npm test -- --maxWorkers=2" ""
    plan novatalks.ui build "" ""
fi

# --- wiring -------------------------------------------------------------------------
for old in linter unit-test; do
    if jq -e --arg j "$old" '.names | index($j)' "$WORK/job.json" > /dev/null; then
        fail "the old $old job is gone"
    else ok "the old $old job is gone"; fi
done

if [ "$(jq_job '[.job | .. | objects | has("continue-on-error")] | any')" = false ]; then
    ok "no continue-on-error anywhere in the job"
else fail "no continue-on-error anywhere in the job"; fi

# Unit tests are advisory and independent of lint: they must still run after lint failed.
for step in "Install deps for unit tests" "Run unit tests"; do
    cond="$(jq -r --arg s "$step" '.job.steps[] | select(.name == $s) | .if // ""' "$WORK/job.json")"
    if [[ "$cond" == *'!cancelled()'* ]]; then ok "\"$step\" runs after a lint failure"
    else fail "\"$step\" runs after a lint failure" "if: $cond"; fi
done

cond="$(jq -r '.job.steps[] | select(.name == "Run unit tests") | .if // ""' "$WORK/job.json")"
if [[ "$cond" == *"steps.unit_install.outcome != 'failure'"* ]]; then ok "unit tests never run on top of a failed install"
else fail "unit tests never run on top of a failed install" "if: $cond"; fi

for step in "Install deps for lint" "Run lint" "Install deps for unit tests" "Run unit tests"; do
    t="$(jq -r --arg s "$step" '.job.steps[] | select(.name == $s) | ."timeout-minutes" // ""' "$WORK/job.json")"
    if [ -n "$t" ]; then ok "\"$step\" keeps its step timeout ($t)"
    else fail "\"$step\" keeps its step timeout"; fi
done

# The end step's inputs must come from the right steps: the script above is only as
# right as what feeds it (UNIT_OUTCOME from the install step would read core's skipped
# install as a red test run, and flowrunner's failed tests as green).
want_env='{"LINT_COMMAND":"${{ steps.lint_plan.outputs.lint_command }}","LINT_OUTCOME":"${{ steps.linter.outcome }}","LINT_PLAN_OUTCOME":"${{ steps.lint_plan.outcome }}","TEST_PLAN_OUTCOME":"${{ steps.test_plan.outcome }}","UNIT_NA_REASON":"${{ steps.test_plan.outputs.unit_na_reason }}","UNIT_OUTCOME":"${{ steps.unit.outcome }}","UNIT_TEST_COMMAND":"${{ steps.test_plan.outputs.unit_test_command }}"}'
got_env="$(jq -cS '.job.steps[] | select(.name == "End Lint and Unit Step") | .env' "$WORK/job.json")"
if [ "$got_env" = "$(jq -cS . <<<"$want_env")" ]; then ok "End Lint and Unit Step reads each outcome from the right step"
else fail "End Lint and Unit Step reads each outcome from the right step" "env: $got_env"; fi

# The step ids those expressions name must exist, on the steps they mean.
for pair in "lint_plan:Resolve lint plan" "test_plan:Resolve test plan" "lint_install:Install deps for lint" \
            "linter:Run lint" "unit_install:Install deps for unit tests" "unit:Run unit tests"; do
    id="${pair%%:*}" name="${pair#*:}"
    got="$(jq -r --arg s "$name" '.job.steps[] | select(.name == $s) | .id // ""' "$WORK/job.json")"
    if [ "$got" = "$id" ]; then ok "\"$name\" has id $id"; else fail "\"$name\" has id $id" "id: $got"; fi
done

# Exact unit-step conditions, whitespace-normalised: a substring match would pass a
# dedupe that skips the unit install after lint's install failed or timed out.
norm() { tr -s ' \n' '  ' | sed 's/^ //; s/ $//'; }
want_install="\${{ !cancelled() && steps.test_plan.outputs.unit_test_command != '' && steps.test_plan.outputs.install_command != '' && !(steps.test_plan.outputs.install_command == steps.lint_plan.outputs.install_command && (steps.lint_install.outcome == 'success' || steps.nm_restore.outputs.cache-hit == 'true')) }}"
want_run="\${{ !cancelled() && steps.test_plan.outputs.unit_test_command != '' && steps.unit_install.outcome != 'failure' }}"
for pair in "Install deps for unit tests|$want_install" "Run unit tests|$want_run"; do
    name="${pair%%|*}" want="${pair#*|}"
    got="$(jq -r --arg s "$name" '.job.steps[] | select(.name == $s) | .if // ""' "$WORK/job.json" | norm)"
    if [ "$got" = "$want" ]; then ok "\"$name\" runs under exactly its intended condition"
    else fail "\"$name\" runs under exactly its intended condition" "if: $got"; fi
done

# The end step must read step outcomes, not job.status: one red half would otherwise
# red the other half's line.
if grep -q 'job.status' <<<"$(jq -r '.job.steps[] | select(.name == "End Lint and Unit Step") | tostring' "$WORK/job.json")"; then
    fail "End Lint and Unit Step reads step outcomes, not job.status"
else ok "End Lint and Unit Step reads step outcomes, not job.status"; fi

if [ "$(jq_job '.job.outputs.LINTER_CHECK != null and .job.outputs.UNIT_CHECK != null')" = true ]; then
    ok "the job outputs LINTER_CHECK and UNIT_CHECK"
else fail "the job outputs LINTER_CHECK and UNIT_CHECK"; fi

# --- dependency and jest caches ------------------------------------------------------
# node_modules replaces the npm cache for `npm ci` installs (same size, one copy per ref),
# restored on an exact lockfile + Node version key only, and saved right after a fresh
# install, before lint or tests can write into it.
step() { jq -r --arg s "$1" --arg k "$2" '.job.steps[] | select(.name == $s) | .[$k] // "" | if type == "string" then . else tojson end' "$WORK/job.json"; }
idx()  { jq -r --arg s "$1" '[.job.steps[].name] | index($s) // -1' "$WORK/job.json"; }
expect() { # expect <name> <got> <want>
    if [ "$2" = "$3" ]; then ok "$1"; else fail "$1" "got:  $2"; echo "     want: $3"; fi; }

NPMCI="steps.lint_plan.outputs.install_command == 'npm ci'"
expect "setup-node keeps the npm cache only where node_modules is not cached" \
    "$(step '💿 Setup Node.js with npm cache' if | norm)" \
    "\${{ (steps.lint_plan.outputs.node_cache == 'npm' || steps.test_plan.outputs.node_cache == 'npm') && steps.lint_plan.outputs.install_command != 'npm ci' }}"
expect "plain setup-node covers every other case" \
    "$(step '💿 Setup Node.js' if | norm)" \
    "\${{ !((steps.lint_plan.outputs.node_cache == 'npm' || steps.test_plan.outputs.node_cache == 'npm') && steps.lint_plan.outputs.install_command != 'npm ci') }}"
expect "setup-node step ids (the node_modules key reads setup_node)" "$(step '💿 Setup Node.js with npm cache' id) $(step '💿 Setup Node.js' id)" "setup_node_npm setup_node"

expect "Restore node_modules has id nm_restore" "$(step 'Restore node_modules' id)" "nm_restore"
expect "Restore node_modules runs for npm ci installs" "$(step 'Restore node_modules' if | norm)" "\${{ $NPMCI }}"
expect "Restore node_modules uses the pinned restore action" "$(step 'Restore node_modules' uses)" \
    "actions/cache/restore@55cc8345863c7cc4c66a329aec7e433d2d1c52a9"
nm_with="$(step 'Restore node_modules' with)"
# package.json is in the key too: a dependency edit without a lockfile update must
# reach `npm ci` and fail its sync check, and a changed root postinstall must not
# restore a tree it never produced.
# npm installs a dependency of a local `file:` package next to that package when the root has
# another version of it (botflow's redis), so the root directory alone is not the install.
nm_want="$(cat <<'JSON'
{"key":"node-modules-${{ runner.os }}-${{ runner.arch }}-node${{ steps.setup_node.outputs.node-version }}-${{ hashFiles(steps.lint_plan.outputs.cache_dependency_path, 'package.json', 'src/*/package.json') }}","path":"node_modules\nsrc/*/node_modules\n"}
JSON
)"
expect "node_modules key: exact lockfile + package.json hash and Node version, no restore-keys" \
    "$(jq -cS . <<<"$nm_with")" "$(jq -cS . <<<"$nm_want")"

expect "lint install is skipped on an exact node_modules hit" "$(step 'Install deps for lint' if | norm)" \
    "\${{ steps.lint_plan.outputs.install_command != '' && steps.nm_restore.outputs.cache-hit != 'true' }}"
expect "Save node_modules saves only a fresh, successful install" "$(step 'Save node_modules' if | norm)" \
    "\${{ $NPMCI && steps.nm_restore.outputs.cache-hit != 'true' && steps.lint_install.outcome == 'success' }}"
expect "Save node_modules writes the key it restored" "$(jq -cS . <<<"$(step 'Save node_modules' with)")" \
    "$(jq -cS . <<<'{"key":"${{ steps.nm_restore.outputs.cache-primary-key }}","path":"node_modules\nsrc/*/node_modules\n"}')"
if [ "$(idx 'Install deps for lint')" -lt "$(idx 'Save node_modules')" ] && [ "$(idx 'Save node_modules')" -lt "$(idx 'Run lint')" ]; then
    ok "node_modules is saved after the install and before lint"
else fail "node_modules is saved after the install and before lint"; fi

# Every `npm ci` lint plan must name a lockfile, or the key hashes nothing.
jq_job '.job.steps[] | select(.name == "Resolve lint plan") | .run // empty' > "$WORK/lint.sh"
repos="$(grep -oE '^ {2}[a-z][a-z0-9.|-]+\)' "$WORK/lint.sh" | tr -d ' )' | tr '|' '\n' | sort -u)"
nm_bad="" nm_n=0
for r in $repos; do
    : > "$WORK/out"
    REPO_NAME="$r" REF_NAME=build GITHUB_OUTPUT="$WORK/out" bash "$WORK/lint.sh" > /dev/null 2>&1
    if [ "$(last install_command)" = "npm ci" ]; then
        nm_n=$((nm_n + 1)); [ -n "$(last cache_dependency_path)" ] || nm_bad="$nm_bad $r"
    fi
done
if [ "$nm_n" -ge 7 ] && [ -z "$nm_bad" ]; then ok "all $nm_n npm ci lint plans name a lockfile for the node_modules key"
else fail "every npm ci lint plan names a lockfile for the node_modules key" "npm ci plans: $nm_n, without a lockfile:$nm_bad"; fi

# flowrunner got its linter late: a commit without a `lint` script (an old branch or tag)
# must read n/a, one with it must lint. Its lint is type-aware, so the plan installs exactly
# what the unit plan does (npm ci + prisma generate); an equal command also runs only once.
: > "$WORK/out"
REPO_NAME=novatalks.flowrunner BUILD_TARGET=build GITHUB_OUTPUT="$WORK/out" bash "$WORK/plan.sh" > /dev/null 2>&1
fr_install="$(last install_command)"
flowrunner_lint() { # flowrunner_lint <name> <package.json> <want lint_command> <want install_command>
    mkdir -p "$WORK/repo"; printf '%s\n' "$2" > "$WORK/repo/package.json"; : > "$WORK/out"
    (cd "$WORK/repo" && REPO_NAME=novatalks.flowrunner REF_NAME=build GITHUB_OUTPUT="$WORK/out" bash "$WORK/lint.sh") > /dev/null 2>&1
    expect "$1" "$(last lint_command)|$(last install_command)" "$3|$4"
}
flowrunner_lint "flowrunner with a lint script lints after the unit plan's install" \
    '{"scripts":{"lint":"eslint ."}}' "npm run lint" "$fr_install"
flowrunner_lint "flowrunner without a lint script is n/a" '{"scripts":{"test":"jest"}}' "" ""
if [[ "$fr_install" == *"prisma generate"* ]]; then ok "flowrunner's install generates the Prisma client"
else fail "flowrunner's install generates the Prisma client" "install: $fr_install"; fi

# Jest's transform cache: a fresh VM ran core's unit suite in 64 s, a warm one in 30 s.
expect "Locate jest cache has id jest_dir" "$(step 'Locate jest cache' id)" "jest_dir"
expect "Locate jest cache runs only where unit tests will" "$(step 'Locate jest cache' if | norm)" \
    "\${{ !cancelled() && steps.test_plan.outputs.jest_cache == 'true' && steps.test_plan.outputs.unit_test_command != '' && steps.unit_install.outcome != 'failure' }}"
# Without !cancelled() an advisory red lint would skip the restore, and the save would
# then run with an empty key: the jest cache silently off whenever lint is red.
expect "Restore jest cache runs after a red lint, needs a located directory" "$(step 'Restore jest cache' if | norm)" "\${{ !cancelled() && steps.jest_dir.outputs.dir != '' }}"
expect "jest cache key: lockfile hash, exact" "$(jq -cS . <<<"$(step 'Restore jest cache' with)")" \
    "$(jq -cS . <<<'{"key":"jest-${{ runner.os }}-${{ hashFiles(steps.lint_plan.outputs.cache_dependency_path) }}","path":"${{ steps.jest_dir.outputs.dir }}"}')"
expect "Save jest cache after the tests ran, pass or fail" "$(step 'Save jest cache' if | norm)" \
    "\${{ !cancelled() && steps.jest_dir.outputs.dir != '' && steps.jest_restore.outputs.cache-hit != 'true' && (steps.unit.outcome == 'success' || steps.unit.outcome == 'failure') }}"
expect "Restore jest cache has id jest_restore" "$(step 'Restore jest cache' id)" "jest_restore"
if [ "$(idx 'Restore jest cache')" -lt "$(idx 'Run unit tests')" ] && [ "$(idx 'Run unit tests')" -lt "$(idx 'Save jest cache')" ]; then
    ok "jest cache is restored before the tests and saved after"
else fail "jest cache is restored before the tests and saved after"; fi

# Locating the cache must never red the job: a jest that cannot print its config
# leaves the directory empty and the cache steps skip.
step 'Locate jest cache' run > "$WORK/locate.sh"
mkdir -p "$WORK/bin"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/npx"; chmod +x "$WORK/bin/npx"
: > "$WORK/out"
if PATH="$WORK/bin:$PATH" GITHUB_OUTPUT="$WORK/out" bash --noprofile --norc -eo pipefail "$WORK/locate.sh" > /dev/null 2>&1 && grep -qx 'dir=' "$WORK/out"; then
    ok "a jest that fails to print its config leaves dir empty and the step green"
else fail "a jest that fails to print its config leaves dir empty and the step green" "out: $(cat "$WORK/out")"; fi
printf '#!/bin/sh\necho '"'"'{"configs":[{"cacheDirectory":"/tmp/jest_x"}],"globalConfig":{}}'"'"'\n' > "$WORK/bin/npx"
: > "$WORK/out"
if PATH="$WORK/bin:$PATH" GITHUB_OUTPUT="$WORK/out" bash --noprofile --norc -eo pipefail "$WORK/locate.sh" > /dev/null 2>&1 && grep -qx 'dir=/tmp/jest_x' "$WORK/out"; then
    ok "the jest cache directory comes from jest's own config"
else fail "the jest cache directory comes from jest's own config" "out: $(cat "$WORK/out")"; fi

if [ "$(jq -c '.build_needs' "$WORK/job.json")" = '["lint-and-unit"]' ]; then
    ok "build-image needs lint-and-unit only"
else fail "build-image needs lint-and-unit only" "needs: $(jq -c '.build_needs' "$WORK/job.json")"; fi

if grep -q 'needs\.linter\.\|needs\.unit-test\.' "$WF"; then
    fail "nothing reads needs.linter / needs.unit-test any more" "$(grep -n 'needs\.linter\.\|needs\.unit-test\.' "$WF" | head -3)"
else ok "nothing reads needs.linter / needs.unit-test any more"; fi

if [ "$failed" -eq 0 ]; then echo "all $pass checks passed"; else echo "$failed of $((pass + failed)) checks FAILED"; exit 1; fi
