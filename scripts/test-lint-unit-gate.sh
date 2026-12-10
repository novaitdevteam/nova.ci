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
        GITHUB_OUTPUT="$WORK/out" bash "$WORK/end.sh" > /dev/null 2>&1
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
    # A step timeout is outcome=failure; a job cancel or an earlier failure leaves a step
    # cancelled or skipped. None of them may read as green or n/a.
    status "a timed-out unit step is red"             success lint success success unit failure  "✅" "❌"
    status "a cancelled run is red, not n/a"          success lint cancelled success unit cancelled "❌" "❌"
    status "unit skipped by a failed install is red"  success lint success success unit skipped  "✅" "❌"
    status "no lint command is n/a"                   success ""   skipped success unit success  "$NA_L" "✅"
    status "no unit command is n/a"                   success lint success success ""   skipped  "✅" "$NA_U"
    # An empty command only means "not configured" when the plan step itself succeeded.
    status "a failed lint plan is red, not n/a"       failure ""   skipped success unit success  "❌" "✅"
    status "a failed test plan is red, not n/a"       success lint success failure ""   skipped  "✅" "❌"
    status "a skipped plan (checkout failed) is red"  skipped ""   skipped skipped ""   skipped  "❌" "❌"
fi

# --- wiring -------------------------------------------------------------------------
for old in linter unit-test; do
    if jq -e --arg j "$old" '.names | index($j)' "$WORK/job.json" > /dev/null; then
        fail "the old $old job is gone"
    else ok "the old $old job is gone"; fi
done

if [ "$(jq_job '[.. | objects | has("continue-on-error")] | any' <<<"$(jq '.job' "$WORK/job.json")")" = false ]; then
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
