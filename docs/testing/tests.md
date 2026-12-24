# Tests

<p align="center">
  <img src="assets/tests.svg" width="100%" alt="the advisory lint-and-unit job in the build workflow, and the unit, integration and both modes of the test workflow" />
</p>

## Unit tests (build gate)

Unit tests run in the build workflow's `lint-and-unit` job, after lint and in the same job, on both PR and non-PR events (one job, so a build takes one runner slot, one checkout and one install). They run even when lint fails (`!cancelled()`), and their result is advisory — it does not block `build-image`. It is repo-aware via a "Resolve test plan" step: `novatalks.core` runs `npm run test:unit` (jest `--selectProjects unit`, parallel via jest workers), and `novatalks.flowrunner` runs its own `npm test` with `--maxWorkers=2` (jest over `src/**/*.spec.ts`; without the cap, a fallback run in a `nova-arc` pod starts a worker per node CPU and hangs at the pod's memory limit) after `npm ci` **and** `npx prisma generate` — its specs import `PrismaService`, and `@prisma/client` throws on import until the client is generated; generate itself needs a stub `DATABASE_URL`, because `prisma.config.ts` refuses to load without one and generate never connects with it. `nova.botflow` runs its own `npm test` (Node's built-in `node --test` over its contract tests, no network or services) after `npm ci`. `novatalks.rag` runs its own `npm test` (jest `--selectProjects unit`, no database or network) after `npm ci`. Its integration project runs on the `int-test`/`full-test` tags: the integration job starts `pgvector/pgvector:0.8.7-pg16` with `--shm-size=1g` and database `rag`, applies the checkout's own `docker/init-db.sql`, starts MinIO with bucket `rag-kb` (Chainguard's `minio`/`minio-client`, pinned by digest: the `minio/minio` tag rag's own compose file names no longer pulls), and presets `RAG_TEST_FOUND_*_PORT` so the tests never call `docker compose` — every one of those values is what `test/support/test-env.ts` hardcodes, matched rather than chosen. First live run on 2026-11-03 (rag run 41637497237, `small` runner): 51 suites, 1877 tests passed, one suite skipped by design (no Ollama), 850 s. All other standard build repositories resolve to a no-op success, so they stay backward compatible. To enable a new repository, add a case in that step.

A no-op success is reported to the notifier as `⏭️ n/a (no unit tests configured)` — or, on a `novatalks.core` secondary-image tag, `⏭️ n/a (unit tests run on the build-engine build)` — **not** `✅` — the "End Lint and Unit Step" step checks whether `unit_test_command` was resolved, so a repository that ran zero tests is never shown as having passing tests. A no-op unit half adds nothing red to the job, which is red only when lint or the unit tests are.

There is no `continue-on-error`.

## Test workflow modes

[`…-run-test.yaml`](../../.github/workflows/ci-build-ntk-on-push-tags-run-test.yaml) accepts `test_mode`:

| `test_mode` | What runs | Trigger tag substring |
| --- | --- | --- |
| `unit` | unit tests only, no DB or Redis services | `unit-test` |
| `integration` (default) | integration tests against Postgres and redis:8 containers (rag: pgvector, its `init-db.sql` and MinIO too) | `int-test` |
| `both` | unit tests, then integration tests | `full-test` |

The three substrings do not collide. In `both` mode the suites run sequentially — `integration-tests` has `needs: [unit-tests]` with a `!cancelled()` condition, so integration still runs when `unit-tests` was skipped (`integration` mode) or failed (`both` mode; the suites report independently), and a `full-test` run needs only one runner.

The workflow also has a `workflow_dispatch` trigger with a `test_mode` choice input, for manual runs inside `nova.ci` without pushing a tag.

## Integration tests

Integration tests run `npm run test:integration` (which already includes `--runInBand --forceExit --silent --verbose`) against Postgres and redis:8 started with `docker run` in the job (`🐘 Start Postgres + Redis`) — not `services:`, which start before any step and need Docker preinstalled on the runner image, and the self-hosted image has none. There is no `continue-on-error`; failures fail the job (they used to be masked). npm dependencies are cached via setup-node `cache: npm` here; the build workflow's `lint-and-unit` caches `node_modules` instead (see [Build pipeline](../pipeline/build-pipeline.md#dependency-and-jest-caches-lint-and-unit)).

The Postgres image is repository-aware:

- `novatalks.core` → official `postgres:17.9-trixie` (PG 17.9 on Debian trixie), matching the production major version
- `novatalks.rag` → `pgvector/pgvector:0.8.7-pg16`, with `--shm-size=1g` and database `rag`
- all other repositories → `postgres:16`

The `POSTGRES_*` env vars, the `pg_isready` wait and the `CREATE EXTENSION pgcrypto` step are identical everywhere.

The suite runs with `NODE_ENV: test`, not `production`, and a `Generate boot secrets` step writes a fresh `ENCRYPTION_SECRET`, `AUTH_JWT_SECRET` and `SDK_AUTH_TOKEN_SECRET` (`openssl rand -hex 32`, masked) to `$GITHUB_ENV` before it, plus placeholder `LDAP_BIND_DN`/`LDAP_SEARCH_BASE` at `example.invalid` (NC2-2916). The example enables SDK auth and the ldap provider with those values blank. Since novatalks.core#278, the engine validates its environment at boot and refuses to start without both secrets. Its `.env.example` ships them blank on purpose. The same validation forbids `DATABASE_SYNCHRONIZE` under `production`, and the specs set it to rebuild the schema. With `production` and blank secrets, 43 of 45 suites failed at boot. `test` is in core's `NODE_ENV` enum. Two checks in core compare to `'production'` and are therefore off in this run: the session cookie's `secure` flag (`auth.service.ts`) and the `SWAGGER_ENABLE` gate (`main.ts`). The suite does not cover those two paths, and `staging` would behave the same.

`Get Env From Example` loads `.env.example` with Node's own dotenv parser (`util.parseEnv`), not line by line. `$GITHUB_ENV` takes a line literally, so a documented `FILE_MAX_SIZE=10485760 #10mb` used to arrive with its comment and read as `NaN`, and a quoted `LDAP_URL` kept its quotes. After the boot secrets were fixed, that still failed 43 of 45 suites on core's boot validation (run 37043832692, NC2-2916). Both jobs use the same step.

File storage and mail are repository-aware too. For `novatalks.core` only, a `Start S3Mock + Mailpit` step starts the two services of core's `docker-compose.test.yml` that Postgres and Redis do not cover. S3Mock (`adobe/s3mock`, port 9000, bucket `test-bucket`, any credentials) replaced Cloudflare R2 on 2026-12-09, following core's `fix-integration-tests` (75524f95), which moves its own test storage to it because MinIO no longer publishes images. The step writes `FILE_DRIVER=s3` and the `AWS_S3_*` values of core's `test/setup-integration-env.ts` to `$GITHUB_ENV`: that file only fills keys still unset, and `Get Env From Example` has already set them to a real bucket. Mailpit (SMTP 1026, API 8026) catches the system mail the agent, auth and system-mailer suites send and read back; without it those three suites fail on `assertMailpitReachable` (83 tests in run 46188858507). Both images are pinned by digest, both must answer before the run starts or the step fails, and no secret is involved.

**Sharding** (jest `--shard` + matrix) is intentionally not enabled. Integration tests share database state and run with `--runInBand`; each shard would need its own Postgres and Redis services plus `--shard=i/N`. Unit tests already parallelize via jest workers, and the integration bottleneck is DB I/O, not CPU.

## End-to-end tests

The Playwright suite from `novatalks.tests` has its own page: [End-to-end tests](e2e.md).

## Reading failures

- **Unit half of `lint-and-unit` red** — advisory. It does not block the build, but the PR check fails and it is reported in the notifier message.
- **`integration-tests` red** — a real integration failure (no longer hidden). Investigate via the `integration-test-report` artifact on the run.
- **Lint red** — advisory. It does not block the build, but it is reported in the notifier message.

---

[← Notifications](../pipeline/notifications.md) · [Docs index](../README.md) · [End-to-end tests →](e2e.md)
