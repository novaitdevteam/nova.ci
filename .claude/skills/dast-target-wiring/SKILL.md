---
name: dast-target-wiring
description: Use when adding, verifying, or debugging a repository's entry in nova.ci's DAST target table (.github/actions/dast/targets.sh) — wiring a new repository or surface into dast-scan (ZAP baseline) or api-scan (authenticated ZAP), choosing an auth-mode, resolving a repository's real port/health-path/boot environment, or diagnosing a DAST "not-run"/boot-timeout loud skip for a specific repository.
metadata:
  author: novatalks
  version: '1.1.0'
---

# DAST Target Wiring

Every arm in `.github/actions/dast/targets.sh` (count them with
`grep -E '^        [a-z.-]+/(api|browser)\)' .github/actions/dast/targets.sh`) was once
re-derived from scratch, and each wrong guess cost a live CI run — booting the image, waiting
for a timeout, and reading a loud skip that blamed the image for something the table got
wrong. This skill exists so the next one is not that.

## Contents

- Scope
- The one rule everything else follows
- The decisions every arm makes
- Every `DT_*` field and who reads it
- The auth modes, and `none`
- Where required variables hide beyond the validation schema
- Fake values must be structurally valid and obviously fake
- When to say no
- Procedure
- Diagnose a `not run`
- Reference

## Scope

Use this for `.github/actions/dast/targets.sh`, `scripts/test-dast-targets.sh`, and the
`Resolve DAST target` / `Resolve api-scan target` steps that consume it. It is a sub-skill of
`nova-ci` — read the DAST invariants in `.claude/rules/code-scanning.md` (and
`novatalks-core-exceptions.md`) first, and `.agents/skills/nova-ci/references/dast-baseline.md`
/ `dast-api-scan.md` for the mechanics each `DT_*` field feeds into.

## The one rule everything else follows

**Every value in an arm is read from that repository's own code, right now — never inferred
from a sibling, a schema in isolation, or last time.** `signal` was expected to match
`whatsapp` and did, on token schema and header. It did **not** match on health path (no health
controller at all — `/`, not `/health`) or boot environment (a `Joi` schema requiring five
`STORAGE_PATH`/`S3_*` vars whatsapp has no equivalent of). A guessed value does not crash: it
scans the wrong thing and reports it clean, which is worse than not scanning.

## The decisions every arm makes

| Field | Question it answers | Where to look |
| --- | --- | --- |
| `DT_PORT` | What port does the container actually listen on? | The Dockerfile's `EXPOSE`, the app's port config default — but the **production Helm chart** (`novatalks.charts`) wins if it disagrees, since that is what actually runs. |
| `DT_HEALTH_PATH` | What proves the process is up? | A real `@Controller('health')`/`/livez`/`/readyz` route if one exists. If the chart probes over `tcpSocket` or there is no health controller at all, use `/` — the boot loop only needs *any* HTTP response, 404 included. Do not invent a `/health` route that isn't there. |
| `DT_NEEDS_DB` / `DT_NEEDS_NATS` | Does boot (not just some endpoints) depend on a database or broker connecting first? | Read `main.ts`/the entrypoint, not just a schema — `novatalks.dialer` needs NATS because `main.ts` `await`s `microService.listen()` before `app.listen()`, unrelated to any env var. |
| `DT_AUTH_MODE` + its header/scheme/SQL/env-var | How does this repository's own auth guard decide a request is authenticated? | The guard/middleware itself (see auth modes below), never assumed from another connector. |
| `DT_SPEC_PATH` (api-scan only) | Where is the OpenAPI/Swagger JSON served, and is it gated? | The Swagger setup call. If there is no spec at all, there is no api-scan arm — see "When to say no." |

`dast_resolve_target` resets **every** `DT_*` variable to its default before the `case`, so
an arm sets only what differs and a stale value from a previous call can never leak forward.
Do not remove that reset line, and add a new field to it.

## Every `DT_*` field and who reads it

Generated from `targets.sh`'s reset line, `.github/actions/dast-target/action.yml` (which
emits each as a step output) and the two actions' `env:` blocks. Surface: **B** = `dast`
(browser: `dast-scan`, pentest browser step), **A** = `dast-api` (`api-scan`, pentest API
step). "Build" names the build workflow's resolve step that bridges it: `Resolve DAST target`
(B) or `Resolve api-scan target` (A); `ci-dast-pentest.yaml`'s `Resolve target` bridges all.

| Field | Default | Meaning | Action input → `scan.sh` env | Surface |
| --- | --- | --- | --- | --- |
| `DT_PORT` | — | port the container listens on | `port` → `DAST_PORT` | B, A |
| `DT_HEALTH_PATH` | — | path polled until any HTTP answer means "up" | `health-path` → `DAST_HEALTH_PATH` | B, A |
| `DT_SPEC_PATH` | — | OpenAPI JSON path | `spec-path` → `DAST_SPEC_PATH` | A |
| `DT_NEEDS_DB` | `false` | start postgres + redis first (`dast-api` always starts them) | `needs-db` → `DAST_NEEDS_DB` | B |
| `DT_NEEDS_NATS` | `false` | start NATS + the `campaign` stream (`dast_bring_up_nats`) | `needs-nats` → `DAST_NEEDS_NATS` | B, A |
| `DT_AUTH_MODE` | — | `login` / `db-token` / `db-insert` / `env-token` / `jwt-es256` / `none` | `auth-mode` → `DAST_AUTH_MODE` | A |
| `DT_LOGIN_PATH` | — | login endpoint (`login`) | `login-path` → `DAST_LOGIN_PATH` | A |
| `DT_AUTH_HEADER` | — | header the token goes in | `auth-header` → `DAST_AUTH_HEADER` | A |
| `DT_AUTH_SCHEME_PREFIX` | — | e.g. `Bearer ` (trailing space kept by a heredoc output) | `auth-scheme-prefix` → `DAST_AUTH_PREFIX` | A |
| `DT_TOKEN_SQL` | — | `SELECT` of a seeded token (`db-token`), or the tenant id (`jwt-es256`) | `token-sql` → `DAST_TOKEN_SQL` | A |
| `DT_TOKEN_INSERT_SQL` | — | `INSERT` with `%TOKEN%` (`db-insert`) | `token-insert-sql` → `DAST_TOKEN_INSERT_SQL` | A |
| `DT_TOKEN_ENV_VAR` | — | env var holding the accepted tokens (`env-token`) | `token-env-var` → `DAST_TOKEN_ENV_VAR` | A |
| `DT_SETUP_COMMAND` | — | `docker exec` command after boot; empty when the entrypoint migrates and seeds | `setup-command` → `DAST_SETUP_CMD` | A |
| `DT_SWAGGER_ENABLE` | `false` | app needs `SWAGGER_ENABLE=true` to serve the spec | `swagger-enable` → `DAST_SWAGGER_ENABLE` | A |
| `DT_EXTRA_ENV` | — | `KEY=VALUE` lines for the app container (applied after `.env.example` / DB defaults) | `extra-env` → `DAST_EXTRA_ENV` | B, A |
| `DT_UNSEEDED_ENV` | — | lines applied only when no `.env.example` could be seeded (pentest path) | `unseeded-env` → `DAST_UNSEEDED_ENV` | B |
| `DT_ZAP_CONTEXT` | — | ZAP context file, used only under `scan-mode: full` (pentest) | `zap-context` → `DAST_ZAP_CONTEXT` | B |
| `DT_PG_IMAGE` | — | postgres image override (empty: core 17.9, else 16) | `pg-image` → `PG_IMAGE` | A |
| `DT_PRE_BOOT_COMMAND` | — | runner-side command after postgres, before the app (rag: `init-db.sql` + migrations) | `pre-boot-command` → `DAST_PRE_BOOT_CMD` | A |
| `DT_JWT_CLAIMS` | — | static JWT claims JSON (`jwt-es256`) | `jwt-claims` → `DAST_JWT_CLAIMS` | A |
| `DT_AUTH_PROBE_PATH` | — | one authenticated GET before ZAP; non-2xx is `not-run` | `auth-probe-path` → `DAST_AUTH_PROBE_PATH` | A |

A new field is added in four places at once: the reset line, an arm, `dast-target/action.yml`
(output + emit line), and the consuming action input / `scan.sh` — plus the resolve steps that
pass it. `scripts/test-dast-targets.sh` checks emitted ↔ read in both directions.

## The auth modes, and `none`

Read the connector's own auth guard/middleware before picking one — do not pattern-match on
what "looks like" a REST API:

- **`login`** — the app exposes a login endpoint; POST username/password, read the token from
  the response body. Used where the app itself issues short-lived session tokens
  (`novatalks.core`, `Authorization: Bearer`).
- **`db-token`** — a token already exists in the seeded database after the entrypoint's own
  `db:seed`; read it with a caller-supplied `SELECT`. Used where the seeder creates a
  super-admin token as part of normal boot and nothing needs writing (telegram).
- **`db-insert`** — no usable seeded token exists (or its role/lookup key is inconvenient to
  depend on); generate one and `INSERT` it directly with a caller-supplied statement,
  `%TOKEN%` substituted in. Used where the schema is known but relying on the seeder's own
  `findOrCreate` key is fragile (whatsapp, signal).
- **`env-token`** — the app's auth middleware accepts *any* token present in an environment
  variable, with no database row behind it at all. Used only when that is actually how the
  guard works (`novatalks.dialer`'s `API_ACCESS_TOKENS`) — verify this by reading the
  middleware, not by assuming "no visible token table" implies it. This is the one mode that
  must generate and `::add-mask::` its token **before the container starts**: the app reads
  the variable once, at its own startup, so a token acquired after boot (every other mode's
  approach) would authenticate nothing.
- **`jwt-es256`** — the app verifies ES256 JWTs against public keys it reads from an
  environment variable, and no token exists until somebody signs one (`novatalks.rag`'s
  `JWT_PUBLIC_KEYS`). `scan.sh` generates the key pair before the container starts, signs
  `jwt-claims` + the `tid` that `token-sql` returns after boot, and reports a scan that
  outlived the token's 300 s as `not-run`. Read the guard for `aud`, the key-entry shape, the
  claim formats (rag keeps only a numeric `sub` as the actor) and the lifetime cap. If the
  image cannot set its own database up, `pre-boot-command` does it from the checkout, and
  `pg-image` names a postgres the schema needs (rag: pgvector).
- **`none`** — the target has no authentication at all. Legitimate, not a placeholder: say so
  explicitly and scan unauthenticated, rather than inventing a mode that doesn't exist in the
  code.

An empty token from `login`/`db-token` (login failed, or the `SELECT` matched no row) is a
loud `not-run`, never a scan that proceeds unauthenticated. `db-insert` and `env-token` cannot
produce an empty token — both are generated locally, never read back — so their failure modes
are different: a failed `INSERT` (`db-insert`) or a missing `token-env-var` name (`env-token`,
a scanner-configuration error, not a runtime one).

## Where required variables hide beyond the validation schema

A repository's Joi/class-validator schema is not the only place a required variable lives.
Two boot failures came from module-registration code that runs before any request, which no
schema check catches by reading the schema alone:

- **`getOrThrow()` calls with no fallback, reached at module registration.**
  `novatalks.core`'s `MulterConfigService` `getOrThrow()`s five `file.awsS3*` keys the moment
  its module registers — before any file is ever uploaded, and invisible unless you trace
  what runs at import time, not just what a request handler needs.
- **A feature gated behind a raw `process.env` check made before any `ConfigService` exists.**
  `novatalks.dialer`'s `HealthModule` is only pushed onto the `imports` array inside
  `if (process.env.HEALTH_ENABLED === 'true')` in `app.module.ts` — no schema entry, no
  default, just a 404 on `/readyz` for the container's whole life if it's unset.
- **A third-party constructor that throws at init time.** `multer-s3`'s constructor throws
  `bucket is required` synchronously if the S3 bucket config is undefined, and
  `MulterModule.registerAsync` runs that factory at module init — so any module that
  unconditionally imports the module wired to it (even one your scan surface never touches)
  can crash the whole container before it listens.

The check that catches these: **trace what actually executes between process start and the
health route responding** — every module imported unconditionally, every `registerAsync`
factory, every top-level `getOrThrow`/`process.env` read — not just the file named
`*validation*` or `*schema*`.

## Fake values must be structurally valid and obviously fake

Any dummy value that reaches a validator (an email, a bucket name, an endpoint URL) must pass
that validator's syntax check and must be unable to resolve to anything real.
`nova-ci-apiscan@local` failed the engine's own `isEmail` check because `@local` has no
top-level domain — the container died mid-boot and the job spent 300 seconds blaming the
image for a bad input instead. The fix, and the pattern to repeat: `@example.invalid` — RFC
2606 reserves `.invalid` for exactly this, so it always passes an email/URL syntax check and
can never be a live mailbox or host. Do not make a dummy "more realistic" — `TELEGRAM_API_HASH`
is kept as identical repeated hex characters on purpose, because a plausible-looking fake
would trip Gitleaks' entropy heuristic and red the required `secret-scan` check, and this
repository is public, so nobody reading a fake later can tell it from a leak unless it is
obviously fake.

## When to say no

Not every repository can be wired, and inventing an arm anyway is worse than refusing:

- **No OpenAPI/Swagger spec → no `api-scan` arm.** `api-scan` is spec-driven with no spider
  fallback; an arm with no spec to read would loud-skip forever and add nothing but a
  false sense of coverage. `novatalks.uspacy.connector` and `novatalks.geoip-api` are excluded
  for exactly this.
- **No auth at all is a legitimate `none` arm for `api-scan`** (if a spec exists), but combined
  with no spec it means no DAST coverage at all — `novatalks.geoip-api` gets neither `dast-scan`
  nor `api-scan` nor the pentest workflow, by explicit decision, recorded in `.claude/rules/code-scanning.md` and in
  `targets.sh`'s own comment.
- **No real browser surface → no `dast-scan` (baseline) arm.** The ZAP baseline is a browser
  tool; against a headless JSON API it finds a handful of response headers and nothing a
  browser would. That is why the six headless repositories were removed from the baseline on
  2026-09-01 in favor of `api-scan`.
- Say so in the PR/commit description rather than leaving a silent gap — the next person
  reading `targets.sh`'s `case` should not have to wonder whether a repository was forgotten
  or excluded on purpose.

## Procedure

1. **Read the repository's own boot path**, not its schema file alone: the Dockerfile's
   runtime stage (does it ship `npm`, or only compiled JS — decides whether a `setup-command`
   is even possible), the entrypoint script (does it already migrate/seed itself — if so,
   `setup-command` stays empty; a second migration over `docker exec` buys nothing and can
   race the entrypoint's own), and every module registered unconditionally at startup (see
   "Where required variables hide" above).
2. **Read the health route and the production Helm chart** (`novatalks.charts`) for the real
   port and health path — chart wins over a code default when they disagree, since it is what
   is actually deployed.
3. **Read the auth guard/middleware** to pick one of the auth modes above (or `none`), and read
   the exact header name, scheme prefix, and (for `db-token`/`db-insert`) the real table/column
   names and role value — copy nothing from a sibling connector without checking.
4. **Check for an OpenAPI/Swagger spec** if wiring `api-scan`: find the `SwaggerModule.setup`
   call, note its path, and note whether serving it is gated behind an env var
   (`swagger-enable` input) or unconditional. No spec means no `api-scan` arm — see "When to
   say no."
5. **Write the arm** in `.github/actions/dast/targets.sh`: set every `DT_*` this
   surface reads (the field table) — even one that equals its default, if the choice was
   deliberate — and comment each non-obvious value with the file and reasoning that justifies
   it — the comment is what stops the next reader (or the next repository "expected to match
   this one") from re-deriving it from scratch, or worse, copying a value that happened to be
   wrong for a reason specific to this repository.
6. **Bridge every `DT_*` you set to a real consumer.** A value set in `targets.sh` but never
   emitted by the `Resolve DAST target`/`Resolve api-scan target`/pentest `Resolve target`
   step, or never read by `dast/scan.sh`/`dast-api/scan.sh`, produces a scan that looks
   configured and is not — this exact gap happened with `DT_ZAP_CONTEXT` before the resolve
   steps caught up. If you add a field, grep for where the existing ones are emitted and read,
   and add it in the same places.
7. **Add a scenario to `scripts/test-dast-targets.sh`** asserting the new arm's shape (the
   existing checks are the pattern to copy) — this is the offline check that a typo or a
   missing `DT_*` fails fast, without a live run.
8. **Run `./scripts/validate.sh`.** It runs the offline self-checks but cannot boot a real
   container — treat it as necessary, not sufficient.
9. **Expect the first live dispatch to fail, and budget for it.** A live boot-failure loud
   skip is normal the first time — the report names the reason (`not-run — <reason>`); read
   it, fix the specific missing/wrong `DT_*` value, and re-dispatch. Every arm currently in
   `targets.sh` took at least one such round; some of the harder ones (`novatalks.core`'s two
   arms, `novatalks.dialer`'s NATS consumer) took several, each about five minutes for the
   image to boot, fail, and report.

## Diagnose a `not run`

The report, job summary and notification all carry `⚠️ not run — <reason>`; the step log has
the evidence (container logs, psql output). Match the reason to its cause:

- [ ] **`postgres did not start` / `postgres never became ready in 60s`** — the postgres image
      (`DT_PG_IMAGE`, or the repo default) is not one whose entrypoint starts Postgres; the log
      prints `docker logs nova-pg`.
- [ ] **NATS stream errors** — `DT_NEEDS_NATS` set for a repository whose subjects differ from
      `dast_bring_up_nats`'s `campaign` stream.
- [ ] **`the pre-boot command … failed`** — `DT_PRE_BOOT_COMMAND`; its output is above in the
      log. It runs in the scanned repository's checkout, so it cannot work from the pentest
      workflow (no product checkout there).
- [ ] **`the image did not start` / `the application container refused to start`** — bad
      `docker run` arguments; check `DT_EXTRA_ENV` lines for quoting.
- [ ] **`the image did not come up within <n>s`** — the most common. In order: the container
      log for a boot-time throw (a `getOrThrow`, a `Joi` schema, a third-party constructor — see
      "Where required variables hide"); a fake value failing a validator (`@local`, see "Fake
      values"); `DT_PORT` / `DT_HEALTH_PATH` against the chart; `DT_NEEDS_DB` / `DT_NEEDS_NATS`
      against `main.ts`. A suffix `— and no .env.example was seeded…` means the pentest path:
      the boot env must come from `DT_UNSEEDED_ENV`.
- [ ] **`database setup failed`** — `DT_SETUP_COMMAND` ran and failed (output above); most
      images self-seed, so the right value is usually empty.
- [ ] **`the token INSERT failed`** / **`the tenant query failed / returned no id`** /
      **`no auth token`** — `DT_TOKEN_INSERT_SQL` / `DT_TOKEN_SQL` against the real schema
      (table, column, role value and case), or a login that returned nothing.
- [ ] **`the app refused the scan's token (HTTP n on <path>)`** — `DT_AUTH_HEADER` /
      `DT_AUTH_SCHEME_PREFIX` / `DT_JWT_CLAIMS` against the guard; never drop the probe to
      get a run through.
- [ ] **`the OpenAPI spec was empty — SWAGGER_ENABLE?`** — `DT_SWAGGER_ENABLE` or
      `DT_SPEC_PATH`.
- [ ] **`the scan ran <n>s, past its token's 300s lifetime`** (`jwt-es256`) — the scan is too
      long for one token; do not raise the lifetime.

The exact strings live in `.github/actions/dast/scan.sh` and `.github/actions/dast-api/scan.sh`
(`grep -n 'not_run "' …`); trust those over this list. A red job (`❌ scanner failed`) is a
different thing: ZAP itself broke, not the target.

## Reference

- `.github/actions/dast/targets.sh` — the table itself; read an existing arm's comments before
  writing a new one, and add rationale comments at the same density.
- `scripts/test-dast-targets.sh` — how an arm's shape is asserted offline.
- `docs/security/sast-dast.md` — the narrative reasoning, the auth-mode section in full, and the live
  proof log.
- The DAST invariants in `.claude/rules/code-scanning.md` and `novatalks-core-exceptions.md` — the rules that must never be re-broken, including the
  per-repository exceptions this table encodes.
- `.agents/skills/nova-ci/references/dast-baseline.md` and
  `.agents/skills/nova-ci/references/dast-api-scan.md` — what each `DT_*` field feeds into on
  the scanning side, and the shared mechanics (`dast-common.sh`) an arm can rely on.
