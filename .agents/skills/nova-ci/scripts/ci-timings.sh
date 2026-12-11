#!/usr/bin/env bash
# Read-only: print queue, run and step times of completed jobs across product repositories.
#
#   bash .agents/skills/nova-ci/scripts/ci-timings.sh [-s SINCE] [-j JOB_RE] [-t STEP_RE] [-n RUNS] [repo ...]
#
#   -s SINCE    runs created after this ISO time (default: 24 h ago, UTC)
#   -j JOB_RE   jq regex on the job name (default: "Lint and Unit")
#   -t STEP_RE  jq regex on step names to list under each job (default: "" = no steps)
#   -n RUNS     runs per repository (default 20)
#   repo ...    default: the six repositories with a lint-and-unit plan
#
# Per job: queue = started_at - created_at (waiting for a runner), run = completed_at -
# started_at, and the runner name (first job on a fresh VM = cold). Exits 1 if nothing matched.
set -euo pipefail

since=$(date -u -v-24H +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ)
job_re='Lint and Unit' step_re='' runs=20
while getopts 's:j:t:n:' o; do
  case "$o" in
    s) since=$OPTARG ;; j) job_re=$OPTARG ;; t) step_re=$OPTARG ;; n) runs=$OPTARG ;;
    *) sed -n '2,13p' "$0"; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ "$#" -gt 0 ] || set -- novatalks.core novatalks.ui nova.botflow novatalks.rag novatalks.dialer novatalks.flowrunner

found=1
for r in "$@"; do
  # gh api --jq takes no --arg, so values go to a separate jq.
  for id in $(gh api "repos/novaitdevteam/$r/actions/runs?created=>$since&per_page=$runs" --jq '.workflow_runs[].id'); do
    out=$(gh api "repos/novaitdevteam/$r/actions/runs/$id/jobs?per_page=100" |
      jq -r --arg job "$job_re" --arg step "$step_re" '
        def secs(a; b): if a and b then ((b|fromdate) - (a|fromdate)) else null end;
        .jobs[] | select(.status == "completed" and (.name | test($job))) |
        "\(.name | split(" / ") | .[1:] | join("/")) \(.conclusion) queue=\(secs(.created_at; .started_at))s run=\(secs(.started_at; .completed_at))s runner=\(.runner_name // "-")",
        (if $step == "" then empty else
          (.steps[] | select(.name | test($step)) |
           "    \(.name): \(.conclusion) \(secs(.started_at; .completed_at))s") end)')
    if [ -n "$out" ]; then printf '== %s run %s\n%s\n' "$r" "$id" "$out"; found=0; fi
  done
done
exit $found
