# Cache nested node_modules Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** A `node_modules` cache hit gives the unit gate the same tree as `npm ci`.

**Architecture:** Both cache steps of `lint-and-unit` list the root and the nested directories.

**Tech Stack:** GitHub Actions, bash harness, `./scripts/validate.sh`.

**Spec:** [`2026-12-24-cache-nested-node-modules-design.md`](../specs/2026-12-24-cache-nested-node-modules-design.md)

## Global Constraints

- The conditions and the order of the steps do not change; no `restore-keys`. The key only gains `src/*/package.json`
  (found in review): a dependency edit in a local package must reach `npm ci`, as one in the root does.
- The paths of the two steps are identical, otherwise a saved entry is never found.

## Review Focus

- A repository without `src/*/node_modules` (core, ui) still saves and restores.
- Entries saved before the change are not restored.

### Task 1: both paths in both steps

- [x] Change the two expectations in `scripts/test-lint-unit-gate.sh` to `node_modules` and `src/*/node_modules`. Run it: 2 of 66 checks fail.
- [x] Change `path` in `Restore node_modules` and `Save node_modules`. Run it: all 66 pass.
- [x] Reproduce on `nova.botflow` `development`: `npm ci` in one checkout, copy the cached paths to another, `npm test` there. With the root only: `Cannot find module 'redis'`. With both paths: 141 of 141 pass.
- [x] Update `docs/pipeline/build-pipeline.md`, `.claude/rules/dispatch-build-test.md` and the `nova-ci` skill with its mirror.
- [x] `./scripts/validate.sh` ends with `VALIDATION OK`.
