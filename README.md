# BookOrbit on Windows without Docker

Scripts that run and maintain a native BookOrbit installation on Windows: PostgreSQL and
the Node.js server live on disk, no containers.

## What this is (and is not)

BookOrbit itself is **not** included here. These scripts download, build and manage the
official source from [bookorbit/bookorbit](https://github.com/bookorbit/bookorbit) on your
machine. Nothing in the application is modified.

The scripts automate what would otherwise be a long manual job:

- a portable PostgreSQL cluster with the `pgvector` extension (needed for vector search),
- building the server and the web client from a release tag (the SWC native compiler does
  not load in some Windows profiles, so `tsc` is used instead),
- start, stop, health checks and a daily update check,
- a full updater with a database backup and automatic rollback on failure.

## Not production packaging

This is a set of scripts, not an installer. It assumes Node.js 24+, PostgreSQL, Visual
Studio C++ build tools (for pgvector) and pnpm are installed. Data lives in this folder,
the library folder is only ever read.

## Folder layout

```
<root>\
  app\                 built BookOrbit server and web client
  pgsql\               portable PostgreSQL binaries
  pgdata\              the database cluster
  logs\                application, migration and updater logs
  backup\              database dumps and update backups
  bookorbit.env        runtime environment (must be filled in)
  updater.config.json  update source and behaviour
  version.txt          installed BookOrbit version
  *.ps1                start, stop, update
  updater\             update, check, rollback, build and registration scripts
  tests\               self tests
  tools\               cleanup, archive check, startup measurement
```

## Quick start

1. Create `bookorbit.env` with your own secrets (see the README in `updater\`).

   ```ini
   NODE_ENV=production
   PORT=3000
   HOST=127.0.0.1
   DATABASE_URL=postgres://bookorbit:<password>@localhost:5433/bookorbit
   JWT_SECRET=<random string, 16+ characters>
   APP_URL=http://localhost:3000
   CLIENT_URL=http://localhost:3000
   APP_DATA_PATH=<root>\data\app
   LIBRARY_BROWSE_ROOT=<library folder>
   TZ=<your time zone>
   ```

2. Start the services: `.\start-bookorbit.ps1`
3. Stop them: `.\stop-bookorbit.ps1`
4. Check and install updates: `.\updater\check-update.ps1`, `.\update.ps1`

Every script prints what it does and exits non-zero on failure.

## Installer

[INSTALLER.md](INSTALLER.md) describes how this runtime could be shipped as a single
Windows installer: package contents, wizard steps, layout, limitations and the work needed.

## Tests

```
.\tests\Test-NativeUpdater.ps1   # files, syntax, version logic, release feed, health
.\tests\Test-UpdateFlow.ps1      # full update and rollback in a throwaway sandbox
```

The flow test never touches the live installation or database: it uses a temporary copy,
a local release feed and a stub `node.exe`.

## Notes

- Checks never install anything. `update.ps1` asks for approval, backs up the database,
  replaces the application, applies migrations, waits for the health endpoint and restores
  the previous version if anything fails.
- The library folder is never written by these scripts. File write-back is a BookOrbit
  feature that stays off unless enabled in the library settings.
- License: the scripts are released under the MIT license. BookOrbit itself is AGPL-3.0
  and is downloaded from its own repository.
