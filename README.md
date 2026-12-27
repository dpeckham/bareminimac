# Bare Minimac

A macOS menu bar app that stops everything that is not part of macOS to free memory, CPU and network before you
launch something demanding. That covers third-party apps and their helpers, launch agents and login items,
background daemons, and stray command-line processes.

When it finishes it shows a before/after comparison of system resources and a list of everything it stopped,
with a one-click way to start it all again.

## Install

Requires an Apple silicon Mac running macOS 14 (Sonoma) or later. Install with [Homebrew](https://brew.sh).
This repository is its own tap, so tap it by URL:

```sh
brew tap dpeckham/bareminimac https://github.com/dpeckham/bareminimac
brew trust --formula dpeckham/bareminimac/bareminimac   # newer Homebrew asks you to trust third-party formulae
brew install dpeckham/bareminimac/bareminimac
open "$(brew --prefix bareminimac)/Bare Minimac.app"
```

This installs two things:

- **Bare Minimac.app**, in the Homebrew prefix. To have it in `/Applications`, run
  `ln -sf "$(brew --prefix bareminimac)/Bare Minimac.app" /Applications/`.
- **`bareminimac`**, a command-line tool, on your `PATH`.

To start the app at login, add it in System Settings → General → Login Items.

### Signing

Releases are built by this repository's GitHub Actions workflow and published as GitHub Releases. The formula pins
each archive's SHA-256.

The app is ad-hoc signed, not notarized. Homebrew quarantines cask downloads but not formula downloads, so
Gatekeeper is not involved and nothing has to be bypassed.

To uninstall:

```sh
brew uninstall bareminimac
rm -f "/Applications/Bare Minimac.app"   # only if you created the link
```

## Using it

Click the leaf in the menu bar and choose **Free Up Resources…**. Bare Minimac scans and opens a review window.
Nothing is stopped until you press **Stop**.

- Items are grouped the way you think of them: an app together with its helpers, launch agents and child processes.
- **Pre-selected:** every non-system item that runs as you.
- **Shown but not pre-selected:**
  - Apple apps such as Safari or Mail. They are part of macOS, but you may want them gone too.
  - Root-owned daemons.
  - Anything flagged **Caution**, such as network/VPN system extensions and input methods.
- **Always Keep** (in the ⋯ menu, or the "Always keep the items I unchecked" option) adds an item to a keep list
  that is remembered between runs. A kept item's child processes are kept too. Add your terminal or editor if you
  are working in it.
- Bare Minimac never stops itself, or anything it is running inside.

### The results screen

It compares these figures from before and after the run:

- memory used and available, compressed memory, swap and memory pressure
- CPU use and load average
- network throughput
- process counts

It also lists each item with what was done to it. **Restart Stopped Items** reopens the apps and reloads the
launch agents it stopped. Launch agents also come back on their own at your next login.

## How "part of macOS" is decided

A process is part of macOS when its executable is on the sealed, read-only system volume or the OS cryptexes:
`/System`, `/usr` (except `/usr/local`), `/bin` and `/sbin`. Executables in Apple-owned but writable locations
(`/Library/Apple`, `/private/var/db/com.apple.*`) must also pass the `anchor apple` code-signature check.

Everything else is non-system, including Apple-signed software that is not part of the OS, such as Xcode and its
simulators. There are two refinements:

- A launchd job whose plist is outside `/System` is third-party, even if it runs `/bin/bash` or `python3`.
- macOS binaries started by third-party code belong to that third-party item. Examples are the shell inside a
  third-party terminal, or `git` run by an editor.

If a process cannot be identified, it is left alone.

## How things are stopped

Each step uses the least forceful method available:

1. **Third-party launch agents** in your session are unloaded with `launchctl bootout`. This stops `KeepAlive`
   from respawning them.
2. **Apps** are asked to quit like ⌘Q and given 10 seconds.
   - An app still asking about unsaved changes is left alone, along with its helpers.
   - It is reported as "Not quit yet", with a **Force Quit** button.
   - To force quit such apps automatically, turn on the option in the review window. Unsaved work in them is lost.
3. **Remaining processes** get SIGTERM. Any that ignore it get SIGKILL after 3 seconds.
4. **Root-owned processes and system launchd daemons** are stopped only if you opt in.
   - You get one administrator password prompt.
   - The privileged script contains only validated launchd labels and PIDs.
   - It checks each PID's start time again before signalling, so a reused PID is never hit.

Before every signal, the PID and start time are checked against the process that was reviewed, so nothing else
is affected. After the run, anything that started again, such as something relaunched by another process, is
flagged as respawned.

## Command-line tool

`bareminimac` uses the same engine:

```sh
bareminimac --ui                  # open the menu bar app
bareminimac --all                 # stop everything recommended, without asking; prints before/after and what is left
bareminimac scan [--all]          # what would be stopped: ids, memory, CPU, flags
bareminimac stop <id> [<id>…]     # stop specific items by id; prints before/after
bareminimac restore               # restart what earlier runs stopped
bareminimac --version
```

`bareminimac --all` accepts the recommendations: it stops exactly the items the app would pre-select, which `scan`
marks `selected`. Run `scan` first to preview them.

- It leaves Apple apps, root-owned daemons, **Caution** items and your **Always Keep** list alone, and never asks
  for a password.
- It ends with a list of everything still running that is not part of macOS, and why: kept, root-owned, not quit
  yet, started again, and so on. Apple apps are not listed.
- It never stops the terminal it runs in. Under `tmux` or `screen` it can only see the multiplexer, so add your
  terminal app to **Always Keep**.
- Apps still open after 10 seconds, usually because of unsaved changes, are left running. Add `--force-quit` to
  force quit them and lose that work. The app's own force-quit setting does not apply here.
- The exit status is 0 if everything stopped and 2 if something is still running.

## Building from a clone

The Swift toolchain is pinned in `mise.toml`. The macOS SDK comes from Xcode.

```sh
mise install
swift test
scripts/build-app.sh              # -> build/Bare Minimac.app (CLI at Contents/Helpers/bareminimac)
```

`scripts/build-app.sh debug` builds a debug app with developer hooks for testing the UI without clicking:

- `--scan` opens the window and scans.
- `--stop id,…` stops only the named items.
- `--snapshot-dir DIR` saves a PNG of each screen.

These hooks are left out of release builds.

## Releasing

1. Bump `AppVersion.current` in `Sources/BareMinimacCore/Version.swift` and commit.
2. Push a matching tag, e.g. `git tag v1.2.3 && git push origin v1.2.3`.

The `release` workflow then does the rest:

- tests, builds and packs the app (`scripts/package-release.sh`)
- publishes the GitHub Release
- regenerates `Formula/bareminimac.rb` (`scripts/write-formula.sh`) and pushes it to `main`
- installs from the tap on a clean runner and runs `brew test`, `brew audit` and the CLI

If the formula push fails, re-run the formula step from the Actions tab with the tag.

## Limitations

- Memory and CPU figures for root-owned processes cannot be read without root, so they show as "—".
- Some items come back by design: apps relaunched by another app, or XPC services started on demand. These are
  reported as respawned.
- Network throughput is a 2-second, system-wide sample, so other traffic on the machine can affect it.
