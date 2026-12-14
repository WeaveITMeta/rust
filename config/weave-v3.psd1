# Build configuration of weave-1.100.0-v3, as recorded in that toolchain's WEAVE-TOOLCHAIN.txt
# (built 2026-11-30 12:18 -07:00 from port/1.100-all 35c9d0a86ea1 by build\tc\make-toolchain.ps1).
# weave is NOT an x.py build: it is the official rustup compiler (binaries byte-identical) plus a
# standard library rebuilt from the patched library/ tree. This file holds the make-toolchain.ps1
# parameters; build-weave.ps1 passes them through.
@{
    # Upstream release the patch series sits on, and its commit (rustc -vV commit-hash).
    UpstreamTag      = '1.100.0'
    UpstreamCommit   = '0ef1bc386059596dada8fb65b50425aab2ea637a'
    # The rustup toolchain whose compiler is reused unchanged.
    OfficialToolchain = '1.100.0-x86_64-pc-windows-msvc'

    # Targets whose std is rebuilt from the patched library (the rest are copied from the official dist).
    Targets          = @('x86_64-pc-windows-msvc', 'wasm32-unknown-unknown', 'aarch64-linux-android')
    # Extra std rustflags per target.
    TargetRustflags  = @{ 'x86_64-pc-windows-msvc' = '-Ctarget-cpu=x86-64-v3 -Ctarget-feature=+aes' }
    MinCpu           = 'x86_64-pc-windows-msvc std: x86-64-v3 + AES-NI (AVX, AVX2, BMI1, BMI2, FMA, F16C, LZCNT, MOVBE, AES; Intel Haswell / AMD Excavator or Zen and newer). wasm32 and aarch64-linux-android std: target baseline.'

    # Official std targets that must be present in the official toolchain (rustup target add) and that
    # weave ships unpatched.
    OfficialOnlyTargets = @('aarch64-apple-ios', 'aarch64-apple-visionos', 'aarch64-apple-visionos-sim', 'wasm32-wasip2', 'x86_64-linux-android')

    # The submodule make-toolchain.ps1 needs (library/backtrace), pinned by the tree itself.
    Submodules       = @('library/backtrace')
}
