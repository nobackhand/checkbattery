# BatteryPill

[![verify](https://github.com/nobackhand/checkbattery/actions/workflows/verify.yml/badge.svg)](https://github.com/nobackhand/checkbattery/actions/workflows/verify.yml)

BatteryPill shows how long your laptop battery will last, in a small pill that stays on your Windows desktop. It says "3h 8m", so you don't have to work it out from a percentage.

It is one small program for Windows 10 and 11. There is no installer and no account.

**[Download BatteryPill.exe](https://github.com/nobackhand/checkbattery/releases/latest/download/BatteryPill.exe)**

## Getting started

1. Put `BatteryPill.exe` in a folder where it can stay, such as one in your Documents. It keeps its settings file next to itself.
2. Double-click it. Windows will probably show a warning first; see below.
3. The pill appears on your desktop, and a battery icon near the clock.

Then:

- **Hover** over the pill for details: percentage, time left, power use and a small graph.
- **Click** it to switch between time, percentage, both, and watts.
- **Drag** it where you want it. It snaps to the screen edges.
- **Right-click** it for settings, battery health and Exit.

To have it there every time you sign in, turn on **Start with Windows** in Settings.

## The Windows warning

The first time you open BatteryPill, Windows may say **"Windows protected your PC"**. It does this for downloaded programs it doesn't know. BatteryPill has no digital signature, so Windows can't tell who made it. The warning doesn't mean a virus was found, and it doesn't mean the file was checked and found safe either.

If you got the file from the link above and want to run it, choose **More info**, then **Run anyway**. If you would rather look first, all the code is in this repository, and you can [build it yourself](#setup).

Two other things can happen:

- **Smart App Control**, a Windows 11 feature that is on in many new PCs, blocks unsigned programs completely. There is no "Run anyway", and BatteryPill won't run on that PC.
- **Antivirus programs** sometimes flag it, because it is packed with a tool (PS2EXE) that harmful programs have used too.

[DISTRIBUTION.md](DISTRIBUTION.md) has the background.

## Updating

When a new version is out, BatteryPill tells you once and adds a link to its menu. Download the new file, choose **Exit** from the pill's menu, put the new file in place of the old one, and start it. Your settings stay as long as it is in the same folder.

## Removing it

1. In Settings, turn off **Start with Windows** if you had turned it on. This removes the shortcut it added.
2. Right-click the pill and choose **Exit**.
3. Delete `BatteryPill.exe` and `BatteryWidget.config.json` next to it. If there is also a `BatteryWidget.config.json.corrupt`, delete that too.

Nothing else is left behind. If you already deleted the program with Start with Windows on, press Windows+R, enter `shell:startup`, and delete the BatteryPill shortcut there.

## What it stores and sends

- **Stored on your PC:** your settings, the pill's position, and the most recent battery readings for the graph, all in `BatteryWidget.config.json`.
- **Sent:** once a day it asks GitHub for the latest version number. GitHub sees that request the way it sees any visit, along with the version you have. No battery readings or settings are sent. You can turn this off with **Check for updates** in Settings.

## Features

- **Time left that stays steady**: the estimate is smoothed, so it doesn't jump each time the PC gets busy for a moment.
- **Power use in watts**: on battery, how much the PC is using right now, with the average and peak. While charging, how fast the battery is filling. Not every PC reports this.
- **Low battery warnings**: a red border at 15%, and a message at 10% and again at 5%.
- **Battery health**: how much of its original capacity the battery still holds. Middle-click the pill to open it.
- **Your look**: dark, light or automatic theme, 8 accent colors, 3 sizes. Animations and the playful status lines can be turned off.
- **Out of the way**: it can hide while a game or video is fullscreen.

# For developers

BatteryPill is written in PowerShell with WinForms and compiled to an `.exe` with PS2EXE.

## Setup

One command takes a fresh clone to a running widget:

```bash
./scripts/setup.sh
```

It checks prerequisites, installs the `ps2exe` dependency (bootstrapping TLS 1.2 and the NuGet provider that stock PowerShell 5.1 lacks), builds `BatteryPill-<version>.exe`, and launches it. It is idempotent — re-run it any time. Use `./scripts/setup.sh --no-run` to build without launching, and `--help` for usage.

The only prerequisites are Windows, Windows PowerShell 5.1 (`powershell.exe` on PATH), and a bash shell (Git Bash works). Everything else is installed for you.

## Usage

Quit from the tray icon's **Exit** item. To start it again afterwards, run the compiled executable (the version suffix comes from `$script:appVersion` in the source; end users grab the stable-named `BatteryPill.exe` from the [latest release](https://github.com/nobackhand/checkbattery/releases/latest/download/BatteryPill.exe) instead):
```powershell
.\BatteryPill-<version>.exe
```

To run the widget from source without building (assembles the `src/` modules to a staging file and runs it):
```powershell
powershell -ExecutionPolicy Bypass -File .\BatteryWidget.Run.ps1
```

To rebuild the executable on its own:
```powershell
.\Build.ps1
```

Quick battery status check via CLI:
```batch
CheckBattery.bat
```
or
```powershell
.\CheckBattery.ps1
```

## Verify

`scripts/verify.sh` is the single gate for this repo: it runs lint, the full test suite, and a real build, and exits nonzero if any stage fails. Run it before committing.

```bash
./scripts/verify.sh
```

It runs (cheapest signal first, each with a wall-clock timeout so the whole run stays well under 10 minutes):

1. **Lint** — `tools/check-source.ps1`: verifies every `src/*.ps1` module still carries its UTF-8 BOM, parse-checks each module plus the assembled whole and every shipped `.ps1`, runs PSScriptAnalyzer (settings in `PSScriptAnalyzerSettings.psd1`), checks that every `.ps1` is autoformatted, and runs the type gate (`tools/check-types.ps1`, below). The gate fails on **any** warning, so the build log stays warning-free — write new non-ASCII display characters as `[char]0xNNNN` rather than literals.
2. **Tests** — `scripts/run-tests.ps1`: runs every `tests/*.Tests.ps1`, each in its own `powershell.exe`.
3. **Build** — `Build.ps1`: assembles `src/*.ps1` and compiles the result to `BatteryPill-<version>.exe` with ps2exe.

Requires Windows PowerShell 5.1 (`powershell.exe` on PATH) and a bash shell (Git Bash works). Typical runtime on a dev machine is a few seconds.

To run just the tests, or one file:

```powershell
.\scripts\run-tests.ps1
.\scripts\run-tests.ps1 -Filter Formatting
```

Tests dot-source individual functions out of the assembled widget source via the PowerShell AST (`Import-WidgetFunction` in `tests/_harness.ps1`) — the script itself ends in a WinForms message loop, so it can never be dot-sourced whole.

### Formatting

House style is enforced by an autoformatter, so layout is never a review topic. If the lint stage reports unformatted files, fix them mechanically:

```powershell
.\tools\format-source.ps1           # rewrite every .ps1 in place
.\tools\format-source.ps1 -Check    # what verify.sh runs; exits 1 if anything is unformatted
```

It wraps PSScriptAnalyzer's `Invoke-Formatter` (K&R braces, 4-space indent, aligned hashtable assignments), preserves each file's UTF-8 BOM and line endings, and refuses to write a file whose token stream changed — a reformat can only move whitespace.

### Typing

PowerShell has no compiler, so signatures are held to a written standard instead:

```powershell
.\tools\check-types.ps1    # also run by the lint stage; exits 1 on any violation
```

It reads every `.ps1` with the AST and enforces four rules repo-wide, with no per-file allowlist:

1. **Typed parameters** — every parameter of every function, and of every script-level `param()` block, carries an explicit type constraint.
2. **Declared return type** — every function declares `[OutputType(...)]`; functions that emit nothing declare `[OutputType([void])]`.
3. **No blanket `[object]`** — rule 1 cannot be satisfied by typing everything `[object]`. A genuinely polymorphic parameter needs an `# any-typed: ...` comment on its own line or the line above, saying what it holds.
4. **Honest `[void]`** — a function declaring `[OutputType([void])]` must not `return` a value from its own body (returns inside nested functions and event-handler scriptblocks belong to those and are ignored). This is what keeps declared return types from drifting as the code changes.

## Release

Releases are one command. Bump `$script:appVersion` in `src/010-init.ps1`, commit, then:

```powershell
.\release.ps1
```

It refuses to run on a dirty tree or an already-released version, runs the full `scripts/verify.sh` gate, builds via `Build.ps1`, tags `v<version>`, pushes the tag, and creates the GitHub release with two assets: the versioned `BatteryPill-<version>.exe` and a stable-named `BatteryPill.exe`. The website's download button points at `.../releases/latest/download/BatteryPill.exe`, so it always serves the newest release without any site edit. Requires `git`, `gh` (authenticated), and bash on PATH.

## How it works

- **Data Retrieval**: Reads the battery through WMI (`Win32_Battery`, plus the charge and discharge rates in `root\WMI`) and .NET (`System.Windows.Forms.SystemInformation`).
- **Smoothing**: Implements an EMA formula (`R_EMA_t = α × R_raw_t + (1 - α) × R_EMA_(t-1)`) with α=0.15 by default (0.08 to 0.30, depending on how steady the rate is) to stabilize discharge/charge rates.
- **UI Rendering**: Uses WinForms for the windowing system and GDI+ for custom drawing of gradients, glass highlights, and rounded corners.
- **DPI Awareness**: Uses P/Invoke to call `SetProcessDPIAware()` so it is drawn sharply on scaled displays. With several monitors at different scales, Windows may blur it on some of them.
- **Single instance**: A per-session mutex allows one pill per signed-in user.

## Project structure

- `src/`: The widget source, split into ordered modules (`010-init.ps1` … `140-main.ps1`) that concatenate byte-exactly into the shipped script (`tools/_assemble.ps1`).
- `BatteryWidget.Run.ps1`: Runs the widget straight from `src/` without building.
- `Build.ps1`: Script that assembles `src/` and compiles it into a standalone `.exe` using `ps2exe`.
- `release.ps1`: One-command GitHub release (verify, build, tag, upload assets).
- `CheckBattery.ps1` / `.bat`: Standalone CLI scripts for battery status.
- `DISTRIBUTION.md`: SmartScreen/AV expectations for the unsigned exe and the signing/rewrite decision record.
- `scripts/`: `setup.sh` (one-command setup), `verify.sh` (the lint + tests + build gate), and `run-tests.ps1` (test runner).
- `tests/`: Test suite - `_harness.ps1` (assertions + AST function loader) plus `*.Tests.ps1` files.
- `tools/`: Dev harness - `check-source.ps1` (BOM + parse + PSScriptAnalyzer + formatting + typing gate), `format-source.ps1` (autoformatter), `check-types.ps1` (type gate), and `render-states.ps1` (headless renderer of popup/pill/settings states).
- `.github/workflows/`: CI - `verify.yml` runs `scripts/verify.sh` on windows-latest for every push and PR.
- `docs/`: Website files for the project landing page.
- `history/`: Archived mission records and evidence from past improvement loops (historical reference only).
