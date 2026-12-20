# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

<#
.SYNOPSIS
    brainframe-sync dev-environment setup and validation for Windows.

.DESCRIPTION
    The Windows counterpart to the Debian/Ubuntu playbook,
    ansible/dev-environment.yml. `make setup` runs whichever fits, so both
    keep the same tool checks and the same exit contract. What winget can
    install quickly (Node, uv, make) it installs; Flutter, Rust and the Android
    SDK it checks, and says how to set up:

        scripts\install.ps1            set up the environment (install missing
                                       tooling, fetch packages, wire git hooks)
        scripts\install.ps1 -Check     validate only; change nothing; exit
                                       non-zero if anything is missing

    Runs on Windows PowerShell 5.1 and PowerShell 7+. Keep this file plain
    ASCII: 5.1 reads a file without a byte-order mark in the local code page.
#>
[CmdletBinding()]
param(
    [switch]$Check
)

Set-StrictMode -Version Latest

# Native tools (git, node, flutter, dart, npm, pre-commit) write progress and
# notices to stderr. Under 'Stop', Windows PowerShell 5.1 turns any such line
# into a terminating error, so leave this at 'Continue' and test
# $LASTEXITCODE instead.
$ErrorActionPreference = 'Continue'

# Decode native-tool output as UTF-8, so Flutter's bullets don't turn into
# mojibake on the default OEM code page.
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$NodeMinMajor = 20   # markdownlint-cli2 needs Node 20+ (uses the regex /v flag)

# ---- output helpers ------------------------------------------------------
function Write-Ok   { param([string]$Msg) Write-Host '  ok   ' -ForegroundColor Green  -NoNewline; Write-Host $Msg }
function Write-Warn { param([string]$Msg) Write-Host '  warn ' -ForegroundColor Yellow -NoNewline; Write-Host $Msg }
function Write-Fail { param([string]$Msg) Write-Host '  fail ' -ForegroundColor Red    -NoNewline; Write-Host $Msg }
function Write-Hint { param([string]$Msg) Write-Host "       $Msg"                      -ForegroundColor DarkGray }

$script:Problems = 0
function Add-Problem { $script:Problems++ }

function Test-Cmd {
    param([string]$Name)
    [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

# Add the PATH entries an installer has just saved to this session, which still
# has the PATH it started with.
function Update-SessionPath {
    foreach ($scope in @('Machine', 'User')) {
        foreach ($dir in ([string][Environment]::GetEnvironmentVariable('Path', $scope) -split ';')) {
            if ($dir -and ($env:PATH -split ';') -notcontains $dir) { $env:PATH += ";$dir" }
        }
    }
}

# Put a directory on PATH, for this session and for good. Not with setx, which
# cuts the value off at 1024 characters. The registry value is read unexpanded,
# so entries such as %USERPROFILE%\bin stay as they are.
function Add-ToPath {
    param([string]$Dir)
    if (($env:PATH -split ';') -notcontains $Dir) { $env:PATH += ";$Dir" }
    $saved = @(foreach ($scope in @('Machine', 'User')) {
        [string][Environment]::GetEnvironmentVariable('Path', $scope) -split ';' | ForEach-Object { $_.TrimEnd('\') }
    })
    if ($saved -contains $Dir.TrimEnd('\')) { return }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
    try {
        $raw = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        $new = (@($raw.TrimEnd(';'), $Dir) | Where-Object { $_ }) -join ';'
        $key.SetValue('Path', $new, [Microsoft.Win32.RegistryValueKind]::ExpandString)
    }
    finally { $key.Close() }
    # Deleting a variable, even one that does not exist, announces the change,
    # so terminals opened from now on see it.
    [Environment]::SetEnvironmentVariable('BRAINFRAME_SYNC_SETUP', [NullString]::Value, 'User')
    Write-Ok "added $Dir to your PATH"
    $script:PathChanged = $true
}
$script:PathChanged = $false

# Install a package, unless -Check was given or there is no winget. Its output
# stays visible: it may ask you to accept its terms. The caller tests for the
# tool afterwards, which says more than winget's exit code.
function Install-WithWinget {
    param([string]$Id)
    if ($Check -or -not (Test-Cmd winget)) { return }
    Write-Warn "installing $Id via winget..."
    winget install --id $Id --exact --source winget
    Update-SessionPath
    $script:PathChanged = $true
}

# ---- 0. must be inside the repo -----------------------------------------
git rev-parse --is-inside-work-tree 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Fail 'Not inside a git repository: run this from your brainframe-sync checkout.'
    exit 1
}
$Root = (git rev-parse --show-toplevel).Trim()
Set-Location $Root
Write-Host 'brainframe-sync environment check' -ForegroundColor White -NoNewline
Write-Host "  ($Root)"

# ---- 1. Node >= 20 -------------------------------------------------------
if (-not (Test-Cmd node)) { Install-WithWinget 'OpenJS.NodeJS.LTS' }
if (-not (Test-Cmd node)) {
    Write-Fail 'node not found.'
    Write-Hint "Install Node ${NodeMinMajor}+:  winget install OpenJS.NodeJS.LTS"
    Add-Problem
}
else {
    $nodeVer = (node -v).Trim()
    $nodeMajor = 0
    [int]::TryParse($nodeVer.TrimStart('v').Split('.')[0], [ref]$nodeMajor) | Out-Null
    if ($nodeMajor -lt $NodeMinMajor) {
        Write-Fail "node $nodeVer is too old: need ${NodeMinMajor}+."
        Write-Hint 'Install a newer LTS:  winget install OpenJS.NodeJS.LTS  (then restart the shell)'
        Add-Problem
    }
    else {
        Write-Ok "node $nodeVer"
    }
}

# ---- 2. Flutter and its Dart --------------------------------------------
# Not installed from here, since it's a large SDK; only checked. The versions
# come from .github/workflows/ci.yml, which is the real gate: another version
# formats files differently. A library can't pin Flutter in pubspec.yaml the
# way an app can, since every app using the package would be held to it.
$ci = Get-Content -LiteralPath '.github\workflows\ci.yml' -Raw
$FlutterPin = [regex]::Match($ci, 'flutter-version:\s*([0-9.]+)').Groups[1].Value
$DartPin = [regex]::Match($ci, 'sdk:\s*([0-9.]+)').Groups[1].Value
$FlutterOk = $false
if (-not ($FlutterPin -and $DartPin)) {
    Write-Fail '.github\workflows\ci.yml names no Flutter or Dart version.'
    Add-Problem
}
elseif (Test-Cmd flutter) {
    # A new SDK prints its own download progress before the JSON.
    $flutterJson = (flutter --version --machine 2>$null) -join "`n"
    $flutterVer = [regex]::Match($flutterJson, '"frameworkVersion":\s*"([^"]+)"').Groups[1].Value
    $dartVer = [regex]::Match($flutterJson, '"dartSdkVersion":\s*"([0-9.]+)').Groups[1].Value
    if ($flutterVer -eq $FlutterPin -and $dartVer -eq $DartPin) {
        Write-Ok "Flutter $flutterVer, Dart $dartVer"
        $FlutterOk = $true
    }
    else {
        if (-not $flutterVer) { $flutterVer = 'of an unknown version' }
        $flutterRoot = Split-Path (Split-Path (Get-Command flutter | Select-Object -First 1).Source)
        Write-Fail "Flutter $flutterVer found, but ci.yml pins Flutter $FlutterPin with Dart $DartPin."
        Write-Hint "git -C `"$flutterRoot`" fetch origin tag $FlutterPin"
        Write-Hint "git -C `"$flutterRoot`" checkout $FlutterPin"
        Add-Problem
    }
}
else {
    Write-Fail 'flutter not found: the checks and the git hooks need it.'
    Write-Hint "git clone --depth 1 --branch $FlutterPin https://github.com/flutter/flutter.git `"$HOME\flutter`""
    Write-Hint "then add $HOME\flutter\bin to your PATH, reopen the terminal and re-run this script"
    Add-Problem
}

# ---- 2a. Developer Mode --------------------------------------------------
# Flutter links each plugin into the project, and Windows lets an ordinary user
# create symlinks only in Developer Mode. Without it, `flutter pub get` fails
# in brainframe_sync_flutter.
$devMode = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' `
    -Name AllowDevelopmentWithoutDevLicense -ErrorAction SilentlyContinue
$DevModeOk = [bool]($devMode -and $devMode.AllowDevelopmentWithoutDevLicense -eq 1)
if ($DevModeOk) {
    Write-Ok 'Developer Mode is on'
}
else {
    Write-Fail 'Developer Mode is off: Flutter needs it to link plugins.'
    Write-Hint 'Turn it on in the window this opens:  start ms-settings:developers'
    Add-Problem
}

# ---- 3. markdownlint-cli2 ------------------------------------------------
$mdlOk = $false
if (Test-Cmd markdownlint-cli2) {
    markdownlint-cli2 --version 2>&1 | Out-Null
    $mdlOk = ($LASTEXITCODE -eq 0)
}
if ($mdlOk) {
    $verLine = (markdownlint-cli2 --version 2>$null | Select-Object -First 1)
    $m = [regex]::Match($verLine, 'v[0-9.]+')
    $ver = if ($m.Success) { $m.Value } else { 'present' }
    Write-Ok "markdownlint-cli2 $ver"
}
elseif ($Check) {
    Write-Fail 'markdownlint-cli2 not available.'
    Write-Hint 'npm install -g markdownlint-cli2'
    Add-Problem
}
elseif (Test-Cmd npm) {
    Write-Warn 'markdownlint-cli2 missing: installing via npm...'
    npm install -g markdownlint-cli2 2>&1 | Out-Null
    $npmOk = ($LASTEXITCODE -eq 0)
    # On Windows npm puts global commands in the prefix itself, not in bin.
    $npmPrefix = [string](npm prefix -g 2>$null | Select-Object -Last 1)
    if ($npmOk -and $npmPrefix) { Add-ToPath $npmPrefix.Trim() }
    if ($npmOk -and (Test-Cmd markdownlint-cli2)) {
        Write-Ok 'markdownlint-cli2 installed'
    }
    else {
        Write-Fail 'npm install of markdownlint-cli2 failed: install it manually.'
        Add-Problem
    }
}
else {
    Write-Fail 'markdownlint-cli2 missing, and npm not found to install it.'
    Add-Problem
}

# ---- 4. pre-commit -------------------------------------------------------
function Install-PreCommit {
    # Prefer uv (self-contained, manages its own tool bin), then pipx, then a
    # Python pip. The bare `pip` command is often absent on Windows even when
    # Python is installed, so fall back to `python -m pip` and the `py` launcher.
    if (Test-Cmd uv) {
        uv tool install pre-commit 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { return $false }
        $uvBin = [string](uv tool dir --bin 2>$null | Select-Object -Last 1)
        if ($uvBin) { Add-ToPath $uvBin.Trim() }
        return $true
    }
    elseif (Test-Cmd pipx)   { pipx install pre-commit                 2>&1 | Out-Null; return ($LASTEXITCODE -eq 0) }
    elseif (Test-Cmd pip)    { pip install --user pre-commit           2>&1 | Out-Null; return ($LASTEXITCODE -eq 0) }
    elseif (Test-Cmd python) { python -m pip install --user pre-commit 2>&1 | Out-Null; return ($LASTEXITCODE -eq 0) }
    elseif (Test-Cmd py)     { py -m pip install --user pre-commit     2>&1 | Out-Null; return ($LASTEXITCODE -eq 0) }
    else                     { return $false }
}
if (Test-Cmd pre-commit) {
    $pcVer = ((pre-commit --version) -split '\s+')[1]
    Write-Ok "pre-commit $pcVer"
}
elseif ($Check) {
    Write-Fail 'pre-commit not installed.'
    Write-Hint 'Easiest on Windows:  winget install astral-sh.uv  then  uv tool install pre-commit'
    Write-Hint 'Or with Python:  py -m pip install --user pre-commit'
    Add-Problem
}
else {
    Write-Warn 'pre-commit missing: installing...'
    if (-not (Test-Cmd uv)) { Install-WithWinget 'astral-sh.uv' }
    if ((Install-PreCommit) -and (Test-Cmd pre-commit)) {
        Write-Ok 'pre-commit installed'
    }
    else {
        Write-Fail 'could not install pre-commit automatically (no uv, pipx, pip or python found, or it landed off PATH).'
        Write-Hint 'Easiest on Windows:  winget install astral-sh.uv  then re-run this script.'
        Write-Hint 'If you installed via pip --user, add its Scripts dir to PATH, then re-run.'
        Add-Problem
    }
}

# ---- 5. repo config files ------------------------------------------------
foreach ($f in @('.pre-commit-config.yaml', '.markdownlint-cli2.jsonc')) {
    if (Test-Path -LiteralPath $f) { Write-Ok "found $f" } else { Write-Fail "missing $f"; Add-Problem }
}

# ---- 6. wire the git hooks ----------------------------------------------
# pre-commit stage: markdownlint, dart format, dart and flutter analyze.
# pre-push stage: the tests and the coverage gate. The hooks dir comes from
# git, so it honors core.hooksPath and resolves inside a worktree, where .git is
# a file rather than a directory.
$HooksDir = (git config --get core.hooksPath 2>$null)
if (-not $HooksDir) { $HooksDir = git rev-parse --git-path hooks 2>$null }
$HooksDir = if ($HooksDir) { $HooksDir.Trim() } else { '' }

if (Test-Cmd pre-commit) {
    if ($Check) {
        foreach ($hook in @('pre-commit', 'pre-push')) {
            $hookFile = Join-Path $HooksDir $hook
            if ((Test-Path -LiteralPath $hookFile) -and
                (Select-String -LiteralPath $hookFile -Pattern 'pre-commit' -Quiet)) {
                Write-Ok "git $hook hook installed"
            }
            else {
                Write-Fail "git $hook hook not installed."
                Write-Hint 'pre-commit install --hook-type pre-commit --hook-type pre-push'
                Add-Problem
            }
        }
    }
    else {
        pre-commit install --hook-type pre-commit --hook-type pre-push 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) {
            Write-Ok 'git pre-commit and pre-push hooks installed'
        }
        else {
            Write-Fail 'pre-commit install failed.'
            Add-Problem
        }
    }
}

# ---- 7. make ------------------------------------------------------------
# The Makefile is the way in: `make` lists the targets, `make check` runs what
# CI runs. It needs GNU make 4: the GnuWin32 package is 3.81, too old for its
# multi-line recipes. Run it from Git Bash, which supplies the shell.
$MakeMinMajor = 4
$MakeInstall = 'winget install --id ezwinports.make -e'
if (-not (Test-Cmd make)) { Install-WithWinget 'ezwinports.make' }
if (Test-Cmd make) {
    $makeLine = [string](make --version 2>$null | Select-Object -First 1)
    if ($makeLine -match '^GNU Make (\d+)' -and [int]$Matches[1] -ge $MakeMinMajor) {
        Write-Ok "$makeLine (run it from Git Bash)"
    }
    else {
        Write-Fail "the make on PATH is not GNU make ${MakeMinMajor} or newer: $makeLine"
        Write-Hint "Found at $((Get-Command make).Source)"
        Write-Hint "Remove it or move it later on PATH, then:  $MakeInstall"
        Add-Problem
    }
}
else {
    Write-Fail 'make not found: the Makefile is how the checks run.'
    Write-Hint "$MakeInstall   (then reopen your terminals)"
    Add-Problem
}

# ---- 8. optional tools ---------------------------------------------------
# Neither is needed for the checks, so each is a warning.
#
# Rust runs the partner in `make interop`; snow, the partner, needs 1.87 or
# later. On Windows it links with the Visual Studio C++ build tools, which
# rustup offers to install.
$toml = Get-Content -LiteralPath 'tool\noise_interop\Cargo.toml' -Raw
$RustMin = [regex]::Match($toml, 'rust-version = "([0-9.]+)"').Groups[1].Value
$rustVer = ''
if (Test-Cmd rustc) {
    $rustVer = [regex]::Match([string](rustc --version 2>$null), '[0-9]+\.[0-9]+\.[0-9]+').Value
}
if ($rustVer -and [version]$rustVer -ge [version]$RustMin) {
    Write-Ok "Rust $rustVer (for make interop)"
}
else {
    if (-not $rustVer) { $rustVer = 'none' }
    Write-Warn "Rust $RustMin or later not found (found: $rustVer): only make interop needs it."
    Write-Hint 'winget install --id Rustlang.Rustup -e   then follow its prompts for the C++ build tools'
}

# The Android SDK builds the plugin's example app (`make example-apk`).
$androidSdk = ''
if ($FlutterOk) {
    $flutterConfig = (flutter config --machine 2>$null) -join "`n"
    $androidSdk = [regex]::Match($flutterConfig, '"android-sdk":\s*"([^"]+)"').Groups[1].Value
}
if (-not $androidSdk) { $androidSdk = [string]$env:ANDROID_HOME }
if ($androidSdk) {
    Write-Ok "Android SDK at $androidSdk (for make example-apk)"
}
else {
    Write-Warn 'Android SDK not found: only make example-apk needs it.'
    Write-Hint 'Install Android Studio, then run: flutter doctor'
}

# ---- 9. the packages -----------------------------------------------------
# pubspec.lock is not committed, since this is a library: each app that uses
# it resolves its own versions. So each package is fetched when its package
# map is missing or older than its pubspec.yaml.
$Packages = @(
    @{ Dir = '.';                              Tool = 'dart' },
    @{ Dir = 'brainframe_sync_flutter';         Tool = 'flutter' },
    @{ Dir = 'brainframe_sync_flutter\example'; Tool = 'flutter' }
)
foreach ($package in $Packages) {
    $map = Join-Path $package.Dir '.dart_tool\package_config.json'
    $spec = Join-Path $package.Dir 'pubspec.yaml'
    $fresh = (Test-Path -LiteralPath $map) -and
        ((Get-Item -LiteralPath $map).LastWriteTime -gt (Get-Item -LiteralPath $spec).LastWriteTime)
    if ($fresh) {
        Write-Ok "packages fetched in $($package.Dir)"
    }
    elseif ($Check) {
        Write-Fail "packages not fetched in $($package.Dir)."
        Write-Hint "cd $($package.Dir); $($package.Tool) pub get"
        Add-Problem
    }
    elseif (-not ($FlutterOk -and $DevModeOk)) {
        Write-Fail "packages not fetched in $($package.Dir): fix Flutter and Developer Mode above first."
        Add-Problem
    }
    else {
        Write-Warn "fetching the packages in $($package.Dir)..."
        Push-Location $package.Dir
        $pubGet = & $package.Tool pub get 2>&1
        $pubOk = ($LASTEXITCODE -eq 0)
        Pop-Location
        if ($pubOk) {
            Write-Ok "packages fetched in $($package.Dir)"
        }
        else {
            Write-Fail "$($package.Tool) pub get failed in $($package.Dir):"
            $pubGet | Select-Object -Last 8 | ForEach-Object { Write-Hint "$_" }
            Add-Problem
        }
    }
}

# ---- summary -------------------------------------------------------------
Write-Host ''
if ($script:PathChanged) {
    Write-Hint 'Close and reopen your terminals, Git Bash and your editor included, to pick up what was installed.'
}
if ($script:Problems -eq 0) {
    Write-Host 'Environment ready.' -ForegroundColor Green -NoNewline
    Write-Host ' Lint + analyze on commit, tests + coverage gate on push.'
    Write-Hint 'Run every check now, from Git Bash:  make check'
    exit 0
}
Write-Host "$($script:Problems) issue(s) need attention" -ForegroundColor Red -NoNewline
Write-Host ' - see the fixes above.'
exit 1
