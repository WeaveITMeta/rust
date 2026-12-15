# Weave Forge

Weave is a Rust toolchain built from the official Rust release plus a small set of
standard-library patches, with an optional build that uses
[Prism Forge](https://github.com/0xtlt/forge) as the code generator instead of LLVM.

Everything here is produced by scripts. No file in the Rust tree is edited by hand:
the weave changes are a `git format-patch` series applied with `git am`, and Forge is
fetched at a pinned commit and built against the matching official compiler. When Rust
or Forge ships a new release, run the same commands with the new tag.

## What weave changes

Weave reuses the official `rustc` and `cargo` binaries unchanged (byte-identical to the
rustup release). Only the standard library is rebuilt, from 12 patches on the release tag:

- a faster default hasher for short keys, using AES-128 where the CPU has AES-NI
- SSE2 `memchr` and `memrchr` on x86_64
- a SIMD prefilter for forward `&str` searches
- faster decimal integer formatting
- a branch-free `Vec::retain` for small elements
- a build marker string in every binary that links weave's std

The list with authors and commit metadata is in `patches/weave/series.tsv`.

On Windows x86_64 the standard library is compiled with
`-Ctarget-cpu=x86-64-v3 -Ctarget-feature=+aes`, so programs built with it need a
Haswell (Intel) or Excavator/Zen (AMD) CPU or newer. Other targets use their baseline.

## Toolchains it builds

| Name | Code generator | Use |
|---|---|---|
| `weave-1.100.0-v3` | LLVM (official) | release builds |
| `weave-1.100.0-v3-forge` | Prism Forge v0.2.1 plus `patches/forge`, LLVM fallback off | fast check and test builds |

In the Forge toolchain, Forge compiles your crates, their dependencies, build scripts,
proc-macros and the standard library. LLVM is still present in these places: inside the
official `rustc_driver` (unused for code generation), `rust-lld` for linking wasm32,
wasm32's `compiler_builtins` and `proc_macro` (Forge has no `f16` on wasm32), and the
std targets weave ships unpatched (iOS, visionOS, wasip2, x86_64 Android).

Forge's Windows support is marked experimental upstream, and Forge auto-vectorizes much
less than LLVM. Weave uses it for check and test builds, and keeps release builds on LLVM
until a project passes its own tests under Forge.

## Requirements

- Git and rustup. PowerShell 7 on Windows; bash in Linux.
- A clone of this repository (`WeaveITMeta/rust`) with the `rust-lang/rust` tags.
- The official toolchain of the same version, with `rustc-dev` for the Forge build:
  `rustup toolchain install 1.100.0` and `rustup component add rustc-dev --toolchain 1.100.0`.
- Windows: Visual Studio Build Tools (MSVC linker).

The scripts default to paths under `C:\OpenSource`. Every path is a parameter; read the
`param(...)` block at the top of each script.

## Build

Windows:

```powershell
pwsh -File build-all.ps1 -UpstreamTag 1.100.0 -RustupName weave-1.100.0-v3-forge
```

Linux:

```bash
bash linux/build-all.sh --rustup-name weave-1.100.0-v3-forge
```

`build-all` applies the patch series to a fresh worktree at the tag, builds weave's std,
builds the Forge plugin and `forge` from source, assembles the toolchain and links it with
rustup. It refuses to relink a name that already exists.

## Use

With the Forge toolchain, use `weave-forge` (in the toolchain's `bin` folder:
`weave-forge.cmd` on Windows, `weave-forge` on Linux) where you would type `cargo`:

```powershell
<toolchain>\bin\weave-forge.cmd build --release
<toolchain>\bin\weave-forge.cmd test -p my-crate
```

It runs Forge's cargo front end with its build cache, and turns the LLVM fallback off, so a
crate Forge cannot compile is an error rather than a silent switch. Plain `rustc` in that
toolchain uses LLVM unless you pass `-Zcodegen-backend=forge` (with `RUSTC_BOOTSTRAP=1`,
and `FORGE_EXPERIMENTAL_WINDOWS=1` on Windows).

## Updating

- New Rust release: `pwsh -File apply-weave.ps1 -UpstreamTag <tag>`. Any patch that no
  longer applies stops the run with the conflicted files listed. After fixing,
  `export-weave.ps1` regenerates the series.
- New Forge release: `pwsh -File update-forge.ps1 <tag>`. It re-pins `forge/forge.lock.psd1`
  and reruns the build. `patches/forge/` holds four small patches on the pinned Forge:
  - `0001` lets Forge build against a stable compiler;
  - `0002` compiles proc-macros with Forge on Windows;
  - `0003` fixes `LNK1223: invalid .pdata contributions` from MSVC `link.exe` on very large
    crates (a codegen unit too big for one section per function put hot and cold code under
    one `.pdata`);
  - `0004` passes rustc its arguments in a file on Windows when Forge's added flags would make
    the command line too long (`os error 206`), so long target paths work.

  `build-forge` makes the Forge source worktree `src-<commit>-<series hash>`, so a changed
  patch series always gets a fresh worktree. Drop a patch once the Forge release it targets
  includes the fix.

## License

The standard-library patches modify the Rust project's code and are under the same terms:
MIT OR Apache-2.0. Prism Forge is MIT OR Apache-2.0 and is fetched from its own repository,
not copied here.
