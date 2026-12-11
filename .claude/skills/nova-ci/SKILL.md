---
name: nova-ci
description: Use when working in or on the NovaTalks shared CI repository nova.ci — changing or reviewing its GitHub Actions workflows, composite actions or scripts; tag, pull request or branch routing in the switcher; runner sizing, caps, a build stuck in a runner queue or a slow Hetzner create; a red, skipped or slow CI run in a product repository; wiring a new product repository into CI; a scanner that reports "not run" or "scan failed" (Gitleaks, Semgrep, Trivy, OSV, ZAP); image tags, Dockerfile selection or build targets; moving a pinned scanner or action version; measuring job or queue times; or keeping docs/, .claude/rules and AGENTS.md in sync with a CI change. A repository's entry in the DAST target table (.github/actions/dast/targets.sh) belongs to the dast-target-wiring skill.
metadata:
  author: novatalks
  version: '2.0.0'
---

# nova.ci

`novaitdevteam/nova.ci` holds the reusable GitHub Actions workflows every NovaTalks product
repository calls through one thin caller. It is **public**. This file is a router: the
invariants first, then where each area lives. The depth is one hop away in `references/`,
`docs/` and `.claude/rules/`; **code is the authority** — if any of them disagrees with a
workflow, verify against the code and fix the prose.

## Hard invariants

Breaking one is a regression even when the workflow still parses. Each links to the rules
file that holds its reasoning and incident.

- Dispatch logic stays in `ci-build-trigger-switcher.yaml`, build-target interpretation in
  `ci-build-ntk-on-push-tags-build.yaml`; never edit a product caller unless asked.
  [dispatch-build-test](../../../.claude/rules/dispatch-build-test.md)
- **A scanner that could not run is not a clean scan.** `warn-only` governs findings only; a
  broken scanner reds its job; a DAST app that never booted is a loud, green `⚠️ not run`.
  [code-scanning](../../../.claude/rules/code-scanning.md)
- Guards that look deletable and are not — never remove or weaken one to get a run through:
  - the Semgrep canary **and** the `.errors[]` check (one guard, two halves; canary excluded by rule ID)
  - the Gitleaks `git rev-list --count` guard (`--log-opts` exits 0 on an empty range)
  - the ZAP tally anchor `^FAIL-NEW: <n>` + literal tab, ANSI-C quoted, and the `0|1|2` exit case
  - the OSV-Scanner exit-code ladder (`0`/`1`/`128` only; JSON alone proves nothing)
  - the honest states `⏭️ n/a (<reason>)` and `⚠️ not run`, never a `✅`/`🟢` for zero checks
  - the commented legacy branch-push route (`call-external-on-pull-request-merged`) — commented, not deleted
- Gitleaks, Semgrep, ZAP and OSV-Scanner run only through their `.github/actions/*` wrapper;
  `validate.sh` fails a direct call. [code-scanning](../../../.claude/rules/code-scanning.md)
- The check name **`CI Build Trigger Switcher / secret-scan`** is the required-status-check
  string; never rename or nest the job. `scan.sh` fails closed.
  [secret-detection](../../../.claude/rules/secret-detection.md)
- Never `continue-on-error` on `lint-and-unit` or `integration-tests` (a report-upload
  *step* may carry it). Never re-add the draft-PR filter.
  [dispatch-build-test](../../../.claude/rules/dispatch-build-test.md)
- Changing any `scan.sh` or `ci-build-create-runner.sh` adds a scenario to the matching
  `scripts/test-*.sh` in the same change — scenario first.
- Third-party `uses:` pinned by commit SHA with a version comment; nova.ci's own on `@main`;
  every checkout `persist-credentials: false`; every job an explicit minimal `permissions:`
  (PR-controlled code runs with `contents: read`). Never expand `${{ … }}` into `run:` or
  `github-script` — pass through step `env:`; plan commands run as `eval "$PLAN_COMMAND"`;
  sanitise ref-derived values where first computed. `docs/security/workflow-security.md`
- Runner caps move together (small 4 + medium 4 + large 2 = `MAX_TOTAL_RUNNERS` 10, E2E 4);
  the create lock fails **open**; bootstrap stays on `ci-bootstrap`, never `ubuntu-latest`.
  [runners](../../../.claude/rules/runners.md)
- Never print a credential; ask for secret names; if one leaks into the transcript, say so
  first and say rotation is the only remedy. `references/secret-detection.md`
- The invariants outrank any simplification pass: a finding that would remove a guard is
  dropped, and a guard that looks wrong is raised with the user, not edited around.

## Map

| Area | `docs/` page | Code | Rules | Harness | Skill reference |
| --- | --- | --- | --- | --- | --- |
| Routing, PRs, tags | `pipeline/routing.md` | `ci-build-trigger-switcher.yaml` | `dispatch-build-test` | — | `references/dispatch-and-build.md` |
| Build, targets, image tags, notifier | `pipeline/build-pipeline.md`, `pipeline/notifications.md` | `ci-build-ntk-on-push-tags-build.yaml`, `actions/notify`, `actions/action-cond` | `dispatch-build-test`, `runner-environment` | `test-lint-unit-gate.sh` | `references/dispatch-and-build.md` |
| Lint, unit, integration | `testing/tests.md` | build workflow `lint-and-unit`; `ci-build-ntk-on-push-tags-run-test.yaml` | `dispatch-build-test`, `novatalks-core-exceptions` | `test-lint-unit-gate.sh` | `references/tests.md` |
| Runners | `pipeline/runners.md` | `ci-build-create-runner.sh`, `infra/arc/` | `runners` | `test-create-runner.sh` | `references/runners.md` |
| Secrets (Gitleaks) | `security/secret-detection.md` | switcher `secret-scan`, `actions/gitleaks`, `security/gitleaks/` | `secret-detection` | `test-secret-scan.sh` | `references/secret-detection.md` |
| Trivy image scan | `security/container-scanning.md` | build `trivy-scan` | `code-scanning` | — | `references/trivy-image-scan.md` |
| Semgrep, deps (Trivy fs + OSV) | `security/sast-dast.md` | `actions/semgrep`, `actions/deps-scan`; switcher and build jobs | `code-scanning` | `test-sast-scan.sh`, `test-deps-scan.sh` | `references/sast-and-deps-scan.md` |
| ZAP baseline/full | `security/sast-dast.md` | `actions/dast`, `dast/targets.sh`, `actions/dast-target` | `code-scanning`, `novatalks-core-exceptions` | `test-dast-scan.sh`, `test-dast-targets.sh` | `references/dast-baseline.md` |
| ZAP API scan | `security/sast-dast.md` | `actions/dast-api` | `code-scanning` | `test-dast-api-scan.sh` | `references/dast-api-scan.md` |
| Live baseline, pentest | `security/sast-dast.md` | `ci-dast-live-baseline.yaml`, `ci-dast-pentest.yaml` | `code-scanning` | (validate.sh guards) | `references/dast-live-and-pentest.md` |
| E2E (Playwright) | `testing/e2e.md` | `ci-e2e-tests-manual.yaml`, `actions/e2e-stack/` | `e2e` | (validate.sh mask check) | rules file only |
| Pins, permissions, injection | `security/workflow-security.md` | every workflow; `.github/dependabot.yml`, `.github/zizmor.yml` | CLAUDE.md everywhere-rules | zizmor, actionlint in `validate.sh` | `references/scanner-pin-bump.md` |
| Harness itself | `reference/validation.md` | `scripts/validate.sh`, `ci-self-validate.yaml` | — | — | — |
| Docs and diagrams | `README.md` (index) | `docs/**/assets/` | `docs-style` | `validate.sh` docs checks | skill `beautify-github-readme` |

`docs/` paths are under `docs/`, code under `.github/workflows/` or `.github/`, rules under
`.claude/rules/<name>.md`, harnesses under `scripts/`. `docs/reference/reference.md` is the
full inventory.

## Change checklist

Copy and tick:

```markdown
- [ ] Read the rules file and the docs page for the area (Map above) — and the code it describes
- [ ] Touching a `scan.sh` or `ci-build-create-runner.sh`? Write the `scripts/test-*.sh` scenario first and watch it fail
- [ ] Make the smallest edit; reuse what `.github/actions/` already has
- [ ] Docs sync in the same change: the `docs/` page (and its diagram if it now lies), the `.claude/rules/` file if an invariant moved, `AGENTS.md` if the entry point moved, this skill and its `.claude/skills/nova-ci/` mirror (`cp -R .agents/skills/nova-ci .claude/skills/`)
- [ ] `./scripts/validate.sh` until it prints `VALIDATION OK` (actionlint can hang locally on the build workflow; CI runs it)
- [ ] `git diff -- .github/workflows .github/actions security scripts docs README.md AGENTS.md CLAUDE.md .claude/rules .agents/skills .claude/skills`
- [ ] Branch off `main`, PR, wait for `ci-self-validate`, review — never push to `main`
```

## Review checklist

- Does it remove, weaken or bypass any guard in "Hard invariants"? Then it is wrong.
- Does a new value reach `run:` through `env:`, sanitised where first computed?
- Are new jobs' `permissions:` minimal and inside the caller's ceiling?
- Does a new or changed decision branch have a harness scenario?
- Can a "not run" or "n/a" now render as clean or ✅? Can a PR now build, publish or delete a tag?
- Do docs, rules and both skill copies still say what the code does?
- Review with `/code-review` and `ponytail:ponytail-review`; `/security-review` when a
  scanner, secret or token path moved.

## Recipes

| Task | Read |
| --- | --- |
| Wire a new product repository | `references/new-product-repo.md` |
| A build waits for a runner / a create hangs | `references/runner-diagnostics.md` |
| Measure job, step or queue times | `references/ci-timings.md` (`bash .agents/skills/nova-ci/scripts/ci-timings.sh …`) |
| Bump Gitleaks, Semgrep, OSV, ZAP, zizmor or an action pin | `references/scanner-pin-bump.md` |
| Add or fix a repository's DAST arm, or a DAST `not run` | skill `dast-target-wiring` |
| A red test or a failed run | `superpowers:systematic-debugging`; reproduce on local Docker first |
| A new docs page or diagram | skill `beautify-github-readme`, house style in `.claude/rules/docs-style.md`; verify by rendering (`rsvg-convert -w 900` and `-w 360`). Give the diagram a job — the secret-detection one carries the thing readers get wrong: the scan reads the commits a change adds, not the working tree |

## Validation

`./scripts/validate.sh` (or `make validate`) bundles every check — what each covers is in
`docs/reference/validation.md`. The same harness runs in CI (`ci-self-validate.yaml`) on pull
requests and pushes to `main`. If a product repository's caller was touched, confirm the user
asked for it and check that repository separately.
