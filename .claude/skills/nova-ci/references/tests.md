# Lint, unit and integration tests — depth

The skill's reference for the `lint-and-unit` gate in the build workflow and for
`ci-build-ntk-on-push-tags-run-test.yaml`. Rules:
[`.claude/rules/dispatch-build-test.md`](../../../../.claude/rules/dispatch-build-test.md) and, for core's
test environment, [`novatalks-core-exceptions.md`](../../../../.claude/rules/novatalks-core-exceptions.md).
Human pages: `docs/testing/tests.md`, `docs/pipeline/build-pipeline.md`.

## Contents

- The `lint-and-unit` gate (build workflow)
- Per-repository plans
- Dependency caches
- Status lines
- Test workflow modes (`int-test` / `unit-test` / `full-test`)
- Integration environment
- Sharding

## The `lint-and-unit` gate (build workflow)

- **One job, `lint-and-unit`** ("Lint and Unit Tests"), on PR and non-PR events: one runner
  slot, one checkout and one install per pipeline. It used to be two jobs, `linter` and
  `unit-test` (`needs: [linter]`); the second queued for a runner again after lint, and under
  contention another pipeline took that runner first.
- The unit steps run even when lint failed (`!cancelled()`), reuse lint's install when both
  plans name the same command and it succeeded (or `node_modules` was restored), and never run
  on top of a failed install.
- `build-image` has `needs: [lint-and-unit]` and `if: !cancelled() && github.event_name !=
  'pull_request'`. Lint and unit are **advisory**: the build runs even if either fails; both
  are reported in the notifier and the PR check. On a PR, `lint-and-unit` is the whole
  pipeline; a red unit half fails the PR check and blocks nothing downstream.
- Step `timeout-minutes`: both `Install deps…` 15, `Run lint` 20, `Run unit tests` 45,
  `Build and push` 30 — a hang reds the job instead of holding it for GitHub's 6 h cap (runs
  46978915950 and 47211181828 hung 6 h and 4.8 h before). Never `continue-on-error` on
  `lint-and-unit`; it must report red on failure.
- Backward compatible: a repository without a plan resolves to a no-op success reported as
  `⏭️ n/a`, never an error and never `✅`.
- `scripts/test-lint-unit-gate.sh` runs `End Lint and Unit Step`'s own script under every
  outcome and asserts the wiring, including that every `npm ci` plan names a lockfile and the
  cache conditions below. Changing the job means updating it.

## Per-repository plans

Two `case` steps, `Resolve lint plan` and `Resolve test plan`. To add a repository, add an arm
in each (none means `⏭️ n/a`). The canonical-script rule is that the command lives in the
product repository's `package.json`, not that its name is literal.

| Repository | Lint | Unit |
| --- | --- | --- |
| `novatalks.core` | per target: `build-engine` / `build-reporting` eslint over the app + `libs/`, else `npm run lint`; `NODE_OPTIONS=--max-old-space-size=4096` | `npm run test:unit`, **engine builds only** (below) |
| `novatalks.flowrunner` | `npm run lint` when the commit has a `lint` script, else no command (`⏭️ n/a`: branches and tags from before NC2-3468); type-aware, so its install is the unit plan's, `prisma generate` included | its own `npm test -- --maxWorkers=2` (the cap keeps a fallback run inside a `nova-arc` pod's memory), after `npm ci` **and** `DATABASE_URL=<stub> npx prisma generate` — its specs import `PrismaService`, `@prisma/client` throws on import before generate, and `prisma.config.ts` will not load without that variable |
| `nova.botflow` | `npm run lint` | its own `npm test` (Node's built-in `node --test` over its contract tests, no network or services) after a plain `npm ci` |
| `novatalks.rag` | `npm run lint` | its own `npm test` (`jest --selectProjects unit`, no database or network) after `npm ci` |
| everything else | the repository's own arm (ui, dialer, the three chat connectors, uspacy) or the fallback eslint bootstrap | no-op, `⏭️ n/a` |

**Core runs unit tests once per commit**: only on engine builds (`build-engine`, `scan*`,
`apiscan*`, the PR matrix's `build-engine` leg). The secondary images report
`⏭️ n/a (unit tests run on the build-engine build)`. A tag batch runs concurrently, so every
image used to re-run the same suite (≈1.3 runner-hours in two weeks to 2026-12-11). Keep it a
skip **list**: an unknown target runs the tests rather than silently losing them.

## Dependency caches

- **Build workflow, `npm ci` installs** (core, ui, botflow, rag, dialer and the three chat
  connectors): `Restore node_modules` on an exact key — OS, arch, Node version, hash of the
  lockfile **and** `package.json` (root and `src/*`), no `restore-keys` — and `Save node_modules` right after a
  fresh install, before lint or tests write into it. The paths are `node_modules` and
  `src/*/node_modules` (nested installs of local `file:` packages, botflow's `redis`). For these, `setup-node` runs
  **without** `cache: npm`: never both (core's Actions cache was at 8.2 of 10 GB on
  2026-12-11).
- **Build workflow, other installs** keep setup-node's `cache: npm` (the
  `💿 Setup Node.js with npm cache` step, taken when the plan names npm caching and the
  install is not exactly `npm ci`): `novatalks.flowrunner`'s two-command install
  (`npm ci` + `prisma generate`) and the yarn / `npm install` repositories.
- **jest transform cache, core only** (~7 MB; unit suite 64 s cold vs 30 s warm): located
  with `jest --showConfig`; failing to locate it skips the cache, never reds the job.
- **Test workflow**: both jobs use setup-node `cache: npm` with `package-lock.json`; there is
  no `node_modules` cache there.

## Status lines

`End Lint and Unit Step` computes each half from **its own step outcomes, never
`job.status`** — a red lint must not red the unit line — and a plan step that did not
succeed reads ❌, never `n/a`.

- `ESLinter Check Status:` ✅ / ❌ / `⏭️ n/a (no lint configured)` (empty `lint_command`).
- `Unit Tests Status:` ✅ (ran and passed) / ❌ (tests, their install or the plan did not
  succeed) / `⏭️ n/a (<reason>)` — the plan carries the reason: `no unit tests configured`,
  or on a core secondary image `unit tests run on the build-engine build`.

Keep `n/a`: a `✅` for a repository that ran zero tests is the guard-that-measures-nothing
this repository refuses everywhere. A no-op half adds nothing red; the job is red whenever
either half is.

## Test workflow modes

`test_mode: unit | integration | both` (default `integration`), set by the switcher from the
tag substring (`unit-test`, `int-test`, `full-test`); a `workflow_dispatch` trigger offers the
same choice for manual runs. Routed for `novatalks.core` and `novatalks.rag`.

- `unit-tests` runs in `unit`/`both`: no databases, `npm run test:unit` (rag: `npm test`).
- `integration-tests` runs in `integration`/`both`, `needs: [unit-tests]` with `!cancelled()`:
  in `both` the suites run one after another on one runner (integration still runs if unit
  fails; they report independently), and in `integration` the skipped unit job does not block
  it. `npm run test:integration` already carries `--runInBand --forceExit --silent
  --verbose`; never replace it with raw `npx jest` flags. No `continue-on-error` on either
  job — integration failures used to be masked.
- `delete-tag` runs in parallel and deletes the trigger tag with `actions/github-script`
  `git.deleteRef`; both test jobs therefore check out `github.sha`, not the tag.

## Integration environment

- **Postgres and Redis are `docker run` containers, not `services:`** — `services:` start
  before any step and need Docker on the runner image, which the self-hosted image lacks, so
  the job runs `install-docker` and then `🐘 Start Postgres + Redis` (`nova-pg`, `redis:8`)
  with host port mapping.
- Postgres image by repository: `novatalks.core` → `postgres:17.9-trixie` (production's
  major), `novatalks.rag` → `pgvector/pgvector:0.8.7-pg16` with `--shm-size=1g` and database
  `rag`, everything else → `postgres:16`. `CREATE EXTENSION pgcrypto` runs everywhere.
- **rag** also applies its own `docker/init-db.sql`, starts MinIO `rag`/`rag-test-secret`
  with bucket `rag-kb` (Chainguard `minio`/`minio-client` by digest — `minio/minio` no longer
  pulls) and presets `RAG_TEST_FOUND_*_PORT`, matching what `test/support/test-env.ts`
  hardcodes, so the tests never call `docker compose`.
- **core**: `Start S3Mock + Mailpit` (S3Mock `test-bucket` on 9000, Mailpit SMTP 1026 / API
  8026, by digest) fails if either never answers and writes `FILE_DRIVER=s3` plus core's
  `AWS_S3_*` test values to `$GITHUB_ENV`. It replaced the Cloudflare R2 step on 2026-12-09.
  `Generate boot secrets` writes fresh masked `ENCRYPTION_SECRET` / `AUTH_JWT_SECRET` /
  `SDK_AUTH_TOKEN_SECRET` and placeholder LDAP DNs, and the run uses `NODE_ENV: test`
  (NC2-2916) — so core's two `=== 'production'` checks (secure cookie, Swagger gate) are off
  there. Why each exists: `novatalks-core-exceptions.md`.
- `Get Env From Example` loads `.env.example` with Node's `util.parseEnv`, not line by line
  (a trailing comment and quotes used to reach `$GITHUB_ENV` literally).

## Sharding

Integration sharding (jest `--shard` + matrix) is intentionally off: the suites share
database state and run `--runInBand`, so each shard would need its own Postgres and Redis plus
`--shard=i/N`. Unit tests already parallelise via jest workers.
