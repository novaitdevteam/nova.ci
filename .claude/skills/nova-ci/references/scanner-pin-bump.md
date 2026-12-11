# Recipe — move a scanner or tool pin

Two kinds of pin, two paths. Rules: `.claude/rules/code-scanning.md`,
`secret-detection.md`; human page: `docs/security/workflow-security.md#pins-and-dependabot`.

## `uses:` pins — Dependabot

Every third-party `uses:` is pinned by commit SHA with the version as a comment
(`@<sha> # v6.1.0`). `.github/dependabot.yml` moves them weekly, with a 7-day cooldown,
minor+patch grouped, a major in its own PR, and `aquasecurity/*` (trivy-action, 0.x: a minor
moves the Trivy binary, its DB and cache behaviour) always in its own PR. `gradle/actions`
stops at v5 by decision (licence). A hand bump keeps the same shape: full SHA plus the version
comment, and every occurrence moved together (`rg -n 'trivy-action@'`). nova.ci's own actions
stay on `@main`. Merging a major that needs a newer runner is safe here only because every
runner is on 2.337.0 or newer.

## Image and binary pins — by hand

Each lives in one place; a pin is a tag **and** a digest (or a version **and** a SHA-256),
never `latest`.

| Tool | Where | How to bump | Before merging |
| --- | --- | --- | --- |
| Gitleaks | `.github/actions/gitleaks/action.yml` `GITLEAKS_VERSION` + `GITLEAKS_SHA256` | the `linux_x64` line of `gitleaks_<ver>_checksums.txt` from the release | `scripts/test-secret-scan.sh` reads the pin out of `action.yml` and downloads it, so the harness tests the new version |
| Semgrep | `.github/actions/semgrep/action.yml` `SEMGREP_IMAGE` | bump the tag, `docker buildx imagetools inspect semgrep/semgrep:<tag>`, take the **manifest-list** digest | the three live checks in that file's comment: JSON shape (`.results[].extra.severity`, `.check_id`, `.paths.scanned`, `.errors[]`), same rule IDs and severities on a fixture, and a bogus `--config` still landing in `.errors[]` — the harness stubs `docker` and proves none of them |
| OSV-Scanner | `.github/actions/deps-scan/action.yml` `OSV_IMAGE` | same `imagetools inspect` on `ghcr.io/google/osv-scanner:<tag>` | re-read the exit codes in `cmd/osv-scanner/internal/cmd/run.go` at the new tag: the `0`/`1`/`128` ladder was verified against `v2.5.1` source, and a changed code would turn an API failure into a clean scan |
| ZAP | `ZAP_IMAGE` in `dast/action.yml`, `dast-api/action.yml`, `ci-dast-live-baseline.yaml`, `ci-dast-pentest.yaml` — all four together | `docker buildx imagetools inspect ghcr.io/zaproxy/zaproxy:stable --format '{{.Manifest.Digest}}'` | the tally line (`FAIL-NEW: n<TAB>FAIL-INPROG: …`) and the `0\|1\|2` exit ladder are what `dast-common.sh` parses; confirm both still hold in the new image's `zap-baseline.py` / `zap-full-scan.py` |
| zizmor, actionlint | `.github/workflows/ci-self-validate.yaml` `*_VERSION` + `*_SHA256` | release checksum for the linux asset | `validate.sh` reads `ZIZMOR_VERSION` from there for its local fallback; a new zizmor may add findings — the four audits held at zero must stay zero |

## Always

- One scanner per PR, so a changed count can be blamed on the scanner or on the code.
- `./scripts/validate.sh` (pin checks, harnesses, zizmor's `unpinned-uses`), then the PR.
- After merge, look at the next real run of the scanner (a trunk build, or the switcher's PR
  jobs) and compare its counts with the run before — the harnesses never pull an image.
