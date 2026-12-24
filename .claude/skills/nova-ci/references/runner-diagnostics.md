# Recipe — diagnose a runner queue

For "my build is waiting", "nothing starts", "Create Hetzner Cloud runner ran an hour". The
model behind each answer is in `runners.md`; the human table of bootstrap failures is
`docs/pipeline/runners.md#reading-a-bootstrap-failure`. Everything here is read-only.

## Contents

- Step 1: read `Check available runners`
- Step 2: what the pool really holds
- Step 3: a create that hangs
- Who may do what
- Never

## Step 1: read `Check available runners`

Open the run's first job (the caller's `find-runner`). Its log and job summary say which
branch the script took:

| What it says | Meaning | Usually |
| --- | --- | --- |
| `Using existing runner: <label>` | reused an idle runner | the build should start in seconds; if not, the runner went busy or offline right after (reuse is a label, not a reservation) |
| `::notice::Runner wait queue: global cap reached (N/10 …)` | every `dev-00-gh-runner-*` slot is taken across sizes | wait; it frees as builds finish |
| `::notice::… per-size cap reached (N/4 small servers)` | that size is full | wait; the job starts when one of those N frees |
| `::notice::… other runs took every free <size> create slot moments ago` | per-slot create locks held (another trigger is creating) | wait; the winner's runner picks the job up, else the next trigger after ≤ 20 min creates one |
| `::warning::Runner wait queue starvation risk …` | a cap or lock sent it to wait while **no** VM of that size is active | nothing may come; check step 2 |
| `::warning::Create lock … failed …; creating without lock` | lock machinery failed open | harmless alone; at worst two VMs |
| `::error::Hetzner API …` / `::error::GitHub API …` | API or parse failure; the script stopped | `runner_labels` is empty → the build falls back to `self-hosted` (ARC `nova-arc`) |
| red with "recent account payments have failed…" | that branch's caller still runs bootstrap on `ubuntu-latest` | fixed by the owner merging the `ci-bootstrap` caller PR on that branch |

The job summary's "Runner wait queue" block lists reason, required size and type (and the
cpx fallback), active VMs of that size and the total against the cap.

## Step 2: what the pool really holds

Load the token without printing it (`HCLOUD_TOKEN=$(grep -m1 '^HCLOUD_TOKEN=' .env | cut -d= -f2-)`
in a repository whose `.env` holds it — never `cat` the file).

```bash
# Runner VMs: name, type, status, age
curl -s -H "Authorization: Bearer $HCLOUD_TOKEN" \
  'https://api.hetzner.cloud/v1/servers?per_page=50' |
  jq -r '.servers[] | select(.name|startswith("dev-00-gh-runner-")) |
         [.name, .server_type.name, .status, .created] | @tsv'

# Create locks: one per slot, epoch = acquisition time
curl -s -H "Authorization: Bearer $HCLOUD_TOKEN" \
  'https://api.hetzner.cloud/v1/placement_groups?per_page=50' |
  jq -r '.placement_groups[] | select(.name|startswith("runner-create-lock-")) |
         [.name, .labels.epoch] | @tsv'

# Is a type available anywhere? (/v1/datacenters answers 410 now)
curl -s -H "Authorization: Bearer $HCLOUD_TOKEN" \
  'https://api.hetzner.cloud/v1/server_types?name=cx33' |
  jq '.server_types[0].locations[] | {name, available}'

# GitHub's view: registered runners, online/busy, labels
gh api --paginate 'orgs/novaitdevteam/actions/runners?per_page=100' \
  --jq '.runners[] | select(.name|startswith("dev-00-gh-runner-")) |
        [.name, .status, .busy, ([.labels[].name]|join(","))] | @tsv'
```

Read them together:

- **Queue at a cap** — the counts match the cap and the VMs are `running` and busy. Normal.
- **Ghosts** — GitHub lists `offline` runners whose VM is gone or `deleting`. The script
  already skips them for reuse and does not count them; they are not why a job waits.
- **Starvation** — a job waits on a size label and no VM of that size is `running` or
  `starting`. Something needs to create one: any new trigger in any repository will.
- **Leaked VMs** — `running` VMs with no matching online runner for a long time count against
  the cap. The k3s watchdog CronJob deletes them; do not delete VMs by hand unless the user
  says so.

## Step 3: a create that hangs

`Create Hetzner Cloud runner` logs `Attempt N/360: <code> for <type> in <location>` every 10 s:

- `resource_unavailable` — out of capacity. The action walks `fsn1,nbg1,hel1`, then the cpx
  twin in the same locations. Hetzner can also accept the server and fail its `create_server`
  action ~20 s later (`Hetzner accepted the server, then its create_server action failed`);
  since hcloud#6 that moves on the same way instead of waiting 5 min for a server that is gone. If both lines are out everywhere (check `server_types` above),
  it is a Hetzner shortage: wait. After 360 attempts it fails and the build falls back to
  `nova-arc`.
- `resource_limit_exceeded` — the project's server limit. The action does not move. The
  create goes through once any server is deleted, so wait. The script avoids this state
  through `HCLOUD_SERVER_LIMIT` (10); it still happens when the size has no VM at all.

A build that fell back to `nova-arc` runs in a pod (1 CPU / 2 Gi request, 3 CPU / 6 Gi
limit) on a cluster shared with the labs: slower, and `nova-arc` has three pods at most, so
three fallback builds also hold back the next bootstrap.

## Who may do what

- **A developer**: read the run, wait, or push a *new* trigger (which also creates a VM that
  picks up older queued jobs by label). Ask the person who pushed a tag to re-push it.
- **An admin** (Hetzner project, org runners): check the project limit in the console,
  remove a stuck VM, force-cancel a run. Changing caps or sizing is a nova.ci PR, with a
  scenario in `scripts/test-create-runner.sh`.

## Never

- **Never cancel and re-run a stuck tag build.** The trigger tag is often literally `build`
  and the build deletes it when done. On 2026-09-25 a rerun's checkout found no tag after the
  developer had deleted and re-pushed it, and the rerun's own tag delete removed the
  developer's fresh tag, failing their new run. A plain `gh run cancel` also hangs on
  self-hosted queues (`always()` jobs stay queued on an unserved label); only force-cancel
  works. Once a VM exists, older queued jobs start by label — no rerun is needed.
- Never "fix" a queue by editing a product caller or by pointing jobs at `ubuntu-latest`.
