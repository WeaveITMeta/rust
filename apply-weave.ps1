#Requires -Version 7.0
<#
.SYNOPSIS
  Creates a fresh rust-lang/rust worktree at an upstream tag and applies the weave patch series
  with `git am --3way`. No file is edited by hand.

.DESCRIPTION
  1. Resolves -UpstreamTag in -RustRepo (with -Fetch, runs `git fetch upstream tag <tag>` first).
  2. `git worktree add --detach <Worktree> <tag commit>` (refuses an existing path).
  3. Applies patches\weave\*.patch one at a time with `git am --3way`, each with the committer
     name, e-mail and date recorded in patches\weave\series.tsv, so that on the original base the
     resulting commits are byte-identical to the originals (checked at the end).
  4. On a conflict: stops, prints the patch, the conflicted paths and how to continue, and exits 2.
     The worktree is left in the `git am` state so the conflict can be resolved and exported as a
     new series (see export-weave.ps1).
  5. Initializes the submodules the std build needs (library/backtrace) from the local module
     store of -RustRepo, without a network fetch.
  6. Copies the build config and make-toolchain.ps1 into <Worktree>\.weave\.

  Re-running with a newer -UpstreamTag is the upstream path.

.EXAMPLE
  pwsh -File apply-weave.ps1 -UpstreamTag 1.100.0 -Worktree C:\OpenSource\rust\build\forge-wt\weave-1.100.0
#>
[CmdletBinding()]
param(
    [string]$UpstreamTag,
    [Parameter(Mandatory)][string]$Worktree,
    [string]$RustRepo = 'C:\OpenSource\rust',
    [string]$Config = (Join-Path $PSScriptRoot 'config\weave-v3.psd1'),
    [switch]$Fetch
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
function Fail([string]$m, [int]$code = 1) { Write-Host "apply-weave: $m" -ForegroundColor Red; exit $code }
function Invoke-Git { & git.exe @args; if ($LASTEXITCODE -ne 0) { Fail "git $($args -join ' ') failed (exit $LASTEXITCODE)" } }

$cfg = Import-PowerShellDataFile -LiteralPath $Config
if (-not $UpstreamTag) { $UpstreamTag = $cfg.UpstreamTag }
$Worktree = [IO.Path]::GetFullPath($Worktree)
if (Test-Path -LiteralPath $Worktree) { Fail "$Worktree already exists; pick a new path (worktrees are never reused)" }

if ($Fetch) { Invoke-Git -C $RustRepo fetch --no-tags upstream "refs/tags/${UpstreamTag}:refs/tags/${UpstreamTag}" }
$base = (& git.exe -C $RustRepo rev-parse --verify --quiet "$UpstreamTag^{commit}")
if ($LASTEXITCODE -ne 0 -or -not $base) { Fail "tag $UpstreamTag not found in $RustRepo (use -Fetch)" }
Write-Host "base: $UpstreamTag = $base"

Invoke-Git -C $RustRepo worktree add --detach $Worktree $base

$seriesDir = Join-Path $PSScriptRoot 'patches\weave'
$rows = @(Get-Content -LiteralPath (Join-Path $seriesDir 'series.tsv') | Where-Object { $_ -and -not $_.StartsWith('#') } | ForEach-Object {
    $f = $_ -split "`t"; [pscustomobject]@{ Patch = $f[0]; Original = $f[1]; Name = $f[2]; Email = $f[3]; Date = $f[4] } })
$onPatches = @(Get-ChildItem -LiteralPath $seriesDir -Filter '*.patch' | Sort-Object Name | ForEach-Object Name)
if (Compare-Object $onPatches @($rows.Patch)) { Fail 'series.tsv and patches\weave\*.patch disagree' }

$applied = 0
foreach ($r in $rows) {
    $env:GIT_COMMITTER_NAME = $r.Name; $env:GIT_COMMITTER_EMAIL = $r.Email; $env:GIT_COMMITTER_DATE = $r.Date
    & git.exe -C $Worktree am --3way --keep-non-patch --quiet (Join-Path $seriesDir $r.Patch)
    $code = $LASTEXITCODE
    Remove-Item Env:GIT_COMMITTER_NAME, Env:GIT_COMMITTER_EMAIL, Env:GIT_COMMITTER_DATE
    if ($code -ne 0) {
        $conf = @(& git.exe -C $Worktree diff --name-only --diff-filter=U)
        Write-Host ''
        Write-Host "CONFLICT applying $($r.Patch) on $UpstreamTag ($applied of $($rows.Count) applied)" -ForegroundColor Red
        Write-Host 'Conflicted paths:'
        if ($conf.Count) { $conf | ForEach-Object { Write-Host "  $_" } } else { Write-Host '  (none listed: the patch did not apply and 3-way had no base blob; see git am --show-current-patch)' }
        Write-Host "Resolve in $Worktree, then: git -C $Worktree add <paths>; git -C $Worktree am --continue"
        Write-Host "Then re-export the series: pwsh -File $PSScriptRoot\export-weave.ps1 -Worktree $Worktree -UpstreamTag $UpstreamTag"
        exit 2
    }
    $applied++
}
$head = (& git.exe -C $Worktree rev-parse HEAD)
Write-Host "applied $applied patches; HEAD $head"
if ($base -eq $cfg.UpstreamCommit) {
    $want = $rows[-1].Original
    if ($head -ne $want) { Fail "on the original base the series must reproduce $want, got $head" }
    Write-Host "reproduced the original weave head exactly: $head"
}

# Submodules from the local module store (no network).
foreach ($sm in $cfg.Submodules) {
    $store = Join-Path $RustRepo ".git\modules\$sm"
    Invoke-Git -C $Worktree submodule init -- $sm
    if (Test-Path -LiteralPath $store) { Invoke-Git -C $Worktree config "submodule.$sm.url" ($store -replace '\\', '/') }
    Invoke-Git -C $Worktree -c protocol.file.allow=always submodule update --no-fetch -- $sm
}

$dot = Join-Path $Worktree '.weave'
New-Item -ItemType Directory -Force -Path $dot | Out-Null
Copy-Item -LiteralPath $Config -Destination $dot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'tools\make-toolchain.ps1') -Destination $dot
"weave worktree: $UpstreamTag + $applied patches, HEAD $head, $(Get-Date -Format o)" | Set-Content -LiteralPath (Join-Path $dot 'APPLIED.txt') -Encoding utf8NoBOM
Write-Host "OK: $Worktree"
