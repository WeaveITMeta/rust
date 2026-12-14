#Requires -Version 7.0
<#
.SYNOPSIS
  Builds a Rust toolchain = the OFFICIAL Rust 1.100.0 compiler (untouched) + a standard
  library rebuilt from a patched `library/` source tree.

.DESCRIPTION
  1. Verifies the official toolchain (rustc 1.100.0, commit 0ef1bc386) and hashes its compiler.
  2. For each target, builds the library workspace (`library/sysroot`) with the official cargo
     and rustc, the library's own `dist` profile (the profile bootstrap uses for shipped std:
     codegen-units=1, debug=1, -Cembed-bitcode=yes, frame pointers, and `-Cpanic=abort` for
     `panic_abort` via `[profile.dist.package.panic_abort]`), plus the rustflags bootstrap adds
     for std (-Zforce-unstable-if-unmarked, -Cprefer-dynamic, -Zinline-mir, ...). std crates are
     workspace members, so their lints are NOT capped; -Dwarnings makes any std warning fatal.
     No wrapper executable is used.
  3. Copies the official toolchain to a staging directory, replaces every .rlib/.rmeta and the
     std dylib (std-*.dll/.dll.lib/.pdb or libstd-*.so) of each rebuilt target, replaces
     rust-src with the patched library, writes WEAVE-TOOLCHAIN.txt, smoke-tests, then swaps the
     staging directory into -OutDir.
  Any failed step throws and leaves -OutDir untouched.

.EXAMPLE
  pwsh -File make-toolchain.ps1 -LibrarySrc C:\OpenSource\rust\build\wt-port\library `
       -OutDir C:\OpenSource\rust\build\tc\weave-1.100.0 -Targets x86_64-pc-windows-msvc,wasm32-unknown-unknown
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$LibrarySrc,
    [Parameter(Mandatory)][string]$OutDir,
    [string[]]$Targets = @('x86_64-pc-windows-msvc', 'wasm32-unknown-unknown'),
    [string]$OfficialToolchain = (Join-Path $env:USERPROFILE '.rustup\toolchains\1.100.0-x86_64-pc-windows-msvc'),
    [string]$WorkDir = (Join-Path $PSScriptRoot 'work'),
    [int]$Jobs = 12,
    [string]$AndroidNdk = (Join-Path $env:LOCALAPPDATA 'Android\Sdk\ndk\29.0.14206865'),
    [int]$AndroidApi = 21,
    # Extra rustflags for one target's std only, e.g. @{ 'x86_64-pc-windows-msvc' = '-Ctarget-cpu=x86-64-v3 -Ctarget-feature=+aes' }.
    [hashtable]$TargetRustflags = @{},
    # Required with -TargetRustflags: the minimum CPU the flags imply, written to the manifest.
    [string]$MinCpu = '',
    # Ship lib\rustlib\src (the patched library) for a developer copy. Off by default: with
    # rust-src present rustc embeds the toolchain's local path into user binaries.
    [switch]$IncludeRustSrc,
    # Codegen backend for the std crates. Empty (default): the compiler's own (LLVM), exactly as
    # before. A name rustc finds in <OfficialToolchain>\lib\rustlib\<host>\codegen-backends, e.g.
    # 'forge' (weave-toolchain: make-forge-toolchain). Uses cargo -Zcodegen-backend.
    [string]$CodegenBackend = '',
    # Crates kept on LLVM when -CodegenBackend is set, per target ('*' = any other target).
    [hashtable]$LlvmCrates = @{ '*' = @() }
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSNativeCommandUseErrorActionPreference = $false   # exit codes are checked explicitly
(Get-Process -Id $PID).PriorityClass = 'BelowNormal'

$ExpectedRelease = '1.100.0'
$ExpectedCommit = '0ef1bc386059596dada8fb65b50425aab2ea637a'
$Features = 'panic-unwind backtrace'
$Started = Get-Date
$Sw = [Diagnostics.Stopwatch]::StartNew()

function Step([string]$msg) { Write-Host ("[{0,6:n1}s] {1}" -f $Sw.Elapsed.TotalSeconds, $msg) -ForegroundColor Cyan }
function Fail([string]$msg) { throw "make-toolchain: $msg" }
function Invoke-Checked {
    param([string]$Exe, [string[]]$ArgList, [string]$What)
    & $Exe @ArgList
    if ($LASTEXITCODE -ne 0) { Fail "$What failed (exit $LASTEXITCODE): $Exe $($ArgList -join ' ')" }
}
function Get-Sha256([string]$path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLowerInvariant() }
function Get-CompilerHashes([string]$tc) {
    $h = [ordered]@{}
    $files = @(Get-ChildItem -LiteralPath (Join-Path $tc 'bin') -File | Where-Object { $_.Name -match '^(rustc\.exe|rustc_driver-[0-9a-f]+\.dll|cargo\.exe|rustdoc\.exe)$' } | Sort-Object Name)
    if (-not ($files | Where-Object Name -like 'rustc_driver-*.dll')) { Fail "no rustc_driver-*.dll in $tc\bin" }
    foreach ($f in $files) { $h[$f.Name] = Get-Sha256 $f.FullName }
    return $h
}
function Copy-Tree([string]$from, [string]$to, [string[]]$excludeDirs = @()) {
    $a = @($from, $to, '/E', '/R:1', '/W:1', '/NFL', '/NDL', '/NJH', '/NJS', '/NP', '/MT:8')
    if ($excludeDirs.Count) { $a += '/XD'; $a += $excludeDirs }
    & robocopy.exe @a | Out-Null
    if ($LASTEXITCODE -ge 8) { Fail "robocopy $from -> $to failed (exit $LASTEXITCODE)" }
    $global:LASTEXITCODE = 0
}

# ---------------------------------------------------------------------------------------------
Step 'Validating inputs'
$LibrarySrc = (Resolve-Path -LiteralPath $LibrarySrc).Path.TrimEnd('\')
$OutDir = [IO.Path]::GetFullPath($OutDir).TrimEnd('\')
$OfficialToolchain = (Resolve-Path -LiteralPath $OfficialToolchain).Path.TrimEnd('\')
foreach ($p in 'Cargo.toml', 'Cargo.lock', 'sysroot\Cargo.toml', 'std\Cargo.toml', 'core\Cargo.toml', 'backtrace\Cargo.toml', 'stdarch\crates\core_arch\Cargo.toml') {
    if (-not (Test-Path -LiteralPath (Join-Path $LibrarySrc $p))) { Fail "LibrarySrc is missing $p (is the backtrace submodule initialized?)" }
}
if ($OutDir.StartsWith($OfficialToolchain, [StringComparison]::OrdinalIgnoreCase)) { Fail 'OutDir must not be inside the official toolchain' }
$Rustc = Join-Path $OfficialToolchain 'bin\rustc.exe'
$Cargo = Join-Path $OfficialToolchain 'bin\cargo.exe'
$vv = & $Rustc -vV
if ($LASTEXITCODE -ne 0) { Fail 'official rustc -vV failed' }
if (-not ($vv -contains "release: $ExpectedRelease")) { Fail "official rustc is not $ExpectedRelease`n$vv" }
if (-not ($vv -contains "commit-hash: $ExpectedCommit")) { Fail "official rustc commit is not $ExpectedCommit`n$vv" }
foreach ($t in $Targets) {
    if (-not (Test-Path -LiteralPath (Join-Path $OfficialToolchain "lib\rustlib\$t\lib"))) { Fail "official toolchain has no std for $t (rustup target add it to the official toolchain first)" }
}

$SrcRoot = Split-Path $LibrarySrc -Parent
$SrcCommit = (& git -C $LibrarySrc rev-parse HEAD 2>$null)
if ($LASTEXITCODE -ne 0 -or -not $SrcCommit) { $SrcCommit = 'unknown (not a git checkout)'; $SrcDirty = 'unknown'; $SrcBranch = 'unknown' }
else {
    $SrcBranch = (& git -C $LibrarySrc rev-parse --abbrev-ref HEAD)
    $st = @(& git -C $LibrarySrc status --porcelain --untracked-files=no -- .)
    $SrcDirty = if ($st.Count) { "DIRTY ($($st.Count) modified paths under library/)" } else { 'clean' }
}
# Build id embedded in every linked binary as `weave-std/1.100.0/<id>` (std/src/rt.rs).
$StdId = if ($SrcCommit -match '^[0-9a-f]{40}$') { $SrcCommit.Substring(0, 12) + $(if ($SrcDirty -ne 'clean') { '-dirty' } else { '' }) } else { 'unknown' }
$Marker = "weave-std/$ExpectedRelease/$StdId"
$HasMarker = [bool](Select-String -LiteralPath (Join-Path $LibrarySrc 'std\src\rt.rs') -SimpleMatch 'WEAVE_STD_ID' -Quiet)
foreach ($k in $TargetRustflags.Keys) {
    if ($Targets -notcontains $k) { Fail "-TargetRustflags names $k, which is not in -Targets" }
    if ($TargetRustflags[$k] -match 'native|avx512') { Fail "-TargetRustflags for ${k}: target-cpu=native and AVX-512 are not allowed" }
}
if ($TargetRustflags.Count -and -not $MinCpu) { Fail '-TargetRustflags needs -MinCpu (the minimum CPU, for the manifest)' }
$Flavor = Split-Path $OutDir -Leaf
$FlavorWork = Join-Path $WorkDir $Flavor
foreach ($p in "$OutDir", "$OutDir.staging") {
    if ($FlavorWork.StartsWith($p, [StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith($FlavorWork, [StringComparison]::OrdinalIgnoreCase)) { Fail "OutDir and the work directory $FlavorWork overlap; pick another OutDir or -WorkDir" }
}
New-Item -ItemType Directory -Force -Path $FlavorWork, (Join-Path $FlavorWork 'logs') | Out-Null

Step 'Hashing official compiler binaries (before)'
$OfficialHashesBefore = Get-CompilerHashes $OfficialToolchain

# ---------------------------------------------------------------------------------------------
# Environment for the std build. Only the official binaries are used; rustup proxies are not.
$cargoHome = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { Join-Path $env:USERPROFILE '.cargo' }
foreach ($v in 'RUSTFLAGS', 'CARGO_BUILD_RUSTFLAGS', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER', 'CARGO_BUILD_RUSTC_WRAPPER',
    'CARGO_TARGET_DIR', 'CARGO_BUILD_TARGET', 'RUSTUP_TOOLCHAIN', 'CARGO_INCREMENTAL', 'RUSTDOCFLAGS', 'CARGO_PROFILE_DIST_LTO') {
    Remove-Item -LiteralPath "Env:$v" -ErrorAction SilentlyContinue
}
$env:RUSTC = $Rustc
$env:RUSTDOC = Join-Path $OfficialToolchain 'bin\rustdoc.exe'
$env:RUSTC_BOOTSTRAP = '1'
$env:CARGO_INCREMENTAL = '0'
# Distinct -Cmetadata so our crates never unify with official ones.
$env:__CARGO_DEFAULT_LIB_METADATA = "weave-std-$ExpectedRelease"
$sep = [char]0x1f
$rustflags = @(
    '-Zforce-unstable-if-unmarked',
    '-Cprefer-dynamic',
    '-Zinline-mir',
    '-Zinline-mir-preserve-debug',
    '-Zmir_strip_debuginfo=locals-in-tiny-functions',
    '-Dwarnings'
)
# Paths: cargo's -Ztrim-paths, as bootstrap does it. Library sources become
# /rustc/<official sha>/library/<crate>/... (exactly the official prefix, so panic locations,
# backtraces and debuggers behave as with stock; rust-src is our patched library), registry
# crates become /cargo/registry/<hash>/..., the target dir /cargo/build-dir.
$env:__CARGO_RUSTC_BOOTSTRAP_WS_REMAP = "/rustc/$ExpectedCommit/library"
$env:WEAVE_STD_ID = $StdId

$Built = [ordered]@{}
foreach ($t in $Targets) {
    $tsw = [Diagnostics.Stopwatch]::StartNew()
    Step "Building patched std for $t"
    $tdir = Join-Path $FlavorWork "target-$t"
    if (Test-Path -LiteralPath $tdir) { Remove-Item -LiteralPath $tdir -Recurse -Force }
    $log = Join-Path $FlavorWork "logs\$t.log"
    $json = Join-Path $FlavorWork "logs\$t.json"
    $tenv = @{}
    if ($t -like '*-linux-android') {
        $bin = Join-Path $AndroidNdk 'toolchains\llvm\prebuilt\windows-x86_64\bin'
        $arch = $t.Split('-')[0]
        $clang = Join-Path $bin "$arch-linux-android$AndroidApi-clang.cmd"
        if (-not (Test-Path -LiteralPath $clang)) { Fail "Android NDK linker not found: $clang" }
        $up = $t.ToUpperInvariant().Replace('-', '_')
        $tenv["CARGO_TARGET_${up}_LINKER"] = $clang
        $tenv["CARGO_TARGET_${up}_AR"] = Join-Path $bin 'llvm-ar.exe'
    }
    foreach ($k in $tenv.Keys) { Set-Item -LiteralPath "Env:$k" -Value $tenv[$k] }
    $trf = @($rustflags)
    # Deterministic MSVC links (PE timestamp, PDB GUID), as bootstrap passes for MSVC.
    if ($t -like '*-msvc') { $trf += '-Clink-arg=/Brepro' }
    if ($TargetRustflags.ContainsKey($t)) { $trf += @($TargetRustflags[$t] -split '\s+' | Where-Object { $_ }) }
    $env:CARGO_ENCODED_RUSTFLAGS = $trf -join $sep
    $cargoArgs = @('build', '-v', '-Ztrim-paths', '--config', "profile.dist.trim-paths='all'", '-Zembed-metadata=no', '--profile', 'dist', '--locked', '-j', "$Jobs",
        '--target', $t, '--manifest-path', (Join-Path $LibrarySrc 'sysroot\Cargo.toml'),
        '--features', $Features, '--target-dir', $tdir, '--message-format=json-render-diagnostics')
    $tLlvm = @(if ($LlvmCrates.ContainsKey($t)) { $LlvmCrates[$t] } elseif ($LlvmCrates.ContainsKey('*')) { $LlvmCrates['*'] })
    if ($CodegenBackend) {
        $cargoArgs += @('-Zcodegen-backend', '--config', "profile.dist.codegen-backend='$CodegenBackend'")
        foreach ($c in $tLlvm) { $cargoArgs += @('--config', "profile.dist.package.$c.codegen-backend='llvm'") }
    }
    & $Cargo @cargoArgs 2> $log 1> $json
    $code = $LASTEXITCODE
    foreach ($k in $tenv.Keys) { Remove-Item -LiteralPath "Env:$k" -ErrorAction SilentlyContinue }
    if ($code -ne 0) {
        Get-Content -LiteralPath $log -Tail 40 | Write-Host
        Fail "std build for $t failed (exit $code); log: $log"
    }

    # Lints must not be capped for library crates; panic_abort must be panic=abort.
    $running = @(Select-String -LiteralPath $log -Pattern '^\s+Running `' | ForEach-Object Line)
    foreach ($c in 'core', 'alloc', 'std', 'panic_abort', 'proc_macro', 'test') {
        $line = @($running | Where-Object { $_ -match "--crate-name $c " })
        if ($line.Count -ne 1) { Fail "expected one rustc invocation for $c in $log, found $($line.Count)" }
        if ($line[0] -match '--cap-lints') { Fail "$c was compiled with --cap-lints for $t" }
        if ($c -eq 'panic_abort' -and $line[0] -notmatch '-Cpanic=abort') { Fail "panic_abort was not compiled with -Cpanic=abort for $t" }
    }
    if ($CodegenBackend) {
        # Every std crate must name its backend: -CodegenBackend, or llvm for -LlvmCrates.
        foreach ($line in $running | Where-Object { $_ -match '--crate-name (\S+) ' -and $_ -notmatch '--crate-name build_script_' }) {
            $cn = ([regex]::Match($line, '--crate-name (\S+) ')).Groups[1].Value
            $want = if ($tLlvm -contains $cn) { 'llvm' } else { $CodegenBackend }
            if ($line -notmatch "-Z ?codegen-backend=$want\b") { Fail "$cn for $t was not compiled with -Zcodegen-backend=$want" }
        }
    }

    # Collect the artifacts cargo reports (works with both deps/ and build/<crate>/<hash>/out/ layouts).
    $files = [Collections.Generic.List[string]]::new()
    foreach ($ln in Get-Content -LiteralPath $json) {
        if (-not $ln.StartsWith('{')) { continue }
        $m = $ln | ConvertFrom-Json
        if ($m.reason -ne 'compiler-artifact') { continue }
        if ($m.target.kind -contains 'custom-build') { continue }
        foreach ($f in $m.filenames) {
            $n = Split-Path $f -Leaf
            $ship = ($n -match '^lib[A-Za-z0-9_]+-[0-9a-f]{16}\.(rlib|rmeta)$') -or ($n -match '^std-[0-9a-f]{16}\.(dll|dll\.lib|pdb)$') -or ($n -match '^libstd-[0-9a-f]{16}\.so$')
            if ($ship) { $files.Add($f); continue }
            # Root units and dylibs are reported by their uplifted, unhashed copy; ship the hashed
            # original from the unit's own output directory (deps/ or build/<pkg>/<hash>/out/).
            if ($n -match '^(lib)?([A-Za-z0-9_]+)\.(rlib|rmeta|dll|dll\.lib|pdb|so)$') {
                $pre = $Matches[1]; $nm = $Matches[2]; $ext = $Matches[3]
                if ($ext -notin 'rlib', 'rmeta' -and $nm -ne 'std') { continue }
                $pat = "$pre$nm-*.$ext"
                $cand = @(Get-ChildItem -Path (Join-Path $tdir "$t\dist\build\*\*\out\$pat"), (Join-Path $tdir "$t\dist\deps\$pat") -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Name -match "^$pre$nm-[0-9a-f]{16}\.$([regex]::Escape($ext))$" })
                if ($cand.Count -ne 1) { Fail "expected one $pat for $t, found $($cand.Count)" }
                $files.Add($cand[0].FullName)
            }
        }
    }
    $files = @($files | Sort-Object -Unique)
    foreach ($req in 'core', 'alloc', 'std', 'panic_abort', 'panic_unwind', 'proc_macro', 'test', 'compiler_builtins', 'sysroot', 'unwind') {
        foreach ($ext in 'rlib', 'rmeta') {
            if (-not ($files | Where-Object { (Split-Path $_ -Leaf) -match "^lib$req-[0-9a-f]{16}\.$ext$" })) { Fail "build for $t did not produce lib$req-*.$ext" }
        }
    }
    $Built[$t] = [pscustomobject]@{ Files = $files; Seconds = [int]$tsw.Elapsed.TotalSeconds; Log = $log; Rustflags = ($trf -join ' '); Llvm = $tLlvm }
    Step ("  {0}: {1} files in {2}s" -f $t, $files.Count, [int]$tsw.Elapsed.TotalSeconds)
}

# ---------------------------------------------------------------------------------------------
$Stage = "$OutDir.staging"
Step "Copying official toolchain to $Stage"
if (Test-Path -LiteralPath $Stage) { Remove-Item -LiteralPath $Stage -Recurse -Force }
Copy-Tree $OfficialToolchain $Stage

$Swap = [ordered]@{}
foreach ($t in $Targets) {
    Step "Swapping std for $t"
    $libdir = Join-Path $Stage "lib\rustlib\$t\lib"
    $all = @(Get-ChildItem -LiteralPath $libdir -File | Where-Object { $_.Name -match '\.(rlib|rmeta)$' -or $_.Name -match '^std-[0-9a-f]+\.(dll|dll\.lib|pdb)$' -or $_.Name -match '^libstd-[0-9a-f]+\.so$' })
    $oldCrates = @($all | Where-Object Name -match '\.rlib$' | ForEach-Object { $_.Name -replace '^lib(.+)-[0-9a-f]+\.rlib$', '$1' } | Sort-Object -Unique)
    # profiler_builtins is `#![no_core]` with no crate dependencies, so its metadata does not
    # reference core/std: the official rlib is kept unchanged (the runtime Rust CI ships).
    $keep = @($all | Where-Object { $_.Name -match '^libprofiler_builtins-[0-9a-f]+\.(rlib|rmeta)$' })
    if ($oldCrates -contains 'profiler_builtins') {
        foreach ($ext in 'rlib', 'rmeta') {
            if (@($keep | Where-Object { $_.Name -like "*.$ext" }).Count -ne 1) { Fail "official $t has profiler_builtins but not exactly one libprofiler_builtins-*.$ext" }
        }
    }
    $keepHashes = @{}; foreach ($k in $keep) { $keepHashes[$k.Name] = Get-Sha256 $k.FullName }
    $keepNames = @($keep | ForEach-Object Name)
    $old = @($all | Where-Object { $keepNames -notcontains $_.Name })
    $old | Remove-Item -Force
    foreach ($f in $Built[$t].Files) { Copy-Item -LiteralPath $f -Destination $libdir }
    $newCrates = @($Built[$t].Files | Where-Object { $_ -match '\.rlib$' } | ForEach-Object { (Split-Path $_ -Leaf) -replace '^lib(.+)-[0-9a-f]+\.rlib$', '$1' } | Sort-Object -Unique)
    $keptCrates = @($keep | Where-Object Name -match '\.rlib$' | ForEach-Object { $_.Name -replace '^lib(.+)-[0-9a-f]+\.rlib$', '$1' })
    if ($newCrates | Where-Object { $keptCrates -contains $_ }) { Fail "rebuilt std for $t also contains a kept official crate ($($keptCrates -join ', '))" }
    $missing = @($oldCrates | Where-Object { $newCrates -notcontains $_ -and $keptCrates -notcontains $_ })
    $extra = @($newCrates | Where-Object { $oldCrates -notcontains $_ })
    $hadDylib = [bool]($old | Where-Object { $_.Name -match '^(std-[0-9a-f]+\.dll|libstd-[0-9a-f]+\.so)$' })
    $hasDylib = [bool]($Built[$t].Files | Where-Object { (Split-Path $_ -Leaf) -match '^(std-[0-9a-f]+\.dll|libstd-[0-9a-f]+\.so)$' })
    if ($hadDylib -and -not $hasDylib) { Fail "official $t ships a std dylib but the rebuild produced none" }
    if ($missing.Count) { Fail "rebuilt std for $t lacks crates the official std has: $($missing -join ', ')" }
    foreach ($k in $keep) {
        $p = Join-Path $libdir $k.Name
        if (-not (Test-Path -LiteralPath $p) -or (Get-Sha256 $p) -ne $keepHashes[$k.Name]) { Fail "kept official $($k.Name) for $t is missing or changed" }
    }
    # Leftover check: every rlib/rmeta in the dir must be one we copied or a kept official one.
    $now = @(Get-ChildItem -LiteralPath $libdir -File | Where-Object { $_.Name -match '\.(rlib|rmeta)$' })
    if ($now.Count -ne @($Built[$t].Files | Where-Object { $_ -match '\.(rlib|rmeta)$' }).Count + $keep.Count) { Fail "unexpected rlib/rmeta count in $libdir" }
    $Swap[$t] = [pscustomobject]@{ Removed = $old.Count; Missing = $missing; Extra = $extra; Dylib = $hasDylib; Kept = $keep; KeptHashes = $keepHashes }
}

Step 'Checking shipped libraries for local paths'
$localPats = @($SrcRoot, $WorkDir, $cargoHome, $env:USERPROFILE, $env:USERNAME) | Where-Object { $_ } | Sort-Object -Unique
foreach ($t in $Targets) {
    foreach ($f in $Built[$t].Files) {
        if ($f -like '*.pdb') { continue }   # PDBs carry linker paths, as the official one carries CI paths
        $s = [Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($f))
        foreach ($p in $localPats) { if ($s.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0) { Fail "$(Split-Path $f -Leaf) for $t contains the local path '$p'" } }
    }
}

$srcRootDir = Join-Path $Stage 'lib\rustlib\src'
if (Test-Path -LiteralPath $srcRootDir) { Remove-Item -LiteralPath $srcRootDir -Recurse -Force }
if ($IncludeRustSrc) {
    Step 'Adding rust-src (the patched library; developer copy)'
    $srcDst = Join-Path $srcRootDir 'rust\library'
    New-Item -ItemType Directory -Force -Path $srcDst | Out-Null
    Copy-Tree $LibrarySrc $srcDst @('target', '.git')
    Get-ChildItem -LiteralPath $srcDst -Recurse -Force -Filter '.git' -File | Remove-Item -Force
    if (-not (Test-Path -LiteralPath (Join-Path $srcDst 'std\src\lib.rs'))) { Fail 'rust-src copy is incomplete' }
}
else { Step 'Leaving rust-src out (release toolchain)' }

# rustup's install metadata lists the official files and is stale for a modified toolchain;
# a linked toolchain does not use it. Remove it so nothing mistakes this for a dist install.
foreach ($m in Get-ChildItem -LiteralPath (Join-Path $Stage 'lib\rustlib') -File) {
    if ($m.Name -match '^(components|rust-installer-version|multirust-.*|manifest-.*)$') { Remove-Item -LiteralPath $m.FullName -Force }
}

Step 'Verifying compiler binaries are byte-identical to official'
$StageHashes = Get-CompilerHashes $Stage
foreach ($k in $OfficialHashesBefore.Keys) {
    if ($StageHashes[$k] -ne $OfficialHashesBefore[$k]) { Fail "$k differs from the official binary" }
}

# ---------------------------------------------------------------------------------------------
Step 'Smoke test with the staged compiler'
$smoke = Join-Path $FlavorWork 'smoke'
if (Test-Path -LiteralPath $smoke) { Remove-Item -LiteralPath $smoke -Recurse -Force }
New-Item -ItemType Directory -Force -Path $smoke | Out-Null
$sRustc = Join-Path $Stage 'bin\rustc.exe'
$SmokeResults = [ordered]@{}
@'
use std::collections::HashMap;
fn main() {
    let mut m = HashMap::new();
    for i in 0..1000u64 { m.insert(format!("k{i}"), i); }
    let s: u64 = (0..1000u64).map(|i| m[&format!("k{i}")]).sum();
    println!("hello weave {} {}", s, "abcxyz".find("xyz").unwrap());
}
'@ | Set-Content -LiteralPath (Join-Path $smoke 'hello.rs') -Encoding utf8NoBOM
@'
use std::collections::HashMap;
#[unsafe(no_mangle)]
pub extern "C" fn weave_smoke(n: u64) -> u64 {
    let mut m = HashMap::new();
    m.insert(format!("k{n}"), n);
    m.len() as u64 + "abcxyz".find("xyz").unwrap() as u64
}
'@ | Set-Content -LiteralPath (Join-Path $smoke 'hello_lib.rs') -Encoding utf8NoBOM
foreach ($t in $Targets) {
    $sysroot = (& $sRustc --print sysroot).Trim()
    if ($sysroot -ne $Stage) { Fail "staged rustc reports sysroot $sysroot" }
    $out = Join-Path $smoke "hello-$t"
    $crateType = if ($t -like 'x86_64-pc-windows-*') { 'bin' } else { 'lib' }
    $ext = if ($crateType -eq 'bin') { '.exe' } else { '.rlib' }
    Invoke-Checked $sRustc @('--edition=2024', '-O', "--remap-path-prefix=$smoke=/smoke", '--target', $t, '--crate-type', $crateType, '-o', "$out$ext", (Join-Path $smoke 'hello.rs'), '-Adead_code') "smoke compile for $t"
    $res = 'compiled'
    # A linked artifact for every target must carry the marker (and, on the host, the official
    # source prefix in panic locations).
    $linked = "$out$ext"
    if ($crateType -ne 'bin') {
        $cdy = @('--edition=2024', '-O', "--remap-path-prefix=$smoke=/smoke", '--target', $t, '--crate-type', 'cdylib', '-o', "$out-cdylib.bin", (Join-Path $smoke 'hello_lib.rs'))
        if ($t -like '*-linux-android') {
            $cdy += "-Clinker=$(Join-Path $AndroidNdk "toolchains\llvm\prebuilt\windows-x86_64\bin\$($t.Split('-')[0])-linux-android$AndroidApi-clang.cmd")"
        }
        Invoke-Checked $sRustc $cdy "smoke cdylib link for $t"
        $linked = "$out-cdylib.bin"; $res = 'cdylib linked'
    }
    $bytes = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($linked))
    if ($HasMarker) {
        $mk = ([regex]::Matches($bytes, [regex]::Escape($Marker))).Count
        if ($mk -lt 1) { Fail "smoke artifact for $t lacks the marker $Marker" }
        $res += "; marker x$mk"
    }
    if ($crateType -eq 'bin') {
        $pre = ([regex]::Matches($bytes, [regex]::Escape("/rustc/$ExpectedCommit/library/"))).Count
        if ($pre -lt 1) { Fail "smoke binary for $t has no /rustc/$ExpectedCommit/library/ source paths" }
        # Build-machine paths must never appear. Without rust-src (the default) nothing local may
        # appear at all: the smoke sources are remapped, so any hit is a leak from the toolchain.
        $bad = @($SrcRoot, (Join-Path $FlavorWork 'target-'), (Join-Path $cargoHome 'registry'))
        if (-not $IncludeRustSrc) { $bad += @($OutDir, $Stage, 'OpenSource', $env:USERNAME, $env:USERPROFILE) }
        foreach ($p in $bad | Where-Object { $_ }) {
            if ($bytes.IndexOf($p, [StringComparison]::OrdinalIgnoreCase) -ge 0) { Fail "smoke binary for $t contains the local path '$p'" }
        }
        $res += "; official-prefix paths: $pre"
    }
    if ($crateType -eq 'bin') {
        $o = & "$out$ext"
        if ($LASTEXITCODE -ne 0 -or $o -ne 'hello weave 499500 3') { Fail "smoke run for $t printed '$o'" }
        $res = $res -replace '^compiled', "ran: $o"
        $objdump = 'C:\Program Files\LLVM\bin\llvm-objdump.exe'
        if (Test-Path -LiteralPath $objdump) {
            $n = @(& $objdump -d --no-show-raw-insn "$out$ext" | Select-String -Pattern '\baesenc\b').Count
            $expectAes = (Test-Path -LiteralPath (Join-Path $LibrarySrc 'std\src\hash\aes_prf.rs')) -or (Test-Path -LiteralPath (Join-Path $LibrarySrc 'std\src\sys\hash\aes_prf.rs'))
            if ($expectAes -and $n -eq 0) { Fail "HashMap smoke binary for $t has no aesenc although the library has the AES hasher" }
            if (-not $expectAes -and $n -gt 0) { Fail "HashMap smoke binary for $t has aesenc although the library has no AES hasher" }
            $res += "; aesenc instructions: $n"
        }
    }
    $SmokeResults[$t] = $res
}

# ---------------------------------------------------------------------------------------------
Step 'Writing manifest'
$allTargets = @(Get-ChildItem -LiteralPath (Join-Path $Stage 'lib\rustlib') -Directory | Where-Object { $_.Name -ne 'src' -and (Test-Path -LiteralPath (Join-Path $_.FullName 'lib')) } | ForEach-Object Name | Sort-Object)
$official = @($allTargets | Where-Object { $Targets -notcontains $_ })
$L = [Collections.Generic.List[string]]::new()
$L.Add('WEAVE TOOLCHAIN MANIFEST')
$L.Add("flavor:            $Flavor")
$L.Add("built:             $($Started.ToString('yyyy-MM-dd HH:mm:ss zzz')) on $env:COMPUTERNAME")
$L.Add("compiler:          official rustc $ExpectedRelease ($ExpectedCommit), binaries byte-identical to the rustup dist")
$L.Add("library source:    $LibrarySrc")
$L.Add("source commit:     $SrcCommit ($SrcBranch, library/ $SrcDirty)")
$L.Add("std features:      $Features")
$L.Add('std profile:       library/Cargo.toml [profile.dist] (codegen-units=1, debug=1, -Cembed-bitcode=yes, -Cforce-frame-pointers=non-leaf; panic_abort -Cpanic=abort)')
$L.Add("std -Cmetadata:    $env:__CARGO_DEFAULT_LIB_METADATA")
if ($CodegenBackend) { foreach ($t in $Targets) { $L.Add("std codegen $($t): $CodegenBackend for every std crate and build script$(if ($Built[$t].Llvm.Count) { "; llvm: $($Built[$t].Llvm -join ', ')" } else { '; no llvm crates' })") } }
else { $L.Add('std codegen:       llvm (the compiler default)') }
$L.Add("binary marker:     $(if ($HasMarker) { "$Marker  (byte string in every binary that links this std)" } else { 'none (library source has no rt::WEAVE_STD_ID)' })")
$L.Add("minimum CPU:       $(if ($MinCpu) { $MinCpu } else { 'target baseline (no target-cpu / target-feature flags on std)' })")
$L.Add("source paths:      cargo -Ztrim-paths: library -> /rustc/$ExpectedCommit/library/..., registry -> /cargo/registry/<hash>/..., target dir -> /cargo/build-dir")
foreach ($t in $Targets) { $L.Add("rustflags $($t): $($Built[$t].Rustflags)") }
$L.Add('')
$L.Add('compiler binary sha256 (identical to official):')
foreach ($k in $StageHashes.Keys) { $L.Add("  $($StageHashes[$k])  bin\$k") }
$L.Add('')
$L.Add('targets with PATCHED std (rebuilt from the source above):')
foreach ($t in $Targets) {
    $s = $Swap[$t]
    $L.Add("  $t   (build $($Built[$t].Seconds)s; std dylib: $(if ($s.Dylib) {'rebuilt'} else {'none (official has none)'}); smoke: $($SmokeResults[$t]))")
    if ($s.Extra.Count) { $L.Add("    crates not in the official std: $($s.Extra -join ', ')") }
    foreach ($f in $Built[$t].Files) { $L.Add("    $(Get-Sha256 $f)  $(Split-Path $f -Leaf)") }
    foreach ($k in $s.Kept) { $L.Add("    $($s.KeptHashes[$k.Name])  $($k.Name)   (kept from the official toolchain, unchanged; no_core, no crate dependencies)") }
}
$L.Add('')
$L.Add('targets with OFFICIAL, UNPATCHED std (copied unchanged from the rustup dist):')
foreach ($t in $official) { $L.Add("  $t") }
$L.Add('')
$L.Add($(if ($IncludeRustSrc) { 'rust-src: INCLUDED (developer copy): lib\rustlib\src\rust\library = the patched library source above. rustc then embeds this local path in user binaries.' } else { 'rust-src: NOT shipped (release toolchain). rustc embeds no local toolchain path in user binaries.' }))
$L.Add('removed rustup install metadata: lib\rustlib\{components,manifest-*,multirust-*,rust-installer-version}')
$L.Add('profiler_builtins: kept from the official toolchain, unchanged, for every patched target that has it. It is #![no_core]')
$L.Add('  with no crate dependencies, so it does not reference the rebuilt core/std (-Cprofile-generate and -Cinstrument-coverage work).')
$L.Add('known gaps vs official: compiler_builtins built without the C (compiler-rt) intrinsics (Rust implementations are used instead).')
$L | Set-Content -LiteralPath (Join-Path $Stage 'WEAVE-TOOLCHAIN.txt') -Encoding utf8NoBOM

# ---------------------------------------------------------------------------------------------
Step "Installing to $OutDir"
if (Test-Path -LiteralPath $OutDir) {
    $old = "$OutDir.old-$((Get-Date).ToString('yyyyMMddHHmmss'))"
    try { Rename-Item -LiteralPath $OutDir -NewName (Split-Path $old -Leaf) }
    catch { Fail "cannot replace $OutDir (a process may be using it: rust-analyzer, cargo, an editor). Staged result left at $Stage. $_" }
    Rename-Item -LiteralPath $Stage -NewName (Split-Path $OutDir -Leaf)
    Remove-Item -LiteralPath $old -Recurse -Force
}
else {
    Rename-Item -LiteralPath $Stage -NewName (Split-Path $OutDir -Leaf)
}

$OfficialHashesAfter = Get-CompilerHashes $OfficialToolchain
foreach ($k in $OfficialHashesBefore.Keys) {
    if ($OfficialHashesAfter[$k] -ne $OfficialHashesBefore[$k]) { Fail "official $k changed during the run" }
}
Step "Done in $([int]$Sw.Elapsed.TotalSeconds)s: $OutDir"
Get-Content -LiteralPath (Join-Path $OutDir 'WEAVE-TOOLCHAIN.txt') -TotalCount 25 | Write-Host

