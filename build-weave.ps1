#Requires -Version 7.0
<#
.SYNOPSIS
  Builds a weave toolchain from a worktree made by apply-weave.ps1: tools\make-toolchain.ps1
  with the parameters in config\weave-v3.psd1 (official compiler + patched std).

.EXAMPLE
  pwsh -File build-weave.ps1 -Worktree C:\OpenSource\rust\build\forge-wt\weave-1.100.0 `
       -OutDir C:\OpenSource\rust\build\forge\tc\weave-1.100.0-v3
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Worktree,
    [Parameter(Mandatory)][string]$OutDir,
    [string]$Config = (Join-Path $PSScriptRoot 'config\weave-v3.psd1'),
    [string]$WorkDir = 'C:\OpenSource\rust\build\forge\mtwork',
    [switch]$IncludeRustSrc,
    [int]$Jobs = 12,
    # Compile the std crates with this codegen plugin (e.g. the Forge dll from build-forge.ps1);
    # proc_macro stays on LLVM. The plugin is placed in a private copy of the official toolchain
    # (<WorkDir>\official-forge), never in the rustup one.
    [string]$CodegenPlugin = ''
)
$ErrorActionPreference = 'Stop'
$cfg = Import-PowerShellDataFile -LiteralPath $Config
$official = Join-Path $env:USERPROFILE ".rustup\toolchains\$($cfg.OfficialToolchain)"
foreach ($t in @($cfg.Targets) + @($cfg.OfficialOnlyTargets)) {
    if (-not (Test-Path (Join-Path $official "lib\rustlib\$t\lib"))) { throw "official toolchain lacks std for $t (rustup target add --toolchain $($cfg.OfficialToolchain) $t)" }
}
if (Test-Path (Join-Path $official "lib\rustlib\$($cfg.Targets[0])\lib\librustc_driver-*.rmeta")) { throw 'the official toolchain has rustc-dev installed; make-toolchain needs it without (keep rustc-dev in build-forge.ps1''s host copy)' }
$a = @{
    LibrarySrc        = (Join-Path $Worktree 'library')
    OutDir            = $OutDir
    Targets           = $cfg.Targets
    OfficialToolchain = $official
    WorkDir           = $WorkDir
    TargetRustflags   = $cfg.TargetRustflags
    MinCpu            = $cfg.MinCpu
    Jobs              = $Jobs
}
if ($IncludeRustSrc) { $a.IncludeRustSrc = $true }
if ($CodegenPlugin) {
    $base = Join-Path $WorkDir 'official-forge'
    if (Test-Path $base) { Remove-Item $base -Recurse -Force }
    & robocopy.exe $official $base /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP /MT:8 | Out-Null
    if ($LASTEXITCODE -ge 8) { throw 'copy of the official toolchain failed' }
    $global:LASTEXITCODE = 0
    $rel = ([regex]::Match(((& (Join-Path $base 'bin\rustc.exe') -vV) -join "`n"), '(?m)^release: (\S+)')).Groups[1].Value
    $cb = Join-Path $base "lib\rustlib\$($cfg.Targets[0])\codegen-backends"
    New-Item -ItemType Directory -Force $cb | Out-Null
    Copy-Item $CodegenPlugin (Join-Path $cb "rustc_codegen_forge-$rel.dll")
    $a.OfficialToolchain = $base
    $a.CodegenBackend = 'forge'
    # wasm32: Forge has no scalar f16 there (compiler_builtins, proc_macro).
    $a.LlvmCrates = @{ '*' = @(); 'wasm32-unknown-unknown' = @('compiler_builtins', 'proc_macro') }
}
& (Join-Path $PSScriptRoot 'tools\make-toolchain.ps1') @a
