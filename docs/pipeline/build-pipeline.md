# Build pipeline

<p align="center">
  <img src="assets/pipeline.gif" width="100%" alt="one lint-and-unit job runs lint, then unit tests, on every event including pull requests; build-image and the scan jobs run only on push and tag events" />
</p>

[`ci-build-ntk-on-push-tags-build.yaml`](../../.github/workflows/ci-build-ntk-on-push-tags-build.yaml) accepts:

| Input | Default | Meaning |
| --- | --- | --- |
| `runner_labels` | — | runner label override |
| `build_target` | — | synthetic build selector, used mainly by PR dispatch |
| `trivy_severity` | `CRITICAL,HIGH` | severities counted by the scan and its fail policy |
| `trivy_mode` | `warn-only` | `warn-only`, `fail-on-critical`, or `fail-on-high` |

When `build_target` is empty, behavior is resolved from `github.ref_name`. When it is set, it drives lint and Dockerfile selection.

**Gates.** Lint and unit tests run in **one job, `lint-and-unit`**: one runner slot, one checkout and one install per pipeline. They were two jobs, `linter` and `unit-test` (`needs: [linter]`), and the second queued for a runner all over again once lint finished; under contention another pipeline's job took that runner first. Inside the job the unit steps run whatever lint did (`!cancelled()`), and reuse lint's install when both plans name the same command (`npm ci` for core, botflow and rag, `npm ci` + `prisma generate` for flowrunner) and it succeeded. `build-image` has `needs: [lint-and-unit]` and the condition `!cancelled() && github.event_name != 'pull_request'`. Both halves are advisory — the build still runs if either fails — and each keeps its own status: `End Lint and Unit Step` reads each half's step outcomes, not `job.status`, so a red lint never turns the unit line red, and a plan step that did not succeed reads ❌, never `⏭️ n/a`. The two plan steps are plain `case` statements; if the lint plan itself failed, the test plan after it is skipped and the unit half reads ❌ without running, where two jobs would have run it anyway. [`scripts/test-lint-unit-gate.sh`](../../scripts/test-lint-unit-gate.sh) runs that step's own script under every outcome. They are reported in the notifier and in the PR checks (one check, `Lint and Unit Tests`).

**Step timeouts.** The heavy steps carry `timeout-minutes`: both `Install deps…` steps 15, `Run lint` 20, `Run unit tests` 45 and `Build and push` 30, which covers its whole retry loop (up to three attempts, 20 s apart), not each attempt. Before them nothing had a timeout. Unit tests hung for 6 h in core run 46978915950 and 4.8 h in run 47211181828, both on the in-cluster fallback, and `build-image` waited the whole time. The limit sits on the step, not the job: a timed-out step's outcome is `failure`, so `End Lint and Unit Step` reports that half ❌, never ✅. The unit limit is 45 rather than ~10 because the `nova-arc` fallback runs core's suite in 23–27 min. A timeout is a red result. Never replace it with `continue-on-error`.

## Pull request builds

Pull request events run **lint and unit tests only**. The switcher routes supported PR events into the build workflow, but `build-image` and the notifier are gated on `github.event_name != 'pull_request'`, and every scan job in this workflow (`trivy-scan`, `sast-scan`, `dast-scan`, `api-scan`) in turn needs `build-image` — see [Container scanning](../security/container-scanning.md) and [SAST and DAST](../security/sast-dast.md). No image is built or published, no scan of any kind runs here, no notification is sent, and no tags are created or deleted. (The switcher's own inline `sast-scan` and `deps-scan` jobs are the exception — they scan the PR's proposed source directly and do run there; see [How a trigger is routed](routing.md).)

**Drafts are linted too.** Skipping them used to look like a saving and was in fact a hole: `pull_request:` in the product callers carries no `types:`, so GitHub only ever sends `opened`, `synchronize` and `reopened` — never `ready_for_review`. A pull request opened as a draft and then marked ready got **no lint and no unit tests at all**, and reported `skipped` rather than red, so nobody noticed. [`novatalks.core#217`](https://github.com/novaitdevteam/novatalks.core/pull/217) sat open for a month that way.

Every head SHA arrives through `opened` or `synchronize`, so marking a pull request ready needs no event of its own — the check already sits on that SHA. The cost is that a push to a draft occupies a self-hosted runner for lint and unit; image builds are unaffected.

The switcher passes a synthetic `build_target` so lint targeting still resolves:

- `novatalks.core` lints two targets per PR: `build-engine` and `build-reporting`. Unit tests run once — on the `build-engine` leg, skipped on `build-reporting` to avoid duplicate runs.
- On a core tag, unit tests run only on builds of the engine: `build-engine`, `scan*` and `apiscan*`. The secondary images (`build-reporting`, `build-restore-historical`, `build-message-source-id`, `build-ai-token-envelope`, `build-ai-agent-worker`) report `⏭️ n/a (unit tests run on the build-engine build)`. The tests are the same for every image of one commit, and a tag batch runs concurrently, so before this each of them ran the whole suite again: in the two weeks to 2026-12-11, about 1.3 runner-hours. The cost: a commit tagged only with a secondary image gets no unit run; tag `build-engine` with it, or open a PR.
- Other standard PR build repositories get `build_target: build`, so PR lint follows the same strategy as `build*` tags.

## Lint behavior

For `novatalks.core`, linting is targeted by build target:

- `build-engine` → `npx eslint apps/engine libs/common libs/database --ext .ts`
- `build-reporting` → `npx eslint apps/reporting libs/common libs/database --ext .ts`
- any other target → `npm run lint`

`novatalks.core` lint also uses `NODE_OPTIONS=--max-old-space-size=4096`. Other repository-specific lint strategies live inside the build workflow; repositories without one use the fallback eslint bootstrap path.

`novatalks.flowrunner` runs `npm run lint` when the commit's `package.json` has a `lint` script. Commits from before its linter (NC2-3468: old branches and tags) have none, so their plan resolves to no command and the lint half reports `⏭️ n/a (no lint configured)`, never `✅`: a green tick for zero checks is the same guard-that-measures-nothing the unit gate already refuses. The lint is type-aware and its install is the unit plan's own, `npm ci` **and** `npx prisma generate`, run once for both. Without the generated client Prisma calls have no type, and the lost-`await` rules skip them silently.

## Dockerfile selection

Based on `build_target` when present, otherwise `github.ref_name`. The `novatalks.core` targets match the tag **exactly**: `build-ai-agent-worker-2` is not `build-ai-agent-worker`, falls through to `docker/server.Dockerfile`, which core does not have, and fails.

| Target | Dockerfile | Image suffix |
| --- | --- | --- |
| `build-engine` | `docker/engine.Dockerfile` | `_engine` |
| `build-reporting` | `docker/reporting.Dockerfile` | `_reporting` |
| `build-restore-historical` | `docker/restore-historical.Dockerfile` | `_restore-historical` |
| `build-message-source-id` | `docker/message-source-id.Dockerfile` | `_migrate-message-source-id` |
| `build-ai-token-envelope` | `docker/ai-token-envelope.Dockerfile` | `_ai-token-envelope` |
| `build-ai-agent-worker` | `docker/ai-agent-worker.Dockerfile` | `_ai-agent-worker` |
| `build` / default | `docker/server.Dockerfile` | none |
| any target, on `novatalks.flowrunner` | `Dockerfile` (repository root — it has no `docker/` directory) | none |
| `build-<process>[-…]`, on `novatalks.rag` — one tag per microservice; the process list is the checkout's own `docker/*.Dockerfile`, so a new process needs no nova.ci change, and the longest matching name wins | `docker/<process>.Dockerfile` | `_<process>` |
| bare `build`, `scan*`, `apiscan*`, on `novatalks.rag` | `docker/api.Dockerfile` — the representative image; `apiscan*` then runs its `api-scan` | `_api` |
| a name with no Dockerfile, on `novatalks.rag` | — the step fails and lists the valid `build-<process>` tags: a mistyped name must not publish the wrong image under a plausible tag | — |
| `build-pwa` / `build-spa` / `build-crm` (mobile workflow) | — | `_pwa` / `_spa` / `_crm` |

## Image tags

Images are pushed to Docker Hub and GHCR as:

```text
<release>_<short-ref-name><image-suffix>_<short-sha>
```

`short-ref-name` comes from `github.head_ref` for pull requests, `github.ref_name` for branch builds, and `github.event.base_ref` for tag builds. It is sanitized so characters invalid in Docker tags (such as `/`) become `-`.

The workflow deletes the source tag only for real tag-triggered builds where `build_target` is empty. PR builds never delete tags.

A tag build whose commit is on `master` also moves `latest` to the new image. In a repository with several images (`novatalks.core`'s engine and reporting, `novatalks.rag`'s processes) that is whichever image built last, so deploy those by the full tag above, never by `latest`. A per-image `latest${IMAGE_SUFFIX}` would fix it but changes what core's `latest` points at, so it waits for its own decision.

The build passes no `--build-arg`, so the `GIT_SHA` / `BUILD_DATE` labels the product Dockerfiles declare (`org.opencontainers.image.revision`, `.created`) are empty in CI-built images. The commit is still in the tag's `<short-sha>`.

## Build cache

A GHCR registry cache is kept per image variant:

```text
ghcr.io/<owner>/<repo>:buildcache<image-suffix>
```

Cache import is always configured. Cache export is enabled only when the source branch is `master`, `development`, or `main`.

### Dependency and jest caches (`lint-and-unit`)

- **`node_modules`, for every `npm ci` install** (core, ui, botflow, rag, dialer and the three chat connectors). `Restore node_modules` looks up an exact key: OS, architecture, the Node version `setup-node` installed, and the hash of the lockfile **and** `package.json` (the root one and `src/*/package.json`). The `package.json` half matters: a dependency edit without a lockfile update must still reach `npm ci` and fail its sync check, and a changed root `postinstall` must not restore a tree it never produced. The cache holds the root `node_modules` and `src/*/node_modules`: npm installs a dependency of a local `file:` package next to that package when the root has another version of it (botflow's `redis`), and a hit without it fails with `Cannot find module`. A repository that keeps local packages elsewhere needs its directory added to both cache steps. On a hit the install is skipped outright (about 80 s on core). On a miss `npm ci` runs, and `Save node_modules` stores the result right away, before lint or tests can write into it. There are no `restore-keys`: a near miss would be a `node_modules` that does not match the lockfile.
- **It replaces the npm download cache, not adds to it.** For those repositories `setup-node` runs without `cache: npm`. One entry is about the same size as the npm cache it replaces, and core's Actions cache was already at 8.2 of its 10 GB on 2026-12-11. A full cache is not an outage — GitHub evicts the least recently used entries — but two copies of every dependency set would evict each other. `novatalks.flowrunner`, whose install also runs `prisma generate`, and the yarn/`npm install` repositories keep the npm cache.
- **jest's transform cache, core only.** Core's unit suite took 64 s on a fresh VM and 30 s on a warm one (2026-12-11), and the cache is about 7 MB. `Locate jest cache` asks jest for its `cacheDirectory` (`--showConfig`); when it cannot, the step stays green and the cache is skipped. The entry is keyed on the lockfile only, so it is written once per ref and lockfile and is not refreshed until the lockfile changes — it slowly goes stale as the source moves, which costs speed, never correctness. It is saved after the tests ran, whether they passed or failed, and restored even when lint was red. Every branch that pushes a tag shares that tag's entry, as reused VMs already share `/tmp/jest_*`; the job holds no secrets and only reports, so a tampered entry can mislead its status but cannot reach an image or a credential.
- Caches are scoped to the ref. A re-pushed tag (`build-engine`) finds its own cache; a pull request's first run finds none, because `development` has no build that would save one.

## Docker and Buildx

Docker build jobs call [`install-docker/action.yml`](../../.github/actions/install-docker/action.yml) before Docker login, Buildx setup, or image builds. It is idempotent: it exits early when the Docker CLI and daemon are already available, otherwise it installs Docker and starts the daemon.

[`…-mob-pwa-build.yaml`](../../.github/workflows/ci-build-ntk-on-push-tags-mob-pwa-build.yaml) uses a named Docker context `builder` for Buildx and creates it idempotently, so reused self-hosted runners where the context already exists do not fail:

```bash
docker context inspect builder >/dev/null 2>&1 || docker context create builder
```

## Mobile APK builds

Mobile APK workflows use Node.js `22.22.0` so current Quasar/Icongenie tooling satisfies its Node engine requirement:

- [`…-mob-apk-build.yaml`](../../.github/workflows/ci-build-ntk-on-push-tags-mob-apk-build.yaml): internal `novatalks.ui-lite` APK/AAB build
- [`…-mob-apk-build-public.yaml`](../../.github/workflows/ci-build-ntk-on-push-tags-mob-apk-build-public.yaml): public `novatalks.mobile` APK build from `novatalks.ui-lite`

Self-hosted runner images do not ship the full Android toolchain, so both workflows install `zip` and `unzip` before Gradle setup (`unzip` is required by `gradle/actions/setup-gradle`, `zip` packages release artifacts) and then:

- resolve the Android SDK from `ANDROID_SDK_ROOT` or `ANDROID_HOME`, falling back to common self-hosted runner locations, and export it back to both variables
- install `platform-tools`, `platforms;android-35`, `platforms;android-36` (Capacitor 8 compiles against 36) and `build-tools;35.0.0` with `sdkmanager`, on JDK 21 (Capacitor 7+ requires it)
- write `src-capacitor/android/local.properties` with `sdk.dir=<resolved-sdk-path>`
- locate `apksigner` under the resolved SDK and sign the APK/AAB with it

Release names carry the branch the tag was pushed from, with `refs/heads/` stripped and every other character outside `[A-Za-z0-9_.-]` turned into `-` (the same rule the image build uses): a tag on `feature/ui-lite-modernization` builds `NTK.UI-LITE_<release>_feature-ui-lite-modernization_<sha>`. The internal workflow then publishes the APK as a pre-release in `novatalks.mobile`. A failure there reds the build. A rebuild of the same commit reuses the existing pre-release and uploads the APK only if it is missing.

---

[← How a trigger is routed](routing.md) · [Docs index](../README.md) · [Runners →](runners.md)
