# The official rustc-dev component of the compiler weave reuses (decision 339). Its rlibs are
# what rustc_codegen_forge links against; weave's rustc_driver-7e26db7803845d2b.dll is the
# official binary, so a plugin built against this component loads into weave unchanged.
# Hashes: the channel manifest's xz_hash, equal to the published .sha256.
@{
    Release = '1.100.0'
    Date    = '2026-11-12'
    Hosts   = @{
        'x86_64-pc-windows-msvc'   = @{ File = 'rustc-dev-1.100.0-x86_64-pc-windows-msvc.tar.xz';   Sha256 = '6280f7a8977fc70eb40c66fcd9c2b21c513322034e7884adc126ab66c26ed682' }
        'x86_64-unknown-linux-gnu' = @{ File = 'rustc-dev-1.100.0-x86_64-unknown-linux-gnu.tar.xz'; Sha256 = 'd392d050c615f9aa85b46e6267c1d2a72ca41d8b2216a13895c872a2ee18cac6' }
    }
}
