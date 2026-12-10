#!/usr/bin/env bash
#
# Validation harness for the nova.ci repository.
#
# Runs every check the agent/human docs reference, in one place:
#   - YAML parse of all reusable workflows and composite actions
#   - whitespace check (git diff --check)
#   - .agents <-> .claude skill mirror sync
#   - docs assets (every page has a diagram; every referenced asset exists)
#   - ci-build-create-runner.sh scenario self-check (offline, curl stubbed)
#   - secret-scan scan.sh scenario self-check (git fixtures, pinned gitleaks)
#   - SAST scan.sh scenario self-check (docker stubbed)
#   - dependency scan.sh scenario self-check (docker stubbed for OSV-Scanner; Trivy JSON
#     read from a fixture file)
#   - scanner invocation guard (no workflow may run Gitleaks, Semgrep or OSV-Scanner itself)
#   - notifier transport guard (no workflow may call the chat APIs directly)
#   - token permissions: every job explicit; reusable workflows within their caller's ceiling
#   - zizmor template-injection gate (required in CI; uvx fallback locally)
#   - actionlint (enforced; required in CI)
#
# Usage: ./scripts/validate.sh   (works from any cwd; resolves repo root itself)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

fail=0
section() { printf '\n=== %s ===\n' "$1"; }

section "YAML: reusable workflows and composite actions"
ruby -e 'require "yaml"; ARGV.each { |f| YAML.load_file(f); puts "OK #{f}" }' \
  .github/workflows/*.yaml .github/actions/*/action.yml

section "Whitespace (git diff --check)"
if git rev-parse --git-dir >/dev/null 2>&1; then
  if git diff --check; then
    echo "OK: no whitespace errors in the working tree"
  else
    echo "ERROR: whitespace problems reported by git diff --check"
    fail=1
  fi
else
  echo "skip: not a git repository"
fi

section "Skill mirror (.agents vs .claude)"
# Every skill under .agents/skills (the canonical copy) is mirrored byte-for-byte into
# .claude/skills, SKILL.md and every reference file alike. Checked as a directory diff, not
# a single-file diff, so a skill split into SKILL.md + references/*.md (like nova-ci) stays
# covered without a second edit here, and so does the next skill anyone adds under
# .agents/skills. A skill that lives only under .claude/skills (with no .agents counterpart)
# is not a mirrored one and is intentionally not checked here.
mirror_ok=1
for agents_dir in .agents/skills/*/; do
  skill="$(basename "$agents_dir")"
  claude_dir=".claude/skills/$skill"
  if [ ! -d "$claude_dir" ]; then
    echo "ERROR: .agents/skills/$skill has no .claude/skills/$skill counterpart"
    mirror_ok=0
    continue
  fi
  if diff -rq "$agents_dir" "$claude_dir" >/dev/null; then
    echo "OK: .agents/skills/$skill and .claude/skills/$skill are identical"
  else
    echo "ERROR: .agents/skills/$skill and .claude/skills/$skill differ"
    diff -rq "$agents_dir" "$claude_dir" || true
    mirror_ok=0
  fi
done
if [ "$mirror_ok" -ne 1 ]; then
  echo "       keep every canonical .agents/skills copy and its .claude/skills mirror in sync"
  fail=1
fi

section "Documentation assets"
# Three rules that started as prose in CLAUDE.md. Prose is exactly what got skipped when
# docs/security/secret-detection.md was added without a diagram, so they are checks now.
#
# In Ruby, not Bash: the natural shell form needs a `case` inside a `$( ... )`, and bash
# 3.2 - which macOS still ships - mis-parses the pattern's `)` as closing the
# substitution. Ruby is already required above for the YAML parse.
if ruby -e '
  fail_count = 0

  # 1. every page under docs/ opens with a diagram from the assets/ folder of its section
  Dir.glob("docs/**/*.md").sort.each do |page|
    next if File.basename(page) == "README.md"
    next if page.include?("docs/superpowers/")   # specs and plans are records, not pages
    # src="assets/..." exactly: the folder next to the page, not a URL or another section
    next if File.read(page) =~ %r{(?<![-\w])src="assets/[\w.-]+\.(svg|gif|png|webp)"}
    puts "       #{page}"
    fail_count += 1
  end
  abort "ERROR: these pages do not open with a diagram from their own assets/ folder (.claude/rules/docs-style.md)" if fail_count > 0
  puts "OK: every docs page embeds a diagram"

  # 2. every local link and asset resolves - a moved page or renamed file is an invisible diff.
  # Markdown links and href as well as src: moving the pages into sections broke four hrefs
  # while this check, reading src alone, still passed. Fenced code is skipped (examples, not
  # links), and so are the dated records under docs/superpowers/, which describe the tree as
  # it was when they were written.
  pages = Dir.glob("docs/**/*.md").reject { |md| md.include?("docs/superpowers/") }
  (pages + Dir.glob("*.md") + Dir.glob(".claude/rules/*.md")).sort.each do |md|
    text = File.read(md).gsub(/^ *```.*?^ *```/m, "")
    # The lookbehind is load-bearing: an unanchored src=" also matches the tail of any
    # identifier ending in "src", so a shell variable like zap_conf_src="..." was read
    # as an HTML attribute and failed the whole run.
    refs = text.scan(/(?<![-\w])(?:src|href)="([^"]+)"/).flatten +
           text.scan(/\]\(([^)\s]+)(?:\s+"[^"]*")?\)/).flatten
    refs.each do |ref|
      next if ref =~ %r{\A(https?:|mailto:|#)}
      target = File.expand_path(ref.sub(/#.*/, ""), File.dirname(md))
      next if File.exist?(target)
      puts "       #{md} -> #{ref}"
      fail_count += 1
    end
  end
  abort "ERROR: these links or asset references do not resolve" if fail_count > 0
  puts "OK: every local link and asset resolves"

  # 3. below 18 SVG units a label is unreadable at GitHub content width
  Dir.glob("docs/**/assets/*.svg").sort.each do |svg|
    small = File.read(svg).scan(/font-size="(\d+)"/).flatten.map(&:to_i).select { |n| n < 18 }
    next if small.empty?
    puts "       #{svg} uses font-size #{small.uniq.sort.join(", ")}"
    fail_count += 1
  end
  abort "ERROR: these assets use font-size below 18 - unreadable at 900px" if fail_count > 0
  puts "OK: no asset drops below font-size 18"

  # 4. a path-scoped rule loads only when Claude Code reads a file its paths match, so a glob
  # that matches nothing - a renamed workflow, a typo - silently unloads the invariants it holds.
  Dir.glob(".claude/rules/*.md").sort.each do |rule|
    fm = File.read(rule)[/\A---\n(.*?)\n---\n/m, 1]
    globs = fm.to_s.scan(/^\s*-\s*[\x22\x27]?([^\x22\x27\n]+?)[\x22\x27]?\s*$/).flatten
    if globs.empty?
      puts "       #{rule} has no paths: frontmatter"
      fail_count += 1
    end
    # Each brace alternative on its own: Dir.glob on "{a,typo}" passes when a alone matches.
    expand = ->(g) { m = g.match(/\{([^{}]*)\}/); m ? m[1].split(",").flat_map { |alt| expand.(m.pre_match + alt + m.post_match) } : [g] }
    globs.flat_map(&expand).each do |g|
      next unless Dir.glob(g).empty?
      puts "       #{rule} -> #{g} matches no file"
      fail_count += 1
    end
  end
  abort "ERROR: these .claude/rules paths would never load their rules" if fail_count > 0
  puts "OK: every .claude/rules glob matches a file"
'; then
  :
else
  fail=1
fi

section "Runner script self-check"
# ci-build-create-runner.sh decides whether CI provisions a VM, so its branches get a
# real regression net: the harness stubs curl and asserts the emitted $GITHUB_OUTPUT.
if command -v jq >/dev/null 2>&1; then
  if out="$(./scripts/test-create-runner.sh 2>&1)"; then
    echo "OK: all ci-build-create-runner.sh scenarios passed"
  else
    printf '%s\n' "$out"
    echo "ERROR: ci-build-create-runner.sh self-check failed"
    fail=1
  fi
else
  echo "skip: jq not installed"
fi

section "Secret scan self-check"
# scan.sh decides whether a pull request may merge, so its branches get the same
# treatment as the runner script: real git fixtures, the pinned gitleaks binary, and
# an assertion per decision branch (including that findings stay redacted).
# Exit 99 means the harness could not get a gitleaks binary. Reporting that as OK is
# the same silent-pass bug scan.sh guards against, so keep the three cases apart.
set +e
out="$(./scripts/test-secret-scan.sh 2>&1)"
scan_rc=$?
set -e
case "$scan_rc" in
  0)
    printf '%s\n' "$out" | tail -1
    echo "OK: all scan.sh scenarios passed"
    ;;
  99)
    printf '%s\n' "$out" | grep '^skip:' | sed 's/^/       /'
    echo "skip: scan.sh scenarios not run (CI always runs them on linux/x86_64)"
    ;;
  *)
    printf '%s\n' "$out"
    echo "ERROR: scan.sh self-check failed"
    fail=1
    ;;
esac

section "Secret-echo guard self-check"
# guard-secret-echo.sh runs as a PreToolUse hook and can refuse an agent's command, so a
# false positive is not the safe side of the trade — it teaches people to bypass the
# check. Both directions are asserted: the dumps it must block, and the redacted reads,
# `open(` calls and unrelated `tail -1`s it must not.
if out="$(./scripts/guard-secret-echo.sh --self-test 2>&1)"; then
  printf '%s\n' "$out" | tail -1
  echo "OK: all secret-echo guard scenarios passed"
else
  printf '%s\n' "$out"
  echo "ERROR: guard-secret-echo.sh self-check failed"
  fail=1
fi

section "SAST scan self-check"
# Semgrep's scan.sh decides whether a build reports findings, a clean scan or a broken
# scanner, and conflating the last two is the failure this guard exists to prevent.
# The harness stubs docker, so it needs no image and no network.
if command -v jq >/dev/null 2>&1; then
  if out="$(./scripts/test-sast-scan.sh 2>&1)"; then
    printf '%s\n' "$out" | tail -1
    echo "OK: all semgrep scan.sh scenarios passed"
  else
    printf '%s\n' "$out"
    echo "ERROR: semgrep scan.sh self-check failed"
    fail=1
  fi
else
  echo "skip: jq not installed"
fi

section "Dependency scan self-check"
# deps-scan's scan.sh decides whether a build reports declared-dependency findings, a
# clean scan, "no manifests found", or a broken scanner — and the four have to stay
# distinct the same way Semgrep's do. The harness stubs docker (OSV-Scanner only; Trivy
# is read from a plain JSON file, never invoked here) so it needs no image and no network.
if command -v jq >/dev/null 2>&1; then
  if out="$(./scripts/test-deps-scan.sh 2>&1)"; then
    printf '%s\n' "$out" | tail -1
    echo "OK: all deps-scan scan.sh scenarios passed"
  else
    printf '%s\n' "$out"
    echo "ERROR: deps-scan scan.sh self-check failed"
    fail=1
  fi
else
  echo "skip: jq not installed"
fi

section "DAST target table self-check"
# targets.sh is the one per-repository table sourced by dast-scan, api-scan and (later)
# the live-baseline dispatch. A wrong value is not a crash: it is a scan of the wrong
# port that finds nothing and reports it clean, so every arm's shape is asserted here
# and the default arm is asserted to fail rather than guess.
if out="$(./scripts/test-dast-targets.sh 2>&1)"; then
  printf '%s\n' "$out" | tail -1
  echo "OK: all DAST target table scenarios passed"
else
  printf '%s\n' "$out"
  echo "ERROR: DAST target table self-check failed"
  fail=1
fi

section "Lint and unit gate self-check"
# lint and unit tests share one job but must keep separate statuses: a red half must not
# red the other's line, a failed plan must not read as n/a, and the unit steps must run
# after a lint failure. The harness runs the workflow's own end-step script.
if out="$(./scripts/test-lint-unit-gate.sh 2>&1)"; then
  printf '%s\n' "$out" | tail -1
  echo "OK: all lint-and-unit gate checks passed"
else
  printf '%s\n' "$out"
  echo "ERROR: lint-and-unit gate self-check failed"
  fail=1
fi

section "DAST scan self-check"
# The four DAST outcomes must stay distinct: a build that could not boot its own image
# is not a clean scan. The harness stubs docker and curl, so no image is pulled. Unlike
# the SAST self-check above, nothing here parses JSON, so there is no jq dependency to
# gate on — gating it anyway would silently skip a check that has no reason to skip.
if out="$(./scripts/test-dast-scan.sh 2>&1)"; then
  printf '%s\n' "$out" | tail -1
  echo "OK: all dast scan.sh scenarios passed"
else
  printf '%s\n' "$out"
  echo "ERROR: dast scan.sh self-check failed"
  fail=1
fi

section "DAST API scan self-check"
# The authenticated api-scan action shares the four-outcome contract with the baseline
# but adds one precondition class of its own — boot, migrate, seed, log in, fetch the
# spec — each its own loud skip. docker and curl are stubbed, same as the baseline
# check above; no image, no network, no real ZAP.
if out="$(./scripts/test-dast-api-scan.sh 2>&1)"; then
  printf '%s\n' "$out" | tail -1
  echo "OK: all dast-api scan.sh scenarios passed"
else
  printf '%s\n' "$out"
  echo "ERROR: dast-api scan.sh self-check failed"
  fail=1
fi

section "Scanner invocation"
# The install-and-scan logic lives in .github/actions/gitleaks only. A workflow that
# calls the binary or the upstream action itself is the copy-paste that action exists
# to prevent, and would bypass the central config and the redaction flag.
# Two shapes count as invoking it: running the binary (a gitleaks subcommand in a run
# block) or using some other gitleaks action. Referencing the step - `id: gitleaks`,
# `steps.gitleaks.outputs.*` - is not an invocation, so match the invocation shapes
# rather than the bare word. Both greps use -E: the allowlist needs an alternation that
# ends in `$`, and that combination did not behave the same under BRE here.
offenders="$(grep -nE 'gitleaks +(git|dir|detect|protect|stdin)\b|uses:.*gitleaks' .github/workflows/*.yaml \
  | grep -vE 'uses:.*/\.github/actions/gitleaks(@|$)' \
  | grep -v ':[0-9]*: *#' || true)"
if [ -z "$offenders" ]; then
  echo "OK: every workflow scans through .github/actions/gitleaks"
else
  printf '%s\n' "$offenders" | sed 's/^/       /'
  echo "ERROR: these lines invoke Gitleaks directly; use .github/actions/gitleaks"
  fail=1
fi

# Same argument as Gitleaks: the pin, the canary guard and the harness all live in
# .github/actions/semgrep, and an inline `docker run semgrep` bypasses all three at once.
# `ci` is as real a subcommand as `scan` for gating purposes, so both are covered.
# The docker-image pattern names the actual images rather than the bare word
# "semgrep", so the sanctioned `uses: .../.github/actions/semgrep@main` line, which
# also contains that word, does not trip it.
# Residual gap (shared with the Gitleaks guard above, not fixed here): this is a
# per-line grep, so a `docker run` invocation split across a line-broken YAML block
# scalar is not caught. It stops careless copy-paste, not a determined bypass.
semgrep_offenders="$(grep -nE 'semgrep +(scan|ci)\b|uses:.*semgrep|docker +run.*(semgrep/semgrep|returntocorp/semgrep)' .github/workflows/*.yaml \
  | grep -vE 'uses:.*/\.github/actions/semgrep(@|$)' \
  | grep -v ':[0-9]*: *#' || true)"
if [ -z "$semgrep_offenders" ]; then
  echo "OK: every workflow scans through .github/actions/semgrep"
else
  printf '%s\n' "$semgrep_offenders" | sed 's/^/       /'
  echo "ERROR: these lines invoke Semgrep directly; use .github/actions/semgrep"
  fail=1
fi

# Same argument again: the pin and the harness live in .github/actions/dast (baseline)
# and .github/actions/dast-api (authenticated), and a workflow that shells out to
# zap-baseline.py, zap-full-scan.py or zap-api-scan.py directly, or uses a third-party
# zaproxy action, bypasses the digest pin and the not-run/error distinction. Narrower
# than the Semgrep guard above on purpose-not-yet-done: it does NOT match a bare
# `docker run ghcr.io/zaproxy/zaproxy`, because ZAP is normally driven through one of the
# three scripts above. Say so rather than claim coverage this pattern does not have - a
# guard described as stronger than it is, is worse than an honestly narrow one.
#
# Two deliberate exemptions from the blanket check below, same shape of carve-out as
# ci-self-validate.yaml gets elsewhere in this file. Both are meta/ops workflows, not a
# product build, and both still pin the same digest and call the shared zap_tally_parse
# from dast/dast-common.sh, so the drift-dangerous parsing logic is not copied:
#
#   - ci-dast-live-baseline.yaml: a workflow_dispatch one-off that points the pinned ZAP
#     image at a single allowlisted live URL, not at a product image, so neither
#     .github/actions/dast (boots an image) nor .github/actions/dast-api (boots + logs
#     in) applies. It has only the one path, so a plain file exclusion is the whole
#     story — nothing else in it could ever call ZAP directly.
#   - ci-dast-pentest.yaml has two paths, and only one of them — `target: live` — may
#     call ZAP directly; `target: ephemeral` must keep routing through dast/dast-api.
#     A file-path exclusion cannot express "this file except these lines", so instead
#     of exempting it from the blanket check, it is exempted and separately
#     count-checked below: exactly one direct-invocation line is allowed, the live
#     path's zap-full-scan.py call. A second line is a direct call that landed
#     somewhere it should not have — most likely the ephemeral path regressing — and
#     fails the build.
#
# Do not widen either exemption to a third file.
zap_offenders="$(grep -nE 'zap-baseline\.py|zap-full-scan\.py|zap-api-scan\.py|uses:.*zaproxy' .github/workflows/*.yaml \
  | grep -vE '^\.github/workflows/ci-dast-live-baseline\.yaml:|^\.github/workflows/ci-dast-pentest\.yaml:' \
  | grep -v ':[0-9]*: *#' || true)"
if [ -z "$zap_offenders" ]; then
  echo "OK: no workflow runs ZAP directly"
else
  printf '%s\n' "$zap_offenders" | sed 's/^/       /'
  echo "ERROR: these lines invoke ZAP directly; use .github/actions/dast or .github/actions/dast-api"
  fail=1
fi

# The count assertion ci-dast-pentest.yaml's exemption above depends on: exactly one
# direct ZAP invocation line, the target: live path's zap-full-scan.py call. This is
# what keeps the ephemeral path honestly covered despite the file-level exemption two
# blocks up — it does not (and cannot, from a line count alone) confirm that the one
# line is in the live path specifically, only that a second one has not appeared
# somewhere it should not have.
#
# Deliberately narrower than the blanket pattern above: anchored on the script name as
# the line's first token (`^[[:space:]]*zap-*\.py\b`), not a bare substring match. A
# substring match also catches this same file's own `scanner_error "zap-full-scan.py
# exited ${zap_rc}"` — text naming the script in an error message, not a second
# invocation — and would make the count permanently 2, which is not the constraint
# being asserted. The real invocation is a continuation line of the `docker run ... \`
# command above it and so starts with the script name; the error-message mention never
# does. `[[:space:]]`, not `\s`, for the same GNU-vs-BSD reason the tally-line anchor in
# dast-common.sh is ANSI-C quoted — GNU grep's `\s` is a non-portable extension, and
# this file is meant to run identically on a contributor's Mac and on the Linux runner.
# -H forces the file:line: prefix grep otherwise omits on a single-file match — without
# it the comment-exclusion pattern below (built for the "path:line:content" shape the
# multi-file glob above produces) silently matches nothing, and every mention of
# zap-full-scan.py in a comment counts as an offending line too.
pentest_zap_lines="$(grep -HnE '^[[:space:]]*zap-(baseline|full-scan|api-scan)\.py\b|uses:.*zaproxy' .github/workflows/ci-dast-pentest.yaml \
  | grep -v ':[0-9]*: *#' || true)"
pentest_zap_count=0
[ -n "$pentest_zap_lines" ] && pentest_zap_count="$(printf '%s\n' "$pentest_zap_lines" | wc -l | tr -d ' ')"
if [ "$pentest_zap_count" -eq 1 ]; then
  echo "OK: ci-dast-pentest.yaml invokes ZAP directly exactly once (the target: live path)"
else
  printf '%s\n' "$pentest_zap_lines" | sed 's/^/       /'
  echo "ERROR: ci-dast-pentest.yaml has ${pentest_zap_count} direct ZAP invocation line(s), expected exactly 1 (the target: live path's zap-full-scan.py call) — a direct call reached somewhere it should not have, most likely the target: ephemeral path"
  fail=1
fi

# The live path is a browser full scan and nothing else: no image to boot means no spec
# to drive zap-api-scan.py from and no token to inject. Without this rejection,
# `surface: api` ran the same anonymous zap-full-scan.py against the host root while the
# report banner, the job summary and the notification all said `api` — a mislabelled
# artifact, which is worse than a missing one. Asserted here rather than left to review
# because the label and the scan live in different steps of the file.
if grep -q 'target=live supports surface=browser only' .github/workflows/ci-dast-pentest.yaml; then
  echo "OK: ci-dast-pentest.yaml's live path rejects surface: api"
else
  echo "ERROR: ci-dast-pentest.yaml no longer rejects surface: api on the live path — a browser crawl would be reported as an API scan"
  fail=1
fi

# Same argument again for OSV-Scanner: the pinned digest and the exit-code guard (the
# silent-zero trap documented at the top of deps-scan/scan.sh) live in
# .github/actions/deps-scan only, and a workflow that runs `osv-scanner scan` or
# `docker run ghcr.io/google/osv-scanner` itself bypasses both. Trivy has no equivalent
# guard here on purpose — it is called directly in every Trivy job in this repository,
# deps-scan included, and there never was a "wrap it in an action" rule for it.
osv_offenders="$(grep -nE 'osv-scanner +scan\b|docker +run.*google/osv-scanner' .github/workflows/*.yaml \
  | grep -vE 'uses:.*/\.github/actions/deps-scan(@|$)' \
  | grep -v ':[0-9]*: *#' || true)"
if [ -z "$osv_offenders" ]; then
  echo "OK: every workflow scans through .github/actions/deps-scan"
else
  printf '%s\n' "$osv_offenders" | sed 's/^/       /'
  echo "ERROR: these lines invoke OSV-Scanner directly; use .github/actions/deps-scan"
  fail=1
fi

section "GITHUB_WORKSPACE self-reference"
# The class of bug behind nova.botflow run 33955935398: a `run:` step doing
# . "${GITHUB_WORKSPACE}/.github/actions/dast/targets.sh" assumes GITHUB_WORKSPACE holds
# nova.ci's own checkout. In a workflow_call-triggered (reusable) workflow it never does —
# it holds whichever repository called it (nova.botflow, novatalks.core, ...), and a
# nova.ci-only path has never existed there. Two reviews missed this because both asked
# whether a Checkout step preceded the step in question, which it did; neither asked which
# repository that checkout contained.
#
# Composite actions don't have this problem: `uses:` checks out the WHOLE calling
# repository next to itself, so github.action_path always points at nova.ci regardless of
# whose checkout GITHUB_WORKSPACE is — see .github/actions/dast-target and
# .github/actions/gitleaks for the pattern this guard pushes every callable workflow
# toward.
#
# Scoped to workflow_call-triggered files only: the workflow_dispatch-only ops workflows
# (ci-dast-pentest.yaml, ci-dast-live-baseline.yaml) and ci-self-validate.yaml run directly
# in nova.ci, so their own GITHUB_WORKSPACE genuinely is nova.ci's checkout and sourcing a
# nova.ci path from it there is correct, not an instance of this bug. Case-insensitive: the
# same mistake can appear as the bash env var (${GITHUB_WORKSPACE}) or the workflow
# expression context (${{ github.workspace }}).
workspace_offenders=""
for f in .github/workflows/*.yaml; do
  grep -q 'workflow_call:' "$f" || continue
  hits="$(grep -inE 'github[._]workspace.*\.github/' "$f" | grep -v ':[0-9]*: *#' || true)"
  if [ -n "$hits" ]; then
    workspace_offenders="${workspace_offenders}$(printf '%s\n' "$hits" | sed "s#^#$f:#")
"
  fi
done
if [ -z "$workspace_offenders" ]; then
  echo "OK: no callable workflow sources a nova.ci path via GITHUB_WORKSPACE"
else
  printf '%s' "$workspace_offenders" | sed 's/^/       /'
  echo "ERROR: these callable-workflow lines source a nova.ci-only path via GITHUB_WORKSPACE, which holds the CALLER's checkout, not nova.ci's — route through a composite action (github.action_path) instead, like .github/actions/dast-target"
  fail=1
fi

section "Notifier transport"
# The Telegram and Google Chat transport lives in .github/actions/notify only. A
# workflow that reaches either API itself is the copy-paste that action replaced.
# Passing the webhook to the action (gchat_webhook:) is the supported form; commented
# out code is not a live call.
offenders="$(grep -n 'api\.telegram\.org\|chat\.googleapis\.com\|telegram-action\|GC_NOTIFICATION_WEBHOOK' .github/workflows/*.yaml \
  | grep -v 'gchat_webhook:' \
  | grep -v ':[0-9]*: *#' || true)"
if [ -z "$offenders" ]; then
  echo "OK: no workflow reaches the chat APIs directly"
else
  printf '%s\n' "$offenders" | sed 's/^/       /'
  echo "ERROR: these lines reach Telegram or Google Chat directly; use .github/actions/notify"
  fail=1
fi

section "Self-reference pins"
# Every uses: that points back into nova.ci must pin @main. A branch ref here is a
# TEMPORARY testing state: it lets a product repo's test branch exercise unmerged CI,
# and it must never reach main, where it would make the pipeline reference a branch
# that no longer exists — or, worse, one that still does and has since moved.
#
# This check failing is not a bug. While a test ref is in place validate.sh is red on
# purpose, and that red is what makes the temporary state impossible to merge by
# accident. Restore the refs to @main and it goes green.
#
# Commented lines are skipped: the legacy branch-push route is kept commented, not
# deleted, and its ref is inert.
selfrefs="$(grep -nE 'uses: *novaitdevteam/nova\.ci/[^@]+@' .github/workflows/*.yaml \
  | grep -vE '@main([[:space:]]|$)' \
  | grep -v ':[0-9]*: *#' || true)"
if [ -z "$selfrefs" ]; then
  echo "OK: every nova.ci self-reference pins @main"
else
  printf '%s\n' "$selfrefs" | sed 's/^/       /'
  echo "ERROR: these lines pin a non-main nova.ci ref."
  echo "       If this is a deliberate test state, restore them to @main before merging."
  fail=1
fi

section "E2E stack masks"
# stack.sh also runs on a laptop through local.sh, where a bare ::add-mask:: line is not a mask:
# it is the token, printed. It leaked the lab BotFlow's admin session that way on 2026-09-23.
# Every mask goes through stack.sh's mask(), which only prints under GitHub Actions.
bare_masks="$(grep -n '::add-mask::' .github/actions/e2e-stack/*.sh | grep -v 'mask() {' || true)"
if [ -z "$bare_masks" ]; then
  echo "OK: every e2e-stack token is masked through mask()"
else
  printf '%s\n' "$bare_masks" | sed 's/^/       /'
  echo "ERROR: bare ::add-mask:: in e2e-stack; use mask \"\$value\" instead."
  fail=1
fi

section "Token permissions"
# Two rules, both static so they cannot wait for a real run to fail:
#   1. every job states its GITHUB_TOKEN permissions (job- or workflow-level). zizmor's
#      excessive-permissions does not look inside workflow_call-only files, so without
#      this a job in a reusable workflow silently inherits its caller's whole ceiling;
#   2. a job that calls one of our reusable workflows is that workflow's ceiling: no job
#      in it may ask for more. GitHub rejects the whole run before it starts otherwise.
if ruby -ryaml -e '
  level = { nil => 0, "none" => 0, "read" => 1, "write" => 2 }
  norm = ->(p) { p == "write-all" ? Hash.new("write") : p == "read-all" ? Hash.new("read") : (p || {}) }
  wf = Dir.glob(".github/workflows/*.yaml").to_h { |f| [File.basename(f), YAML.safe_load(File.read(f), aliases: true)] }
  bad = []
  wf.each do |name, y|
    (y["jobs"] || {}).each do |jn, j|
      bad << "#{name}: job #{jn} has no permissions: block" unless j.key?("permissions") || y.key?("permissions")
      next unless (m = j["uses"].to_s.match(%r{\A(?:\./\.github/workflows/|novaitdevteam/nova\.ci/\.github/workflows/)([^@]+)}))
      called = wf[m[1]] or next
      ceiling = norm.(j["permissions"] || y["permissions"])
      (called["jobs"] || {}).each do |cjn, cj|
        norm.(cj["permissions"] || called["permissions"]).each do |scope, want|
          next if level[want] <= level[ceiling[scope]]
          bad << "#{name}: #{jn} allows #{scope}: #{ceiling[scope] || "none"}, but #{m[1]} job #{cjn} asks for #{want}"
        end
      end
    end
  end
  bad.each { |b| puts "       #{b}" }
  exit(bad.empty? ? 0 : 1)
'; then
  echo "OK: every job states its token permissions, and no reusable workflow asks for more than its caller allows"
else
  echo "ERROR: token permissions above would not load or would inherit a whole ceiling"
  fail=1
fi

section "zizmor"
# Security lint for workflows and actions. Before actionlint on purpose: actionlint can
# park locally on the build workflow, and this is the gate that must not be skipped.
#
# Four audits are held at zero and fail the run on any finding, with file:line and the fix:
#   - template-injection: a ${{ }} expression expanded into run: or a github-script is
#     code written by whoever controls the value. Pass it through step env: and use $VAR
#     (process.env.X in JS). A value laundered through GITHUB_ENV is as dangerous as the
#     original, so ref-derived names are sanitized where they are first computed;
#   - unpinned-uses: third-party actions by commit SHA (.github/zizmor.yml keeps nova.ci's
#     own @main references allowed; .github/dependabot.yml moves the pins);
#   - excessive-permissions: every job states the token permissions it uses;
#   - artipacked: every checkout drops its token (persist-credentials: false).
# All four reached zero on 2026-09-29. Everything else (secrets: inherit, which the
# switcher uses by design, and a few informational audits) is reported only.
# The version CI pins: audits and severities move between releases, and the zero gates
# below depend on which findings it reports, so any other version could red an untouched
# tree or pass a bad one.
z_ver="$(sed -n 's/^ *ZIZMOR_VERSION: *"\(.*\)"$/\1/p' .github/workflows/ci-self-validate.yaml)"
zizmor_cmd=()
if command -v zizmor >/dev/null 2>&1 && [[ "$(zizmor --version 2>/dev/null)" == "zizmor ${z_ver}" ]]; then
  zizmor_cmd=(zizmor)
elif command -v uvx >/dev/null 2>&1 && [[ -n "$z_ver" ]]; then
  zizmor_cmd=(uvx "zizmor@${z_ver}")
fi
if [[ ${#zizmor_cmd[@]} -gt 0 ]]; then
  z_err="$(mktemp)"
  z_out="$("${zizmor_cmd[@]}" --offline --strict-collection --format json .github 2>"$z_err" || true)"
  z_rc=0
  ruby -rjson -e '
      begin
      findings = JSON.parse(STDIN.read)
      loc = ->(f) { l = f["locations"].find { |x| x.dig("symbolic", "kind") == "Primary" } || f["locations"][0]
                    k = l.dig("symbolic", "key", "Local") || {}
                    "#{k["verbatim_path"] || k["given_path"]}:#{l.dig("concrete", "location", "start_point", "row").to_i + 1}" }
      hard = []
      zero = {
        "template-injection"    => "pass the value through step env: and use $VAR (process.env.X in JS), not ${{ }} inline",
        "unpinned-uses"         => "pin by commit SHA with the version as a comment (Dependabot keeps it current)",
        "excessive-permissions" => "give the job an explicit permissions: block with only what it uses",
        "artipacked"            => "add persist-credentials: false to the checkout",
      }
      zero.each do |ident, fix|
        findings.select { |f| f["ident"] == ident }.each do |f|
          puts "       #{loc.(f)}  #{ident}: #{fix}"
          hard << f
        end
      end
      counts = findings.group_by { |f| f["ident"] }.map { |k, v| "#{v.size} #{k}" }.sort_by(&:to_i).reverse
      puts "WARN: zizmor backlog, advisory: #{counts.join(", ")}" unless counts.empty?
      exit(hard.empty? ? 0 : 1)
      rescue StandardError => e
        warn "#{e.class}: #{e.message}"
        exit 2
      end
    ' <<<"$z_out" || z_rc=$?
  if [[ "$z_rc" -eq 2 ]]; then
    # no report: zizmor itself failed (a file it could not parse, a bad flag, uvx offline)
    if [[ "${CI:-}" == "true" ]]; then
      echo "ERROR: zizmor produced no report:"
      fail=1
    else
      echo "WARN: zizmor produced no report — CI will still run the gate:"
    fi
    { grep -v ' INFO ' "$z_err" || true; } | sed 's/^/       /'
  elif [[ "$z_rc" -ne 0 ]]; then
    echo "ERROR: zizmor gate failed (findings above)"
    fail=1
  else
    echo "OK: no template injection, unpinned use, default-permission job or persisted checkout credential"
  fi
  rm -f "$z_err"
elif [[ "${CI:-}" == "true" ]]; then
  echo "ERROR: zizmor not installed in CI — the template-injection gate would never run"
  fail=1
else
  echo "skip: neither zizmor nor uvx installed (brew install uv, or install zizmor)"
fi

section "actionlint"
# Enforced since 2026-09-29, when the backlog went to zero: 185 findings, which grew to
# 256 once removing template expressions let shellcheck see the unquoted variables they
# had hidden — 232 shellcheck (quoting, backticks) and 24 expression errors such as an
# undeclared inputs.environment. In CI a missing actionlint fails, for the same reason as zizmor: a gate that never
# runs passes. It has been seen to park locally on the build workflow; CI does not.
if command -v actionlint >/dev/null 2>&1; then
  if out="$(actionlint 2>&1)"; then
    echo "OK: actionlint passed"
  else
    printf '%s\n' "$out"
    echo "ERROR: actionlint reported problems"
    fail=1
  fi
elif [[ "${CI:-}" == "true" ]]; then
  echo "ERROR: actionlint not installed in CI"
  fail=1
else
  echo "skip: actionlint not installed (https://github.com/rhysd/actionlint)"
fi

echo
if [[ "$fail" -ne 0 ]]; then
  echo "VALIDATION FAILED"
  exit 1
fi
echo "VALIDATION OK"
