#Requires -Version 7.0
<#
.SYNOPSIS
  Assembles weave-<release>-v3-forge: a weave toolchain (from build-weave.ps1) plus the Forge
  codegen plugin and the forge front end (from build-forge.ps1). Optionally links it in rustup
  under its own name. Never touches another toolchain and never makes anything the default.

.DESCRIPTION
  Layout added to the copy:
    lib\rustlib\<host>\codegen-backends\rustc_codegen_forge-<release>.dll   (-Zcodegen-backend=forge finds it by name)
    lib\rustlib\<host>\codegen-backends\rustc_codegen_forge-<release>.rustc-version   (forge's marker: this rustc's -vV)
    lib\rustlib\src\rust\library   (only with -IncludeRustSrc)
    bin\forge.exe                  (Forge's cargo front end and rustc wrapper: the build cache)
    bin\weave-forge.ps1, bin\weave-forge.cmd   (run forge pinned to this toolchain, no LLVM fallback)
    WEAVE-FORGE.txt                (what went in, with sha256)
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$WeaveToolchain,
    [Parameter(Mandatory)][string]$WeaveWorktree,
    [Parameter(Mandatory)][string]$Plugin,
    [Parameter(Mandatory)][string]$ForgeExe,
    [Parameter(Mandatory)][string]$OutDir,
    [string]$RustupName,
    # Ship the patched library as rust-src (only for FORGE_BUILD_STD, which forge refuses on a stable rustc). Off: rustc would embed the local path in user binaries.
    [switch]$IncludeRustSrc,
    [string]$Host_ = 'x86_64-pc-windows-msvc'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
function Fail([string]$m) { throw "make-forge-toolchain: $m" }
$OutDir = [IO.Path]::GetFullPath($OutDir).TrimEnd('\')
if (Test-Path $OutDir) { Fail "$OutDir exists; remove it first (a toolchain is never overwritten in place)" }
$lock = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'forge\forge.lock.psd1')
# A base with a WEAVE-FORGE.txt is an earlier weave-forge toolchain (reusing its Forge-built std).
$baseInfo = Join-Path $WeaveToolchain 'WEAVE-FORGE.txt'
$baseForge = if (Test-Path $baseInfo) { "$(@(Get-Content $baseInfo | Where-Object { $_ -match '^name:' }) -replace '^name:\s*', '')".Trim() } else { '' }
if ((Test-Path $baseInfo) -and -not $baseForge) { $baseForge = 'an earlier weave-forge build' }

$stage = "$OutDir.staging"
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
& robocopy.exe $WeaveToolchain $stage /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP /MT:8 | Out-Null
if ($LASTEXITCODE -ge 8) { Fail 'copy failed' }
$rustc = Join-Path $stage 'bin\rustc.exe'
$vv = (& $rustc -vV) -join "`n"
$rel = ([regex]::Match($vv, '(?m)^release: (\S+)')).Groups[1].Value
if (-not $rel) { Fail "cannot read release from $rustc -vV" }

$cb = Join-Path $stage "lib\rustlib\$Host_\codegen-backends"
New-Item -ItemType Directory -Force $cb | Out-Null
$pluginDst = Join-Path $cb "rustc_codegen_forge-$rel.dll"
Copy-Item $Plugin $pluginDst
$pdb = [IO.Path]::ChangeExtension($Plugin, '.pdb'); if (Test-Path $pdb) { Copy-Item $pdb ([IO.Path]::ChangeExtension($pluginDst, '.pdb')) }
"$vv`n" | Set-Content ([IO.Path]::ChangeExtension($pluginDst, '.rustc-version')) -Encoding utf8NoBOM -NoNewline
Copy-Item $ForgeExe (Join-Path $stage 'bin\forge.exe')

$srcDst = Join-Path $stage 'lib\rustlib\src\rust\library'
if ($IncludeRustSrc -and -not (Test-Path (Join-Path $srcDst 'std\src\lib.rs'))) {
    New-Item -ItemType Directory -Force $srcDst | Out-Null
    & robocopy.exe (Join-Path $WeaveWorktree 'library') $srcDst /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP /MT:8 /XD target .git | Out-Null
    if ($LASTEXITCODE -ge 8) { Fail 'rust-src copy failed' }
    Get-ChildItem -LiteralPath $srcDst -Recurse -Force -Filter '.git' -File | Remove-Item -Force
    # -Zbuild-std reads the library workspace's lockfile next to library/
    $global:LASTEXITCODE = 0
}

# The front-end wrapper: forge pinned to this toolchain and plugin, LLVM fallback off.
$ps1 = @'
#Requires -Version 7.0
# weave-forge: Forge's cargo front end, pinned to this toolchain. Use it where you would type cargo:
#   weave-forge build --release
# LLVM fallback is OFF (a crate Forge cannot compile is an error). FORGE_* variables you set win.
$tc = Split-Path $PSScriptRoot -Parent
$cb = Join-Path $tc 'lib\rustlib\__HOST__\codegen-backends\rustc_codegen_forge-__REL__.dll'
if (-not $env:FORGE_CARGO) { $env:FORGE_CARGO = Join-Path $tc 'bin\cargo.exe' }
if (-not $env:FORGE_RUSTC) { $env:FORGE_RUSTC = Join-Path $tc 'bin\rustc.exe' }
if (-not $env:FORGE_BACKEND) { $env:FORGE_BACKEND = $cb }
if (-not $env:FORGE_HOME) { $env:FORGE_HOME = Join-Path $env:USERPROFILE '.forge-weave' }
if (-not $env:FORGE_EXPERIMENTAL_WINDOWS) { $env:FORGE_EXPERIMENTAL_WINDOWS = '1' }
if (-not $env:FORGE_NO_LLVM_FALLBACK) { $env:FORGE_NO_LLVM_FALLBACK = '1' }
Remove-Item Env:RUSTUP_TOOLCHAIN -ErrorAction SilentlyContinue
& (Join-Path $PSScriptRoot 'forge.exe') @args
exit $LASTEXITCODE
'@
$ps1.Replace('__HOST__', $Host_).Replace('__REL__', $rel) | Set-Content (Join-Path $stage 'bin\weave-forge.ps1') -Encoding utf8NoBOM
$cmd = "@echo off`r`npwsh -NoProfile -ExecutionPolicy Bypass -File `"%~dp0weave-forge.ps1`" %*`r`nexit /b %ERRORLEVEL%`r`n"
[IO.File]::WriteAllText((Join-Path $stage 'bin\weave-forge.cmd'), $cmd)

$sha = { param($p) (Get-FileHash -Algorithm SHA256 $p).Hash.ToLowerInvariant() }
@(
    'WEAVE + FORGE TOOLCHAIN'
    "name:        $(Split-Path $OutDir -Leaf)"
    "built:       $(Get-Date -Format o) on $env:COMPUTERNAME"
    "weave base:  copied from $WeaveToolchain (its WEAVE-TOOLCHAIN.txt is kept)$(if ($baseForge) { "; the base was a Forge toolchain itself ($baseForge): its std is reused, its plugin and forge.exe are replaced" })"
    "forge:       $($lock.Tag) $($lock.Commit), patches: $(@(Get-ChildItem (Join-Path $PSScriptRoot 'patches\forge') -Filter *.patch -ErrorAction SilentlyContinue).Count)"
    "plugin:      $(& $sha $pluginDst)  lib\rustlib\$Host_\codegen-backends\rustc_codegen_forge-$rel.dll"
    "forge.exe:   $(& $sha (Join-Path $stage 'bin\forge.exe'))  bin\forge.exe"
    "rust-src:    $(if ($IncludeRustSrc) { 'the patched weave library' } else { 'not shipped' })"
    'use:         bin\weave-forge.cmd build --release   (LLVM fallback off; FORGE_HOME defaults to %USERPROFILE%\.forge-weave)'
    'raw rustc:   RUSTC_BOOTSTRAP=1 rustc -Zcodegen-backend=forge ...'
    'default codegen backend of this rustc is still LLVM (the official rustc_driver links it statically); Forge is selected per build.'
) | Set-Content (Join-Path $stage 'WEAVE-FORGE.txt') -Encoding utf8NoBOM

Rename-Item $stage (Split-Path $OutDir -Leaf)
if ($RustupName) {
    $existing = & rustup toolchain list -v | Where-Object { $_ -match "^$([regex]::Escape($RustupName))\s" }
    if ($existing) { Fail "rustup already has $RustupName; refusing to relink" }
    & rustup toolchain link $RustupName $OutDir
    if ($LASTEXITCODE -ne 0) { Fail 'rustup toolchain link failed' }
}
Write-Host "OK: $OutDir"
