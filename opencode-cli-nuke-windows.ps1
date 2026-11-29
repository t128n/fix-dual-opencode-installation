<#
.SYNOPSIS
  opencode-cli-nuke-windows.ps1
  Removes separately-installed OpenCode CLIs (npm, bun, winget v1, scoop, curl)
  WITHOUT touching the OpenCode Desktop app, its staged CLI, or your data
  (sessions, DB, auth in ~/.local/share/opencode stay untouched).

.DESCRIPTION
  Optionally leaves a tiny shim on PATH (opencode.cmd + opencode.ps1) that always
  execs the Desktop app's own staged CLI (newest version, resolved at runtime),
  so terminal `opencode` keeps working and can never drift from the Desktop
  version again. It is NOT a second install.

  NOTE (WSL): if you also run OpenCode inside WSL, run the bash variant of this
  script inside the WSL distro as well; Windows processes can't manage it.

.USAGE
  .\opencode-cli-nuke-windows.ps1 [-DryRun] [-Yes] [-NoShim]
    -DryRun   show what would happen, change nothing
    -Yes      don't ask, proceed even if the Desktop app is running
    -NoShim   skip the PATH shim
#>
[CmdletBinding()]
param(
  [switch]$DryRun,
  [switch]$Yes,
  [switch]$NoShim
)

$ErrorActionPreference = 'Stop'

if (-not $env:APPDATA -or -not $env:LOCALAPPDATA) {
  Write-Error 'This script is for Windows: it needs %APPDATA% and %LOCALAPPDATA%. For macOS/Linux/WSL use opencode-cli-nuke-macos.sh.'
  exit 1
}

function Note($msg)  { Write-Host "  $msg" }
function Step($msg)  { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Do-Step {
  param([string]$Desc, [scriptblock]$Block)
  if ($DryRun) { Note "[dry-run] $Desc" } else { Invoke-Command -ScriptBlock $Block }
}

$cliBase  = Join-Path $env:APPDATA  'ai.opencode.desktop\cli'
$shimDir  = Join-Path $env:USERPROFILE '.opencode\bin'
$shimCmd  = Join-Path $shimDir 'opencode.cmd'
$shimPs1  = Join-Path $shimDir 'opencode.ps1'

function Get-StagedCli {
  # newest staged CLI dir, names like "2.4.1-x64", containing opencode-cli.exe
  if (-not (Test-Path $cliBase)) { return $null }
  $dirs = Get-ChildItem $cliBase -Directory -ErrorAction SilentlyContinue |
          Where-Object { Test-Path (Join-Path $_.FullName 'opencode-cli.exe') }
  if (-not $dirs) { return $null }
  $newest = $dirs | Sort-Object { ($_.Name -replace '-[^-]*$', '') -as [version] } |
            Select-Object -Last 1
  [pscustomobject]@{ Dir = $newest.FullName; Exe = (Join-Path $newest.FullName 'opencode-cli.exe') }
}

Step 'Detecting OpenCode Desktop'
$appPaths = @(
  (Join-Path $env:LOCALAPPDATA 'Programs\@opencodedesktop\OpenCode.exe'),
  (Join-Path $env:LOCALAPPDATA 'Programs\ai.opencode.desktop\OpenCode.exe'),
  (Join-Path $env:LOCALAPPDATA 'Programs\opencode\OpenCode.exe')
)
$desktopApp = $appPaths | Where-Object { Test-Path $_ } | Select-Object -First 1
$staged = Get-StagedCli

Note "app:        $(if ($desktopApp) { $desktopApp } else { 'NOT FOUND under LOCALAPPDATA\Programs' })"
Note "staged CLI: $(if ($staged) { "$($staged.Exe)" } else { "NOT FOUND under $cliBase" })"
if ($staged) { & $staged.Exe --version }

if (-not $staged) {
  Write-Host ''
  Write-Host 'ABORT: no Desktop staged CLI found. Launch OpenCode Desktop once (it stages'
  Write-Host 'its own CLI), then rerun this script.' -ForegroundColor Red
  exit 1
}

$desktopRunning = [bool](Get-Process OpenCode -ErrorAction SilentlyContinue)
if ($desktopRunning -and -not $Yes) {
  Write-Host ''
  Write-Host 'ABORT: OpenCode Desktop is currently running. Quit it first, then rerun' -ForegroundColor Red
  Write-Host 'this script - or pass -Yes to continue anyway.' -ForegroundColor Red
  exit 1
}
if ($desktopRunning) { Note 'WARNING: Desktop is running; its service will be briefly restarted by the app.' }

Step 'Stopping background service (started by old CLI binaries)'
Do-Step "service stop via staged CLI" { & $staged.Exe service stop 2>$null }
Do-Step "kill leftover serve --service processes" {
  Get-Process opencode-cli, opencode -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path -notlike '*ai.opencode.desktop*' } |
    Stop-Process -Force -ErrorAction SilentlyContinue
}

$removed = $false

Step 'Scanning CLI installation methods'

# --- npm (v2 package and legacy v1 package) ---
if (Get-Command npm -ErrorAction SilentlyContinue) {
  foreach ($pkg in '@opencode/cli', 'opencode-ai') {
    npm ls -g $pkg --depth=0 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
      Write-Host "npm: global $pkg found"
      Do-Step "npm uninstall -g $pkg" { npm uninstall -g $pkg 2>&1 | Out-Null }
      $removed = $true
    }
  }
}

# --- bun ---
$buGlobal = Join-Path $env:USERPROFILE '.bun\install\global\node_modules\@opencode\cli'
if ((Get-Command bun -ErrorAction SilentlyContinue) -and (Test-Path $buGlobal)) {
  Write-Host 'bun: global @opencode/cli found'
  Do-Step 'bun remove -g @opencode/cli' { bun remove -g @opencode/cli 2>&1 | Out-Null }
  $removed = $true
}

# --- winget: v1 CLI package only (SST.opencode). Desktop winget packages are left alone. ---
if (Get-Command winget -ErrorAction SilentlyContinue) {
  $w = winget list --id SST.opencode --exact --disable-interactivity 2>$null
  if ($LASTEXITCODE -eq 0 -and ($w -match 'SST\.opencode')) {
    Write-Host 'winget: v1 CLI package SST.opencode found'
    Do-Step 'winget uninstall SST.opencode' {
      winget uninstall --id SST.opencode --exact --disable-interactivity | Out-Null
    }
    $removed = $true
  } else {
    Note 'winget: no SST.opencode (v1 CLI) package'
    $deskPkg = winget list opencode 2>$null | Select-String 'opencode' | Select-String -NotMatch 'SST.opencode'
    if ($deskPkg) { Note "winget: other opencode packages found (Desktop?) - left alone: $($deskPkg -join '; ')" }
  }
}

# --- scoop ---
if ((Get-Command scoop -ErrorAction SilentlyContinue) -and
    (scoop list 2>$null | Select-String '^opencode\s')) {
  Write-Host 'scoop: opencode found'
  Do-Step 'scoop uninstall opencode' { scoop uninstall opencode 2>&1 | Out-Null }
  $removed = $true
}

# --- curl installer (~/.opencode/bin/opencode.exe); path is reused for the shim ---
$curlExe = Join-Path $shimDir 'opencode.exe'
if (Test-Path $curlExe) {
  Write-Host "curl installer: $curlExe found (will be replaced by the Desktop shim)"
  Do-Step "remove $curlExe" { Remove-Item $curlExe -Force }
  $removed = $true
}

# --- WindowsApps hardlink workaround (issue #59727 leftovers) ---
$waLink = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\opencode.exe'
if (Test-Path $waLink) {
  Write-Host "WindowsApps link: $waLink found (stale workaround)"
  Do-Step "remove $waLink" { Remove-Item $waLink -Force }
}

if (-not $removed -and -not $DryRun) { Note 'no separately installed CLI found - nothing to uninstall' }

# --- PATH shim ---
if (-not $NoShim) {
  Step "Installing PATH shim in $shimDir"
  Write-Host 'The shim execs the newest CLI staged by OpenCode Desktop, so terminal and'
  Write-Host 'Desktop always run the exact same binary - version mismatch becomes impossible.'
  Do-Step "write $shimPs1" {
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null
    @'
# OpenCode CLI shim -> OpenCode Desktop's staged CLI (newest version).
# Generated by opencode-cli-nuke-windows.ps1. Not a separate install:
# the Desktop app owns and updates this binary.
$base = Join-Path $env:APPDATA 'ai.opencode.desktop\cli'
$d = Get-ChildItem $base -Directory -ErrorAction SilentlyContinue |
     Where-Object { Test-Path (Join-Path $_.FullName 'opencode-cli.exe') } |
     Sort-Object { ($_.Name -replace '-[^-]*$', '') -as [version] } |
     Select-Object -Last 1
if (-not $d) {
  Write-Error "opencode: no OpenCode Desktop staged CLI under $base - launch OpenCode Desktop once, then retry"
  exit 1
}
& (Join-Path $d.FullName 'opencode-cli.exe') @args
exit $LASTEXITCODE
'@ | Set-Content -Path $shimPs1 -Encoding UTF8
    @'
@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%USERPROFILE%\.opencode\bin\opencode.ps1" %*
'@ | Set-Content -Path $shimCmd -Encoding ASCII
    Note "written: $shimPs1"
    Note "written: $shimCmd"
  }
  $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
  if ($userPath -split ';' -contains $shimDir) {
    Note 'PATH: ~/.opencode/bin is on PATH ✓'
  } else {
    Note "PATH: $shimDir is NOT on your user PATH. Add it with:"
    Note "[Environment]::SetEnvironmentVariable('Path', `"$shimDir;`$([Environment]::GetEnvironmentVariable('Path','User'))`", 'User')"
  }
}

# --- leftovers we don't manage ---
Step 'Checking for leftovers'
$left = Get-Command opencode -ErrorAction SilentlyContinue
if ($left -and ($left.Source -ne $shimCmd) -and ($left.Source -ne "$shimDir\opencode.exe")) {
  Note "WARNING: 'opencode' still resolves to $($left.Source) (unknown install method - left as is)"
}

# --- restart service ---
if (-not $DryRun -and -not (Get-Process OpenCode -ErrorAction SilentlyContinue)) {
  Step "Starting background service on the Desktop's CLI"
  & $staged.Exe service start 2>$null
}

Step 'Done'
Note 'data untouched: ~/.local/share/opencode (sessions, DB, auth)'
if ($DryRun) { Note 'dry run - nothing was changed' }
Write-Host ''
Write-Host 'Verify with:'
Write-Host '  opencode --version       # should print the same version as the Desktop app'
Write-Host '  opencode service status'
