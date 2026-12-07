# Windows installer design

How a native BookOrbit installation could be shipped as one Windows installer, and what it
would take. This document is a design proposal, not an implementation: no installer exists
yet. The scripts in this repository are the runtime that the installer would wrap.

## What the user gets

One file, `BookOrbitNative-Setup-<version>.exe` (about 450-550 MB), a normal setup wizard,
and then a **BookOrbit** shortcut on the desktop and in the Start menu. From then on the
desktop app starts and stops the database and the server by itself, opens the library and
lets the user pick their book folder on first run. No Docker, no console, no scripts to run.

## What goes into the package

Sizes measured on the current installation (uncompressed on disk):

| Component | On disk | In installer (compressed) |
| --- | --- | --- |
| Portable PostgreSQL with the compiled `pgvector` | 970 MB | about 200-250 MB |
| Built `app\` runtime (server and web client, with `node_modules`) | 399 MB | about 100-140 MB |
| Desktop app (Electron) | 358 MB | about 90-120 MB, packed by its own packager |
| `node.exe`, embedded so Node.js is not a prerequisite | 87 MB | about 25-30 MB |
| Scripts, environment template, icons | under 1 MB | under 1 MB |
| **Total** | | **about 450-550 MB** |

Inno Setup, the most common free Windows installer builder, roughly halves the size at
maximum compression for this mix. PostgreSQL and Node are slow to pack, so the result is
larger than a first estimate suggests.

## The wizard, step by step

1. **Welcome** - what is being installed.
2. **License** - MIT for these scripts; the BookOrbit AGPL-3.0 notice is shown as well.
3. **Install location** - program files in `C:\Program Files\BookOrbit` by default. Data goes
   elsewhere (see below), so updates and uninstall cannot damage it.
4. **Library folder** - a field for the existing book folder (for example `I:\Books`), opened
   read-only.
5. **Database** - the port (5433 by default). Passwords are generated automatically: the
   database password and the JWT secret; nothing to type.
6. **Options** - "Start BookOrbit at sign-in", "Create desktop shortcut", "Open BookOrbit
   after install".
7. **Install** - about 2-4 minutes with a progress bar.
8. **Finish** - launches the desktop app; the first run applies migrations and creates the
   administrator account.

Two packaging routes:

- **A. Self-contained (recommended):** PostgreSQL, the built server, `node.exe` and the
  desktop app are all inside the `.exe`. Works offline; the internet is only needed for
  updates. Simplest for beginners.
- **B. Slim bootstrapper:** the `.exe` is about 10 MB and downloads the large parts during
  setup. Smaller download, needs the internet and more error handling. Not worth it for a
  personal installation.

## Layout after installation

```
C:\Program Files\BookOrbit\          program files, replaced by updates
    node.exe
    pgsql\                           portable PostgreSQL binaries
    app\                             built server and web client
    scripts\                         start, stop, update
    BookOrbit.exe                    desktop app

%LOCALAPPDATA%\BookOrbit\data\       user data, never deleted on update or uninstall
    pgdata\                          the database cluster
    appdata\                         covers, book dock, uploads
    bookorbit.env                    generated environment
    logs\
    backup\                          database dumps and update backups
```

- **Start:** the desktop app does what `start-bookorbit.ps1` does now - start PostgreSQL,
  apply migrations, start the server, wait for the health endpoint - silently, and only if
  the services are not already running.
- **Stop:** closing the app stops the server (and optionally PostgreSQL). A tray icon offers
  start and stop when it runs in the background.
- **Update:** the existing updater keeps working, with its data folder instead of the install
  folder: build or download, database dump, swap, migrate, health check, automatic rollback.
  The user sees "Update available - vX -> Install" and decides.
- **Uninstall:** removes the program only. User data stays unless the optional "Also delete
  my library data" box is ticked, so a library cannot be lost by accident.

## Things the process already solves

- **`pgvector` build:** users need no Visual Studio; the compiled binaries ship in the
  package.
- **Node.js:** `node.exe` is embedded, so Node.js is not installed separately.
- **Configuration:** passwords and keys are generated; `bookorbit.env` is written by the
  installer from a template.
- **Database setup:** the cluster is created by `initdb` and configured from the generated
  environment; the installer runs migrations once.

## Limitations and risks

1. **Code signing is the big one.** An unsigned installer triggers SmartScreen ("Windows
   protected your PC"), which puts many people off. A code-signing certificate plus
   timestamping fixes it; without one, the "More info -> Run anyway" path works but looks
   untrustworthy.
2. **Portable PostgreSQL is not an officially supported product.** The EDB zip archive is
   released for FOSS use. Redistribution needs the PostgreSQL license notice and attribution
   in the package; holding a copy of the server binaries in an installer is generally fine.
   This should be documented in the package and the repository.
3. **Slower first start:** the installer writes over a thousand files, so the "preparing"
   phase takes a while. After that startup is the same as now: PostgreSQL about 0.1 s,
   migrations about 1 s, server about 23 s to health.
4. **Several Windows accounts:** each account has its own `%LOCALAPPDATA%`, so data is per
   user while the program is shared. Fine, but worth knowing.
5. **Prebuilt updates:** the current updater builds from a source tag. An installed product
   would receive prebuilt release assets instead - faster and simpler for users - while
   "build from tag" stays for development. The release feed in `updater.config.json` would
   need a prebuilt mode.

## Repository structure

```
installer\
  BookOrbit.iss             Inno Setup script: files, wizard, icons, uninstall
  prepare-payload.ps1       collects pgsql\, app\, node.exe and the desktop app
  build-installer.ps1       runs the Inno Setup compiler
  payload\                  large inputs (git-ignored): pgsql\, app\, node.exe, desktop\
  README.md                 how to build, what to install, license notes
```

`prepare-payload.ps1` takes `app\` from `updater\build-release.ps1`, copies the portable
PostgreSQL folder (already containing `pgvector`) and adds `node.exe`. `build-installer.ps1`
runs `ISCC.exe` on `BookOrbit.iss` and writes the `.exe` into `installer\dist\`.

## Suggested first step

Build a **static trial installer**: the wizard appears and installs files, but nothing is
started and no shortcuts launch services - just to confirm the layout, the size and the look.
From there follow the tray icon, the first-run wizard, the generated environment and finally
the switch to prebuilt release assets for updates.

Building the real installer needs:

- [Inno Setup 6](https://jrsoftware.org/isinfo.php) (free, about 5 MB) on the build machine,
- the payload inputs listed above, produced by the current build scripts,
- optionally a code-signing certificate for `signtool.exe`.
