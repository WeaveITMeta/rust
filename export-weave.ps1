#Requires -Version 7.0
<#
.SYNOPSIS
  Re-exports the weave patch series from a worktree (after a conflict was resolved on a new
  upstream tag, or after a new weave commit) into patches\weave, with series.tsv.

.EXAMPLE
  pwsh -File export-weave.ps1 -Worktree C:\OpenSource\rust\build\forge-wt\weave-1.100.1 -UpstreamTag 1.100.1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Worktree,
    [Parameter(Mandatory)][string]$UpstreamTag
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$dir = Join-Path $PSScriptRoot 'patches\weave'
$base = (& git.exe -C $Worktree rev-parse "$UpstreamTag^{commit}")
if ($LASTEXITCODE -ne 0) { throw "tag $UpstreamTag not found" }
Get-ChildItem -LiteralPath $dir -Filter '*.patch' | Remove-Item -Force
& git.exe -C $Worktree format-patch --no-signature --zero-commit -N "$base..HEAD" -o $dir | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'git format-patch failed' }
$rows = @(& git.exe -C $Worktree log --reverse --format="%H`t%cn`t%ce`t%cd" --date=raw "$base..HEAD")
$files = @(Get-ChildItem -LiteralPath $dir -Filter '*.patch' | Sort-Object Name)
if ($rows.Count -ne $files.Count) { throw "commit count $($rows.Count) != patch count $($files.Count)" }
$out = @("# patch`toriginal_commit`tcommitter_name`tcommitter_email`tcommitter_date_raw")
for ($i = 0; $i -lt $rows.Count; $i++) { $out += "$($files[$i].Name)`t$($rows[$i])" }
$out | Set-Content -LiteralPath (Join-Path $dir 'series.tsv') -Encoding utf8NoBOM
Write-Host "exported $($files.Count) patches from $base..HEAD; update config\weave-v3.psd1 UpstreamTag/UpstreamCommit if the base moved"
