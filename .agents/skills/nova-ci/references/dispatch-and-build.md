# Dispatch and build — depth

The skill's reference for the switcher and the build workflow. Rules:
[`.claude/rules/dispatch-build-test.md`](../../../../.claude/rules/dispatch-build-test.md). Human pages:
`docs/pipeline/routing.md` (the full route table) and `docs/pipeline/build-pipeline.md`.
Code is the authority — when this file and a workflow disagree, the workflow wins and this
file gets fixed.

## Contents

- Workflow model
- Dispatch rules to preserve
- Build targets and Dockerfile selection
- Pull request builds and tag deletion
- Image tags
- Chat widget and mobile web builds
- Playwright E2E dispatch
- Notifier

## Workflow model

Each product repository keeps one caller, `.github/workflows/ci-build-trigger.yaml`. It
picks or creates a Hetzner runner (`find-runner`, `create-runner` — see `runners.md`) and
then hands the original event to:

```yaml
uses: novaitdevteam/nova.ci/.github/workflows/ci-build-trigger-switcher.yaml@main
secrets: inherit
```

Dispatch belongs in `ci-build-trigger-switcher.yaml`, build-target interpretation in
`ci-build-ntk-on-push-tags-build.yaml`. Never move either into a product caller, and never
edit a caller unless the user asks.

## Dispatch rules to preserve

- **Tag route** (`call-external-on-push-tags`): a tag on a standard build repository whose
  name contains `build`, or starts with `scan` or `apiscan`, calls the build workflow.
  `apiscan*` is its own clause because `apiscan` does not start with `scan`
  (switcher, the comment above that job's `if:`).
- **Branch pushes build only through `build-me-please`.** The
  `call-external-on-push-branches` job routes any branch whose name contains
  `build-me-please` to `ci-build-ntk-on-push-branches.yaml`. The other branch route,
  `call-external-on-pull-request-merged` ("Call Builder On Merge PR"), is **commented out
  since 2026-08-12**: its `contains(github.event.head_commit.message, 'build')` matched the
  substring anywhere in the full commit message, so prose like "Specs build partial module
  graphs" or "Verified: nest build" built and published images from feature branches. Keep
  the block commented rather than deleted; if it is revived, gate it on an explicit marker
  (e.g. `[build]`) and/or a branch allowlist, never a bare `build` substring.
- **Pull requests** (`opened`, `synchronize`, `reopened`, `ready_for_review`) call the build
  workflow for lint and unit tests only: `build-image`, every scan job and the notifier are
  gated on `github.event_name != 'pull_request'`.
- **Drafts included — do not re-add `!github.event.pull_request.draft`.** The product
  callers' `pull_request:` carries no `types:`, so GitHub never sends `ready_for_review`;
  with the draft filter in place, a pull request opened as a draft and then marked ready got
  no lint and no unit tests at all, and reported `skipped` rather than red
  (`novatalks.core#217` sat open a month that way). Every head SHA arrives via `opened` or
  `synchronize`, so marking ready needs no event of its own. `ready_for_review` stays in the
  action lists: inert with today's callers, correct if one subscribes.
- `novatalks.core` PRs lint two targets, `build-engine` and `build-reporting` (a matrix);
  unit tests run once, on `build-engine`. Every other standard PR repository lints with
  `build_target: build`. `novatalks.core` is excluded from the generic PR route for that
  reason.
- **Test tags** go to `ci-build-ntk-on-push-tags-run-test.yaml`: `int-test` →
  `test_mode: integration`, `unit-test` → `unit`, `full-test` → `both`. The three substrings
  do not collide. They serve `novatalks.core` and `novatalks.rag` — see `tests.md`.
- **Specialised tag workflows** exist for docs (`nova.docs`), mobile APK/PWA/SPA/CRM
  (`novatalks.ui-lite`, `novatalks.mobile`), the chat widget and botflow flows
  (`novatalks.botflow.flows`). The full table is `docs/pipeline/routing.md`.
- **Inline jobs.** `secret-scan`, `sast-scan` and `deps-scan` run inside the switcher, not
  behind a `uses:`, on the same fourteen repositories — see `secret-detection.md` and the
  scanner references. `secret-scan` also runs on branch pushes to the trunk.

Standard build repositories (the tag route's list): `novatalks.core`, `novatalks.ui`,
`nova.botflow`, `novatalks.flowrunner`, `nova.chatsconnector.telegram-client-api`,
`novatalks.dialer`, `nova.chatsconnector.genesys.cloud.premium.wizard.engine`,
`novatalks.geoip-api`, `nova.chatsconnector.whatsapp-client-api`,
`nova.chatsconnector.signal-client-api`, `novatalks.uspacy.connector`, `novatalks.rag`.
The authoritative list is the `fromJSON` in the switcher's `call-external-on-push-tags` job.

## Build targets and Dockerfile selection

`ci-build-ntk-on-push-tags-build.yaml` takes an optional `build_target`. Empty: lint and
Dockerfile come from `github.ref_name`. Set: it is a synthetic selector (PR dispatch).

| Target | Dockerfile | Suffix |
| --- | --- | --- |
| `build-engine` | `docker/engine.Dockerfile` | `_engine` |
| `build-reporting` | `docker/reporting.Dockerfile` | `_reporting` |
| `build-restore-historical` | `docker/restore-historical.Dockerfile` | `_restore-historical` |
| `build-message-source-id` | `docker/message-source-id.Dockerfile` | `_migrate-message-source-id` |
| `build-ai-token-envelope` | `docker/ai-token-envelope.Dockerfile` | `_ai-token-envelope` |
| `build-ai-agent-worker` | `docker/ai-agent-worker.Dockerfile` | `_ai-agent-worker` |
| `build` / anything else | `docker/server.Dockerfile` | none |

- The core targets match **exactly**; `build-ai-agent-worker-2` falls through to
  `server.Dockerfile`, which core does not have, and fails.
- On `novatalks.core` a `scan*` or `apiscan*` tag builds `build-engine`, the representative
  image (core has no `server.Dockerfile`).
- `novatalks.flowrunner`, any target: `./Dockerfile` at the repository root, no suffix — it
  has no `docker/` directory for the default arm to find.
- `novatalks.rag` is microservices, one image per process, each built by its own tag:
  `build-<process>[-…]` → `docker/<process>.Dockerfile`, suffix `_<process>`. The process
  list is read from the checkout's `docker/*.Dockerfile`, not kept in nova.ci, so a new
  process needs no change here; the longest matching name wins (`build-worker-index-2` is
  `worker-index` even beside a `worker`). A bare `build`, a `scan*` or an `apiscan*` tag
  builds the API, the representative image — `apiscan*` then runs its `api-scan`
  (`jwt-es256`). A name with no Dockerfile fails the step rather than publishing the wrong
  image under a plausible tag. It has no `server.Dockerfile`.

## Pull request builds and tag deletion

- PR events run lint and unit tests only. Keep `build-image` and the notifier gated on
  `github.event_name != 'pull_request'` so a PR never builds or publishes an image.
- PR builds never delete tags. Tag deletion stays guarded by
  `github.ref_type == 'tag' && inputs.build_target == ''`, done with `actions/github-script`
  `git.deleteRef` (no third-party action).
- Docker build jobs call `.github/actions/install-docker/action.yml` before Docker login,
  Buildx setup or image builds. Keep Docker out of notifier jobs.

## Image tags

```text
<release>_<short-ref-name><image-suffix>_<short-sha>
```

`short-ref-name` is `github.head_ref` for PRs, `github.ref_name` for branch builds and the
event's `base_ref` for tag builds, sanitised for Docker where it is first computed
(`SHORT_REF_NAME`) — a value laundered through `GITHUB_ENV` is as dangerous as the original.
Mobile PWA/SPA/CRM keep their variant suffix (`_pwa`, `_spa`, `_crm`) before the short SHA,
the same shape. Registry build cache, the `latest` caveat and the missing `--build-arg`
labels: `docs/pipeline/build-pipeline.md#image-tags`.

## Chat widget and mobile web builds

- The chat widget builds with `npm ci` from its lockfile (never `yarn`: the repository has
  no `yarn.lock`, so yarn ignored the lockfile and shipped whatever was newest in range).
  The tag must be `build-<target>[-…]` with `<target>` ∈ `v2` `v3` `qa1` `ka` `dev`; the
  workflow sets `PUBLIC_PATH=/static/widget/<target>` itself and does not rely on the
  repository's `.env` (untracked once chatwidget#112 merges), folds the target into
  `SHORT_REF_NAME` so the release and zip carry it, and fails a bare `build` after deleting
  the tag.
- Mobile PWA/SPA/CRM builds use a named Docker context `builder`, created idempotently:
  `docker context inspect builder >/dev/null 2>&1 || docker context create builder`.
- APK workflows: Node `22.22.0` or newer and explicit Android setup — `runners.md`.

## Playwright E2E dispatch

E2E is **dispatch only**: `workflow_dispatch` in `novatalks.tests` → the switcher →
`ci-e2e-tests-manual.yaml`, inputs read from `github.event.inputs`. No tag route. Everything
else — the `env_url` concurrency group and the stand lease, the seven environment variables,
never `FLUSHALL`, the `target: ephemeral` stack on `localhost:18080` whose concurrency keys
on the run id and which refuses `reset_stand` — is in
[`.claude/rules/e2e.md`](../../../../.claude/rules/e2e.md) and `docs/testing/e2e.md`. Read the rules
before changing it — most of what it does is a scar.

## Notifier

- Notifier jobs pick message text with `.github/actions/action-cond/action.yml` and send it
  through `.github/actions/notify/action.yml` — the only place that talks to Telegram and
  Google Chat (`actions/github-script` with Node `fetch`, no Docker). `validate.sh`'s
  "Notifier transport" check fails a workflow that calls either API itself. Never bring back
  a Docker-based Telegram action such as `appleboy/telegram-action`.
- The build workflow's `notify-telegram` `needs: [build-image, lint-and-unit, trivy-scan,
  sast-scan, deps-scan, dast-scan, api-scan]`. `Compose Trivy line` colours by worst severity
  (`🔴 CRITICAL found!` / `🟠 HIGH found` / `🟢 clean`, plus `❌ FAILED` under a fail mode or
  `⏭️ skipped`) with CRITICAL/HIGH counts and the report link. The lint and unit lines come
  from `lint-and-unit` (`tests.md`). The SAST, deps and DAST lines are the `MESSAGE` each
  `scan.sh` composes, so the harnesses cover the wording, with a workflow fallback for a job
  that died before `scan.sh` ran — silence reads as a clean scan. Keep `⚠️ not run` distinct
  from `🟢 clean`.
- SAST and DAST lines read by severity like Trivy's: `🟠 HIGH found · H high · M medium ·
  L low` or `🟢 clean · M medium · L low` (ZAP adds `informational · noted · accepted`, and
  `🔴 N must-fix` for register `FAIL`s). `outcome=findings` follows High (or a `FAIL`) only;
  Medium stays counted and listed. ZAP's risk comes from `zap_risk_counts` (console verdicts
  joined with `-J`), never the report alone. The job summary carries a matching
  CAUTION/WARNING/NOTE banner. Full wording: `docs/pipeline/notifications.md`.
