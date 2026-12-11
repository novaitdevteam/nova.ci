# Secret detection — depth

The skill's reference for the `secret-scan` job and the transcript rules. Rules:
[`.claude/rules/secret-detection.md`](../../../../.claude/rules/secret-detection.md). Human page:
`docs/security/secret-detection.md` (scope, the required-check story, "a finding failed my
check — now what?"). Harness: `scripts/test-secret-scan.sh`.

## Contents

- Where it runs
- Behaviours to preserve
- Repositories covered
- Enforcement and the free plan
- Credentials in the transcript

## Where it runs

Gitleaks runs as a `secret-scan` job — inline in `ci-build-trigger-switcher.yaml` for
product repositories, and in `ci-self-validate.yaml` for nova.ci itself (which has no
caller workflow). Both delegate to `.github/actions/gitleaks`.

## Behaviours to preserve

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

## Repositories covered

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

## Enforcement and the free plan

Enforcement is blocked by the GitHub plan, not by CI. The org is on **free**, where
rulesets are plan-gated for private repositories — verified: the same token gets
`403 Upgrade to GitHub Pro` on private `novatalks.core/rulesets` and `200 []` on public
`nova.ci/rulesets`. Classic branch protection is documented as Pro/Team-only for
private repos too, but that was not verified (needs org admin). What is lost is only
the hard merge block: the scan still runs, still reports red on the pull request, and
still fails on default-branch pushes. The compensating control is `secret-scan-notify`
(above), which is wired. nova.ci, being public, can enforce now.

## Credentials in the transcript

- Never print a credential value. Read the secrets file redacted, or read the one key
  you need (`KEY=$(grep -m1 '^KEY=' .env | cut -d= -f2-)`); do not source an unchecked
  `.env`, whose multi-line values echo through "command not found" errors. Then use the
  variable — never `echo` it, never paste it into a file, commit, issue or wiki page. `scripts/guard-secret-echo.sh` runs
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
