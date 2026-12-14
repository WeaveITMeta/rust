#Requires -Version 7.0
<#
.SYNOPSIS
  Moves the pinned Forge to a new tag and rebuilds everything: update-forge.ps1 v0.2.2

.DESCRIPTION
  Fetches the tag into the Forge clone, records tag + commit in forge\forge.lock.psd1, then runs
  build-all.ps1. If a patch in patches\forge no longer applies, build-forge.ps1 stops with the
  conflicted paths; resolve in the printed worktree and re-export with git format-patch.
  Commit the lock change in this repo once the proof passes.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)][string]$Tag,
    [string]$ForgeClone = 'C:\OpenSource\forge-src',
    [string]$RustupName,
    [switch]$NoBuild
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (-not (Test-Path $ForgeClone)) {
    & git.exe clone --no-checkout https://github.com/0xtlt/forge.git $ForgeClone
    if ($LASTEXITCODE -ne 0) { throw 'clone failed' }
}
& git.exe -C $ForgeClone fetch --no-tags origin "+refs/tags/${Tag}:refs/tags/${Tag}"
if ($LASTEXITCODE -ne 0) { throw "fetch of tag $Tag failed" }
$commit = (& git.exe -C $ForgeClone rev-parse "$Tag^{commit}")
if ($LASTEXITCODE -ne 0 -or $commit -notmatch '^[0-9a-f]{40}$') { throw "cannot resolve $Tag" }
@"
# Pinned Forge source. update-forge.ps1 rewrites this file.
@{
    Repo   = 'https://github.com/0xtlt/forge.git'
    Tag    = '$Tag'
    Commit = '$commit'
}
"@ | Set-Content (Join-Path $PSScriptRoot 'forge\forge.lock.psd1') -Encoding utf8NoBOM
Write-Host "forge pinned to $Tag $commit"
if (-not $NoBuild) {
    $a = @{}; if ($RustupName) { $a.RustupName = $RustupName }
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build-all.ps1') @a
    exit $LASTEXITCODE
}
