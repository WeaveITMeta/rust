#Requires -Version 7.0
<#
.SYNOPSIS
  The whole recipe, start to finish: weave-<release>-v3-forge from official sources.

.DESCRIPTION
  1. apply-weave.ps1    fresh rust worktree at the upstream tag + the weave series (git am).
  2. build-forge.ps1    Forge plugin + forge.exe from the pinned source (+ patches\forge) against
                        the official compiler with the official rustc-dev.
  3. build-weave.ps1    control: weave-<rel>-v3 rebuilt with LLVM std (must match the shipped v3).
  4. build-weave.ps1    weave std compiled by Forge (-CodegenPlugin): weave-<rel>-v3-forgestd.
  5. make-forge-toolchain.ps1  weave-<rel>-v3-forge = (4) + plugin + forge.exe + weave-forge wrapper.
  Every output goes under -BuildRoot\<stamp>; nothing existing is overwritten, nothing is relinked
  unless -RustupName is given and that name is free.

.EXAMPLE
  pwsh -File build-all.ps1 -Stamp 20261214 -RustupName weave-1.100.0-v3-forge
#>
[CmdletBinding()]
param(
    [string]$UpstreamTag,
    [string]$Stamp = (Get-Date -Format 'yyyyMMdd-HHmm'),
    [string]$BuildRoot = 'C:\OpenSource\rust\build\forge',
    [string]$RustupName,
    [switch]$SkipControl,
    [int]$MinFreeGB = 25
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$cfg = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'config\weave-v3.psd1')
if (-not $UpstreamTag) { $UpstreamTag = $cfg.UpstreamTag }
function Step([string]$m) { Write-Host "== $(Get-Date -Format 'HH:mm:ss') $m" -ForegroundColor Cyan }
function Check-Disk([int]$needGB) {
    $free = [math]::Floor((Get-PSDrive ($BuildRoot.Substring(0, 1))).Free / 1GB)
    if ($free - $needGB -lt $MinFreeGB) { throw "disk: $free GB free, step needs ~$needGB GB, floor $MinFreeGB GB" }
}
function Run([string]$script, [hashtable]$a) {
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot $script) @a
    if ($LASTEXITCODE -ne 0) { throw "$script failed (exit $LASTEXITCODE)" }
}
$out = Join-Path $BuildRoot "out-$Stamp"
New-Item -ItemType Directory -Force $out | Out-Null
$wt = Join-Path $BuildRoot "wt-$Stamp\weave-$UpstreamTag"
$rel = $UpstreamTag

Step "1 apply-weave $UpstreamTag -> $wt"; Check-Disk 3
& pwsh -NoProfile -File (Join-Path $PSScriptRoot 'apply-weave.ps1') -UpstreamTag $UpstreamTag -Worktree $wt
if ($LASTEXITCODE -ne 0) { throw "apply-weave failed (exit $LASTEXITCODE); conflicts are listed above" }

Step '2 build-forge'; Check-Disk 6
$lines = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'build-forge.ps1') -WorkRoot $BuildRoot
if ($LASTEXITCODE -ne 0) { throw 'build-forge failed' }
$plugin = $lines[-2]; $forge = $lines[-1]
Write-Host "plugin $plugin`nforge  $forge"

$env:FORGE_EXPERIMENTAL_WINDOWS = '1'
if (-not $SkipControl) {
    Step '3 control: weave v3 with LLVM std'; Check-Disk 4
    Run 'build-weave.ps1' @{ Worktree = $wt; OutDir = (Join-Path $out "weave-$rel-v3"); WorkDir = (Join-Path $out 'mtwork') }
}
Step '4 weave std compiled by Forge'; Check-Disk 4
Run 'build-weave.ps1' @{ Worktree = $wt; OutDir = (Join-Path $out "weave-$rel-v3-forgestd"); WorkDir = (Join-Path $out 'mtwork'); CodegenPlugin = $plugin }

Step '5 assemble weave-v3-forge'; Check-Disk 3
$a = @{ WeaveToolchain = (Join-Path $out "weave-$rel-v3-forgestd"); WeaveWorktree = $wt; Plugin = $plugin; ForgeExe = $forge; OutDir = (Join-Path $out "weave-$rel-v3-forge") }
if ($RustupName) { $a.RustupName = $RustupName }
Run 'make-forge-toolchain.ps1' $a
# The intermediate Forge-std toolchain is inside the final one; drop it and the std work dirs.
Remove-Item (Join-Path $out "weave-$rel-v3-forgestd"), (Join-Path $out 'mtwork') -Recurse -Force -ErrorAction SilentlyContinue
Step "done: $(Join-Path $out "weave-$rel-v3-forge")"
