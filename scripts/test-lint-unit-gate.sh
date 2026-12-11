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
    # plan <repo> <target> <want unit_test_command> <want unit_na_reason>
    plan() {
        : > "$WORK/out"
        REPO_NAME="$1" BUILD_TARGET="$2" GITHUB_OUTPUT="$WORK/out" bash "$WORK/plan.sh" > /dev/null 2>&1
        # Last write wins, as in GitHub: the script writes every key empty first.
        last() { awk -v k="$1<<EOF" '$0==k{f=1;v="";next} /^EOF$/{if(f)r=v;f=0;next} f{v=v (v==""?"":"\n") $0} END{printf "%s",r}' "$WORK/out"; }
        local cmd reason
        cmd="$(last unit_test_command)"
        reason="$(last unit_na_reason)"
        if [ "$cmd" = "$3" ] && [ "$reason" = "$4" ]; then ok "$1 $2: unit [${3:-none}]"
        else fail "$1 $2: unit [${3:-none}]" "unit_test_command [$cmd] want [$3], unit_na_reason [$reason] want [$4]"; fi
    }
    ON_ENGINE="unit tests run on the build-engine build"
    for t in build-engine scan-sense_2026r4 apiscan-x; do plan novatalks.core "$t" "npm run test:unit" ""; done
    for t in build-reporting build-restore-historical build-message-source-id build-ai-token-envelope build-ai-agent-worker; do
        plan novatalks.core "$t" "" "$ON_ENGINE"
    done
    plan nova.botflow build "npm test" ""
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
want_install="\${{ !cancelled() && steps.test_plan.outputs.unit_test_command != '' && steps.test_plan.outputs.install_command != '' && !(steps.test_plan.outputs.install_command == steps.lint_plan.outputs.install_command && steps.lint_install.outcome == 'success') }}"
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

if [ "$(jq -c '.build_needs' "$WORK/job.json")" = '["lint-and-unit"]' ]; then
    ok "build-image needs lint-and-unit only"
else fail "build-image needs lint-and-unit only" "needs: $(jq -c '.build_needs' "$WORK/job.json")"; fi

if grep -q 'needs\.linter\.\|needs\.unit-test\.' "$WF"; then
    fail "nothing reads needs.linter / needs.unit-test any more" "$(grep -n 'needs\.linter\.\|needs\.unit-test\.' "$WF" | head -3)"
else ok "nothing reads needs.linter / needs.unit-test any more"; fi

if [ "$failed" -eq 0 ]; then echo "all $pass checks passed"; else echo "$failed of $((pass + failed)) checks FAILED"; exit 1; fi
