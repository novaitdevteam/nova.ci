# NC2-3468: lint novatalks.flowrunner in the build gate

Ticket: [NC2-3468](https://sd.novait.com.ua/browse/NC2-3468). The product change is in the
flowrunner branch of the same name.

## Problem

`Resolve lint plan` gives `novatalks.flowrunner` no command, because the repository had no linter.
NC2-3468 adds ESLint there, but the build would still report `⏭️ n/a (no lint configured)`.

## Design

- The flowrunner arm sets `npm run lint` when the checked-out `package.json` has a `lint` script. The
  checkout already runs before the plan. Without the script the plan stays empty: old branches and
  tags read `n/a`, not `❌` for a missing script. The two pull requests can merge in any order.
- The install is the unit plan's own, `npm ci` + `prisma generate`. The lint is type-aware: without
  the generated client Prisma calls are untyped and `no-floating-promises` skips them. An identical
  command also means one install per job, and the npm download cache is used as before.

## Checks

`scripts/test-lint-unit-gate.sh` runs the real plan script with and without a `lint` script, and
asserts that the lint install equals the unit install and generates the client.
