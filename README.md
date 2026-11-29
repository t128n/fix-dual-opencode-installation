# fix-dual-opencode-installation

Migration scripts that remove a separately installed OpenCode CLI **without
breaking OpenCode Desktop** — and leave terminal `opencode` working forever by
pointing it at the Desktop app's own CLI.

## The problem

OpenCode Desktop and an OpenCode CLI share **one background service**
(`127.0.0.1:49374` by default). Any client that touches the service kills it
whenever the versions differ — *in both directions, silently, with no prompt*
(`service.ensure` uses `mismatch: "replace"`). The TUI splash even renders a
downgrade as `OpenCode updated to <older version>`.

Combined with version drift between installs, this produces:

- Terminal sessions that "downgrade" themselves (e.g. 2.3.0 → 2.0.1) and break
- Desktop losing the connection to the background service
- "OpenCode updated to X" messages that are actually downgrades
- Breakage from older binaries opening a schema-migrated `opencode.db`

Drift happens because the Desktop app auto-updates while package-managed CLIs
(mise, brew, a pinned npm/bun version) don't — and `opencode upgrade` cannot
detect several install methods, so the CLI never catches up.

Tracked upstream:

- https://github.com/anomalyco/opencode/issues/55429 — bare `opencode` silently replaces a Desktop-deployed service
- https://github.com/anomalyco/opencode/issues/60796 — TUI and Desktop flap the shared service
- https://github.com/anomalyco/opencode/issues/50672 — hardcoded port 49374 lockout (the "Desktop IPC handler failed" error)

## The fix

**One binary owns everything: the Desktop app's staged CLI.**

The Desktop app stages its own CLI copy (`.../ai.opencode.desktop/cli/<version>/`)
and runs the background service from it. These scripts uninstall every
separately-installed CLI, then install a tiny shim on `PATH` that resolves the
*newest staged* CLI at runtime. Terminal and Desktop always run the exact same
binary, which the Desktop app keeps updated — version mismatch becomes
impossible, and the shim is not a second install that can drift.

## What the scripts do

1. Detect the Desktop app and its staged CLI (abort if neither exists — that is
   the "no fallback target" scenario)
2. Stop the background service and kill orphaned `serve --service` processes
   (this is what causes the *"Desktop IPC handler failed" / "Timed out waiting
   for the background service to start"* error if you skip it)
3. Detect and uninstall the CLI from every supported install method
4. Install the PATH shim (skippable with `--no-shim`)
5. Restart the background service on the Desktop's CLI and verify

### Supported CLI install methods

| Script | CLI install methods handled |
|---|---|
| `opencode-cli-nuke-macos.sh` (bash) | mise, bun, npm (`@opencode/cli`, legacy `opencode-ai`), Homebrew, cargo, curl installer (`~/.opencode/bin`) |
| `opencode-cli-nuke-windows.ps1` (PowerShell) | npm, bun, winget (v1 `SST.opencode` only — Desktop packages are left alone), scoop, curl installer (`~/.opencode/bin`) |

### Supported Desktop install methods (detected, never touched)

| Script | Desktop detection |
|---|---|
| macOS | `/Applications/OpenCode.app` or `~/Applications/OpenCode.app` + staged CLI under `~/Library/Application Support/ai.opencode.desktop/cli/` |
| Windows | `%LOCALAPPDATA%\Programs\@opencodedesktop`, `...\ai.opencode.desktop`, `...\opencode` + staged CLI under `%APPDATA%\ai.opencode.desktop\cli\` |

## Usage

### Run directly (no clone)

Run a dry run first — it prints everything it *would* do and changes nothing.

**macOS (bash):**

```bash
# dry run
curl -fsSL https://raw.githubusercontent.com/t128n/fix-dual-opencode-installation/main/opencode-cli-nuke-macos.sh | bash -s -- --dry-run
# then, for real:
curl -fsSL https://raw.githubusercontent.com/t128n/fix-dual-opencode-installation/main/opencode-cli-nuke-macos.sh | bash -s --
```

**Windows (PowerShell):**

```powershell
# dry run
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/t128n/fix-dual-opencode-installation/main/opencode-cli-nuke-windows.ps1))) -DryRun
# then, for real:
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/t128n/fix-dual-opencode-installation/main/opencode-cli-nuke-windows.ps1)))
```

(The `scriptblock` pattern exists so you can pass flags like `-DryRun` /
`-Yes`; the plain `irm <url> | iex` form also works but can't take arguments.)

**Linux / WSL (bash):** same `curl … | bash -s --` command as macOS.

### Or clone and run locally

```bash
# macOS
./opencode-cli-nuke-macos.sh --dry-run
# then, for real:
./opencode-cli-nuke-macos.sh
```

```powershell
# Windows
.\opencode-cli-nuke-windows.ps1 -DryRun
# then, for real:
.\opencode-cli-nuke-windows.ps1
```

Flags:

| Flag | Effect |
|---|---|
| `--dry-run` / `-DryRun` | print the plan, change nothing |
| `--yes` / `-Yes` | proceed even though the Desktop app is running (otherwise the script aborts and asks you to quit it first) |
| `--no-shim` / `-NoShim` | skip the PATH shim |

The scripts abort by default if the Desktop app is running, because its
background service holds the port and should be restarted cleanly.

## What is never touched

- `~/.local/share/opencode` — sessions, database, auth (both platforms)
- The Desktop app itself, its staged CLI, and its settings
- Any Desktop winget package on Windows

## After running

```bash
opencode --version        # must print the same version as the Desktop app
opencode service status
```

Notes:

- **macOS shim**: lives at `~/.opencode/bin/opencode` (the curl installer's
  canonical path). If that dir is not on your `PATH`, the script tells you the
  line to add to your shell rc.
- **Windows shim**: lives at `~/.opencode/bin/opencode.cmd` + `opencode.ps1`.
  If that dir is not on your user `PATH`, the script prints the exact
  `SetEnvironmentVariable` command to add it.
- **WSL**: if you also run OpenCode inside WSL, run the bash script *inside the
  distro* as well; Windows processes cannot manage the WSL side.
- mise version pins (e.g. `opencode = "2.3.0"` in `mise` config) are commented
  out, not deleted, so you can review and restore them.

## FAQ

**I uninstalled the CLI and now Desktop shows an IPC / "can't connect" error.**
That's the orphaned-service scenario: the old CLI's `serve --service` process
(or a stale registration) survived the uninstall and holds the hardcoded port
49374. Fix: quit the Desktop app, kill any leftover `opencode`/`opencode-cli`
process (or run this script, which does it for you), then reopen the app.

**Can I just run Desktop-only with no CLI at all?**
You can, but nothing shells out to `opencode` on `PATH` — desktop does not
register a command there. The shim solves this with zero extra installs.

**Why not keep two installs in sync manually?**
Because every version difference — even a *downgrade* — makes whichever client
touches the service last kill and replace it, silently. Manual sync always
loses that race eventually.
