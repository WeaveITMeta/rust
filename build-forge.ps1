#Requires -Version 7.0
<#
.SYNOPSIS
  Builds the Forge codegen plugin (rustc_codegen_forge.dll) and the forge front end (forge.exe)
  from the pinned source, against the exact compiler weave reuses (official rustc 1.100.0).

.DESCRIPTION
  1. Host toolchain <WorkRoot>\host\<release>-dev: a copy of the official rustup toolchain plus the
     official rustc-dev component (tarball checked against forge\rustc-dev.psd1). The rustup
     toolchain itself is never modified (rustc-dev there would break make-toolchain.ps1).
  2. Source: a detached git worktree <WorkRoot>\src-<commit12>-<series hash> of -ForgeClone at
     forge\forge.lock.psd1's commit, with
     patches\forge\*.patch applied by `git am --3way` (API drift between Forge's target rustc and
     weave's 1.100.0 lives there, generated with git, never applied by hand).
  3. `cargo build --release --locked -p rustc_codegen_forge -p forge-tool` with that compiler
     (RUSTC_BOOTSTRAP=1 for rustc_private), into <WorkRoot>\target-<commit12>.
  Prints the plugin and forge.exe paths on the last two lines.
#>
[CmdletBinding()]
param(
    [string]$WorkRoot = 'C:\OpenSource\rust\build\forge',
    [string]$ForgeClone = 'C:\OpenSource\forge-src',
    [string]$Host_ = 'x86_64-pc-windows-msvc',
    [switch]$NoDownload,
    [int]$Jobs = 8
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
function Fail([string]$m) { throw "build-forge: $m" }
function Invoke-Git { & git.exe @args; if ($LASTEXITCODE -ne 0) { Fail "git $($args -join ' ') failed (exit $LASTEXITCODE)" } }

$lock = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'forge\forge.lock.psd1')
$dev = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'forge\rustc-dev.psd1')
$rel = $dev.Release
$pkg = $dev.Hosts[$Host_]; if (-not $pkg) { Fail "no rustc-dev entry for $Host_" }
New-Item -ItemType Directory -Force -Path (Join-Path $WorkRoot 'dl') | Out-Null

# 1. Host toolchain --------------------------------------------------------------------------
$hostTc = Join-Path $WorkRoot "host\$rel-dev"
if (-not (Test-Path (Join-Path $hostTc 'bin\rustc.exe'))) {
    $tar = Join-Path $WorkRoot "dl\$($pkg.File)"
    if (-not (Test-Path $tar)) {
        if ($NoDownload) { Fail "$tar missing and -NoDownload" }
        & curl.exe -sS -f -o $tar "https://static.rust-lang.org/dist/$($dev.Date)/$($pkg.File)"
        if ($LASTEXITCODE -ne 0) { Fail 'rustc-dev download failed' }
    }
    $sha = (Get-FileHash -Algorithm SHA256 $tar).Hash.ToLowerInvariant()
    if ($sha -ne $pkg.Sha256) { Fail "$tar sha256 $sha != $($pkg.Sha256)" }
    $official = Join-Path $env:USERPROFILE ".rustup\toolchains\$rel-$Host_"
    $vv = & (Join-Path $official 'bin\rustc.exe') -vV
    if (-not ($vv -contains "release: $rel")) { Fail "official $official is not $rel" }
    $x = Join-Path $WorkRoot 'dl\x'
    if (Test-Path $x) { Remove-Item $x -Recurse -Force }
    New-Item -ItemType Directory -Force $x | Out-Null
    & tar.exe -xf $tar -C $x; if ($LASTEXITCODE -ne 0) { Fail 'untar failed' }
    New-Item -ItemType Directory -Force $hostTc | Out-Null
    & robocopy.exe $official $hostTc /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP /MT:8 | Out-Null; if ($LASTEXITCODE -ge 8) { Fail 'copy official failed' }
    & robocopy.exe (Join-Path $x "$($pkg.File -replace '\.tar\.xz$','')\rustc-dev") $hostTc /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP /MT:8 | Out-Null; if ($LASTEXITCODE -ge 8) { Fail 'overlay rustc-dev failed' }
    $global:LASTEXITCODE = 0
    Remove-Item $x -Recurse -Force
}
$hostRustc = Join-Path $hostTc 'bin\rustc.exe'
$driver = @(Get-ChildItem (Join-Path $hostTc 'bin') -Filter 'rustc_driver-*.dll')[0].BaseName
if (-not (Test-Path (Join-Path $hostTc "lib\rustlib\$Host_\lib\lib$driver.rmeta"))) { Fail "rustc-dev in $hostTc does not match $driver" }
Write-Host "host toolchain: $hostTc ($driver)"

# 2. Source worktree -------------------------------------------------------------------------
$short = $lock.Commit.Substring(0, 12)
& git.exe -C $ForgeClone cat-file -e "$($lock.Commit)^{commit}" 2>$null
if ($LASTEXITCODE -ne 0) { Invoke-Git -C $ForgeClone fetch --no-tags origin "refs/tags/$($lock.Tag):refs/tags/$($lock.Tag)" }
$tagCommit = (& git.exe -C $ForgeClone rev-parse "$($lock.Tag)^{commit}")
if ($tagCommit -ne $lock.Commit) { Fail "tag $($lock.Tag) is $tagCommit, lock says $($lock.Commit) (tag moved?)" }
$patches = @(Get-ChildItem (Join-Path $PSScriptRoot 'patches\forge') -Filter '*.patch' -ErrorAction SilentlyContinue | Sort-Object Name)
# The worktree is named after the series too, so a changed or added patch never reuses a worktree
# made from another series.
$seriesId = ($patches | ForEach-Object { "$($_.Name) $((Get-FileHash -Algorithm SHA256 $_.FullName).Hash)" }) -join "`n"
$series = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($seriesId))).Substring(0, 8).ToLowerInvariant()
$src = Join-Path $WorkRoot "src-$short-$series"
if (-not (Test-Path $src)) {
    Invoke-Git -C $ForgeClone worktree add --detach $src $lock.Commit
    foreach ($p in $patches) {
        $env:GIT_COMMITTER_NAME = 'weave-toolchain'; $env:GIT_COMMITTER_EMAIL = 'weave-toolchain@localhost'; $env:GIT_COMMITTER_DATE = '1796000000 -0700'
        & git.exe -C $src am --3way --quiet $p.FullName
        $code = $LASTEXITCODE
        Remove-Item Env:GIT_COMMITTER_NAME, Env:GIT_COMMITTER_EMAIL, Env:GIT_COMMITTER_DATE
        if ($code -ne 0) {
            Write-Host "CONFLICT applying $($p.Name) on Forge $($lock.Tag):" -ForegroundColor Red
            & git.exe -C $src diff --name-only --diff-filter=U | ForEach-Object { Write-Host "  $_" }
            Fail "resolve in $src (git am --continue), then re-export with: git -C $src format-patch $($lock.Commit)..HEAD -o $(Join-Path $PSScriptRoot 'patches\forge')"
        }
    }
}
Write-Host "forge source: $src ($($lock.Tag) $short + $($patches.Count) patches, HEAD $(& git.exe -C $src rev-parse --short=12 HEAD))"

# 3. Build -----------------------------------------------------------------------------------
$tgt = Join-Path $WorkRoot "target-$short"
foreach ($v in 'RUSTFLAGS', 'CARGO_BUILD_RUSTFLAGS', 'CARGO_ENCODED_RUSTFLAGS', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'CARGO_TARGET_DIR', 'RUSTUP_TOOLCHAIN', 'CARGO_BUILD_TARGET') { Remove-Item "Env:$v" -ErrorAction SilentlyContinue }
$env:RUSTC = $hostRustc
$env:RUSTDOC = Join-Path $hostTc 'bin\rustdoc.exe'
$env:RUSTC_BOOTSTRAP = '1'
$env:CARGO_INCREMENTAL = '0'
$env:PATH = "$(Join-Path $hostTc 'bin');$env:PATH"   # build scripts that call rustc/cargo get this one, never a rustup proxy
Push-Location $src
try {
    & (Join-Path $hostTc 'bin\cargo.exe') build --release --locked -j $Jobs -p rustc_codegen_forge -p forge-tool --target-dir $tgt
    if ($LASTEXITCODE -ne 0) { Fail "cargo build failed (exit $LASTEXITCODE)" }
} finally { Pop-Location }
$plugin = Join-Path $tgt 'release\rustc_codegen_forge.dll'
$forge = Join-Path $tgt 'release\forge.exe'
foreach ($f in $plugin, $forge) { if (-not (Test-Path $f)) { Fail "missing $f" } }
"forge $($lock.Tag) $($lock.Commit) + $($patches.Count) patches; built $(Get-Date -Format o) with $hostRustc ($driver)" | Set-Content (Join-Path $tgt 'BUILD-INFO.txt') -Encoding utf8NoBOM
Write-Host $plugin
Write-Host $forge
