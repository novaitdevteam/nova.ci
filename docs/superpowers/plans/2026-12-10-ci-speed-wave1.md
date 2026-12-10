# CI speed, wave 1: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Remove three sources of wasted CI time without touching any invariant:
- multi-hour hangs;
- a do-nothing job that holds a queue slot;
- hour-long waits on a Hetzner location that is out of capacity.

**Architecture:** There are two PRs. nova.ci gets the step timeouts and drops the switcher's `preparation` job (Tasks 1–2). nova.ci.hcloud-github-runner rotates the location on `resource_unavailable` (Task 3). A last docs-only nova.ci change records the new behaviour once Task 3 is merged (Task 4).

**Tech Stack:** GitHub Actions YAML, bash, jq, and a curl-stub harness. The stub follows the pattern of nova.ci's `scripts/test-create-runner.sh`.

**Spec:** `docs/superpowers/specs/2026-12-10-ci-speed-design.md` (wave 1, items 1–3).

## Global Constraints

- Never add `continue-on-error` to `unit-test`. A timeout must fail the job red, so `End Unit Step` / `End Linter Step` report ❌, never ✅ or `⏭️`.
- `resource_limit_exceeded` keeps today's behaviour: wait 10 s and retry in the same location.
- No location rotation when `network`, `primary_ipv4` or `primary_ipv6` is set, because they are location-bound.
- Callers need no edit. Every new input has a default.
- `./scripts/validate.sh` must pass in nova.ci. `shellcheck *.sh` must pass in the hcloud repo.
- Branches only. nova.ci merges after a green `ci-self-validate` and the user's go. hcloud is our repo, with the same flow.

## Review Focus

- A step timeout mid-run, when unit tests hang. Expected: the job is `failure` and the notifier line shows `❌`. Covered by reading `End Unit Step`'s logic in Task 1 step 2.
- 412 `resource_unavailable` in every location in turn. Expected: the rotation wraps around and stops at `create_wait` attempts in total, never loops forever. Test: `rotation_wraps_and_respects_create_wait`.
- 412 `resource_limit_exceeded`. Expected: no rotation. Test: `limit_exceeded_stays_put`.
- `network` set together with `resource_unavailable`. Expected: no rotation. Test: `network_pins_location`.
- A non-resource error, such as 422 invalid input. Expected: immediate failure with the body printed, as today. Test: `other_error_fails_fast`.

---

### Task 1: Step timeouts in the build workflow

**Files:**
- Modify: `.github/workflows/ci-build-ntk-on-push-tags-build.yaml`. Steps `Install deps for lint` (l.172), `Run lint` (l.179), `Install deps for unit tests` (l.308), `Run unit tests` (l.315) and `Build and push` (l.602).
- Modify: `docs/pipeline/build-pipeline.md` (one paragraph), `.claude/rules/dispatch-build-test.md` (one bullet), `.agents/skills/nova-ci/SKILL.md` and its mirror `.claude/skills/nova-ci/SKILL.md` (one sentence under "Unit Test Gate").

- [ ] **Step 1:** Add step-level `timeout-minutes`, using these values:

  | Step | Minutes | Why |
  | --- | --- | --- |
  | both `Install deps…` | 15 | `npm ci` takes ~2 min |
  | `Run lint` | 20 | max seen ~4 min on Hetzner |
  | `Run unit tests` | 45 | Hetzner ≤6 min; the nova-arc fallback takes 23–27 min |
  | `Build and push` | 30 | max seen ~8 min |

  Use step level, not job level: a failed step makes `job.status` `failure`, and that is what the `End * Step` statuses read.

- [ ] **Step 2:** Read `End Unit Step` and `End Linter Step` and confirm that a failed step maps to ❌. Make no change if it does.
- [ ] **Step 3:** Docs: say that each heavy step has a timeout, that a timeout reds the job, and why the unit limit is 45. Add the rule bullet: "Step timeouts on lint/unit/build stay; never replace one with `continue-on-error`." Cite runs 46978915950 (6 h) and 47211181828 (4.8 h).
- [ ] **Step 4:** Run `./scripts/validate.sh`. Expected: `VALIDATION OK`.
- [ ] **Step 5:** Commit: `ci: time out hung lint, unit and build steps`.

### Task 2: Drop the switcher's `preparation` job

**Files:**
- Modify: `.github/workflows/ci-build-trigger-switcher.yaml:10-…` (the `preparation` job, "CI Build Trigger Switcher Start").
- Modify: `docs/pipeline/routing.md` (only if it describes the job; `grep` found no mention outside the workflow on 2026-12-10).

- [ ] **Step 1:** Run `grep -rn 'preparation\|Switcher Start' .github docs .claude .agents AGENTS.md scripts`. Expected: only the job itself.
- [ ] **Step 2:** Delete the job. It only echoes `toJson(github)`, and no job `needs` it.
- [ ] **Step 3:** Run `./scripts/validate.sh`. Expected: `VALIDATION OK`, including the Token permissions check.
- [ ] **Step 4:** Commit: `ci: drop the switcher's do-nothing start job`. Then push the branch and open the PR with Tasks 1–2. The body cites 351 runs and 593 queue-minutes (research 2026-11-25 to 12-09).

### Task 3: Location rotation on `resource_unavailable` (nova.ci.hcloud-github-runner)

**Files** (repo clone at `/tmp/ci-speed-w1/hcloud`; branch `location-fallback`):
- Modify: `action.sh`.
  - `WAIT_SEC=10` becomes `WAIT_SEC=${WAIT_SEC:-10}`. This exists for the test only; the action never sets it.
  - The create loop at l.440–469 gains the rotation and logs `.error.code` on every failed attempt.
- Modify: `action.yml`. New input `location_fallback`, default `fsn1,nbg1,hel1`, passed as `INPUT_LOCATION_FALLBACK`. Set it to `''` to disable rotation.
- Create: `tests/test-create-retry.sh`, a curl stub on `PATH` plus scenarios.
- Modify: `.github/workflows/ci.yml` to also run `bash tests/test-create-retry.sh`. Modify `README.md` to document the new input.

**Interfaces:**
- Produces: `next_location <current> <csv-list>`. It prints the next entry after `<current>`, wrapping round, or the first entry when `<current>` is not in the list. Candidates are the requested `location` followed by the fallback entries, with duplicates removed.
- On rotation, `create-server.json` is rewritten with `jq '.location = $loc'`.

- [ ] **Step 1: Write the failing tests** in `tests/test-create-retry.sh`.
  - The curl stub answers `POST /v1/servers` from a scripted queue of responses: 412 with `{"error":{"code":"resource_unavailable"}}`, 412 with `resource_limit_exceeded`, 422, or 201. It records the `location` of each POST body from `create-server.json`.
  - It answers the GitHub registration-token, server-status and runner-list calls with success.
  - Run with `WAIT_SEC=0`.
  - Scenarios and assertions:
    - `unavailable_rotates`: queue `412u, 412u, 201`, location `fsn1`. Locations posted are `fsn1 nbg1 hel1`, and the exit code is 0.
    - `limit_exceeded_stays_put`: queue `412l, 412l, 201`. Locations posted are `fsn1 fsn1 fsn1`.
    - `network_pins_location`: `INPUT_NETWORK=123`, queue `412u, 201`. Locations posted are `fsn1 fsn1`.
    - `rotation_wraps_and_respects_create_wait`: `INPUT_CREATE_WAIT=4`, all `412u`. Locations posted are `fsn1 nbg1 hel1 fsn1`, and the exit code is non-zero.
    - `other_error_fails_fast`: queue `422`. Exactly 1 POST, a non-zero exit code, and the body is printed.
    - `fallback_disabled`: `INPUT_LOCATION_FALLBACK=''`, queue `412u, 201`. Locations posted are `fsn1 fsn1`.
- [ ] **Step 2:** Run `bash tests/test-create-retry.sh`. Expected: FAIL in `unavailable_rotates`, which posts `fsn1 fsn1 fsn1`.
- [ ] **Step 3:** Implement the rotation in the create loop.
  - It applies only when the code is `resource_unavailable`, the candidate list has more than one entry, and network, primary IPv4 and primary IPv6 are all `null`.
  - Each failed attempt prints `Attempt N/MAX: <code> in <location>`.
- [ ] **Step 4:** Run `bash tests/test-create-retry.sh && shellcheck *.sh tests/*.sh`. Expected: all scenarios PASS and shellcheck is clean.
- [ ] **Step 5:** Commit `feat: try the next location when one is out of capacity`. Push the branch and open the PR. The body cites core run 46978915950: 360 × 412 in fsn1, about 1 h.

### Task 4: Record it in nova.ci (after Task 3 is merged)

**Files:**
- Modify: `docs/pipeline/runners.md`, in the "Reading a bootstrap failure" table. The `resource_limit_exceeded or resource_unavailable` row becomes: unavailable → next location; limit exceeded → retry 360 × 10 s as before.

- [ ] **Step 1:** Edit the row and run `./scripts/validate.sh`. Expected: `VALIDATION OK`.
- [ ] **Step 2:** Commit: `docs: hcloud action now changes location when one is out of capacity`. Open the PR.
