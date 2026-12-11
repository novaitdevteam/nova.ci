# Recipe — measure CI job, step and queue times

For "why is CI slow", "did that cache change help", "how long do builds queue". Read-only;
`gh` must be authenticated with read access to the product repositories.

## The quick way

```bash
bash .agents/skills/nova-ci/scripts/ci-timings.sh -s 2026-12-10T00:00:00Z \
  -j 'Lint and Unit' -t 'node_modules|jest|Install|Run ' novatalks.core novatalks.ui
```

Per matching completed job it prints conclusion, `queue` (`started_at - created_at`), `run`
(`completed_at - started_at`) and the runner name, then the matching steps with their
durations. `-j 'Build Image'` or `-j 'DAST'` measure other jobs; no repository arguments means
the six repositories with a lint-and-unit plan. It exits 1 when nothing matched.

## The API path it walks

1. Runs: `gh api 'repos/novaitdevteam/<repo>/actions/runs?created=>2026-12-10T00:00:00Z&per_page=50'`
   — `.workflow_runs[] | {id, event, head_branch, created_at, run_started_at, updated_at}`.
   Add `&event=push` or `&event=pull_request` to split tags from PRs.
2. Jobs of a run: `gh api 'repos/novaitdevteam/<repo>/actions/runs/<id>/jobs?per_page=100'`
   — each job has `created_at` (queued), `started_at` (a runner took it), `completed_at`,
   `runner_name`, and `.steps[]` with their own `started_at`/`completed_at`/`conclusion`.
   Reusable-workflow jobs are named `<caller job> / <switcher job> / <job>`.
3. Job log: `gh api --allow-escape-sequences 'repos/novaitdevteam/<repo>/actions/jobs/<job id>/logs'`
   — without the flag `gh` mangles the log's terminal escape sequences. Use it for timings
   GitHub does not record (the runner script's jitter, a cache's `Cache restored from key`).

## Gotchas

- **`gh api --jq` cannot take `--arg`.** Pipe the JSON to a real `jq` when a value comes from
  a variable: `gh api … | jq --arg re "$RE" '.jobs[] | select(.name | test($re))'`.
- Durations: `(.completed_at|fromdate) - (.started_at|fromdate)`; skipped steps have null or
  equal timestamps.
- **Queue is two things.** `started_at - created_at` on a build job is time waiting for a
  runner *after* the job became runnable. The bootstrap before it (`Check available runners`,
  `Create Hetzner Cloud runner`, ~2 min for a fresh VM) shows up as the gap between the run's
  `created_at` and the build job's `created_at`. Measure both before calling something "slow".
- **Cold vs warm VM.** Runner names are `dev-00-gh-runner-<YYYYMMDD-HHMMSS-mmm>` (creation
  time, Kyiv). The first job a runner name appears on in the time window ran on a fresh VM;
  later ones reused it (warm npm/jest state, pulled images). Group by `runner_name` and sort
  by `started_at` to split them.
- Org-wide pools: build runners are shared across repositories, so a VM created by one
  repository's trigger may serve another's job.
- Keep raw pulls in `/tmp/<task>/`, not in the repository.
