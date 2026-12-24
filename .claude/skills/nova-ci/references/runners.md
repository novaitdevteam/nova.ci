# Runners — depth

The skill's reference for `.github/workflows/ci-build-create-runner.sh`, the Hetzner create
action and the ARC bootstrap. Rules: [`.claude/rules/runners.md`](../../../../.claude/rules/runners.md)
(the "why" and incident behind each number). Human page: `docs/pipeline/runners.md`.
Harness: `scripts/test-create-runner.sh` — any change to the script adds a scenario there
first. Diagnosing a live queue: `runner-diagnostics.md`.

## Contents

- Where things run
- What the script decides, in order
- Sizing (`novatalks.core` only)
- Caps
- Reuse and counting
- Per-slot create lock
- Hetzner create: location and type fallback
- The E2E pool
- Docker and mobile APK prerequisites

## Where things run

- The caller's `find-runner` ("Check available runners") downloads the script from
  `nova.ci@main` and runs it; `create-runner` ("Create Hetzner Cloud runner") calls
  `novaitdevteam/nova.ci.hcloud-github-runner@main` with `server_type: runner_size`.
- Both bootstrap jobs run on `runs-on: ci-bootstrap` — the in-cluster ARC scale set
  `nova-arc` on `dev-01-dev` (values in `infra/arc/`). Never move them back to
  `ubuntu-latest`: they were the organisation's last billed minutes, and when those ran out
  on 2026-09-28 nothing started. `nova-arc` also carries `self-hosted`, the fallback for an
  empty `runner_labels` (failed `find-runner` or failed create) and for the five callers with
  no `find-runner`; keep that label. See `docs/pipeline/runners.md#where-the-bootstrap-runs`.
- The build jobs run on the Hetzner VM (`dev-00-gh-runner-*`), labelled with its size.

## What the script decides, in order

1. Resolve `REQUIRED_SIZE` (sizing below) and its Hetzner type plus cpx twin.
2. Sleep a 0–9 s random jitter to spread concurrent triggers.
3. List Hetzner servers (paginated, `per_page=50`) and count the pool; fail loudly
   (`::error::`) on any API or parse error rather than deciding on empty counts.
4. List GitHub org runners (`per_page=100`) and **reuse** an online, idle runner of at least
   the required size whose VM is `running` → `runner_need=false`, `runner_labels=<its
   label>`. (The E2E pool skips reuse below its cap — see below.)
5. Global cap reached → wait queue.
6. Per-size cap reached → wait queue; otherwise take a per-slot create lock →
   `runner_need=true`, `runner_size=<cx type>`, `runner_name`, `runner_labels=<size>`.
   Every free slot held → wait queue (`::notice::`).

Outputs: `runner_need`, `runner_labels`, `runner_size`, `runner_name`.

## Sizing (`novatalks.core` only)

Only real tag pushes (`refs/tags/*`) are sized; branch and PR refs always resolve to `small`,
so a branch named `NC2-123-fix-test-timeout` never provisions a large VM.

| Tag | `base_ref` | `test_mode` | Size | Type (cpx twin) | Why |
| --- | --- | --- | --- | --- | --- |
| `scan*` | any | — | `medium` | cx43 (cpx42) | runs DAST: postgres + redis + app + ZAP |
| `apiscan*` | any | — | `medium` | cx43 (cpx42) | runs the authenticated API scan, same load |
| `*build*` | `main`/`master`/`development` | — | `medium` | cx43 (cpx42) | trunk builds run DAST |
| `*build*` | anything else | — | `small` | cx33 (cpx32) | lint + build only |
| `*unit-test*` | — | `unit` | `medium` | cx43 (cpx42) | unit tests, no DB services |
| `*test*` | — | `integration` / `both` | `large` | cx53 (cpx62) | needs postgres + redis + app |
| anything else | — | — | `small` | cx33 (cpx32) | default |

- `scan*`/`apiscan*` match first, and `unit-test` before the generic `test` check, so
  unit-only runs get `medium` and `int-test`/`full-test` get `large`.
- `base_ref` is read from `$GITHUB_EVENT_PATH` with `jq` (a tag push carries no branch in
  `GITHUB_REF`, and a new input would mean editing every product caller); a missing or
  unreadable payload degrades to `small`, never up.
- **The `medium` branch exists for the DAST stack, not for faster builds.** `medium` is sized
  for postgres + redis + app + ZAP on one VM, the load `int-test` gets `large` for. Narrowing
  it to feature-branch builds leaves trunk builds (the ones that run DAST) on `small`;
  widening it to every core build puts ordinary builds into the medium pool, where they
  contend with unit tests.
- A `full-test` tag runs both suites sequentially on one `large` runner (one tag push = one
  size).
- Every other repository is `small` regardless of tag — except `novatalks.tests` (E2E pool).

## Caps

| Pool | Default | Override | Note |
| --- | --- | --- | --- |
| `small` | 4 | `MAX_SMALL_RUNNERS` | where every pipeline's first job queues (2.4× its run time in 2026-11-25..12-09); 4 since 2026-12-11 |
| `medium` | 4 | `MAX_MEDIUM_RUNNERS` | the scan pool: two core build targets each fan out into four parallel scans |
| `large` | 2 | `MAX_PER_SIZE` | one long `int-test` job; a third VM would idle |
| global | 10 | `MAX_TOTAL_RUNNERS` | the sum of the three — move them together or the global cap denies what the per-size caps allow |
| E2E | 4 | `MAX_E2E_RUNNERS` | inside the E2E pool it is also that pool's total |

The global cap counts every `dev-00-gh-runner-*` Hetzner server in any status, across sizes
(the E2E pool counts only its own). `medium` and `large` are independent, so unit-test and
integration-test runs never contend; trunk and `scan*`/`apiscan*` builds do share `medium`
with unit-test runs — the cost of the DAST sizing branch. The Hetzner project holds 10
servers and two are demo hosts, so the caps (10 build + 4 E2E) add up to more than fits:
`HCLOUD_SERVER_LIMIT` is what bounds them together.

## Reuse and counting

- Reuse picks GitHub-registered runners (online, idle, size priority ≥ required) whose VM is
  `running`; registrations whose VM is deleting or gone (ghosts) are skipped, since a job
  queued on them would never start.
- Per-size counts come straight from the Hetzner list (`starting`, `initializing`,
  `running`, matching the cx type **or its cpx twin**), not from GitHub registrations, so
  in-flight creates count and ghost registrations from failed creates do not block new ones.
  Counting only the cx type let a fallback VM slip past the cap; keep `FALLBACK_TYPE` in step
  with the action's `server_type_fallback: auto` map.
- A branch push that routes nothing still gets a VM. Do not teach the script the switcher's
  routing: that VM is the warm runner for the tag or PR pushed seconds later (eight of ten
  such VMs in the week to 2026-12-11).

## Per-slot create lock

Closes the check-then-act race between concurrent triggers (the winner's VM is not yet
visible to the per-size count while it is being created).

- One lock per **slot**: a Hetzner placement group `runner-create-lock-<size>-<k>` guards the
  k-th VM of a size. A run starts at k = the size's listed VM count and moves up while slots
  are held, never to k ≥ the per-size cap. One lock per size made the second of two
  simultaneous runs wait the TTL with 0–1 VMs up (64 of 358 decisions, 2026-11-25..12-09).
- Placement group names are unique per project, so `POST /placement_groups` is atomic
  (`uniqueness_error` = somebody else won). Same `HCLOUD_TOKEN` callers already pass: org-wide,
  no extra credentials, no GitHub permissions. GitHub-ref lock variants all failed on token
  scope; SSH-key objects were rejected because creating one emails account notifications.
- The group's `epoch` label is the acquisition time. Younger than `RUNNER_LOCK_TTL_SECONDS`
  (1200: creates start up to 1000 s after the decision) → next slot; every slot below the cap held → wait queue with `::notice::`. Older,
  far-future or unreadable → stale, deleted and re-acquired. Nobody releases a lock; TTL
  expiry hands the guard back to the per-size count.
- **Fails open**: any lock-machinery error emits `::warning::` and creates without the lock.
  Opposite of `secret-scan`, which fails closed. Keep the lock in Hetzner, org-wide and
  fail-open.
- Old per-size groups `runner-create-lock-<size>` (no slot) are unread leftovers; deleting
  them by hand is safe.

## Hetzner create: location and type fallback

`nova.ci.hcloud-github-runner` (its `action.yml` is the authority):

- `create_wait` (default 360) retries every 10 s — up to an hour — before it fails; the
  caller's `self-hosted` fallback only fires after that. Each attempt logs
  `Attempt N/360: <code> for <type> in <location>`.
- `resource_unavailable` (out of capacity): moves through `location_fallback`
  (default `fsn1,nbg1,hel1`), unless a network, volume or primary IP pins the location; once
  the type failed everywhere, `server_type_fallback: auto` tries the cpx twin
  (cx33→cpx32, cx43→cpx42, cx53→cpx62, same cores and memory, about 4× the hourly price) in
  the same locations. All three cx types were out in all three locations at once on
  2026-12-10. The same move happens when Hetzner accepts the create and its `create_server`
  action fails afterwards (hcloud#6; before it, the action waited 5 min for a vanished server
  and the build fell back to `nova-arc`).
- `resource_limit_exceeded` (the project's server limit): never moves, keeps waiting.
  The script checks `HCLOUD_SERVER_LIMIT` (10, every server in the project) first: at the
  limit it waits on the size's own VMs, and creates only when the size has none.
- The VM boots Hetzner's `ubuntu-24.04` and installs the latest runner agent each boot.

## The E2E pool

`novatalks.tests` resolves to `e2e-small` (cx33) or `e2e-medium` (cx43, when its form asks
for `medium` or `large`); VMs are `dev-00-gh-runner-e2e-*`. Counts, caps, reuse and the
create lock are scoped to that pool, cap **4** since 2026-09-21. `target: ephemeral` raises
the floor to `e2e-medium`. **Below the cap an E2E run creates its own VM rather than reusing
an idle one**: reuse returns a label, not a reservation, so two runs dispatched seconds apart
both saw one idle runner, both skipped creating, and both queued on one machine for 50
minutes. The build pool still reuses: its jobs are minutes long, so a short wait beats a
boot, while a suite that guesses wrong waits for the length of another suite. The pool exists
because the `@e2e` regression runs 1.2 h. Its `runner_size` input stays a measuring tool;
an unknown value or a push/PR falls back to the small size, never up.

## Docker and mobile APK prerequisites

- Docker build jobs call `.github/actions/install-docker/action.yml` (idempotent) before
  Docker login, Buildx or image builds; notifier jobs stay Docker-free.
- APK workflows (`…-mob-apk-build.yaml`, `…-mob-apk-build-public.yaml`) keep Node at
  `22.22.0` or newer (Quasar/Icongenie require it) and must not assume the self-hosted image
  has Android tooling: install `zip` and `unzip` before Gradle setup; resolve the SDK from
  `ANDROID_SDK_ROOT` or `ANDROID_HOME` with the common self-hosted fallbacks; `sdkmanager`
  installs `platform-tools`, `platforms;android-35`, `platforms;android-36` and `build-tools;35.0.0` on JDK 21; write
  `src-capacitor/android/local.properties` with the resolved `sdk.dir`; locate and use
  `apksigner` under that SDK.
