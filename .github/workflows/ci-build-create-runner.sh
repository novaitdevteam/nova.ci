#!/usr/bin/env bash
# Fail loudly instead of silently mis-deciding: an unhandled API or parse error must
# fail the step, not fall through to a create/wait decision made on empty counts.
set -euo pipefail

REPO="${GITHUB_REPOSITORY##*/}"

# Only real tag pushes carry sizing intent. For branch and PR events GITHUB_REF is
# refs/heads/<branch> or refs/pull/<n>/merge, and a branch name that happens to contain
# "test" (e.g. NC2-123-fix-test-timeout) must not provision a large VM for a plain
# build. An empty TAG falls through the sizing matrix to "small".
if [[ "$GITHUB_REF" == refs/tags/* ]]; then
    TAG="${GITHUB_REF#refs/tags/}"
else
    TAG=""
fi

# Global cap on concurrently existing dev-00-gh-runner-* Hetzner servers, across all
# sizes. Defaults to 10 — the sum of the per-size caps below (4 small + 4 medium +
# 2 large). Env-overridable by callers.
MAX_TOTAL_RUNNERS="${MAX_TOTAL_RUNNERS:-10}"
# What the Hetzner project may hold: every server counts, demo hosts and both runner pools.
# The API does not expose the limit; 10 is where creates got resource_limit_exceeded on
# 2026-12-24. Raise it here if the project limit is raised.
HCLOUD_SERVER_LIMIT="${HCLOUD_SERVER_LIMIT:-10}"

# Tag pushes carry no branch in GITHUB_REF, but the event payload does — and the build
# workflow already derives SHORT_REF_NAME from the same field, so sizing and scanning
# agree by construction. Read here rather than taken as an input, because a new input
# would mean editing every product-repository caller.
BASE_REF="$(jq -r '.base_ref // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null || true)"
BASE_BRANCH="${BASE_REF#refs/heads/}"

# Runner sizing matrix.
# novatalks.core differentiates test sizing: unit tests are light and DB-less (medium),
# while integration/both need postgres + redis + the app (large). A scan* tag runs DAST
# and an apiscan* tag runs the authenticated API scan, both on any branch, and a trunk
# build tag also runs DAST (postgres + redis + the app + ZAP) — all three get medium;
# a feature-branch build stays small so it never contends with the
# medium unit-test pool. All other repositories always use small, regardless of tag: the
# switcher only routes test/scan tags to the larger matrices for novatalks.core, so a
# bigger VM for any other repo's tag would be pure waste.
if [[ "$REPO" == "novatalks.core" ]]; then
    if [[ "$TAG" == scan* || "$TAG" == apiscan* ]]; then
        # A scan tag runs DAST, and an apiscan tag runs the authenticated API scan, on
        # any branch — both mean postgres + redis + the app + ZAP on one VM, the same
        # load int-test gets large for.
        REQUIRED_SIZE="medium"
    elif [[ "$TAG" == *build* ]]; then
        case "$BASE_BRANCH" in
            # Trunk builds run DAST; feature builds do not, and must stay out of the
            # medium pool so they never contend with unit-test runs.
            main|master|development) REQUIRED_SIZE="medium" ;;
            *)                       REQUIRED_SIZE="small" ;;
        esac
    elif [[ "$TAG" == *unit-test* ]]; then
        REQUIRED_SIZE="medium"
    elif [[ "$TAG" == *test* ]]; then
        REQUIRED_SIZE="large"
    else
        REQUIRED_SIZE="small"
    fi
elif [[ "$REPO" == "novatalks.tests" ]]; then
    # The E2E suite is dispatched from a form, so the size is asked for, not inferred
    # from a tag: the form's runner_size input, read from the event payload the same way
    # base_ref is. Only the three known sizes pass — a typo or an empty field falls back
    # to small rather than to a bigger VM, and a push or pull request (no inputs at all)
    # stays small as before. Exists to measure how many Playwright workers each size
    # carries; the suite has never needed more than small in routine runs.
    case "$(jq -r '.inputs.runner_size // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null || true)" in
        medium) REQUIRED_SIZE="medium" ;;
        large)  REQUIRED_SIZE="large" ;;
        *)      REQUIRED_SIZE="small" ;;
    esac
    # An ephemeral run boots the whole product on this VM before a browser starts — engine,
    # postgres, botflow, ui, redis, dialer and NATS measured at about 3.5 CPU and 7 GB, plus
    # roughly 2 GB for four Chromium workers (spec D11). A 4-vCPU VM is at its limit before
    # the suite begins, so the target raises the floor rather than trusting the form: the
    # size is a consequence of what the run does, and a small one here is a suite that dies
    # on memory pressure and reads as flaky.
    if [ "$(jq -r '.inputs.target // empty' "${GITHUB_EVENT_PATH:-/dev/null}" 2>/dev/null || true)" = "ephemeral" ] \
       && [ "$REQUIRED_SIZE" = "small" ]; then
        REQUIRED_SIZE="medium"
    fi
else
    REQUIRED_SIZE="small"
fi

# Two pools, counted and capped separately, because they carry different work with
# different shapes. Builds are minutes long and bursty; an E2E run holds its VM for the
# length of a suite — the @e2e regression measured 1.2 h on 2026-09-18. Sharing one pool
# means a regression parks on one of the two small runners for over an hour and every
# other repository's build queues behind it. The pools never borrow from each other:
# their VM names differ, so each counts only its own, and the reuse filter below matches
# labels within one pool only — a build can never pick up an idle E2E runner, or the
# other way round.
if [ "$REPO" = "novatalks.tests" ]; then
    RUNNER_POOL="e2e"
    # Still under dev-00-gh-runner-, so the leak watchdog and the global total keep
    # seeing these VMs; the extra segment is what separates the pools.
    NAME_PREFIX="dev-00-gh-runner-e2e-"
    SIZE_ORDER='["e2e-small","e2e-medium"]'
    case "$REQUIRED_SIZE" in
        small)         REQUIRED_SIZE="e2e-small" ;;
        medium|large)  REQUIRED_SIZE="e2e-medium" ;;
    esac
else
    RUNNER_POOL="build"
    NAME_PREFIX="dev-00-gh-runner-"
    SIZE_ORDER='["small","medium","large"]'
fi

# FALLBACK_TYPE is what nova.ci.hcloud-github-runner creates instead when the cx line
# is out of capacity (its server_type_fallback default); it counts toward the same cap.
case "$REQUIRED_SIZE" in
    small|e2e-small) REQUIRED_TYPE=cx33 FALLBACK_TYPE=cpx32 ;;
    medium|e2e-medium) REQUIRED_TYPE=cx43 FALLBACK_TYPE=cpx42 ;;
    large) REQUIRED_TYPE=cx53 FALLBACK_TYPE=cpx62 ;;
    *) echo "::error::Unknown runner size: $REQUIRED_SIZE" >&2; exit 1 ;;
esac

# Per-size concurrency cap. Not one number for all three sizes any more, because the
# three pools carry different shapes of work.
#
# `medium` is the scan pool. A novatalks.core trunk push builds two targets at once
# (build-engine and build-reporting), and each of those now fans out into trivy-scan,
# sast-scan, dast-scan and api-scan in parallel rather than in a chain. At a cap of 2
# those runs spent 48% of their wall clock queueing — measured on run 33614788933:
# 1083s of work and 1017s of gaps between jobs, with a 397s wait before dast-scan
# alone. The fan-out is worth nothing without somewhere to fan out to, so this is 4.
#
# `small` is 4 because it is where the queue is: in 2026-11-25..12-09 small jobs spent
# 2.4x their run time queueing, and in 72% of those queued minutes fewer than 2 small VMs
# were up. Every pipeline takes its first job there (lint-and-unit, feature builds).
#
# `large` is int-test, one long job by construction, so it stays at 2, where a third VM
# would idle.
#
# The E2E pool is 4. It was 2, on the reasoning that a third suite would only queue behind
# the shared account the stand gives every run — true while every run needed the stand, and
# no longer true: an ephemeral run brings its own stack up on its own VM and shares nothing
# with any other run, so nothing serialises them but this number. Lab runs are still one at
# a time, held there by the concurrency group on env_url rather than by the cap.
#
# 4 rather than more because that is what the contention actually was on 2026-09-21: two
# suites and a stuck run were enough to queue everything for an hour, and a VM that idles
# still costs. The pool counts and caps itself — MAX_TOTAL_RUNNERS becomes this number for
# the E2E pool below — so raising it cannot take runners away from product builds.
case "$REQUIRED_SIZE" in
    small)  MAX_PER_SIZE="${MAX_SMALL_RUNNERS:-4}" ;;
    medium) MAX_PER_SIZE="${MAX_MEDIUM_RUNNERS:-4}" ;;
    e2e-*)  MAX_PER_SIZE="${MAX_E2E_RUNNERS:-4}" ;;
    *)      MAX_PER_SIZE="${MAX_PER_SIZE:-2}" ;;
esac

# Counted within the pool, so an E2E run can never exhaust the build budget and a busy
# build day can never starve the suite.
if [ "$RUNNER_POOL" = "e2e" ]; then
    MAX_TOTAL_RUNNERS="${MAX_E2E_RUNNERS:-4}"
fi

# Create-lock lifetime, 20 min: longer than the slowest decision-to-create wait (1000 s,
# 2026-12-14..24; 37 of 77 were over the old 60 s, and the small pool reached 7 VMs at a
# cap of 4), and no longer than the watchdog's 20 min grace before it may delete a VM.
RUNNER_LOCK_TTL_SECONDS="${RUNNER_LOCK_TTL_SECONDS:-1200}"

DELAY=$((RANDOM % 10))

echo "Sleep $DELAY sec (0-9) to avoid runner race..."
sleep $DELAY

# Retry transient API failures instead of failing the whole runner-check step on a
# momentary GitHub/Hetzner blip (e.g. a 503 "service unavailable" during a provider
# incident). --fail-with-body on the calls below makes curl treat 4xx/5xx as errors;
# --retry then retries only the transient ones (408/429/500/502/503/504, connection
# resets) with exponential backoff, while auth/4xx errors still fail fast. This mirrors
# the build step's own retry loop and GitHub's action-download retries.
CURL_RETRY=(--retry 5 --retry-delay 0 --retry-connrefused)

# Fetch the full server list with pagination. The Hetzner API returns 25 servers per
# page by default; once the project holds more servers than one page, runner VMs fall
# off the truncated list, both caps undercount, and extra runners get created.
HETZNER_PAGES=""
HETZNER_PAGE=1
while true; do
    HETZNER_PAGE_RESPONSE=$(curl -sS --fail-with-body "${CURL_RETRY[@]}" \
        "https://api.hetzner.cloud/v1/servers?per_page=50&page=$HETZNER_PAGE" \
        --header "Authorization: Bearer $HCLOUD_TOKEN") || {
        echo "::error::Hetzner API servers request failed (page $HETZNER_PAGE): ${HETZNER_PAGE_RESPONSE:0:300}"
        exit 1
    }
    if ! echo "$HETZNER_PAGE_RESPONSE" | jq -e '.servers | type == "array"' >/dev/null; then
        echo "::error::Unexpected Hetzner API response shape (page $HETZNER_PAGE, no .servers array): ${HETZNER_PAGE_RESPONSE:0:300}"
        exit 1
    fi
    HETZNER_PAGES="$HETZNER_PAGES$HETZNER_PAGE_RESPONSE"
    HETZNER_NEXT_PAGE=$(echo "$HETZNER_PAGE_RESPONSE" | jq -r '.meta.pagination.next_page // empty')
    if [ -z "$HETZNER_NEXT_PAGE" ] || [ "$HETZNER_PAGE" -ge 20 ]; then
        break
    fi
    HETZNER_PAGE=$HETZNER_NEXT_PAGE
done

# Merge all pages into a single {servers: [...]} document so the jq filters below
# keep working on one response object.
HETZNER_RESPONSE=$(echo "$HETZNER_PAGES" | jq -s '{servers: (map(.servers // []) | add)}')

TOTAL_ALL=$(echo "$HETZNER_RESPONSE" | jq -r \
    --arg prefix "$NAME_PREFIX" --arg pool "$RUNNER_POOL" '
    [
        .servers[]
        | select(.name | startswith($prefix))
        | select($pool == "e2e" or (.name | startswith("dev-00-gh-runner-e2e-") | not))
    ] | length
')

echo "Total $RUNNER_POOL-pool Hetzner servers (${NAME_PREFIX}*, any status/size): $TOTAL_ALL"

# Count per-size directly from Hetzner server state (starting/initializing/running of
# the required server_type), not from GitHub-registered runners. This covers VMs that
# were just created but haven't registered as a GitHub runner yet, and excludes offline
# "ghost" GitHub registrations left over from failed creates that have no backing VM.
TOTAL_SIZE=$(echo "$HETZNER_RESPONSE" | jq -r \
    --arg required_type "$REQUIRED_TYPE" --arg fallback_type "$FALLBACK_TYPE" \
    --arg prefix "$NAME_PREFIX" --arg pool "$RUNNER_POOL" '
    [
        .servers[]
        | select(.name | startswith($prefix))
        | select($pool == "e2e" or (.name | startswith("dev-00-gh-runner-e2e-") | not))
        | select(.server_type.name == $required_type or .server_type.name == $fallback_type)
        | select(.status == "starting" or .status == "initializing" or .status == "running")
    ] | length
')

echo "Current $REQUIRED_SIZE Hetzner servers (starting/initializing/running): $TOTAL_SIZE"

# Emit wait-queue diagnostics: without them a queued job just sits on a runner label
# with no hint in the step log or summary about why nothing was created and what will
# (or will not) eventually pick the job up.
wait_queue() {
    local reason="$1" tone="${2:-auto}"

    if [ "$TOTAL_SIZE" -gt 0 ]; then
        echo "::notice::Runner wait queue: $reason. $TOTAL_SIZE active $REQUIRED_SIZE runner VM(s) exist; the job starts once one frees up."
    elif [ "$tone" = "notice" ]; then
        echo "::notice::Runner wait queue: $reason. If that creation succeeds, its runner picks this job up; otherwise the next trigger after lock expiry (max ${RUNNER_LOCK_TTL_SECONDS}s) creates one."
    else
        echo "::warning::Runner wait queue starvation risk: $reason, and no active $REQUIRED_SIZE runner VM exists. This job waits until another trigger creates one, or until the job timeout."
    fi

    {
        echo "### Runner wait queue"
        echo ""
        echo "- Reason: $reason"
        echo "- Required size: \`$REQUIRED_SIZE\` (\`$REQUIRED_TYPE\` or its fallback \`$FALLBACK_TYPE\`)"
        echo "- Active \`$REQUIRED_SIZE\` runner VMs: $TOTAL_SIZE"
        echo "- Total \`dev-00-gh-runner-*\` servers (any status/size): $TOTAL_ALL (cap $MAX_TOTAL_RUNNERS)"
    } >> "${GITHUB_STEP_SUMMARY:-/dev/null}"

    echo "runner_need=false" >> "$GITHUB_OUTPUT"
    echo "runner_labels=$REQUIRED_SIZE" >> "$GITHUB_OUTPUT"
}

# Fetch every runners page. The GitHub API returns 30 runners per page by default;
# with more registered runners in the org, idle dev-00-gh-runner-* runners beyond the
# first page would be invisible to the reuse check and cause unnecessary VM creation.
RUNNERS='[]'
GH_PAGE=1
while true; do
    RESPONSE=$(curl -sS --fail-with-body "${CURL_RETRY[@]}" \
        -H "Authorization: Bearer $GH_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/orgs/$ORG/actions/runners?per_page=100&page=$GH_PAGE") || {
        echo "::error::GitHub API runners request failed (page $GH_PAGE): ${RESPONSE:0:300}"
        exit 1
    }
    if ! echo "$RESPONSE" | jq -e '.runners | type == "array"' >/dev/null; then
        echo "::error::Unexpected GitHub API response shape (page $GH_PAGE, no .runners array): ${RESPONSE:0:300}"
        exit 1
    fi
    PAGE_RUNNERS=$(echo "$RESPONSE" | jq \
        --arg prefix "$NAME_PREFIX" --arg pool "$RUNNER_POOL" '
        [.runners[]?
        | select(.name | startswith($prefix))
        | select($pool == "e2e" or (.name | startswith("dev-00-gh-runner-e2e-") | not))
        ]')
    RUNNERS=$(jq -n --argjson acc "$RUNNERS" --argjson page "${PAGE_RUNNERS:-[]}" '$acc + $page')
    PAGE_COUNT=$(echo "$RESPONSE" | jq -r '.runners | length')
    if [ -z "$PAGE_COUNT" ] || [ "$PAGE_COUNT" -lt 100 ] || [ "$GH_PAGE" -ge 10 ]; then
        break
    fi
    GH_PAGE=$((GH_PAGE + 1))
done

COUNT=$(echo "$RUNNERS" | jq 'length')

echo "GitHub-registered dev-00-gh-runner-* runners (any status): $COUNT"

# A GitHub registration can outlive (or misrepresent) its VM: a runner may still show
# online && idle while its Hetzner server is already deleting (idle auto-shutdown,
# watchdog cleanup) or gone entirely (ghost registration). Reusing one queues the job
# on a runner that will never pick it up, so only trust runners whose backing Hetzner
# VM is actually running. Of those, take the largest that still meets the required size.
ACTIVE_VM_NAMES=$(echo "$HETZNER_RESPONSE" | jq \
    --arg prefix "$NAME_PREFIX" --arg pool "$RUNNER_POOL" '
    [
        .servers[]
        | select(.name | startswith($prefix))
        | select($pool == "e2e" or (.name | startswith("dev-00-gh-runner-e2e-") | not))
        | select(.status == "running")
        | .name
    ]')

BEST_MATCH=$(echo "$RUNNERS" | jq -r \
    --argjson active_vms "$ACTIVE_VM_NAMES" \
    --argjson order "$SIZE_ORDER" \
    --arg required "$REQUIRED_SIZE" '
    [
        .[]
        | select(.status == "online" and .busy == false)
        | select(.name as $n | $active_vms | index($n))
        | [.labels[].name | select(. as $l | $order | index($l))][0]
        | select(. != null)
        | select(. as $size | ($order | index($size)) >= ($order | index($required)))
    ]
    | sort_by(. as $size | $order | index($size))
    | last // empty
')

# Reuse is a snapshot, and what it returns is a *label*, not a reservation. Two runs
# dispatched seconds apart both see the same idle runner — it is not busy yet, because
# neither job has started — both decide no VM is needed, and both queue on one machine. The
# same happens when the runner disappears between this check and the assignment. Nothing
# retries: the job simply waits. On 2026-09-21 a suite sat queued for 50 minutes that way
# while the pool had room for three more VMs.
#
# For the build pool that trade is still worth it: jobs are minutes long, so a job that waits
# a little for a warm runner costs less than a two-minute boot. For the E2E pool it is not.
# A suite holds its runner for up to an hour, so the wait is an hour, not a minute — and the
# boot it saves is the same two minutes either way. Below the cap, an E2E run gets its own
# VM; at the cap there is nothing to create and an idle runner is exactly what to wait for.
REUSE_OK=yes
if [ "$RUNNER_POOL" = "e2e" ] && [ "$TOTAL_ALL" -lt "$MAX_TOTAL_RUNNERS" ]; then
    REUSE_OK=no
fi

if [ -n "$BEST_MATCH" ] && [ "$REUSE_OK" = "yes" ]; then
    echo "Using existing runner: $BEST_MATCH"
    echo "runner_need=false" >> "$GITHUB_OUTPUT"
    echo "runner_labels=$BEST_MATCH" >> "$GITHUB_OUTPUT"
    exit 0
fi

if [ -n "$BEST_MATCH" ]; then
    echo "Idle runner $BEST_MATCH exists, but the E2E pool is below its cap ($TOTAL_ALL/$MAX_TOTAL_RUNNERS) → creating a dedicated one rather than queueing behind a label"
fi

if [ "$TOTAL_ALL" -ge "$MAX_TOTAL_RUNNERS" ]; then
    echo "Global runner cap reached ($TOTAL_ALL/$MAX_TOTAL_RUNNERS) → wait queue"
    wait_queue "global cap reached ($TOTAL_ALL/$MAX_TOTAL_RUNNERS dev-00-gh-runner-* servers in any status)"
    exit 0
fi

# A create against a full project retries for up to an hour in one of nova-arc's three pods,
# which delays every other bootstrap. Wait on the size's own VMs when it has any. With none,
# still create: the retry takes the first server slot that frees up, a queue never would.
PROJECT_SERVERS=$(echo "$HETZNER_RESPONSE" | jq '.servers | length')
if [ "$PROJECT_SERVERS" -ge "$HCLOUD_SERVER_LIMIT" ] && [ "$TOTAL_SIZE" -gt 0 ]; then
    echo "Hetzner project full ($PROJECT_SERVERS/$HCLOUD_SERVER_LIMIT servers) → wait queue"
    wait_queue "Hetzner project full ($PROJECT_SERVERS/$HCLOUD_SERVER_LIMIT servers of any kind)"
    exit 0
fi

# --- Create lock --------------------------------------------------------------------
# The create decision here and the actual VM creation in the caller can be minutes apart
# (the create job queues for a nova-arc pod), and a new VM only becomes visible to the
# per-size count once Hetzner lists it. Two
# concurrent triggers can therefore both see room in the pool and both create
# (check-then-act race). A TTL lock closes that window.
#
# The lock is a Hetzner placement group named runner-create-lock-<size>-<slot>: placement
# group names are unique per project, so POST /placement_groups is atomic (a
# uniqueness_error means somebody else won). It lives in the same Hetzner project the
# runner VMs are created in, written with the same HCLOUD_TOKEN every caller already
# passes to create those VMs -- org-wide scope with no extra credentials. (The earlier
# GitHub-ref lock variants died exactly there: the org PAT has no contents:write on
# any lock repo, and the built-in GITHUB_TOKEN would need per-caller wiring.) A
# placement group is free, pure metadata, and -- unlike an SSH key -- creating one
# does not trigger account security notifications.
# The group's "epoch" label carries the acquisition timestamp. Nobody releases the
# lock explicitly; it expires via TTL, by which time the winner's VM is visible to the
# counts, and the next trigger for that size clears the stale group. Every failure of
# the lock machinery itself fails OPEN (proceed without the lock, with a ::warning::):
# an API problem must degrade to the small race window, never block all creation.
# One lock per slot: runner-create-lock-<size>-<k> guards the k-th VM of a size. A run
# starts at the slot after the VMs Hetzner already lists and moves up while slots are
# held, so runs that start together each create a VM up to the cap instead of all but
# one waiting out the TTL. One lock per size made 64 of 358 decisions wait with 0-1 VMs
# up (2026-11-25..12-09). The E2E sizes are their own names, so the pools cannot block
# each other's creates.
HC_API_BODY=$(mktemp)

# hcloud_api METHOD PATH [JSON_PAYLOAD] -> sets HC_API_CODE; response body in $HC_API_BODY
hcloud_api() {
    local method="$1" path="$2" payload="${3:-}"
    local args=(-sS -X "$method"
        -H "Authorization: Bearer $HCLOUD_TOKEN"
        -H "Content-Type: application/json"
        -o "$HC_API_BODY" -w "%{http_code}")
    if [ -n "$payload" ]; then
        args+=(-d "$payload")
    fi
    args+=("https://api.hetzner.cloud/v1$path")
    HC_API_CODE=$(curl "${args[@]}") || HC_API_CODE=000
}

acquire_create_lock() {
    local lock_id="" lock_epoch="" now="" age="" epoch="" err_code=""

    hcloud_api GET "/placement_groups?name=$LOCK_NAME"
    if [ "$HC_API_CODE" != "200" ]; then
        echo "::warning::Create lock inspection failed (HTTP $HC_API_CODE); creating without lock"
        return 0
    fi
    lock_id=$(jq -r '.placement_groups[0].id // empty' "$HC_API_BODY") || lock_id=""
    if [ -n "$lock_id" ]; then
        lock_epoch=$(jq -r '.placement_groups[0].labels.epoch // empty' "$HC_API_BODY" | tr -cd '0-9') || lock_epoch=""
        now=$(date +%s)
        # Guard the arithmetic before using the label as an epoch. A malformed value
        # (milliseconds epoch, stray digits, leading zeros) must resolve to
        # "unreadable -> stale", not wedge the lock: a 13-digit ms epoch makes the
        # age permanently negative ("held" forever, fail-closed), and a leading-zero
        # string with 8/9 in it octal-aborts the arithmetic -- which would skip the
        # entire enclosing if/else and leave $GITHUB_OUTPUT empty on a green step.
        if [[ ! "$lock_epoch" =~ ^[1-9][0-9]{8,10}$ ]]; then
            lock_epoch=""
        fi
        if [ -n "$lock_epoch" ]; then
            age=$((now - lock_epoch))
            # Symmetric window: a slightly future-dated epoch (clock skew) still counts
            # as held, but anything far outside the TTL in either direction is stale.
            if [ "$age" -lt "$RUNNER_LOCK_TTL_SECONDS" ] && [ "$age" -gt "-$RUNNER_LOCK_TTL_SECONDS" ]; then
                echo "Create lock $LOCK_NAME held (age ${age}s < ${RUNNER_LOCK_TTL_SECONDS}s TTL)"
                return 1
            fi
        fi
        # Stale (the holder finished or died; its VM, if any, is visible to the counts
        # by now) or unreadable: clear it and fall through to acquisition. Two triggers
        # clearing the same stale group is fine: the second DELETE 404s harmlessly and
        # the create below still decides a single winner.
        echo "Clearing stale create lock $LOCK_NAME"
        hcloud_api DELETE "/placement_groups/$lock_id"
    fi

    epoch=$(date +%s)
    hcloud_api POST "/placement_groups" "$(jq -n \
        --arg name "$LOCK_NAME" --arg epoch "$epoch" \
        '{name: $name, type: "spread", labels: {"nova-ci": "create-lock", epoch: $epoch}}')"
    if [ "$HC_API_CODE" = "201" ]; then
        echo "Acquired create lock $LOCK_NAME"
        return 0
    fi
    # Decide by the API error code, not the HTTP status: name collision is the one
    # "somebody else won" signal; anything else is a machinery failure -> fail open.
    err_code=$(jq -r '.error.code // empty' "$HC_API_BODY") || err_code=""
    if [ "$err_code" = "uniqueness_error" ]; then
        echo "Lost create lock race on $LOCK_NAME"
        return 1
    fi
    echo "::warning::Create lock creation failed (HTTP $HC_API_CODE, ${err_code:-no error code}); creating without lock"
    return 0
}

if [ "$TOTAL_SIZE" -lt "$MAX_PER_SIZE" ]; then
    LOCKED=no
    for ((SLOT = TOTAL_SIZE; SLOT < MAX_PER_SIZE; SLOT++)); do
        LOCK_NAME="runner-create-lock-$REQUIRED_SIZE-$SLOT"
        if acquire_create_lock; then LOCKED=yes; break; fi
    done
    if [ "$LOCKED" = yes ]; then
        echo "Create new runner ($REQUIRED_SIZE)"
        echo "runner_size=$REQUIRED_TYPE" >> "$GITHUB_OUTPUT"
        # %3N (milliseconds) is GNU date only -- fine on the ubuntu runners this runs on.
        echo "runner_name=${NAME_PREFIX}$(TZ=Europe/Kyiv date +%Y%m%d-%H%M%S-%3N)" >> "$GITHUB_OUTPUT"
        echo "runner_labels=$REQUIRED_SIZE" >> "$GITHUB_OUTPUT"
        echo "runner_need=true" >> "$GITHUB_OUTPUT"
    else
        echo "Every create slot below the cap is held → wait queue"
        wait_queue "other runs took every free $REQUIRED_SIZE create slot moments ago" notice
    fi
else
    echo "Limit reached → do nothing (wait queue)"
    wait_queue "per-size cap reached ($TOTAL_SIZE/$MAX_PER_SIZE $REQUIRED_SIZE servers)"
fi