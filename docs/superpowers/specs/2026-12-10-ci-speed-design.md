# CI speed: design

**Status:** approved by the user on 2026-12-10 ("виглядає здраво можна пробувати"), with items 5 and 9 changed as noted below. Research data and the full evidence are in `~/novatalks/_scratch/ci-speed-2026-12-09/` (HANDOFF.md and `data/`).

## Intent

Builds and scans take up to ~30 min of wall time. The user wants them faster.

Measured over 2026-11-25 to 12-09, the jobs themselves run ~6–14 min. The rest is queueing for a Hetzner runner:
- `small` pool: 2646 queue-min against 1085 run-min;
- build wall time: p50 16 min, p90 33 min.

## Goals

- Cut queue time first, then in-job time.
- Target: build wall time at p90 around 15–20 min.

## Non-goals

- Per-pipeline parallelism, i.e. 2 runners per pipeline or lint ‖ unit. Under contention it saves no runner-minutes and doubles each pipeline's slots.

## Anti-goals

- Any change that weakens a guard in `.claude/rules/`.
- Any skip that reports ✅ for work that did not run.
- A timeout or fallback that makes a failure look green.

## Constraints (user decisions, 2026-12-10)

- **No new in-cluster runner pool on the dev cluster.** It has little memory. This drops the original item 5 (`ci-light` ARC scale set).
- **Product base images stay unpinned** (`wolfi-base`, `nginx:latest-dev`), so builds pull the current OS. This drops digest-pinning from the original item 9. A Docker layer cache that depends on a stable base is therefore out of scope.
- Product-repo caller edits are avoided. Everything here lives in nova.ci or nova.ci.hcloud-github-runner.

## Approaches considered

| Approach | Verdict |
| --- | --- |
| A. More runners per pipeline (the original ask) | Rejected: makes contention worse. |
| B. Fix provisioning and remove queue slots and duplicated work | **Chosen.** Simulated p90 33 → ~18 min. |
| C. Warm pool / bigger VMs / per-run FIFO label | Rejected: little gain (C1), no gain (C2), strands pipelines when the watchdog deletes a VM (C3). |

## Delivery: one PR per wave item, in this order

**Wave 1 (no invariant change)**

1. Step-level `timeout-minutes` on the heavy steps of `linter`, `unit-test` and `build-image` in `ci-build-ntk-on-push-tags-build.yaml`.
   - A step timeout fails its job red, so the `End * Step` statuses read ❌, never ✅.
   - Values leave room for the slower in-cluster fallback (core unit tests take up to ~27 min there).
   - Case it fixes: unit tests hung 6 h in run 46978915950.
2. Remove the switcher's `preparation` ("CI Build Trigger Switcher Start") job. It only dumps the event context, nothing `needs` it, and it held one queue slot per pipeline (351 runs, 593 queue-min).
3. In `nova.ci.hcloud-github-runner`, on `resource_unavailable` (location out of capacity), move to the next location: fsn1 → nbg1 → hel1, then round again.
   - `resource_limit_exceeded` (account limit) keeps today's wait-and-retry in place, because another location cannot help.
   - No rotation when a network or primary IP is configured, because both are bound to a location.
   - Every failed attempt logs the Hetzner error code; today it is swallowed.

**Wave 2 (changes `.claude/rules/runners.md`; needs the real Hetzner project limit first)**

4. Provisioning in `ci-build-create-runner.sh`:
   - per-slot create locks (`runner-create-lock-<size>-<k>`, still in Hetzner, still failing open);
   - below the cap, the build pool creates rather than reuses;
   - `small` cap 2 → 4, so `MAX_TOTAL_RUNNERS` becomes 10;
   - plus a scenario in `scripts/test-create-runner.sh`.
6. Core per-SHA dedupe of lint, unit and SAST across sibling target tags. It reports `⏭️ covered by <run>`, and runs everything when no sibling exists. It needs `actions: read`, and the callers' default token permissions must be checked first.
7. Merge `linter` and `unit-test` into one job. This changes the `needs: [linter]` rule in `dispatch-build-test.md`.

**Wave 3 (in-job time)**

8. A `node_modules` cache for lint and unit (`actions/cache`, SHA-pinned), keyed on the lockfile, saved on push only.
10. Pre-warm fresh VMs in the hcloud action's boot script: install Docker and pull the scanner images by their pinned digests.
11. Core `jest.config.js` `maxWorkers`, through a product PR.

## Left to the builder

- Exact timeout values.
- The location order after `hel1`.
- How the rotation is exposed: an input with a default, so callers need no edit.

## Outcome (2026-12-11)

Waves 1–3 are closed. Everything below was checked against `main` at 62357f2. The numbers for the dropped items are the reason they were dropped. If one of these ideas comes up again, start from the number.

**Baseline to compare against** (2026-11-25..12-09): build wall p50 16 min, p90 33 min; the `small` pool queued 2646 min against 1085 min of work. Nobody has re-measured since. The user is watching the effect over time.

| # | Item | Result |
| --- | --- | --- |
| 1 | Step timeouts | **Shipped**, #109: install 15 min, lint 20, unit 45, `Build and push` 30. |
| 2 | Drop the switcher's `preparation` job | **Shipped**, #109. |
| 3 | Location rotation | **Shipped**, hcloud#4 (`location_fallback`, default `fsn1,nbg1,hel1`). On 2026-12-10 the whole cx line was out in all three EU locations at once, so rotation alone did not help. hcloud#5 added `server_type_fallback` (cx33/43/53 → cpx32/42/62 at about 4× the hourly price). #110 counts that cpx twin toward its size's cap; before #110, a fallback VM got past the cap. hcloud#6 (2026-12-11) also moves on when Hetzner accepts the create and then fails its `create_server` action, which twice that day sent a pipeline to the 3-pod `nova-arc` fallback and held every repository's bootstrap for up to 51 min. |
| 4a | Per-slot create locks | **Shipped**, #115. `runner-create-lock-<size>-<k>`. Five old per-size groups `runner-create-lock-<size>` are left in Hetzner. Nothing reads them, and they are safe to delete by hand. |
| 4b | Create instead of reuse below the cap | **Dropped**, #112. A branch push's VM is the warm runner for the tag pushed seconds later: 8 of 10 such VMs (2026-12-04..11) ran a build within minutes. Creating first would throw that away. |
| 4c | `small` cap 2 → 4 | **Open.** It needs the Hetzner project limit (Console → Limits), which the team cannot see yet. The API has no limits endpoint. The simulated p90 of 33 → ~18 min is for item 4 as a whole, not for the cap alone. |
| 5 | `ci-light` ARC pool | **Refused** (constraint above: dev-cluster memory). |
| 6 | Per-SHA dedupe of lint/unit/SAST | **Dropped.** It would have saved 0.1 h in two weeks. The tags of one commit are pushed together and run concurrently, so there is no finished sibling to reuse. PR runs test the merge commit, so PR→tag reuse is invalid. #113 keeps the cheap half: core unit tests run once per commit, on the build-engine target (and `scan*`/`apiscan*`, which build the engine). The five secondary images report `⏭️ n/a (unit tests run on the build-engine build)`. No lookup and no `actions: read` are needed. |
| 7 | Lint and unit in one job | **Shipped**, #111 (`lint-and-unit`). Core job time, as measured: before, two jobs took 5.2–6.9 min with a runner queue between them (three tag pushes, 12-09/10). After, one job takes 2.0–3.8 min (five tag pushes, 12-10/11, four of them red, so this range is indicative). |
| 8 | Dependency cache | **Shipped**, #114. A `node_modules` cache replaces the npm cache for `npm ci` repositories (never both: core's Actions cache was at 8.2 of 10 GB). Core also gets jest's transform cache: 64 s on a fresh VM against 30 s on a warm one, ~7 MB. |
| 9 | Docker layer cache | **Dropped.** The trunk registry cache is imported but hits 0 layers, because `wolfi-base:latest` changes digest and every layer after `apk` misses. Base pinning is refused. Per-branch registry caches would grow GHCR, which counts toward `actions_storage`. A VM-local BuildKit cache would hit 14 of 62 build-image jobs in 14 days, about 14 min per fortnight. |
| 10 | Pre-warm fresh VMs | **Dropped.** A fresh VM pays 25 s for Install Docker (0 s on a warm VM) and 18 s more for Semgrep: ~25 min in total over 4.4 days (42 VMs). Doing it at boot only moves the time. Doing it in the background makes apt race the jobs' own `apt-get`. |
| 11 | jest `maxWorkers` | **Dropped**, core#404 closed. 2 workers took 28.9 s and 3 workers 29.0 s. 4 workers were OOM-killed on the 8 GB cx33. The lever was the cold transform cache (item 8). |
| C1 | Warm pool (one always-on VM) | **Not done.** 120 VM creates in 14 days, boot median 122 s. About 78 of 108 VMs started with no other build VM up, so it would save ~2 min for ~5 pipelines a day. The queue is the cap, not the boot. |
| — | `ci-bootstrap` fallback | **Refused.** It would need edits to the product callers. |

**Seen live by 2026-12-11 13:00Z:**

- #111: yes.
- #113: yes, on a core pull request's `build-reporting` leg (job 149921007217, `UNIT_CHECK=⏭️ n/a (unit tests run on the build-engine build)`). A secondary core *tag* push has not run since.
- #114: no. The last product build started at 11:27Z, before the 11:29Z merge. Look for this on the first `npm ci` build:
  - a miss, then a save;
  - then a hit that skips `Install deps for lint`;
  - on core, `Locate jest cache` printing a directory.
