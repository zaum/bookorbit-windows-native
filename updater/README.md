# BookOrbit native updater

The native installation runs without Docker: PostgreSQL and the Node.js server both
live under `<root>` (for example `C:\BookOrbitNative`). This updater replaces that installation in place and
rolls back automatically when a new version does not start.

## Daily check (never installs anything)

```
.\updater\check-update.ps1            # human readable
.\updater\check-update.ps1 -Json      # machine readable, used by the desktop app
.\updater\check-update.ps1 -Notify    # also shows a message box when an update exists
```

Exit codes: `0` up to date or checks disabled, `10` update available, `2` the check failed.

The check runs at logon (Startup shortcut), when the desktop app starts, and every day
while the desktop app stays open. `updater\register-daily-check.ps1` registers a real
Windows task instead of the shortcut, but that needs an elevated shell.

Result of the last check: `updater.state.json` → `check`.

## Installing an update

```
.\update.ps1                 # newest published release, asks for approval
.\update.ps1 -DryRun         # only prints what would happen
.\update.ps1 -Version 3.13.0 # a specific release
```

What the installer does, in order:

1. Finds the target release on GitHub (or uses `-Version`).
2. Builds it with `updater\build-release.ps1`: source archive, `pnpm install`,
   server (`tsc`), client, shared packages, production `node_modules`.
3. Backs up the database with `pg_dump` into `backup\update-<stamp>\` and copies
   `bookorbit.env` and `version.txt` next to it.
4. Stops the server, parks the current app in `.updater\app-previous`, installs the
   new build, runs the migrations and writes `version.txt`.
5. Starts PostgreSQL and the server and waits for `/api/v1/health`.
6. Verifies the health payload and records the result in `updater.state.json`.
7. On any failure the previous app folder and the database dump are restored and the
   old version is started again.

Log: `logs\updater.log` (one line per step, plus the failure reason).

## Rollback

```
.\updater\rollback.ps1 -List        # versions that were installed before
.\updater\rollback.ps1              # newest previous version
.\updater\rollback.ps1 -Version 3.11.0
```

A rollback runs the same installer with an older target, so it is reversible too.

## Configuration (`updater.config.json`)

| Key | Meaning |
| --- | --- |
| `repository`, `apiUrl`, `tagPattern` | Where releases are read from. `apiUrl` must be HTTPS (loopback is allowed for tests). |
| `check.enabled` | Turns the daily check off. |
| `update.healthTimeoutSeconds` | How long to wait for the new version to answer. |
| `update.keepBackups` | Number of `update-*` backup folders to keep. |
| `build.downloadUrl` | Source archive template, `{tag}` is replaced. |
| `build.nodeMinimumVersion`, `build.pnpmVersion` | Tool requirements for the build. |
| `postgres.dumpBeforeUpdate` | Dump the database before the swap. |
| `postgres.restoreDatabaseOnRollback` | Restore the dump when the update fails. |

## Tests

```
.\tests\Test-NativeUpdater.ps1   # installation, syntax, version logic, feed, health
.\tests\Test-UpdateFlow.ps1      # full update + rollback in a throwaway sandbox
```

The flow test never touches the live installation or database: it works on a temporary
copy with a local release feed, a stub `node.exe` and a fake build.
