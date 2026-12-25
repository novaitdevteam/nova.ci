# Runners

<p align="center">
  <img src="assets/runners.gif" width="100%" alt="runner selection: reuse an idle runner, check per-size and global caps, take a create lock, then either create a runner or wait" />
</p>

Connected repositories download and run [`ci-build-create-runner.sh`](../../.github/workflows/ci-build-create-runner.sh) from `main`. The script:

- fetches the full Hetzner server list with pagination (`per_page=50`), so cap counts are not truncated to the API's default first page of 25
- lists GitHub self-hosted runners named `dev-00-gh-runner-*` (paginated, `per_page=100`, so idle runners past the first page stay visible)
- **reuses** an online idle runner whose size priority is at least the required size **and** whose backing Hetzner VM is in `running` status — registrations whose VM is deleting or gone (ghosts) are skipped, since a job queued on them would never start
- enforces a global `MAX_TOTAL_RUNNERS` cap (env-overridable, default `10` — the sum of the per-size caps: 4 small + 4 medium + 2 large) counting **all** `dev-00-gh-runner-*` Hetzner servers in any status, across all sizes; at the cap the run goes to the wait queue regardless of per-size counts
- checks the whole Hetzner project against `HCLOUD_SERVER_LIMIT` (default `10`, every server counts: demo hosts and both pools). When it is full, a run whose size already has a VM waits for that VM; a run whose size has none still creates, and the action retries until a server goes away
- scopes every count and the reuse filter to one pool, so a build never counts a `dev-00-gh-runner-e2e-*` VM (see [The E2E pool](#the-e2e-pool)). Before the pools reached `main`, the build script counted them as `small`: on 2026-09-25 two idle E2E VMs filled the small cap, and every build queued behind runners it could never use
- otherwise counts per-size Hetzner servers (`starting`, `initializing`, `running` of the required `server_type`) straight from the Hetzner API (the cx type and its cpx twin), and creates a runner only while that size is below its cap — 4 `small`, 4 `medium`, 2 `large`, 4 in the E2E pool (see [Sizing](#sizing-novatalkscore-only))
- emits `runner_need`, `runner_labels`, `runner_size`, `runner_name`
- runs under `set -euo pipefail` and fails the step loudly (`::error::`) on any Hetzner/GitHub API or parse error, instead of deciding on empty counts
- annotates wait-queue decisions with `::notice::` (runners of that size exist and will free up) or `::warning::` (starvation risk: no active VM of that size exists), plus a job-summary diagnostic block with the cap counts

A random 0–9 second jitter runs before the lookups to spread out concurrent triggers.

The script does not know what the switcher will route, so a plain feature-branch push also gets a VM, even though no job runs on it. Leave it that way: developers push the branch and its `build`/PR trigger seconds apart, and that VM is the warm runner the build picks up. Between 2026-12-04 and 2026-12-11, ten push runs created a VM and routed nothing; eight of those VMs then ran a tag or PR build of the same repository within minutes. The other two were not traced: build runners are shared across repositories, so they may have served one elsewhere. Teaching the script the switcher's routing would duplicate dispatch logic and cost those builds a two-minute boot.

## Where the bootstrap runs

The two caller jobs that pick and create a Hetzner runner (`Check available runners`, `Create Hetzner Cloud runner`) run on **`runs-on: ci-bootstrap`**. That label belongs to `nova-arc`, an organisation-level [runner scale set](https://docs.github.com/en/actions/hosting-your-own-runners/managing-self-hosted-runners-with-actions-runner-controller/about-actions-runner-controller) on the `dev-01-dev` cluster: ARC `gha-runner-scale-set` 0.14.2, controller in `arc-systems`, runners in `arc-runners`. Its values file and the commands that install it are in [`infra/arc/`](../../infra/arc/README.md).

The jobs used to be on `ubuntu-latest`, and they were the organisation's last GitHub-hosted jobs. Each one billed a one-minute minimum for about ten seconds of work. On 2026-09-28 the minutes ran out, and GitHub refused every job, the bootstrap included. As a result nothing in the organisation started. The scale set costs no minutes.

`nova-arc` carries two labels, and each one has its own job:

- **`ci-bootstrap`** is what the callers target. No other runner carries it, so bootstrap never waits for a Hetzner VM. It can still wait behind a build: `nova-arc` also takes `self-hosted` jobs, and it has three pods at most. When Hetzner is down and every build falls back, three fallback builds hold every pod, and the next bootstrap queues until one of them finishes.
- **`self-hosted`** is the fallback. If `find-runner` cannot hand out a Hetzner runner (the Hetzner API is down, or the bootstrap itself failed), or it asked for a new VM and `create-runner` did not succeed, the caller passes an empty `runner_labels`, and the switcher's `${{ inputs.runner_labels || 'self-hosted' }}` sends the build to whichever `self-hosted` runner is free: a Hetzner VM or `nova-arc`. GitHub has no "try A, else B" in `runs-on`; a shared label is the whole mechanism. The same label serves the five callers that never had a `find-runner` (`nova.docs`, `novatalks.mobile`, `novatalks.ui-lite`, `novatalks.botflow.flows`, `novatalks.uspacy.connector`).

The runner image is `ghcr.io/actions/actions-runner:2.339.1`, with a pinned `docker:29.7.2-dind` sidecar. The pinning matters: the chart's own dind mode uses an unpinned `docker:dind` with `IfNotPresent`, and the nodes had a 2022 copy cached, which is Docker 20.10. A pinned runner image also has a deadline: GitHub [stops queuing jobs](https://github.blog/changelog/2026-06-12-github-actions-minimum-version-enforcement-timeline-for-self-hosted-runners/) to a runner that is not updated within 30 days of a new runner release, so bump this pin for each release and re-run the `helm upgrade` in [`infra/arc/`](../../infra/arc/README.md); Dependabot does not watch this file. The image lacks `envsubst`, which the Hetzner create action calls, so each pod installs `gettext-base` when it starts. `minRunners: 1` keeps one pod warm. `maxRunners` is 3, and the requests are 1 CPU / 2Gi for the runner plus 250m / 512Mi for dind. The pods share `dev-01-dev` with the labs, the E2E stand, argocd and longhorn: on 2026-09-29 `dev-01-k3sa02d` went `NotReady` at 96% memory requests, just after three of these pods, then requesting 1Gi and nothing for dind, had started there.

The legacy summerwind controller (`actions-runner-system-prod`) still runs beside it until `nova-arc` has carried traffic for a few days. Its runners were patched from `v2.331.0` to `v2.337.0` on 2026-09-29, because GitHub forced a self-update on every job, the ephemeral pod exited partway through, and the pods restarted every 20–60 seconds.

### Reading a bootstrap failure

| What you see | What happened | What to do |
| --- | --- | --- |
| `Check available runners` is red with *"The job was not started because recent account payments have failed or your spending limit needs to be increased"*, and the build jobs after it are green | That branch still carries the old caller, with `runs-on: ubuntu-latest`. GitHub refused the bootstrap, `runner_labels` came out empty, and the build ran on a `self-hosted` runner. On `novatalks.ui` run 36586323268 that was a `nova-arc` pod. | The image is fine. The run stays red on that branch until it has the caller from the owner's `ci/bootstrap-on-arc` PR. |
| A `pull_request_target` run is red on its first job, while `pull_request` on the same PR is green | The old caller still subscribes to `pull_request_target`, and that event runs the **base** branch's copy of the caller, so fixing the PR branch does not fix it. The switcher routes nothing for that event anyway. | Ignore it. It stops when `ci/drop-unused-triggers` is merged into the base branch. |
| `Create Hetzner Cloud runner` runs for up to an hour, then goes red; the build then starts in-cluster | Hetzner kept refusing the create. `nova.ci.hcloud-github-runner` retries every 10 s, 360 times (its `create_wait` default), before it fails; the fallback only fires after that. Each attempt logs `Attempt N/360: <code> for <type> in <location>`. On `resource_unavailable` (out of capacity) it moves to the next location in `location_fallback` (`fsn1,nbg1,hel1`), unless a network, volume or primary IP pins it; once the type has failed everywhere, it tries the cpx twin (`server_type_fallback`) in the same locations. On `resource_limit_exceeded` (the project limit) it stays put. | `resource_limit_exceeded`: the project is at its server limit (10, `HCLOUD_SERVER_LIMIT`). The create goes through on its own once any server is deleted; do not cancel the run. If the limit is raised in the Hetzner Console, raise `HCLOUD_SERVER_LIMIT` with it. `resource_unavailable` for both the cx type and its cpx twin everywhere: a Hetzner capacity shortage; wait it out. |
| The build waits on a size label (`small`, `medium`), and nothing is being created | This is the wait queue at a cap; `Check available runners`' job summary has a "Runner wait queue" block with the counts. **There is no fallback from here.** The job waits for a Hetzner runner of that size to free up. | Usually nothing: a runner frees up within minutes. A `::warning::` means there is no active VM of that size, and nothing may come. |

A build that falls back to `nova-arc` gets a pod that requests 1 CPU and 2 Gi (limit 3 CPU / 6 Gi), on a cluster it shares with the labs. It is slower than a Hetzner VM. The fallback exists to keep builds moving during an outage, not to carry the normal load.

## The Hetzner VM image

A Hetzner runner boots Hetzner's own `ubuntu-24.04` system image and installs the latest runner agent on every boot: that is `nova.ci.hcloud-github-runner`'s default, and callers pass no `image` or `runner_version`. The agent is the version GitHub enforces — an outdated self-hosted runner stops receiving jobs — so `latest` stays. The OS version is ours to choose: `ubuntu-latest` moving to 26.04 does not touch these VMs, and `ubuntu-26.04` is available on Hetzner when we decide to move. Try it on one repository first (`image: ubuntu-26.04` in that caller), then change the action's default, which moves every repository at once.

Callers used to pass `image: 370307291` with `runner_version: skip`: a March 2026 snapshot with the agent preinstalled. The action ignored both from 2026-06-01, and now maps that pair to the default with a warning, because older branches and tags still send it.

## Create lock

The create decision (this script) and the actual VM creation (the caller's next step) are minutes apart when the create job queues for a `nova-arc` pod (up to 1000 s in 2026-12-14..24), and a new VM only becomes visible to the per-size count once Hetzner lists it — so two concurrent triggers could both see room and both create. Before emitting `runner_need=true` the script takes a TTL lock:

- There is **one lock per slot**, not per size: a Hetzner placement group named `runner-create-lock-<size>-<k>` guards the k-th VM of that size. A run starts at slot *k* = the number of that size's VMs Hetzner already lists, and moves to the next slot while one is held, up to the per-size cap. Two runs that both see an empty pool therefore create two VMs; with one lock per size the second waited out the TTL, which was 64 of 358 decisions between 2026-11-25 and 12-09, all with 0–1 VMs up. A slot at or above the cap is never tried, so the cap still bounds the creates. The groups named `runner-create-lock-<size>` (no slot) are left over from the per-size lock; nothing reads them, and deleting them by hand is safe.
- The lock lives in the same project the runner VMs live in. Placement group names are unique per project, so `POST /placement_groups` is atomic — a `uniqueness_error` means somebody else holds the lock. A placement group is free, pure metadata, and creating one triggers no account notifications.
- It uses the same `HCLOUD_TOKEN` every caller already passes to create VMs, so the lock is **org-wide** with **no extra credentials and no GitHub permissions**. (GitHub-side variants — a lock ref in a shared repo or the caller's own repo — all foundered on token scope: the org PAT has no relevant `contents: write`, and the built-in `GITHUB_TOKEN` would need per-caller wiring.)
- The group's `epoch` label carries the acquisition timestamp. A lock younger than `RUNNER_LOCK_TTL_SECONDS` (default `1200`) sends the run to the next slot, and when every slot below the cap is held, to the wait queue with a `::notice::`; an older, far-future, or unreadable lock is treated as stale, deleted and re-acquired.
- Nobody releases it explicitly — it expires by TTL, by which time the winner's VM is visible to the per-size count, which takes over as the guard. The next trigger for that size clears the stale group. The TTL was 60 s until 2026-12-24: 37 of 77 create jobs started later than that, so locks expired before their VMs existed and `small` reached 7 VMs at a cap of 4. 20 minutes covers the slowest wait and is no longer than the watchdog's grace period. The cost: when a create fails, its slot stays held for up to 20 minutes.
- The machinery **fails open**: any API failure emits a `::warning::` and proceeds without the lock (degrading to the small pre-lock race window) rather than blocking runner creation.

## Sizing (`novatalks.core` only)

Different tag types have very different resource needs, so `novatalks.core` uses a differentiated matrix:

| Tag substring | `base_ref` | `test_mode` | Size | Hetzner type | Why |
| --- | --- | --- | --- | --- | --- |
| `scan*` | any branch | — | `medium` | cx43 | runs [DAST](../security/sast-dast.md): postgres + redis + app + ZAP |
| `apiscan*` | any branch | — | `medium` | cx43 | runs the authenticated API scan: postgres + redis + app + ZAP |
| `build` | `main` / `master` / `development` | — | `medium` | cx43 | trunk builds run DAST |
| `build` | any other branch | — | `small` | cx33 | lint + build only |
| `unit-test` | — | `unit` | `medium` | cx43 | CPU-bound, no DB services |
| `int-test` / `full-test` | — | `integration` / `both` | `large` | cx53 | needs postgres + redis + app |
| anything else | — | — | `small` | cx33 | default |

When Hetzner has no capacity for the cx type in any of fsn1, nbg1 and hel1 (all three cx types were out on 2026-12-10), `nova.ci.hcloud-github-runner` creates its cpx twin with the same cores and memory: `cpx32`, `cpx42` or `cpx62`, about four times the hourly price (cx and cpx prices from the Hetzner API on 2026-12-10). The per-size count includes the twin, so the caps hold whichever type was created.

`scan*` and `apiscan*` are matched first, and `unit-test` before the generic `test` check, so unit-only runs get `medium` while `int-test` and `full-test` get `large`.

**The `medium` branch for trunk builds exists for the DAST stack, not to make builds faster.** It mirrors the DAST gate exactly rather than approximating it: a `scan*` tag runs DAST on any branch and used to fall through to `small`, and a `build` tag only runs DAST when its `base_ref` is a trunk branch. `medium` is sized for the DAST stack — postgres, redis, the application and ZAP on one VM, the same load `int-test` already earns `large` for — so narrowing it back to feature-branch builds would leave trunk builds, the ones that actually run DAST, on `small`. Widening it to every `novatalks.core` build moves ordinary feature builds into the `medium` pool, where they start contending with unit-test runs.

A tag push carries no branch in `GITHUB_REF`, so `base_ref` is read from the event payload with `jq` inside the script — the same field `build-image` derives `SHORT_REF_NAME` from, so sizing and scanning agree by construction. It is not a new input, because that would mean editing every product-repository caller.

The matrix applies **only to real tag pushes** (`refs/tags/*`). Branch pushes and pull request events carry no sizing intent — `GITHUB_REF` is `refs/heads/<branch>` or `refs/pull/<n>/merge`, not `refs/tags/*` — so they always resolve to `small`, and a branch named `NC2-123-fix-test-timeout` never provisions a large VM. This is about the *ref that triggered the run*, not about the branch a tag points at: a `build` tag pushed on trunk is still a tag push, and still gets `medium`.

One tag push provisions one runner size for the whole run, so a `full-test` tag runs both suites on the `large` runner (acceptable — only unit-only runs get `medium`), sequentially, since `integration-tests` needs `unit-tests`.

Each size class has its own cap, measured from Hetzner server state rather than GitHub registrations, so in-flight creations count and offline ghost registrations do not. **`small` and `medium` are 4; `large` is 2** (`MAX_SMALL_RUNNERS` / `MAX_MEDIUM_RUNNERS` / `MAX_PER_SIZE` override them). `medium` is the scan pool: a `novatalks.core` trunk push builds two targets at once, and each fans out into `trivy-scan`, `sast-scan`, `dast-scan` and `api-scan` in parallel rather than in a chain — a fan-out is worth nothing without somewhere to fan out to. `large` has no such fan-out (one long `int-test` job), so a third VM there would idle. `small` has none either, but it is where the queue is: in 2026-11-25..12-09 it spent 2.4× its run time queueing, and in 72% of those queued minutes fewer than 2 `small` VMs were up. It is 4 since 2026-12-11. The Hetzner project holds 10 servers, two of them demo hosts, so 8 are left for both pools and the caps add up to more than that; `HCLOUD_SERVER_LIMIT` bounds them together. `medium` and `large` are independent pools, so unit-test and integration-test runs never contend. Trunk and `scan*` builds do share the `medium` pool with unit-test runs — that is the cost of the DAST sizing branch, and the reason it is kept as narrow as it is. All pools also share the global `MAX_TOTAL_RUNNERS` cap.

**All other repositories always use `small`, regardless of tag** — with one exception, `novatalks.tests`, which has a pool of its own.

## The E2E pool

`novatalks.tests` resolves to `e2e-small` (cx33) or `e2e-medium` (cx43, when its form asks for `medium` or `large`), and its VMs are named `dev-00-gh-runner-e2e-*`. Counts, caps, the reuse filter and the create lock are all scoped to one pool, so the two never borrow from each other: a build cannot pick up an idle E2E runner, an E2E run cannot pick up a build one, a full build pool does not block a suite, and the E2E pool has its own cap, 4 since 2026-09-21.

**An E2E run takes a runner of its own while the pool is below that cap**, instead of
reusing an idle one. Reuse returns a *label*, not a reservation: two runs dispatched seconds
apart both see the same idle runner — neither job has started, so it is not busy yet — both
decide no VM is needed, and both queue on one machine. A suite sat queued for 50 minutes that
way on 2026-09-21 while there was room for three more VMs. The build pool still reuses, and
should: its jobs are minutes long, so waiting briefly for a warm runner beats a two-minute
boot, while a suite that guesses wrong waits for the length of another suite. At the cap
there is nothing to create, so an idle runner is exactly what to wait for. It was 2 while every run needed the stand and a third would only queue behind its shared account; an ephemeral run brings its own stack and shares nothing, so the cap was all that serialised them. Raising it takes nothing from product builds, because the pool counts and caps itself.

The reason is duration rather than size. The `@e2e` regression takes 1.2 h; sharing the build pool would park it on one of the two `small` runners for that long and queue every other repository's build behind it. The name still begins with `dev-00-gh-runner-`, so the leak watchdog and any project-wide total keep seeing these VMs.

The size input remains a measuring tool: four Playwright workers load a 4-core runner to 2.3, and the regression took the same 1.2 h on 4 and on 8 cores. An unknown value, or a push or pull request that carries no inputs, resolves to the small size, never up.

---

[← Build pipeline](build-pipeline.md) · [Docs index](../README.md) · [Notifications →](notifications.md)
