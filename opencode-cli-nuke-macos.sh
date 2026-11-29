#!/usr/bin/env bash
# opencode-cli-nuke-macos.sh
# Removes separately-installed OpenCode CLIs (mise, bun, npm, brew, cargo, curl)
# WITHOUT touching the OpenCode Desktop app, its staged CLI, or your data
# (sessions, DB, auth in ~/.local/share/opencode stay untouched).
#
# Optionally leaves a tiny shim on PATH that always execs the Desktop app's
# own staged CLI (newest version, resolved at runtime), so terminal
# `opencode` / `opencode api` / `opencode service` keep working and can
# never drift from the Desktop version again. It is NOT a second install.
#
# Usage:
#   ./opencode-cli-nuke-macos.sh [--dry-run] [--yes] [--no-shim]
#     --dry-run   show what would happen, change nothing
#     --yes       don't ask, proceed even if the Desktop app is running
#     --no-shim   skip the PATH shim
#
# Exit codes: 0 = done, 1 = aborted (Desktop missing / running), 2 = bad args.

set -euo pipefail

DRY_RUN=0
YES=0
SHIM=1

for arg in "$@"; do
  case "$arg" in
    --dry-run|-n) DRY_RUN=1 ;;
    --yes|-y)     YES=1 ;;
    --shim)       SHIM=1 ;;
    --no-shim)    SHIM=0 ;;
    -h|--help)
      sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown arg: $arg (try --help)" >&2; exit 2 ;;
  esac
done

say()   { printf '%s\n' "$*"; }
note()  { printf '  %s\n' "$*"; }
step()  { printf '\n==> %s\n' "$*"; }
run()   { if (( DRY_RUN )); then note "[dry-run] $*"; else "$@"; fi; }
runsh() { if (( DRY_RUN )); then note "[dry-run] $*"; else eval "$@"; fi; }

CLI_BASE="$HOME/Library/Application Support/ai.opencode.desktop/cli"
DATA_DIR="$HOME/.local/share/opencode"
SHIM_PATH="$HOME/.opencode/bin/opencode"

# newest staged CLI dir name, e.g. "2.4.1" (dir "2.4.1-arm64")
newest_staged_ver() {
  ls -1 "$1" 2>/dev/null \
    | grep -E '^[0-9]+(\.[0-9]+)+-' \
    | sed 's/-[^-]*$//' \
    | sort -t. -k1,1n -k2,2n -k3,3n | uniq | tail -1
}

step "Detecting OpenCode Desktop"
desktop_app=""
for p in "/Applications/OpenCode.app" "$HOME/Applications/OpenCode.app"; do
  [ -d "$p" ] && desktop_app="$p" && break
done

staged_cli=""; staged_ver=""
if [ -d "$CLI_BASE" ]; then
  v="$(newest_staged_ver "$CLI_BASE" || true)"
  if [ -n "${v:-}" ]; then
    bin="$(ls -d "$CLI_BASE/${v}"*/opencode-cli 2>/dev/null | head -1 || true)"
    [ -n "$bin" ] && staged_cli="$bin" && staged_ver="$v"
  fi
fi

if [ -n "$desktop_app" ]; then
  note "app:        $desktop_app"
else
  note "app:        NOT FOUND (/Applications or ~/Applications)"
fi
if [ -n "$staged_cli" ]; then
  note "staged CLI: v$staged_ver -> $staged_cli"
else
  note "staged CLI: NOT FOUND under $CLI_BASE"
fi

if [ -z "$staged_cli" ]; then
  say ""
  say "ABORT: no Desktop staged CLI found. The Desktop app is your fallback target;"
  say "launch OpenCode Desktop once (it stages its own CLI), then rerun this script."
  exit 1
fi
"$staged_cli" --version || true

desktop_running=0
pgrep -f "OpenCode.app/Contents/MacOS/OpenCode" >/dev/null 2>&1 && desktop_running=1

if (( desktop_running )) && ! (( YES )); then
  say ""
  say "ABORT: OpenCode Desktop is currently running."
  say "Quit it first (its background service holds the port and will restart anyway),"
  say "then rerun this script — or pass --yes to continue anyway."
  exit 1
fi
(( desktop_running )) && note "WARNING: Desktop is running; its service will be briefly stopped and restarted by the app."

step "Stopping background service (started by old CLI binaries)"
if [ -x "$staged_cli" ]; then
  run "$staged_cli" service stop || true
fi
runsh "pkill -f '(^|/)opencode(-cli)? serve --service' 2>/dev/null || true"

removed=0

step "Scanning CLI installation methods"

# --- mise ---
if command -v mise >/dev/null 2>&1; then
  vers="$(mise ls opencode 2>/dev/null | awk '$2 ~ /^[0-9]/ {print $2}' | sort -u || true)"
  if [ -n "$vers" ]; then
    say "mise: versions installed -> $(echo "$vers" | tr '\n' ' ')"
    for v in $vers; do
      run mise uninstall "opencode@$v" && removed=1
    done
    pins="$(grep -rlE '^[[:space:]]*opencode[[:space:]]*=' "$HOME/.config/mise" 2>/dev/null || true)"
    for f in $pins; do
      say "mise: commenting out version pin in $f (review it later; lines are just commented)"
      runsh "sed -i '' -E 's/^([[:space:]]*opencode[[:space:]]*=)/# \1/' '$f'"
    done
    run mise reshim
  else
    note "mise: no opencode installs"
  fi
fi

# --- bun ---
if command -v bun >/dev/null 2>&1 \
   && [ -d "$HOME/.bun/install/global/node_modules/@opencode/cli" ]; then
  say "bun: global @opencode/cli found"
  run bun remove -g @opencode/cli && removed=1
fi

# --- npm (v2 package and legacy v1 package) ---
if command -v npm >/dev/null 2>&1; then
  for pkg in "@opencode/cli" "opencode-ai"; do
    if npm ls -g "$pkg" --depth=0 >/dev/null 2>&1; then
      say "npm: global $pkg found"
      run npm uninstall -g "$pkg" && removed=1
    fi
  done
fi

# --- Homebrew ---
if command -v brew >/dev/null 2>&1 \
   && brew list --formula 2>/dev/null | grep -qx opencode; then
  say "brew: formula opencode found"
  run brew uninstall opencode && removed=1
fi

# --- cargo ---
if command -v cargo >/dev/null 2>&1 \
   && cargo install --list 2>/dev/null | grep -q '^opencode'; then
  say "cargo: opencode found"
  run cargo uninstall opencode && removed=1
fi

# --- curl installer (~/.opencode/bin/opencode) ---
# This path is reused as the shim location below, so the binary goes away
# but the PATH entry keeps working.
if [ -e "$SHIM_PATH" ]; then
  say "curl installer: $SHIM_PATH found (will be replaced by the Desktop shim)"
  run rm -f "$SHIM_PATH"
  removed=1
fi

if (( ! removed )) && (( ! DRY_RUN )); then
  note "no separately installed CLI found — nothing to uninstall"
fi

# --- PATH shim ---
if (( SHIM )); then
  step "Installing PATH shim at ~/.opencode/bin/opencode"
  say "The shim execs the newest CLI staged by OpenCode Desktop, so terminal and"
  say "Desktop always run the exact same binary — version mismatch becomes impossible."
  if (( DRY_RUN )); then
    note "[dry-run] would write $SHIM_PATH (chmod +x)"
  else
    mkdir -p "$HOME/.opencode/bin"
    cat > "$SHIM_PATH" <<'EOSHIM'
#!/bin/sh
# OpenCode CLI shim -> OpenCode Desktop's staged CLI (newest version).
# Generated by opencode-cli-nuke-macos.sh. Not a separate install: the
# Desktop app owns and updates this binary.
BASE="$HOME/Library/Application Support/ai.opencode.desktop/cli"
v=$(ls -1 "$BASE" 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+)+-' | sed 's/-[^-]*$//' \
    | sort -t. -k1,1n -k2,2n -k3,3n | uniq | tail -1)
bin=""
[ -n "$v" ] && bin=$(ls -d "$BASE/$v"*/opencode-cli 2>/dev/null | head -1)
if [ -z "$bin" ]; then
  echo "opencode: no OpenCode Desktop staged CLI under $BASE" >&2
  echo "  launch OpenCode Desktop once, then retry" >&2
  exit 1
fi
exec "$bin" "$@"
EOSHIM
    chmod +x "$SHIM_PATH"
    note "written: $SHIM_PATH"
  fi
  case ":$PATH:" in
    *":$HOME/.opencode/bin:"*) note "PATH: ~/.opencode/bin is on PATH ✓" ;;
    *) note "PATH: ~/.opencode/bin is NOT on PATH — add it to ~/.zshrc:"
       note "       export PATH=\"\$HOME/.opencode/bin:\$PATH\"" ;;
  esac
fi

# --- leftovers we don't manage ---
step "Checking for leftovers"
hash -r 2>/dev/null || true
leftover="$(command -v opencode 2>/dev/null || true)"
if [ -n "$leftover" ] && [ "$leftover" != "$SHIM_PATH" ]; then
  note "WARNING: 'opencode' still resolves to $leftover (unknown install method — left as is)"
fi
if [ -d "$HOME/.local/share/mise/installs/opencode" ]; then
  note "NOTE: ~/.local/share/mise/installs/opencode still exists (mise cache); safe to delete manually"
fi

# --- restart service ---
if (( ! DRY_RUN )) && ! pgrep -f "OpenCode.app/Contents/MacOS/OpenCode" >/dev/null 2>&1; then
  step "Starting background service on the Desktop's CLI"
  "$staged_cli" service start || true
fi

step "Done"
note "data untouched: $DATA_DIR (sessions, DB, auth)"
(( DRY_RUN )) && note "dry run — nothing was changed"
say ""
say "Verify with:"
say "  opencode --version       # should print the same version as the Desktop app"
say "  opencode service status"
