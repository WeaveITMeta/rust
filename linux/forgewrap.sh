#!/bin/sh
# RUSTC_WRAPPER for a Forge-compiled std (make-toolchain.sh via WEAVE_RUSTC_WRAPPER):
# panic_abort gets -C panic=abort (as panicwrap.sh does), and every compiled crate gets
# -Zcodegen-backend=$FORGE_PLUGIN, except the crates named in FORGE_LLVM_CRATES_<target with _>
# (space separated), which stay on the compiler's LLVM.
case " $* " in *" --crate-name "*) ;; *) exec "$@" ;; esac
crate=$(printf '%s\n' "$@" | awk 'p{print;exit} $0=="--crate-name"{p=1}')
target=$(printf '%s\n' "$@" | awk 'p{print;exit} $0=="--target"{p=1}')
var=FORGE_LLVM_CRATES_$(printf '%s' "$target" | tr '.-' '__')
eval "llvm=\${$var:-}"
extra=""
case " $llvm " in *" $crate "*) ;; *) extra="-Zcodegen-backend=$FORGE_PLUGIN" ;; esac
case "$crate" in panic_abort) extra="$extra -C panic=abort" ;; esac
exec "$@" $extra