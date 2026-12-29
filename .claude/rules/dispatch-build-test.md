---
paths:
  - ".github/workflows/ci-build-trigger-switcher.yaml"
  - ".github/workflows/ci-build-ntk-*.yaml"
  - "docs/pipeline/routing.md"
  - "docs/pipeline/build-pipeline.md"
  - "docs/pipeline/notifications.md"
  - "docs/testing/tests.md"
  - "docs/getting-started/**"
---

# Dispatch, pull request, lint and test rules

Loaded when Claude Code reads a matching file; Codex and humans read it from the table in [`CLAUDE.md`](../../CLAUDE.md). Breaking one of these is a regression even when the workflow still parses.

**Dispatch**

- Keep dispatch logic centralized in `ci-build-trigger-switcher.yaml`, and build target interpretation centralized in `ci-build-ntk-on-push-tags-build.yaml`.
- `novatalks.flowrunner` builds from `./Dockerfile` at its repository root; it has no `docker/` directory for the default `docker/server.Dockerfile` arm to find. That is an arm in the build workflow's `Set Dockerfile path and image suffix` step, not a file move in the product repository.
- `novatalks.rag` is microservices: one Dockerfile per process, each built by its own tag, and no `server.Dockerfile`. `build-<process>[-…]` picks `docker/<process>.Dockerfile` with suffix `_<process>`, the process list **read from the checkout**, so the team adds a process without a nova.ci change — do not turn it back into a hardcoded list. The longest matching name wins. A bare `build`/`scan*`/`apiscan*` builds the API (`apiscan*` then runs rag's `api-scan`), and **a name with no Dockerfile fails the step**. Do not turn that into a fallback to the API: a mistyped `build-worker-idx` would publish the wrong image under a plausible tag.
- Do not edit product repository caller workflows unless the user explicitly asks.
- Keep the legacy branch-push build route (`call-external-on-pull-request-merged`) **commented, not deleted**. A bare `contains(head_commit.message, 'build')` matched ordinary prose and built images from feature branches. If it is ever revived, gate it on an explicit marker (e.g. `[build]`) and/or a branch allowlist.

**Pull requests**

- Pull request events run lint, unit tests, `secret-scan` and the switcher's inline `sast-scan` — no image, so no `build-image`, `trivy-scan`, `dast-scan`, `api-scan` or notifier; those stay gated on `github.event_name != 'pull_request'`.
- **Do not re-add `!github.event.pull_request.draft` to the pull request build routes.** It was removed deliberately: the product callers' `pull_request:` has no `types:`, so `ready_for_review` never arrives, and a draft later marked ready got no lint and no unit tests at all — reported as `skipped`, not red. `novatalks.core#217` sat open for a month that way. Keep `ready_for_review` in the action lists: inert today, correct if a caller ever subscribes.
- Never introduce real tag deletion for PR builds. Tag deletion stays limited to tag-triggered builds with an empty `build_target`, and uses `actions/github-script` (`git.deleteRef`), not a third-party action.

**Lint and tests**

- Keep lint and unit tests in **one job, `lint-and-unit`**, advisory, the unit steps after lint and gated on `!cancelled()` so they run whatever lint did. Two jobs cost a second runner slot, checkout and install per pipeline, and the unit job queued for a runner again after lint. Each half keeps its own status, computed in `End Lint and Unit Step` from **its own step outcomes, never `job.status`** (a red lint must not red the unit line), and a plan step that did not succeed is ❌, never `⏭️ n/a`. `scripts/test-lint-unit-gate.sh` runs that step's script under every outcome and asserts the wiring; changing the job means updating it.
- On `novatalks.core`, unit tests run once per commit: on builds of the engine (`build-engine`, `scan*`, `apiscan*`, the PR matrix's `build-engine` leg). The secondary images skip them with `⏭️ n/a (unit tests run on the build-engine build)`. A tag batch runs concurrently, so every image re-ran the same suite (≈1.3 runner-hours in two weeks to 2026-12-11). Keep it a skip **list**: a new or unknown target runs the tests rather than silently losing them.
- **`node_modules` replaces the npm cache for `npm ci` installs; never cache both.** Restore on the exact key only — lockfile **and** `package.json` hash (root and `src/*`) plus Node version, no `restore-keys`, save straight after a fresh install, before lint or tests write into it. Cache every directory `npm ci` writes to, `src/*/node_modules` included: a hit skips the install, so a missing one is `Cannot find module` (botflow, 2026-12-24). Core's Actions cache was at 8.2 of 10 GB on 2026-12-11, so a second copy of every dependency set would evict the first. jest's transform cache (core, ~7 MB) is located through `jest --showConfig`, and a failure to locate it skips the cache, never reds the job. `scripts/test-lint-unit-gate.sh` asserts these conditions exactly.
- Keep `build-image` ungated on lint and unit results (`needs: [lint-and-unit]`, `if: !cancelled() && …`).
- Keep the step `timeout-minutes` on `Install deps…`, `Run lint`, `Run unit tests` and `Build and push`. Without them, unit tests hung 6 h (run 46978915950) and 4.8 h (run 47211181828) while `build-image` waited. They stay on the step, so a timeout reds the job (❌) rather than cancelling it, and none is ever traded for `continue-on-error`.
- Do **not** add `continue-on-error` to `lint-and-unit` or `integration-tests`. The job must still report red when tests fail. (Their `Save Artifact` step carries it, and that is fine: a full artifact quota is not a test result.)
- The test routes (`int-test`/`unit-test`/`full-test`) serve `novatalks.core` and `novatalks.rag`. rag's integration job matches what its tests hardcode (`test/support/test-env.ts`): pgvector with `--shm-size=1g`, database `rag`, its own `docker/init-db.sql`, MinIO `rag`/`rag-test-secret` with bucket `rag-kb` (Chainguard `minio`/`minio-client` by digest — `minio/minio` no longer pulls from Docker Hub or quay), and the three `RAG_TEST_FOUND_*_PORT` presets so the tests never call `docker compose`. Its unit job runs `npm test` (no `test:unit`).
- Keep the unit gate backward-compatible: repos without a test plan resolve to a no-op success, reported as `⏭️ n/a`, never `✅`.
- Keep `npm run test:unit` and `npm run test:integration` as the canonical scripts. Do not replace them with raw `npx jest` and hand-assembled flags. The rule is that the command lives in the product repository's own `package.json`, not that the name is literal: `novatalks.flowrunner` has no `test:unit`, so its arm runs that repository's own `npm test`, with `-- --maxWorkers=2`: in a `nova-arc` pod jest saw the node's 10 CPUs, started 9 workers and hung at the 6 Gi limit, which on 2026-12-24 blocked the bootstrap of every repository. Its install is two commands, not one — `npm ci` **and** `DATABASE_URL=postgresql://stub:stub@localhost:5432/stub npx prisma generate`: its specs import `PrismaService`, `@prisma/client` throws on import until the client is generated, and `prisma.config.ts` refuses to load without `DATABASE_URL` at all (generate never connects, so a stub is enough — and an obviously-fake one, since this repository is public). `nova.botflow` has no `test:unit` either; its arm runs its own `npm test` after a plain `npm ci`.
- Keep the linter's `⏭️ n/a (no lint configured)` state, computed in `End Lint and Unit Step` from an empty resolved `lint_command`, exactly as the unit gate computes its own. `novatalks.flowrunner` lints only when the commit has a `lint` script; older branches and tags have none and must read `n/a`, not `❌` and not `✅`. Keep its lint install identical to its unit install (`npm ci` + `prisma generate`): lint before generate silently skips every Prisma call, and an equal command runs once. Reporting `✅` for zero checks is the same guard-that-measures-nothing this repository refuses everywhere else.
