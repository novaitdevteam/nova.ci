---
paths:
  - ".github/workflows/ci-build-ntk-on-push-tags-build.yaml"
  - ".github/workflows/ci-build-ntk-on-push-tags-run-test.yaml"
  - ".github/actions/{dast,dast-api,dast-target}/**"
  - "docs/testing/tests.md"
  - "docs/security/sast-dast.md"
  - "scripts/test-dast-scan.sh"
  - "scripts/test-dast-api-scan.sh"
---

# novatalks.core-only exceptions

Loaded when Claude Code reads a matching file; Codex and humans read it from the table in [`CLAUDE.md`](../../CLAUDE.md). Breaking one of these is a regression even when the workflow still parses.

**Repository-scoped exceptions** — all gated on `github.event.repository.name == 'novatalks.core'`, none of them apply to other repositories without an explicit request:

- `postgres:17.9-trixie` as the Postgres image — for the integration suite **and** for the DAST/api-scan stacks, which resolve it from the same `novatalks.core` split (everything else takes `postgres:16`). **The image must be one whose entrypoint actually starts Postgres.** It was `ghcr.io/cloudnative-pg/postgresql` for weeks: that is the CloudNativePG *operator* image, `Entrypoint: null`, `Cmd: ["bash"]`, so `docker run -d` started bash, bash exited, and `POSTGRES_PASSWORD`/`_USER`/`_DB` were read by nobody — while `docker run -d` still returned a container ID, so `|| not_run "postgres did not start"` never fired. Every database-backed DAST scan was a loud skip from then on. `scripts/test-dast-scan.sh` now asserts the `postgres:N` family.
- **The postgres readiness loop must fail loudly when it gives up.** Its silent fall-through is what hid the above: `pg_isready` failed for sixty seconds, the script carried on, and the application died with `ECONNREFUSED` — reported as *"the image did not come up"*, blaming the image for a database that was never there. On exhaustion it now prints `docker logs nova-pg` and loud-skips with `postgres never became ready`.
- **Boot secrets (NC2-2916).** The engine refuses to boot without `ENCRYPTION_SECRET` and `AUTH_JWT_SECRET` under any `NODE_ENV` (`env.validation.ts`, since core#278), and `.env.example` ships both blank on purpose. So both DAST arms carry fixed dummies in `DT_EXTRA_ENV`. The browser arm seeds the example, which enables SDK auth and the ldap provider with blank values, so it also carries `SDK_AUTH_TOKEN_SECRET` and placeholder LDAP DNs; the integration run generates or sets the same three. Never put them in `DT_UNSEEDED_ENV`, which the build path never applies. The integration run generates both per run, masked, and runs with `NODE_ENV: test`, because `production` forbids the `DATABASE_SYNCHRONIZE` the specs set. Without these, every core DAST scan is a loud skip and 43/45 integration suites fail at boot. Do not "fix" this in core's `.env.example`.
- **S3Mock + Mailpit for the integration suite**, the two services of core's `docker-compose.test.yml` beyond Postgres and Redis. S3Mock replaced Cloudflare R2 on 2026-12-09, following core's `fix-integration-tests` (75524f95), which moves its own test storage to it. The `AWS_S3_*` values must be written to `$GITHUB_ENV` explicitly: core's `test/setup-integration-env.ts` pins them only when unset (`??=`), and `Get Env From Example` has already set them to the example's real bucket, so dropping the write sends the suite to a host it cannot reach. Without Mailpit, the agent, auth and system-mailer suites fail on `assertMailpitReachable` (83 tests, run 46188858507). Both containers must answer before the run or the step fails: a storage or mail failure must read as setup, not as 80 red tests.
