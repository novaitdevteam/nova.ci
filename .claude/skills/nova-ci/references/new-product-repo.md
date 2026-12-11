# Recipe — wire a new product repository

Start from `docs/getting-started/quick-start.md`, section "A new repository: the nova.ci side
comes first" (worked example: `novatalks.rag`, NC2-3092, nova.ci#98). This file adds only
what that section leaves implicit.

Do not edit the product repository's caller unless the user asked; if they did, it is a
separate PR in that repository, opened after the nova.ci change merges.

## Checklist

- [ ] **Land nova.ci first.** Every switcher job is gated on a repository list, so a caller
      for an unknown repository runs a green bootstrap and skips everything else.
- [ ] **Switcher lists** (`ci-build-trigger-switcher.yaml`): add the repository to the three
      inline scan lists — `secret-scan`, `sast-scan`, `deps-scan`, which stay identical — and
      to the tag build route (`call-external-on-push-tags`) and the PR build route
      (`call-external-on-pull-request-build`). A repository needing test tags also goes on
      `call-external-on-push-tags-run-test` (today `novatalks.core` and `novatalks.rag`).
- [ ] **Lint plan arm** (`Resolve lint plan` in the build workflow): `install_command`,
      `lint_command`, `node_cache`/`cache_dependency_path`. An `npm ci` install **must** set
      `cache_dependency_path` (the lockfile): `scripts/test-lint-unit-gate.sh` fails when an
      `npm ci` plan names no lockfile, because the `node_modules` key would hash nothing.
      No linter at all → an arm with an empty `lint_command` (`⏭️ n/a`), never the generic
      eslint fallback, which reds on a missing config (the `novatalks.flowrunner` lesson).
- [ ] **Unit plan arm** (`Resolve test plan`): the repository's own `package.json` script
      (`npm test` is fine — the rule is that the command lives in the product repository).
      None → no arm, reported `⏭️ n/a`, never a fake `✅`.
- [ ] **Dockerfile** (`Set Dockerfile path and image suffix`): an arm only if the repository
      has no `docker/server.Dockerfile` (flowrunner: root `Dockerfile`; rag: per process).
- [ ] **Run the repository's own lint and test scripts locally first**, from a clean
      `npm ci`, so the first CI run is not the first time they ran.
- [ ] **Runner sizing**: nothing — every repository except core and `novatalks.tests` is
      `small` (`runners.md`).
- [ ] **Counts and lists in docs**: `docs/pipeline/routing.md`, `docs/security/*.md` ("14
      repositories"), `.claude/rules/*.md` (the "fourteen-repository list"), this skill's
      references and their `.claude/skills` mirror. `rg -n 'fourteen|14 (secret|repositories)'`
      finds them.
- [ ] **`scripts/gitleaks-baseline.sh`**: add it to `DEFAULT_REPOS` (the audit and the gate
      must agree on scope), then run the one-time full-history audit for it:
      `./scripts/gitleaks-baseline.sh <repo>`. CI only scans the commits a change adds.
- [ ] **Secrets**: the caller needs `PERSONAL_ACCESS_TOKEN`, `HCLOUD_TOKEN`; the build
      `CR_DH_USERNAME`/`CR_DH_TOKEN`; notifiers `TG_NOTIFICATION_BOT_ID`,
      `TG_NOTIFICATION_BOT_TOKEN`, `GC_NOTIFICATION_WEBHOOK`. Check **names** with
      `gh secret list -R novaitdevteam/<repo>`; a missing one arrives as an empty string.
- [ ] **Private repository?** Its GHCR package is private too, so jobs that pull the image
      need `packages: read` (already on `trivy-scan` and `api-scan` since rag).
- [ ] **DAST**: nothing by default. A repository joins `dast-scan`/`api-scan` only on an
      explicit request, through the `dast-target-wiring` skill.
- [ ] `./scripts/validate.sh`, then a PR. The caller's first PR is the first live run; read
      its `Lint and Unit Tests`, `secret-scan`, `sast-scan` and `deps-scan` checks.
