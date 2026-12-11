---
name: nova-ci
description: Use when changing, reviewing, or documenting the NovaTalks shared CI repository nova.ci, including GitHub Actions reusable workflows, ci-build-trigger-switcher routing, PR build_target behavior, runner selection, Docker image tags, and agent documentation.
metadata:
  author: novatalks
  version: '1.0.0'
---

# Nova CI Skill

## Scope

Use this skill for work in `novaitdevteam/nova.ci`. The repo owns shared reusable GitHub Actions workflows used by multiple NovaTalks product repositories.

Primary files:

- `docs/`: canonical human-facing documentation, one page per topic (`docs/README.md` is the index)
- `README.md`: landing page only — value, quick start, links into `docs/`
- `AGENTS.md`: Codex-compatible agent instructions
- `CLAUDE.md`: Claude Code project instructions
- `.github/workflows/ci-build-trigger-switcher.yaml`: central dispatcher
- `.github/workflows/ci-build-ntk-on-push-tags-build.yaml`: main lint/build/publish workflow
- `.github/workflows/ci-build-ntk-on-push-tags-run-test.yaml`: test runner workflow (unit/integration/both)
- `.github/workflows/ci-build-create-runner.sh`: runner selection helper downloaded by product repo callers
- `.github/actions/action-cond/action.yml`: success/failure message selector used by notifier jobs
- `.github/actions/install-docker/action.yml`: Docker prerequisite helper for Docker build jobs
- `scripts/validate.sh`: validation harness — YAML, whitespace, skill mirror, docs links and assets, every `scripts/test-*.sh` self-check, the scanner-invocation, GITHUB_WORKSPACE and token-permissions guards, zizmor (template injection, unpinned uses, default-permission jobs and persisted checkout credentials fail at zero; pinned by SHA-256), actionlint (enforced); also `make validate`
- `.github/actions/e2e-stack/`: the ephemeral E2E stack (`target: ephemeral` on `ci-e2e-tests-manual.yaml`); rules in `.claude/rules/e2e.md`
- `scripts/test-create-runner.sh`: offline scenario self-check for `ci-build-create-runner.sh` (curl stubbed); extend it when adding a decision branch
- `.github/actions/gitleaks/action.yml` + `scan.sh`: the only place any workflow may invoke Gitleaks; `security/gitleaks/gitleaks.toml` is the central rule set and allowlist
- `scripts/test-secret-scan.sh`: offline scenario self-check for `scan.sh` (real git fixtures, pinned Gitleaks); extend it when adding a decision branch
- `.github/actions/semgrep/action.yml` + `scan.sh` + `canary.yaml`: the only place any workflow may invoke Semgrep (SAST)
- `.github/actions/dast/action.yml` + `scan.sh` + `dast-common.sh`: the unauthenticated OWASP ZAP scan (DAST) — `scan-mode` picks `zap-baseline.py` (default) or `zap-full-scan.py` (`full`, modern spider); `dast-common.sh` holds the shared tally parse sourced by all three ZAP callers
- `.github/actions/dast/targets.sh`: the one per-repository DAST table (port, health path, auth) — `dast_resolve_target <repo> <api|browser>`. Wiring a new repository into it is its own skill: `.agents/skills/dast-target-wiring/SKILL.md`
- `.github/actions/dast-target/action.yml`: the only way any workflow reaches `targets.sh` — sources it relative to its own `github.action_path` (never `${GITHUB_WORKSPACE}`, which in a `workflow_call` reusable workflow is the *caller's* checkout, not nova.ci's) and emits every `DT_*` value as a step output. Called by the `Resolve DAST target` / `Resolve api-scan target` steps in the build workflow and the `Resolve target` step in `ci-dast-pentest.yaml`.
- `references/`: the depth behind this skill's "SAST and DAST Semantics" section — one file per scanner surface, read on demand rather than in full
- `.github/actions/dast-api/action.yml` + `scan.sh`: the authenticated ZAP API scan (`apiscan*`, `novatalks.core`, telegram, whatsapp, signal, dialer)
- `.github/workflows/ci-dast-live-baseline.yaml`: the `workflow_dispatch` live baseline against the real deployment, target allowlisted
- `.github/actions/deps-scan/action.yml` + `scan.sh`: dependency scan over the checkout's own lockfiles — Trivy fs (called directly in the switcher's `deps-scan` job, same as every other Trivy job here) and OSV-Scanner (`ghcr.io/google/osv-scanner`, tag- and digest-pinned; the only place any workflow may invoke it). Emits `clean` / `findings` / `no-manifests` / `error`. OSV-Scanner's exit code (not just its JSON) decides `error` — a network failure can leave a clean-looking JSON body behind; only `0`/`1`/`128` are acceptable exit codes.
- `scripts/test-sast-scan.sh`, `scripts/test-deps-scan.sh`, `scripts/test-dast-scan.sh`, `scripts/test-dast-api-scan.sh`, `scripts/test-dast-targets.sh`: offline scenario self-checks (`docker`, and for DAST `curl`, stubbed); extend when adding a decision branch
- `scripts/gitleaks-baseline.sh`: one-time full-history secret audit across product repositories; deliberately not a CI job
- `.github/actions/notify/action.yml`: the only place that talks to Telegram and Google Chat
- `.github/workflows/ci-self-validate.yaml`: CI that runs the harness on PRs and pushes to `main`

## Workflow Model

Product repositories usually keep a local `.github/workflows/ci-build-trigger.yaml` workflow. That caller handles events and runner setup, then calls:

```yaml
uses: novaitdevteam/nova.ci/.github/workflows/ci-build-trigger-switcher.yaml@main
secrets: inherit
```

Keep dispatch behavior in `ci-build-trigger-switcher.yaml`, not in product repository callers, unless the task explicitly asks to change caller behavior.

## Dispatch Rules To Preserve

- Push tags containing `build`, or starting with `scan`, in standard build repositories call the main build workflow.
- Branch pushes no longer trigger builds. The `call-external-on-pull-request-merged` job ("Call Builder On Merge PR") is commented out as legacy since 2026-08-12: its `contains(github.event.head_commit.message, 'build')` condition matched the substring anywhere in the full commit message, so prose like "Specs build partial module graphs" or "Verified: nest build" built and published images from feature branches. Keep the block commented rather than deleted; if it is revived, gate it on an explicit marker (e.g. `[build]`) and/or a branch allowlist, not a bare `build` substring.
- `pull_request` events on `opened`, `synchronize`, `reopened`, and `ready_for_review` call the main build workflow, but run lint and unit tests only: the `build-image`, `trivy-scan`, and notifier jobs are gated on `github.event_name != 'pull_request'`.
- **Drafts included — do not re-add `!github.event.pull_request.draft`.** The product callers' `pull_request:` carries no `types:`, so GitHub never sends `ready_for_review`; with the draft filter in place, a pull request opened as a draft and then marked ready got no lint and no unit tests at all, and reported `skipped` rather than red (`novatalks.core#217` sat open a month that way). Every head SHA arrives via `opened` or `synchronize`, so marking ready needs no event of its own. `ready_for_review` stays in the action lists: inert with today's callers, correct if one subscribes.
- `novatalks.core` PRs lint two targets: `build-engine` and `build-reporting`; unit tests run once on `build-engine` and are skipped on `build-reporting`. On core tags they run only on engine builds (`build-engine`, `scan*`, `apiscan*`); the five secondary images report `⏭️ n/a (unit tests run on the build-engine build)`.
- Other standard PR build repositories lint with `build_target: build`.
- Tags containing `int-test` → `ci-build-ntk-on-push-tags-run-test.yaml` with `test_mode: integration` (backward compatible). The three test routes serve `novatalks.core` and `novatalks.rag`; rag's integration job runs pgvector (`shm` 1g, database `rag`), applies its own `docker/init-db.sql`, starts MinIO with bucket `rag-kb` and presets `RAG_TEST_FOUND_*_PORT`, matching the values its tests hardcode; its unit job runs `npm test`.
- Tags containing `unit-test` → `ci-build-ntk-on-push-tags-run-test.yaml` with `test_mode: unit`.
- Tags containing `full-test` → `ci-build-ntk-on-push-tags-run-test.yaml` with `test_mode: both`.
- The three test tag substrings (`int-test`, `unit-test`, `full-test`) do not collide.
- Specialized tag workflows exist for docs, mobile APK/PWA/SPA/CRM, chat widget and botflow assets.
- The chat widget builds with `npm ci` from its lockfile (never `yarn`: the repo has no `yarn.lock`, so yarn ignored the lockfile and shipped whatever was newest in range). The tag must be `build-<target>[-…]` with `<target>` ∈ `v2` `v3` `qa1` `ka` `dev`; the workflow sets `PUBLIC_PATH=/static/widget/<target>` itself and does not rely on the repo's `.env` (untracked once chatwidget#112 merges), folds the target into `SHORT_REF_NAME` so the release and zip carry it, and fails a bare `build` after deleting the tag.
- Playwright E2E is **dispatch only**: `workflow_dispatch` in `novatalks.tests` → `ci-e2e-tests-manual.yaml` with `tests_ref`, `test_tags`, `env_url` and `botflow_url` plus the rest of the form (`target`, `reset_stand`, `workers`, `suite_timeout_minutes`, the four image tags, ...), read in the switcher from `github.event.inputs`. No tag route; the `concurrency` group keys on `env_url`, since runs share a stand, and the stand's reset service holds a lease (`Take the stand` / `Release the stand`) that `/drop`, `/prune` and `/normalize` enforce, because the group cannot see a run from another repository or with the URL spelled differently. The stand's URLs are inputs (public, and one form must reach another stand); only the four credentials and the API token are secrets, named `E2E_*`. Seven environment variables total — the suite derives the client URLs from `ENV_URL`, and with `USE_DB` unset it needs no database, so the workflow carries no kubeconfig and no DB credentials. The lab restore/Redis-sync/engine-restart steps were removed on 2026-09-17: they needed in-cluster access the deprecated in-cluster runners had. Never `FLUSHALL` the stand's Redis — DB 15 holds `nr:flows`. A second **`target`** landed on 2026-09-21 as exactly that — an optional input with a default, not a second workflow: `lab` (unchanged) or `ephemeral`, which boots the whole product on the runner from four image tags and a chart version and destroys it afterwards. Its configuration is rendered from the published chart rather than listed in nova.ci, its flows are copied from the stand at boot, its origin is `localhost:18080` (the runner VM already has an nginx on 8080), and its `concurrency` keys on the run id so ephemeral runs never queue behind each other. `reset_stand` is refused there rather than ignored. See `.claude/rules/e2e.md` before changing it — most of what it does is a scar.
- The inline `secret-scan` job runs on `pull_request` (drafts included, like the build routes since drafts are linted too) and on branch pushes to the repository's `default_branch` or `main`/`master`/`development`, for 14 repositories — the 13 on the NC2-2742 list plus `novatalks.rag` (NC2-3092). Keep the `default_branch` half even when every repository looks conventional: it makes the gate follow whatever a repo treats as its trunk, and dropping it silently un-covers the next repo with an odd default (the failure mode is a scan that never runs, not one that errors). It is the one switcher job that is not a `uses:` dispatch — see Secret Detection Semantics.

Standard build repositories currently are:

- `novatalks.core`
- `novatalks.ui`
- `nova.botflow`
- `novatalks.flowrunner`
- `nova.chatsconnector.telegram-client-api`
- `novatalks.dialer`
- `nova.chatsconnector.genesys.cloud.premium.wizard.engine`
- `novatalks.geoip-api`
- `nova.chatsconnector.whatsapp-client-api`
- `nova.chatsconnector.signal-client-api`
- `novatalks.uspacy.connector`
- `novatalks.rag`

`novatalks.core` is excluded from the generic PR build route because it has dedicated PR targets.

## Build Target Semantics

`ci-build-ntk-on-push-tags-build.yaml` accepts optional `build_target`.

- Empty `build_target`: resolve lint and Dockerfile selection from `github.ref_name`.
- Non-empty `build_target`: use it as a synthetic build selector.
- `build-engine`: engine lint, `docker/engine.Dockerfile`, suffix `_engine`.
- `build-reporting`: reporting lint, `docker/reporting.Dockerfile`, suffix `_reporting`.
- `build-restore-historical`: `docker/restore-historical.Dockerfile`, suffix `_restore-historical`.
- `build-message-source-id`: `docker/message-source-id.Dockerfile`, suffix `_migrate-message-source-id`.
- `build-ai-token-envelope`: `docker/ai-token-envelope.Dockerfile`, suffix `_ai-token-envelope`.
- `build-ai-agent-worker`: `docker/ai-agent-worker.Dockerfile`, suffix `_ai-agent-worker`.
- `build` or any default target: `docker/server.Dockerfile`, no suffix.
- On `novatalks.flowrunner`, any target: `./Dockerfile` at the repository root, no suffix — it has no `docker/` directory for the default arm to find.
- On `novatalks.rag` — microservices, one image per process, each built by its own tag: `build-<process>[-…]` → `docker/<process>.Dockerfile`, suffix `_<process>`. The process list is read from the checkout's `docker/*.Dockerfile`, not kept in nova.ci, so a new process needs no change here; the longest matching name wins (`build-worker-index-2` is `worker-index` even beside a `worker`). A bare `build`, a `scan*` or an `apiscan*` tag builds the API, the representative image — `apiscan*` then runs its `api-scan` (`jwt-es256`). A name with no Dockerfile fails the step rather than publishing the wrong image under a plausible tag. It has no `server.Dockerfile`.

Pull request events run lint and unit tests only. Keep the `build-image` and notifier jobs gated on `github.event_name != 'pull_request'` so PRs never build or publish an image.

PR builds must not delete tags. Keep tag deletion guarded by `github.ref_type == 'tag' && inputs.build_target == ''`.

Image tag ref labels should use `github.head_ref` for PRs and be sanitized for Docker compatibility.

Mobile PWA/SPA/CRM image tags should keep variant suffixes before the short SHA, matching the main build workflow:

```text
<release>_<short-ref-name><image-suffix>_<short-sha>
```

Use `_pwa`, `_spa`, and `_crm` for the corresponding mobile web build tags.

Mobile APK workflows should keep Node.js at `22.22.0` or newer because current Quasar/Icongenie tooling requires at least that Node version.

## Test Execution Semantics

### Unit Test Gate (ci-build-ntk-on-push-tags-build.yaml)

Lint and unit tests run in **one job, `lint-and-unit`** ("Lint and Unit Tests"), on both PR and non-PR events: one runner slot, one checkout and one install per pipeline. The separate `unit-test` job (`needs: [linter]`) queued for a runner again after lint, and under contention another pipeline took that runner first. The unit steps run even when lint failed (`!cancelled()`), reuse lint's install when both plans name the same command and it succeeded (or `node_modules` was restored), and never run on top of a failed install. An `npm ci` install caches `node_modules` on an exact lockfile + `package.json` + Node key **instead of** the npm cache (never both — core's Actions cache was at 8.2 of 10 GB), and core also caches jest's transform cache (~7 MB; 64 s cold vs 30 s warm). It is repo-aware via a "Resolve test plan" step. `novatalks.core` runs `npm run test:unit` and `novatalks.flowrunner` runs its own `npm test` (it has no `test:unit` script; the canonical-script rule is that the command lives in the product repository's `package.json`, not that the name is literal), preceded by `npx prisma generate` with a stub `DATABASE_URL` — its specs import `PrismaService`, `@prisma/client` throws on import before generate, and `prisma.config.ts` will not load without that variable. `nova.botflow` runs its own `npm test` (Node's built-in `node --test` over its contract tests, no network or services) after a plain `npm ci`. `novatalks.rag` runs its own `npm test` (`jest --selectProjects unit`, no database or network) after `npm ci`; its lint is `npm run lint`. All other standard build repos resolve to a no-op success. To enable unit tests for a new repository, add a case in that step.

`build-image` has `needs: [lint-and-unit]`. The condition is `!cancelled() && github.event_name != 'pull_request'`. Both lint and unit tests are advisory: the build runs even if either fails. They are reported in the notifier and PR checks.

PR pipeline: `lint-and-unit` only. No image build. A unit test failure fails the PR check but blocks nothing downstream.

The heavy steps carry step-level `timeout-minutes` (deps 15, lint 20, unit tests 45, `Build and push` 30), so a hang reds the job instead of holding it for GitHub's 6 h cap. Do not add `continue-on-error` to the `lint-and-unit` job — it must still report red on failure. Keep it backward-compatible: repos without a unit test plan must resolve to no-op success, not error.

The lint half carries the same three states, for the same reason: `⏭️ n/a (no lint configured)` when the "Resolve lint plan" step produced no `lint_command`. Both halves are computed in "End Lint and Unit Step" from **their own step outcomes, never `job.status`** — a red lint must not red the unit line — and a plan step that did not succeed reads ❌, never `n/a`. `scripts/test-lint-unit-gate.sh` runs that step's own script under every outcome and asserts the wiring. `novatalks.flowrunner` is the repository that needs it — no eslint config and no `lint` script, so it gets an arm with no command rather than the generic yarn+eslint fallback, which would red every build on the missing config.

The notifier includes a `Unit Tests Status:` line in the build message alongside the ESLinter status, with three states: `✅` (tests ran and passed), `❌` (the unit tests, their install or the test plan did not succeed), and `⏭️ n/a (no unit tests configured)` when the "Resolve test plan" step produced no `unit_test_command`. Keep the `n/a` state: reporting `✅` for a repository that ran zero tests is misleading. The status is computed in the "End Lint and Unit Step" step from the unit steps' outcomes plus the resolved `unit_test_command`. A no-op unit half adds nothing red to the job; the job result is red whenever either half is.

### Test Workflow Modes (ci-build-ntk-on-push-tags-run-test.yaml)

The test workflow accepts `test_mode: unit | integration | both` (default `integration`). The switcher derives `test_mode` from the tag substring and passes it as a workflow input.

| Tag substring | `test_mode` |
| --- | --- |
| `int-test` | `integration` |
| `unit-test` | `unit` |
| `full-test` | `both` |

The workflow also has a `workflow_dispatch` trigger with a `test_mode` choice input for manual runs.

Separate jobs: `unit-tests` (runs when mode is `unit` or `both`, no DB services) and `integration-tests` (runs when mode is `integration` or `both`, with redis:8 and a Postgres service). `integration-tests` has `needs: [unit-tests]` with a `!cancelled()` condition: in `both` mode the suites run sequentially on one runner (integration still runs if unit fails; suites report independently), and in `integration` mode the skipped `unit-tests` job does not block it. A `delete-tag` job deletes the trigger tag via `actions/github-script@v8` `git.deleteRef` (no third-party action).

The Postgres service image is repository-aware: `novatalks.core` uses the official `postgres:17.9-trixie` image (PG 17.9 on Debian trixie, matching the production major version), selected via `github.event.repository.name == 'novatalks.core'`; all other repositories (e.g. `novatalks.ui`) use `postgres:16`. The `POSTGRES_*` env vars, `pg_isready` health check, and `CREATE EXTENSION pgcrypto` step are unchanged across all repos.

File storage and mail are repository-aware too: a `Start S3Mock + Mailpit` step, gated on `github.event.repository.name == 'novatalks.core'`, starts S3Mock (`test-bucket` on 9000) and Mailpit (SMTP 1026, API 8026) by digest, fails if either never answers, and writes `FILE_DRIVER=s3` plus the `AWS_S3_*` values of core's `test/setup-integration-env.ts` to `$GITHUB_ENV` — that file only fills unset keys, and `.env.example` has already set them to a real bucket. It replaced the Cloudflare R2 step on 2026-12-09, following core's `fix-integration-tests` (75524f95), which moves its own test storage to S3Mock; Mailpit is what core's agent, auth and system-mailer suites assert is reachable. Keep it scoped to `novatalks.core`.

Both test jobs use npm scripts: `npm run test:unit` and `npm run test:integration` (the integration script already includes `--runInBand --forceExit --silent --verbose`). Do not replace them with raw `npx jest` flags in CI. No `continue-on-error` on either job; integration failures now fail the job (they were previously masked). The integration run uses `NODE_ENV: test` and generates `ENCRYPTION_SECRET`/`AUTH_JWT_SECRET`/`SDK_AUTH_TOKEN_SECRET` per run, masked, sets placeholder LDAP DNs, loads `.env.example` with `util.parseEnv`, because core's boot-time env validation rejects blank secrets and forbids `DATABASE_SYNCHRONIZE` under `production` (NC2-2916, `.claude/rules/novatalks-core-exceptions.md`). The cost: core's two `=== 'production'` checks (secure cookie, Swagger gate) are off in that run.

npm dependencies are cached via setup-node `cache: npm`.

Integration test sharding (jest `--shard` + matrix) is intentionally not enabled by default. Integration tests share database state and run with `--runInBand`. To parallelize, each shard would need its own postgres and Redis service plus `--shard=i/N`. Unit tests already parallelize via jest workers.

## Runner Tooling Semantics

The caller's two bootstrap jobs (`find-runner`, `create-runner`) run on `runs-on: ci-bootstrap`, which is the in-cluster ARC scale set `nova-arc` on `dev-01-dev`, with values in `infra/arc/`. Never move them back to `ubuntu-latest`: they were the organisation's last billed minutes, and when those ran out on 2026-09-28 nothing started. `nova-arc` also carries `self-hosted`. That label is the fallback for an empty `runner_labels` and for the five callers with no `find-runner`, so keep it. See `docs/pipeline/runners.md#where-the-bootstrap-runs`.

Runner sizing is resolved in `ci-build-create-runner.sh` (downloaded from `nova.ci@main` by product-repo callers). For **`novatalks.core` only**, sizing is differentiated by tag substring:

| Tag | `base_ref` | `test_mode` | Runner size | Hetzner type | Why |
| --- | --- | --- | --- | --- | --- |
| `scan*` | any | — | `medium` | cx43 | runs DAST: postgres + redis + app + ZAP |
| `*build*` | `main`/`master`/`development` | — | `medium` | cx43 | trunk builds run DAST |
| `*build*` | anything else | — | `small` | cx33 | lint + build only |
| `*unit-test*` | — | `unit` | `medium` | cx43 | unit tests, no DB services |
| `*test*` | — | `integration` / `both` | `large` | cx53 | needs postgres + redis + app |
| anything else | — | — | `small` | cx33 | default |

`scan*` is matched first and `unit-test` before the generic `test` check, so unit-only runs get `medium` while `int-test`/`full-test` get `large`. `base_ref` is read from `$GITHUB_EVENT_PATH` with `jq` (a tag push carries no branch in `GITHUB_REF`, and a new input would mean editing every product-repo caller); a missing or unreadable payload degrades to `small`, never to a bigger VM. **The `medium` branch exists for the DAST stack, not for faster builds** — `medium` is sized for postgres + redis + app + ZAP on one VM, the load `int-test` gets `large` for, so narrowing it to feature-branch builds would leave trunk builds (the ones that run DAST) on `small`; widening it to every core build puts ordinary builds into the medium pool where they contend with unit tests. The matrix applies only to real tag pushes (`refs/tags/*`); branch and PR refs always resolve to `small`, so a branch name containing `test` does not provision a large VM. A `full-test` tag runs both unit and integration tests sequentially on a single `large` runner (one tag push = one runner size; `integration-tests` needs `unit-tests`). Per-size concurrency caps are **`small` 4, `medium` 4, `large` 2** (`MAX_SMALL_RUNNERS`/`MAX_MEDIUM_RUNNERS`/`MAX_PER_SIZE` override; `MAX_TOTAL_RUNNERS` 10 is their sum) — `medium` is the scan pool carrying two build targets' parallel scan fan-out, `small` is where every pipeline's first job queues (2.4× its run time before 2026-12-11), `large` is one long `int-test` job. `medium` and `large` are independent pools, so unit-test and integration-test runs never contend — but trunk and `scan*` builds do share the `medium` pool with unit-test runs, which is the cost of the DAST sizing branch. All other repositories always resolve to `small`, regardless of tag — except `novatalks.tests`, which has its own pool: `e2e-small`/`e2e-medium`, VMs named `dev-00-gh-runner-e2e-*`, counts, caps, reuse and the create lock all scoped to that pool, cap **4** since 2026-09-21 (`MAX_E2E_RUNNERS`), and `target: ephemeral` raises the size floor to `e2e-medium` whatever the form asked for. **Below that cap an E2E run creates its own VM rather than reusing an idle one** — reuse returns a label, not a reservation, so two runs dispatched seconds apart both saw one idle runner, both skipped creating, and both queued on one machine for 50 minutes. The build pool still reuses: its jobs are minutes long, so a short wait beats a boot, while a suite that guesses wrong waits for the length of another suite. It exists because the `@e2e` regression runs for 1.2 h, and a shared pool would queue every other repository behind it. Its `runner_size` input stays a measuring tool; an unknown value or a push/PR falls back to the small size, never up.

The reuse check only picks GitHub-registered runners (online, idle, size priority ≥ required) whose backing Hetzner VM is in `running` status — registrations whose VM is deleting or gone (ghosts) are skipped, since a job queued on them would never start. Per-size counts are computed directly from the Hetzner API response (servers named `dev-00-gh-runner-*` with a matching `server_type`, or its cpx twin (`cpx32`/`cpx42`/`cpx62`, which `nova.ci.hcloud-github-runner` creates when the cx type is out of capacity in every location), in `starting`, `initializing`, or `running` status), not from GitHub-registered runners, so in-flight VM creations are counted and offline "ghost" GitHub registrations (left over from failed creates) don't block new ones. A global `MAX_TOTAL_RUNNERS` guard (env-overridable, default `8`, the sum of the per-size caps) counts every `dev-00-gh-runner-*` Hetzner server in any status across all sizes; once that total is reached, new triggers go to the wait queue regardless of per-size counts. The race-jitter sleep before these lookups is 0-9 seconds.

Before emitting `runner_need=true`, the script takes a short-TTL **create lock** to close the check-then-act race between concurrent triggers (the winner's VM is not yet visible to the per-size count while it is being created). There is one lock per slot: a **Hetzner placement group** named `runner-create-lock-<size>-<k>` guards the k-th VM of a size, a run starts at k = the size's listed VM count and moves up while slots are held, never to k ≥ the per-size cap (one lock per size made the second of two simultaneous runs wait the TTL with 0–1 VMs up). The groups live in the runner VMs' own Hetzner project: placement group names are unique per project, so the create is atomic (`uniqueness_error` = somebody else won), and it is written with the same `HCLOUD_TOKEN` every caller already passes to create VMs — org-wide scope, no extra credentials, no GitHub permissions (GitHub-ref lock variants all failed on token scope; SSH-key objects were rejected because their creation emails account notifications). The group's `epoch` label is the acquisition timestamp. A lock younger than `RUNNER_LOCK_TTL_SECONDS` (default 60s) sends the run to the next slot, and with every slot below the cap held, to the wait queue with a `::notice::`; a stale lock (older, far-future, or unreadable epoch) is deleted and re-acquired; nobody releases the lock explicitly (TTL expiry hands the guard back to the per-size count). All lock-machinery failures fail **open** — create without the lock plus a `::warning::` — so an API problem can never block runner creation. Keep the lock in Hetzner, org-wide, and fail-open.

Docker build jobs should call `.github/actions/install-docker/action.yml` before Docker login, Buildx setup, or image builds. Keep Docker setup out of notifier jobs.

Mobile PWA/SPA/CRM builds use a named Docker context `builder`; create it idempotently with `docker context inspect builder >/dev/null 2>&1 || docker context create builder`.

Mobile APK workflows should not assume the self-hosted runner image has all Android tooling preinstalled. Preserve these setup behaviors:

- install `zip` and `unzip` before Gradle setup
- resolve Android SDK from `ANDROID_SDK_ROOT` or `ANDROID_HOME`, with common self-hosted runner fallbacks
- install `platform-tools`, `platforms;android-35`, and `build-tools;35.0.0` with `sdkmanager`
- write `src-capacitor/android/local.properties` with the resolved `sdk.dir`
- locate and use `apksigner` under the resolved SDK

## Secret Detection Semantics

Gitleaks runs as a `secret-scan` job — inline in `ci-build-trigger-switcher.yaml` for
product repositories, and in `ci-self-validate.yaml` for nova.ci itself (which has no
caller workflow). Both delegate to `.github/actions/gitleaks`.

Preserve these behaviors:

- **The check name is an API.** `CI Build Trigger Switcher / secret-scan` for product
  repositories, `secret-scan` for nova.ci. It is the required-status-check string, so
  renaming the job silently un-protects every repository. The job is inline rather than
  behind another `uses:` precisely because a third hop would add a third name segment.
- **Scan only the commits the event adds** — merge-base..head for pull requests,
  `before..after` for pushes. Never point the blocking check at full history: legacy
  findings would then fail every unrelated pull request. Full history is
  `scripts/gitleaks-baseline.sh`'s job.
- Use merge-base, not `base.sha`, for pull requests: the base branch moves while a PR
  is open, so `base.sha..head` would blame it for commits it never touched.
- **Fail closed.** `scan.sh` exits `2` on an unresolvable range, a missing SHA, an
  unreadable central config, or a Gitleaks failure with no finding in the log. It must
  never fall back to Gitleaks' built-in rule set — that silently drops the central
  allowlist. This is the opposite of the runner create lock, which fails open:
  blocking a build is cheaper than leaking a credential.
- **Keep the `git rev-list --count` guard.** `gitleaks git --log-opts` hands the range
  to `git log` and **exits 0 when git resolves nothing**, so a bad or unfetched SHA
  would otherwise report a clean scan of zero commits. `scan.sh` counts commits itself
  and fails if git disagrees.
- Keep `fetch-depth: 0` on the checkout — the base commit and the PR's own commits all
  have to be in the clone.
- Keep the version pinned by release tag **and** SHA-256 in `action.yml` (never
  `latest`: a moved tag or replaced asset would change what a mandatory check
  enforces). `test-secret-scan.sh` reads that pin out of `action.yml`, so bumping the
  version is automatically what gets tested.
- Keep `--redact`, which blanks the value in stdout and in report files. No SARIF
  upload (it would need `security-events: write`) and no report artifact: the redacted
  job summary already carries repository, file, line, rule ID, commit and fingerprint.
- Keep `permissions: contents: read`.
- `secret-scan-notify` (`needs: [secret-scan]`, runs only on `failure`) is the
  compensating control for the missing merge block. The message text is composed in
  `scan.sh`, not in the workflow, so the harness covers it. It must stay free of
  credentials **and rule IDs** (a chat group is wider than the repository) — but file
  paths are not rule IDs and do belong there, since a path is usually enough to
  recognise a fixture or docs directory without opening the run. It attributes findings
  to the **commit author Gitleaks reports per finding**, never `NOTIFY_ACTOR` or
  `GITHUB_SHA` (on a merge PR those name whoever opened it and its tip), says how many
  when findings span several authors, and words remediation by branch shape: rewriting
  history is right on a topic branch and impossible between two long-lived ones, so a
  trunk-to-trunk merge is told to fix forward. The trunk definition is the push gate's,
  reused not reinvented. It must keep
  the three-way split between a pull-request leak, a protected-branch leak and a failed
  scan, and must keep the workflow-level fallback message for a job that dies before
  `scan.sh` runs — silence looks like a clean run. Route it through
  `.github/actions/notify`, Docker-free, like every other notifier.
- The central config never needs fetching: using an action from another repository
  makes GitHub check out that whole repository next to it, so
  `security/gitleaks/gitleaks.toml` is on disk at the same nova.ci ref as the action.
  Do not add a second checkout or a `curl` for it.
- `security/gitleaks/gitleaks.toml` carries exactly one path-scoped allowlist, scoped
  by `targetRules = ["generic-api-key"]` to the heuristic entropy rule in test-fixture
  and docs paths. The ~170 provider-specific rules still apply there at full strength;
  `scripts/test-secret-scan.sh` asserts that a `github-pat` in a `.spec.ts` still
  fails. Never drop `targetRules` and never widen it to a second rule - that is the
  blanket `ignore tests/**` that hides real credentials. Any other exception is per
  finding: a `.gitleaksignore` fingerprint in the product repository, or an inline
  `gitleaks:allow` comment. There must be no workflow input that turns the scanner
  off.
- Deleting a secret in a follow-up commit is deliberately **not** remediation — it is
  still in the commits the PR would merge. The fix is rotate, then rewrite the branch.
- Changing `scan.sh` means adding a scenario to `scripts/test-secret-scan.sh` in the
  same change; `validate.sh` also fails if any workflow invokes Gitleaks directly.

Repositories covered (14, all reached through their existing caller workflow, no
product-repo change): `novatalks.core`, `novatalks.ui`, `novatalks.ui-lite`,
`nova.botflow`, `novatalks.flowrunner`, `novatalks.dialer`, `novatalks.chatwidget`,
`novatalks.geoip-api`, `novatalks.uspacy.connector`, the telegram, whatsapp and
signal chatsconnectors, `novatalks.tests` and `novatalks.rag` (since 2026-11-03, NC2-3092).
`nova.ci` scans itself via `ci-self-validate.yaml`.

`novatalks.tests` joined on 2026-09-25 at the owner's request. Out of scope by decision on
NC2-2742, do not add without a request:
`nova.chatsconnector.genesys.cloud.premium.wizard.engine` (deprecated),
`nova.ai.marketplace`, `novatalks.charts`, `novatalks.grafana.connector`. The last
three also have no `ci-build-trigger.yaml`, so no event of theirs reaches the switcher.
Excluded repositories get no CI coverage at all - `scripts/gitleaks-baseline.sh` is
their only cover and has to be pointed at them by hand.

Enforcement is blocked by the GitHub plan, not by CI. The org is on **free**, where
rulesets are plan-gated for private repositories — verified: the same token gets
`403 Upgrade to GitHub Pro` on private `novatalks.core/rulesets` and `200 []` on public
`nova.ci/rulesets`. Classic branch protection is documented as Pro/Team-only for
private repos too, but that was not verified (needs org admin). What is lost is only
the hard merge block: the scan still runs, still reports red on the pull request, and
still fails on default-branch pushes. A notifier hookup is the compensating control if
the plan is not changing — deliberately not wired up, since it needs a channel
decision. nova.ci, being public, can enforce now.

## Credentials In The Transcript

- Never print a credential value. Read the secrets file redacted, or read the one key
  you need (`KEY=$(grep -m1 '^KEY=' .env | cut -d= -f2-)`); do not source an unchecked
  `.env`, whose multi-line values echo through "command not found" errors. Then use the variable — never `echo` it, never
  paste it into a file, commit, issue or wiki page. `scripts/guard-secret-echo.sh` runs
  as a `PreToolUse` hook and refuses Bash commands that would dump one; run
  `--self-test` after changing it, and keep both the block and the allow cases. It
  over-blocked twice before it worked — once on `open(` in Python, once on a `tail -1`
  in a different segment of the same command — and a security check that cries wolf
  teaches people to route around it.
- The hook covers one accident. It cannot see an editor `@file` reference, which pastes
  the contents in before any tool runs — that is how three live credentials reached a
  transcript on 2026-08-31 — nor a log line, an API response or a paste.
- When a value reaches the transcript, say so **first**, before answering whatever was
  asked, and say rotation is the only remedy. Deleting the line later fixes nothing, and
  `nova.ci` is public: anything ever pushed stays fetchable after a force-push.
- Ask for secret **names**, not values. Values belong in GitHub Secrets.

## Notification Semantics

Notifier jobs use `.github/actions/action-cond/action.yml` to select message text.

Telegram and Google Chat notifications should use `actions/github-script@v8` with Node.js `fetch`. Do not reintroduce Docker-based Telegram actions such as `appleboy/telegram-action`; notifier jobs should not require Docker.

In `ci-build-ntk-on-push-tags-build.yaml` the notifier `needs: [build-image, lint-and-unit, trivy-scan, sast-scan, deps-scan, dast-scan, api-scan]` and a `Compose Trivy line` step builds a scan line color-coded by worst severity (`🔴 CRITICAL found!` / `🟠 HIGH found` / `🟢 clean`, plus `❌ FAILED` under a fail mode or `⏭️ skipped`), with CRITICAL/HIGH counts and the report link, from `trivy-scan` outputs, injected into the same message sent to Telegram and Google Chat. The message also includes a `Unit Tests Status:` line (✅ / ❌ / `⏭️ n/a (no unit tests configured)`) from the `lint-and-unit` job output. `Compose SAST line` and `Compose DAST line` steps add one line per scanner, taken from the `MESSAGE` output each `scan.sh` composes (so the harnesses cover the wording), with a workflow-level fallback for a job that died before `scan.sh` ran — silence reads as a clean scan. Keep `⚠️ not run` distinct from `🟢 clean`. SAST and DAST lines read by severity like Trivy's: `🟠 HIGH found · H high · M medium · L low` or `🟢 clean · M medium · L low` (ZAP adds `informational · noted · accepted`, and keeps `🔴 N must-fix` for register `FAIL`s). `outcome=findings` follows High (or a `FAIL`) only, Medium stays counted and listed, and ZAP's risk comes from `zap_risk_counts` (console verdicts joined with `-J`, never the report alone). The job summary uses a matching colored alert banner (CAUTION/WARNING/NOTE).

## Trivy Image Scan Semantics

`trivy-scan` `needs: [build-image]` and scans the exact GHCR tag the build produced, on trunk and `scan*` only, `warn-only` by default. Pinned action, 5-hour DB cache bucket, one `.report` with OS and Node.js sections on the `TRIVY.SCAN_*` release. Full semantics: `references/trivy-image-scan.md`.

## SAST and DAST Semantics

Three scanners answer three questions: Semgrep (SAST) reads our source, Trivy reads the built
image, ZAP (DAST) probes the running app. Gitleaks covers secrets; ESLint answers none of
them. See `docs/security/sast-dast.md` for the full narrative and `references/` below for the
reasoning and evidence behind every rule in this section — **read the invariant here first,
its "why" lives one hop away, never dropped, only moved.**

Job map: the switcher runs inline `sast-scan` and `deps-scan` jobs on `pull_request` (Semgrep;
Trivy fs + OSV-Scanner) for the fourteen `secret-scan` repositories, since a PR builds no image
and would otherwise get no SAST/dependency feedback until trunk. The build workflow runs
`sast-scan` on every build of every standard repository, and `dast-scan` (ZAP baseline/full)
plus opt-in `api-scan` (authenticated ZAP) only on trunk/`scan*` builds of the repositories
wired into `.github/actions/dast/targets.sh`. Two more `workflow_dispatch`-only workflows —
`ci-dast-live-baseline.yaml` and `ci-dast-pentest.yaml` — scan the real deployment or run an
**active** (real-write) scan. `references/sast-and-deps-scan.md` has the full job-by-job
architecture, including the widget workflow's own `sast-scan`.

Preserve these invariants — each is load-bearing; breaking one is a regression even if the
workflow still parses:

- **A scanner that could not run is not a clean scan.** This is the spine of every scanner
  action here. Semgrep exits 0 with an empty result set when no rules load; a ZAP scan against
  an app that crashed on boot produces the same empty report as a healthy one. Each scanner
  must *prove* it ran: Semgrep via the canary guard, ZAP via the tally-line format, OSV via its
  own exit code. See `references/sast-and-deps-scan.md` and `references/dast-baseline.md`.
- **`warn-only` governs findings only.** A scanner that could not run reds the job regardless
  of `warn-only`; only findings are advisory. Never collapse the two.
- **Do not remove the Semgrep canary guard or the `.errors[]` check next to it** — they are one
  guard in two halves (canary proves the engine ran, empty `.errors[]` proves the registry
  configs resolved), excluded from every severity bucket **by rule ID, not by severity**.
  `references/sast-and-deps-scan.md`.
- **DAST has four outcomes and they must stay distinct**: `clean`, `findings`, `not-run`
  (application never booted — a loud skip, green build, never silenced, never reds the job),
  `error` (ZAP itself failed). `references/dast-baseline.md`.
- **Take the ZAP counts from the single tally line, anchored on `^FAIL-NEW: <digits>` + a
  literal tab byte + `FAIL-INPROG: `, ANSI-C quoted (`$'…\t…'`).** A plainly quoted pattern
  matches nothing on GNU grep (every production runner) and reds every completed scan; only a
  macOS harness run passes. Never take counts from `-w`'s markdown report or a per-rule
  `WARN-NEW:`/`FAIL-NEW:` line. A missing or non-numeric tally is a scanner error, never a
  clean scan. `references/dast-baseline.md`.
- **Keep `0|1|2` in the ZAP exit-code `case`.** Exit 1 is `FAIL`-level findings, not a broken
  scanner; `-I` gates exit 2 alone. Moving 1 into the error arm reds a trunk build the first
  time the triage register gains a `FAIL` entry.
- **The triage registers (`zap-baseline.conf`, `zap-full-scan.conf`, `zap-api-scan.conf`) are
  never interchangeable**, and their reason column is a review-time obligation, not a parsed
  one — do not add a check that enforces it. For `dast/` only (baseline and full, not
  `dast-api`, which has no overlay code), a risk only one repository accepted goes in its
  overlay, `.github/actions/dast/zap-<mode>.<repository>.conf`, appended after the shared
  file — never `OUTOFSCOPE`, which turns an accepted risk into a `PASS`.
  `references/dast-baseline.md`.
- **`scan-mode` picks the whole ZAP invocation together** (script, spider flag, triage
  register) — never one of the three alone. An unrecognised mode is a scanner error, never a
  silent fallback. `references/dast-baseline.md`.
- **A `zap-context`'s `-n`/`-U` travel together, and a context file needs both a logged-in and
  a logged-out indicator regex.** A context that authenticates nobody while looking configured
  is worse than none — do not fill one in "to finish" an arm. `references/dast-baseline.md`.
- **`target: live` in `ci-dast-pentest.yaml` is browser-surface only.** There is no image to
  boot and no spec for `zap-api-scan.py` against a live host. `references/dast-baseline.md`
  and `references/dast-live-and-pentest.md`.
- **Every `DT_*` value `targets.sh` sets must be bridged to a consumer, not just declared** —
  a value set but never emitted or read produces a scan that looks configured and is not.
  `scripts/test-dast-targets.sh` asserts both directions. `references/dast-baseline.md`.
- **`targets.sh` is reached only through `.github/actions/dast-target`, never a workflow's own
  `run:` step.** `github.action_path` on a `uses:` step always points at nova.ci; a `run:`
  step's `GITHUB_WORKSPACE` does not — in a `workflow_call` reusable workflow it is the
  *caller's* checkout. A direct `. "${GITHUB_WORKSPACE}/.github/actions/dast/targets.sh"` step
  broke `dast-scan`/`api-scan` for every repository the build workflow runs in (`nova.botflow`
  run 33955935398); `scripts/validate.sh`'s "GITHUB_WORKSPACE self-reference" guard now fails
  any `workflow_call`-triggered workflow that sources a nova.ci path this way.
  `references/dast-baseline.md`.
- **Neither DAST `scan.sh` infers the scanned repository from the runner's own repository** —
  `ci-dast-pentest.yaml` runs in `nova.ci`, not in the product repository, so a fallback to
  `${GITHUB_REPOSITORY##*/}` would be silently wrong there. `references/dast-baseline.md`.
- **The tally parse, the NATS bring-up, and the per-repository DAST table each live exactly
  once** — in `dast-common.sh` (`zap_tally_parse`, `dast_bring_up_nats`) and `targets.sh`
  (`dast_resolve_target`) respectively. Never re-inline or copy one into a workflow's own
  script or `case` — a copy that rots reds only on the runner flavor nobody tests locally.
  `references/dast-baseline.md`.
- **`.env.example` is documentation and must not decide anything the scan depends on.** Four
  real boot failures came from trusting it literally (a stray comment, unstripped quotes, a
  disagreeing port, a blank value overriding a real default); `scan.sh` filters and forces the
  values the scan itself depends on instead. `references/dast-baseline.md`.
- **The five auth modes for `api-scan` are `login`, `db-token`, `db-insert`, `env-token`,
  `jwt-es256` (plus `none` for an unauthenticated target)** — each acquires or injects a token
  differently. `env-token` and `jwt-es256` must generate and mask their secret *before* the
  container exists, since the app reads it once at its own startup. `jwt-es256`
  (`novatalks.rag`) signs its own ES256 JWT for a tenant `token-sql` returns, and a scan that
  outlives the token's 300 s is `not-run`, never `clean`. `pre-boot-command` sets up a
  database the image cannot set up itself (rag: `init-db.sql`, then migrations from the
  checkout); `pg-image` overrides postgres; `extra-env` is applied after the database
  defaults.
  `references/dast-api-scan.md`.
- **`DEFAULT_ADMIN_USER` must be a syntactically valid email at a domain that can never be
  real** (`@example.invalid`, RFC 2606) — a syntactically invalid one fails a validator and
  blames the image for a boot timeout; a real domain risks a live mailbox.
  `references/dast-api-scan.md`.
- **Keep the `-z` replacer values wrapped in literal single quotes.** `zap-api-scan.py`
  `shlex.split()`s the whole `-z` string; an unquoted value drops the token as a stray
  positional and the scan runs unauthenticated while reporting a plausible result.
  `references/dast-api-scan.md` and `references/dast-live-and-pentest.md`.
- **Each connector's auth model is verified against its own code before its `targets.sh` arm
  is written — never assumed from a sibling**, even one that matches on schema (signal was
  expected to match whatsapp and was checked anyway: same schema, different health path and
  boot environment). `.agents/skills/dast-target-wiring/SKILL.md` and
  `references/dast-api-scan.md`.
- **`ci-dast-pentest.yaml` is the only workflow that runs either scanner in active mode**
  (real injection, traversal, `POST`/`PUT`/`DELETE`), is `workflow_dispatch` only with **no
  `schedule:`**, and its `repository` input is a `type: choice` with **no free-text URL input
  anywhere in the file** — the target is always derived from `targets.sh`, never typed in.
  `image_tag` is required for `target: ephemeral`, with no "most recent" lookup (the registry's
  tag list is not date-ordered) and no GHCR login step (every package is public).
  `references/dast-live-and-pentest.md`.
- **The pentest live target's allowlist is the whole safety mechanism** — one host, named in a
  `case` and nowhere else, compared to the typed `confirm` input **literally**, with the
  `id: confirm_live` structural (a missing/renamed `id` silently resolves to the empty string
  in GitHub Actions, not an error, producing `https://` as the scan target). **Every report,
  summary and notification for a live run must open with an unmistakable
  `⚠️ LIVE TARGET <host> — this scan performed real writes.` banner** — a report that could
  pass for an ephemeral run is exactly the failure this exists to prevent.
  `references/dast-live-and-pentest.md`.
- **`scripts/validate.sh`'s ZAP-direct-invocation guard is exempted for exactly two files**
  (`ci-dast-pentest.yaml`, `ci-dast-live-baseline.yaml`) and, for the pentest file, backed by a
  line-count assertion of **exactly one** direct ZAP call — a file-path exclusion cannot say
  "except these lines," the count is what keeps the ephemeral path honestly covered. Do not
  widen either exemption or replace the count assertion with a second blanket exclusion.
  `references/dast-live-and-pentest.md`.
- **Be honest about reach in any documentation.** The unauthenticated ZAP baseline finds
  header and cookie hygiene, not logic flaws, and is not a penetration test. The authenticated
  `api-scan` adds real logged-in endpoints but stays passive — no IDOR, no privilege
  escalation, no business-logic flaw — and is not a pentest either.
- **DAST baseline scope is three browser-surface repositories** (`novatalks.ui`,
  `novatalks.core`, `nova.botflow`); six headless repositories were removed from it on
  2026-09-01 in favor of the authenticated `api-scan`, and `novatalks.geoip-api` gets **no
  DAST at all** — no OpenAPI spec and no authentication, so an `api-scan` arm would be a green
  tick over zero operations. Adding a repository to any DAST surface needs an explicit request
  and values read from that repository's own code — see
  `.agents/skills/dast-target-wiring/SKILL.md`. `references/dast-baseline.md`.
- Changing any DAST or SAST `scan.sh` means adding a scenario to the matching
  `scripts/test-*.sh` in the same change.

Reference files, one per scanner surface:

- `references/trivy-image-scan.md` — the image scan: gate, passes, DB cache, report and release, `trivy_mode` policy.
- `references/sast-and-deps-scan.md` — Semgrep (inline PR job, build job, widget job) and
  `deps-scan` (Trivy fs + OSV-Scanner) job architecture, canary mechanics, gate details.
- `references/dast-baseline.md` — the unauthenticated ZAP baseline/full scan: outcomes, gates,
  tally-line format, exit ladder, triage registers, scan modes, repository scope,
  `.env.example` handling, the three "lives once" shared pieces.
- `references/dast-api-scan.md` — the authenticated `api-scan`: the five auth modes in full,
  the seed identity, the `-z` quoting bug, per-connector verification notes.
- `references/dast-live-and-pentest.md` — the two `workflow_dispatch`-only workflows: the live
  baseline against the real deployment, and the pentest workflow's ephemeral and live-target
  paths.

## Documentation Assets

Every page under `docs/` opens with a diagram from its section's `assets/` folder; `validate.sh` fails without one. Build new ones with the `beautify-github-readme` skill, in the house style in `.claude/rules/docs-style.md`, and verify by rendering (`rsvg-convert -w 900` and `-w 360`), not by arithmetic. Give the diagram a job: the secret detection one carries the single thing readers get wrong — that the scan reads the commits a change adds, not the working tree.

## Documentation Sync

When changing CI behavior, update all relevant agent/human documentation in the same change:

- the relevant page under `docs/` (`README.md` only if the landing copy changes)
- `AGENTS.md`
- the matching `.claude/rules/<area>.md` when an invariant changes — `CLAUDE.md` only when a rule that applies everywhere does
- `.agents/skills/nova-ci/SKILL.md` (and its mirror `.claude/skills/nova-ci/SKILL.md`)

Keep `docs/` as the canonical broad reference and `README.md` as a thin landing page. Keep this skill concise and procedural.

## Validation

Run the validation harness; it bundles every check (YAML parse of workflows and
actions, `git diff --check`, `.agents` ↔ `.claude` skill mirror sync, the
`ci-build-create-runner.sh`, Gitleaks, Semgrep and DAST (baseline and API) `scan.sh` scenario self-checks,
the scanner-invocation and notifier transport guards, the GITHUB_WORKSPACE self-reference guard (no `workflow_call`-triggered workflow may source a nova.ci path via `GITHUB_WORKSPACE`), zizmor, and `actionlint` — both enforced, and both required in CI):

```bash
./scripts/validate.sh   # or: make validate
```

The same harness runs in CI via `ci-self-validate.yaml` on pull requests and pushes
to `main`. After it passes, review diffs for the files that define behavior:

```bash
git diff -- .github/workflows .github/actions security scripts docs README.md AGENTS.md CLAUDE.md .claude/rules .agents/skills .claude/skills
```

If product repository callers were touched, verify the user explicitly requested that and check those repositories separately.
