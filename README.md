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

## Startup checks

`start-bookorbit.ps1` checks the chain instead of assuming it: the env file exists, port 3000
is not held by another program, a `postmaster.pid` that names a process which no longer exists
is recognised and removed (or, when the port is busy without a PostgreSQL process, reported as
taken by another program), PostgreSQL answers a real query, the server process is running and
the health endpoint answers. The failing step is printed with the tail of the matching log.
The server process id is stored in `logs\server.pid` so a restart can tell its own server from
a stranger on the port.

`start-bookorbit.bat` is the normal entry point. It calls the script through `cmd.exe`, which
keeps a restrictive PowerShell execution policy from blocking it; launchers (desktop apps,
Startup shortcuts, Task Scheduler) should use the batch file.

`stop-bookorbit.ps1` stops the server, then shuts PostgreSQL down with a fast shutdown and
removes a leftover pid file. Both scripts accept `-Quiet` so a launcher can run them hidden.

`tools\Diagnose-BookOrbit.ps1` prints the same checks as a report (or as JSON with `-Json`)
without changing anything, which makes it a good "Diagnostics" entry for a desktop app.

## Startup time

Measured on a laptop with the database on the system disk, from an idle state:

| Step | Time |
| --- | --- |
| Desktop app until the Dashboard is shown, cold | about 14-19 s |
| PowerShell host start | about 0.3 s |
| `pg_ctl start` until the port listens | 1-3 s |
| `pg_isready` / `psql select(1)` | under 1 s |
| migrations (no pending work) | about 1 s |
| Node server until the health endpoint answers, from the bundle | about 5.5 s |
| Closing the window until every process is gone | about 2 s |

## The server bundle

Starting the compiled server means opening tens of thousands of files in `app\node_modules`.
On Windows every one of those opens is checked by the antivirus real-time scanner: reading
the 44,000 files of `app\` took 30 seconds on the first pass and 107 seconds on the second,
on an NVMe drive. That is why the plain `dist\main.js` start varied between 12 and 26 seconds.

`tools\Build-Bundle.ps1` bundles `dist\main.js` into a single `dist\bundle.js` with esbuild
(native modules, WebAssembly payloads and optional peer packages stay outside). Node then
opens a few files instead of tens of thousands: the server phase drops to about 5.5 seconds.

The start script uses the bundle only while it is not older than `dist\main.js`, so an update
that replaces the app falls back to the plain entry point until the bundle is rebuilt. The
updater rebuilds it automatically after installing a new build.

The bundler is not part of the runtime. Install it once on the machine that builds releases:

```powershell
npm install esbuild --prefix C:\BookOrbitNative\tools\bundler
.\tools\Build-Bundle.ps1
```

Three settings further help a cold start:

- address the server as `127.0.0.1`, never as `localhost`. The server listens on IPv4 only,
  while `localhost` resolves to IPv6 first, and every check that takes that path spends about
  2.3 seconds before falling back;
- exclude the installation folder from the antivirus real-time scan. The whole folder also
  covers `pgsql\bin`, whose processes are scanned on every start (run in an administrator
  shell):

  ```powershell
  Add-MpPreference -ExclusionPath 'C:\BookOrbitNative'
  ```

  Undo with `Remove-MpPreference -ExclusionPath 'C:\BookOrbitNative'`.
- keep the database on a local SSD rather than a network or removable drive.

## The moly.hu metadata provider

`flyinpancake/bookorbit-moly-provider` is an optional metadata source for moly.hu, the
Hungarian book community site. Upstream publishes it only as a container image
(`ghcr.io/flyinpancake/bookorbit-moly-provider`): one statically linked Linux binary in a
`scratch` image, listening on port 8080. A Linux binary does not run on Windows, but the
source is Rust with pure-Rust dependencies, so it builds natively here.

Build it once (needs the Rust toolchain with the MSVC target and the Visual Studio C++
build tools):

```powershell
.\providers\build-moly-provider.ps1
```

The script clones `FlyinPancake/bookorbit-moly-provider`, applies the one fix Windows needs
(the SIGTERM handler in `src\main.rs` is Unix-only, so it is behind `#[cfg(unix)]`; the
Windows build waits for Ctrl+C only), builds the release executable and copies it to
`providers\bookorbit-moly-provider.exe`. Add `-Update` to fetch the newest source first.

The desktop app and `start-bookorbit.bat` start it automatically on every run, also when
the BookOrbit server is already up, and closing the window stops it along with everything
else. Both are best-effort: a provider that fails never stops BookOrbit. It reads the optional
`MOLY_AUTH_TOKEN` from `bookorbit.env`, keeps its output in `logs\moly.log` and its pid in
`logs\moly.pid`.

Register it in BookOrbit under **Settings > Metadata > Providers > External providers >
Add provider**:

| Field | Value |
| --- | --- |
| Address | `http://127.0.0.1:8080` |
| Authorization header | `Bearer <the MOLY_AUTH_TOKEN value>` (only when the token is set) |
| Allow private address | on |

Then enable it and add it to the field rules where moly.hu should be searched.

The provider speaks the `book-metadata-provider` protocol on `/search`, `/book/{id}` and
`/provider/info`, with an OpenAPI page at `/docs`. It scrapes moly.hu with at least 500 ms
between requests (`MOLY_MIN_INTERVAL_MS`), so it needs internet access.

## Installer

[INSTALLER.md](INSTALLER.md) describes how this runtime could be shipped as a single
Windows installer: package contents, wizard steps, layout, limitations and the work needed.

## Tests

```
.\tests\Test-NativeUpdater.ps1   # files, syntax, version logic, release feed, health
.\tests\Test-UpdateFlow.ps1      # full update and rollback in a throwaway sandbox
.\tests\Test-StalePid.ps1        # dead postmaster.pid and server pid handling
```

The flow and pid tests never touch the live installation or database: they use a temporary
copy, a local release feed and a stub `node.exe`.

## Notes

- Checks never install anything. `update.ps1` asks for approval, backs up the database,
  replaces the application, applies migrations, waits for the health endpoint and restores
  the previous version if anything fails.
- The library folder is never written by these scripts. File write-back is a BookOrbit
  feature that stays off unless enabled in the library settings.
- License: the scripts are released under the MIT license. BookOrbit itself is AGPL-3.0
  and is downloaded from its own repository.
