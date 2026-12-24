# Cache the nested node_modules of an `npm ci` install

Workflow: [`ci-build-ntk-on-push-tags-build.yaml`](../../../.github/workflows/ci-build-ntk-on-push-tags-build.yaml), job `lint-and-unit`.
Page: [build pipeline, dependency caches](../../pipeline/build-pipeline.md).

## Problem

The unit gate of `nova.botflow` can fail with `Cannot find module 'redis'` on code that has no such defect: the first run
of a pull request passes, the next one fails.

The job caches the root `node_modules` and skips `npm ci` on a hit. That directory is not the whole install. `redis` is
a dependency of the local package `src/node-red-contrib-redis-storage`, the root has another version of it, so npm puts
it into `src/node-red-contrib-redis-storage/node_modules`. A run that installs has it, a run that restores does not.

Deleting the cache entry of the branch hides the failure until the next run.

## Goal

A cache hit leaves the same tree as `npm ci`.

## Approaches

| Approach | Trade-off |
| --- | --- |
| Cache `**/node_modules` | Walks the whole tree and matches directories inside `node_modules` again. Rejected. |
| Turn the cache off for botflow | Every run pays for the install, and the next repository with local packages meets the same failure. Rejected. |
| Hoist `redis` in botflow | Needs one version for both users of it, a product change for a CI defect. Rejected. |
| **Add `src/*/node_modules` to both cache steps (chosen)** | One line per step. Covers the layout of the only repository that has it. |

## Design

`Restore node_modules` and `Save node_modules` take the same two paths. `actions/cache` includes the paths in the version
of an entry, so the entries saved so far no longer match and nothing has to be deleted; each branch installs once more.
The key also hashes `src/*/package.json`: a dependency edit in a local package without a lockfile update must reach `npm ci`
and fail there, as an edit of the root `package.json` does.
In a repository without `src/*/node_modules` the pattern matches nothing and the entry stays as it was.

## Limits

A repository that keeps local packages outside `src/` needs its directory added.
