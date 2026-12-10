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
