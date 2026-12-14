#!/bin/bash
# make-toolchain.sh <port-branch> <out-dir>
#
# Builds a Rust toolchain directory = the OFFICIAL rustc/cargo/clippy/rustfmt 1.100.0 binaries, untouched,
# plus the standard library rebuilt from <port-branch> (a branch on the 1.100.0 tag in ~/weave/rust)
# for x86_64-unknown-linux-gnu and wasm32-unknown-unknown, compiled by that same official rustc.
# Ships without rust-src unless --with-rust-src (developer copy), and writes WEAVE-TOOLCHAIN.txt.
#
# Requirements: rustup toolchain 1.100.0 (x86_64-unknown-linux-gnu) with the wasm32-unknown-unknown target,
# the clone ~/weave/rust with the backtrace submodule checked out, network access for crates.io
# (std's crates.io dependencies), objdump, sha256sum.
# Every step is checked; the script stops with a message on the first failure.
set -euo pipefail
die() { echo "make-toolchain: FAILED: $*" >&2; exit 1; }
step() { echo "== $(date '+%H:%M:%S') $*"; }
trap 'die "command failed at line $LINENO: $BASH_COMMAND"' ERR

USAGE="usage: $0 <port-branch> <out-dir> --std-id <12-hex id> [--x86-64-v3] [--with-rust-src]"
[ $# -ge 2 ] || die "$USAGE"
BRANCH=$1; OUT=$2; shift 2
WITH_SRC=0; CPUFLAGS=""; MINCPU="x86-64 baseline (any x86_64 CPU; AES-NI used when detected at run time)"; STD_ID=""
while [ $# -gt 0 ]; do
  case $1 in
    --x86-64-v3) CPUFLAGS="-C target-cpu=x86-64-v3 -C target-feature=+aes"; MINCPU="x86-64-v3 + AES-NI for the x86_64 std (AVX, AVX2, BMI1/2, FMA, F16C, LZCNT, MOVBE, XSAVE, AES); e.g. Intel Haswell+ / AMD Zen 1+. On an older CPU, programs die with SIGILL"; shift ;;
    --std-id) [ $# -ge 2 ] || die "$USAGE"; STD_ID=$2; shift 2 ;;
    --with-rust-src) WITH_SRC=1; shift ;;
    *) die "$USAGE" ;;
  esac
done
[[ "$STD_ID" =~ ^[0-9a-f]{12}$ ]] || die "--std-id must be 12 lowercase hex digits (got '$STD_ID')"
MARKER="weave-std/1.100.0/$STD_ID"
REPO=${WEAVE_RUST_REPO:-$HOME/weave/rust}
RELEASE=1.100.0
OFF=$HOME/.rustup/toolchains/$RELEASE-x86_64-unknown-linux-gnu
HOST=x86_64-unknown-linux-gnu
TARGETS="x86_64-unknown-linux-gnu wasm32-unknown-unknown"
WRAP=${WEAVE_RUSTC_WRAPPER:-$(dirname "$(readlink -f "$0")")/panicwrap.sh}
WORK=$HOME/weave/mt-work/$(basename "$OUT")

[ -e "$OUT" ] && die "$OUT already exists; refusing to overwrite"
[ -x "$OFF/bin/rustc" ] || die "official toolchain $OFF missing"
[ -x "$WRAP" ] || die "panic_abort wrapper $WRAP missing or not executable"
for t in $TARGETS; do [ -d "$OFF/lib/rustlib/$t/lib" ] || die "official toolchain lacks target $t"; done

step "checking source branch and compiler identity"
COMMIT=$(git -C "$REPO" rev-parse --verify "$BRANCH^{commit}") || die "no branch $BRANCH"
TAGC=$(git -C "$REPO" rev-parse "$RELEASE^{commit}")
git -C "$REPO" merge-base --is-ancestor "$TAGC" "$COMMIT" || die "$BRANCH is not based on the $RELEASE tag"
RUSTC_HASH=$("$OFF/bin/rustc" -vV | awk '/^commit-hash:/{print $2}')
[ "$RUSTC_HASH" = "$TAGC" ] || die "official rustc commit $RUSTC_HASH != tag $RELEASE commit $TAGC"
BT_WANT=$(git -C "$REPO" ls-tree "$COMMIT" library/backtrace | awk '{print $3}')
BT_HAVE=$(git -C "$REPO/library/backtrace" rev-parse HEAD)
[ "$BT_WANT" = "$BT_HAVE" ] || die "backtrace submodule is at $BT_HAVE, $BRANCH wants $BT_WANT"

step "exporting library/ from $BRANCH ($COMMIT)"
rm -rf "$WORK"; mkdir -p "$WORK/src"
git -C "$REPO" archive "$COMMIT" library | tar -x -C "$WORK/src"
rmdir "$WORK/src/library/backtrace"
cp -r "$REPO/library/backtrace" "$WORK/src/library/backtrace"; rm -rf "$WORK/src/library/backtrace/.git"
LIB=$WORK/src/library
[ -f "$LIB/std/src/sys/hash/aes_prf.rs" ] || echo "   note: $BRANCH has no sys/hash/aes_prf.rs"

grep -q 'WEAVE_STD_ID' "$LIB/std/build.rs" || die "$BRANCH has no WEAVE_STD_ID build marker in library/std/build.rs"

step "computing path remaps to match the official std"
# Official std embeds /rustc/<tag commit>/library/... for its own sources and
# /cargo/registry/<token>/<crate>-<ver>/... for crates.io dependencies. Read the token from the official rlib.
OFF_REG=$(grep -a -o -m1 '/cargo/registry/[0-9a-f]\{16\}' "$OFF"/lib/rustlib/x86_64-unknown-linux-gnu/lib/libstd-*.rlib | head -1)
[ -n "$OFF_REG" ] || die "could not read the official registry path prefix"
# rustc applies the LAST matching --remap-path-prefix, so the more specific $LIB comes after $WORK.
REMAP="--remap-path-prefix=$WORK=/rustc/$TAGC --remap-path-prefix=$LIB=/rustc/$TAGC/library"
CH=${CARGO_HOME:-$HOME/.cargo}
for r in "$CH"/registry/src/*/; do REMAP="$REMAP --remap-path-prefix=${r%/}=$OFF_REG"; done
# Test hook only: WEAVE_TEST_NO_REMAP=1 drops the remaps to prove the leak check below fails loudly.
[ "${WEAVE_TEST_NO_REMAP:-0}" = 1 ] && { echo "   TEST: remaps disabled"; REMAP=""; }
echo "   remaps: $REMAP"

step "copying the official toolchain to $OUT"
cp -a "$OFF" "$OUT"

mkdir -p "$WORK/dummy/src"; printf '[package]\nname = "weave_sysroot_build"\nversion = "0.0.0"\nedition = "2024"\n[lib]\npath = "src/lib.rs"\n' > "$WORK/dummy/Cargo.toml"
: > "$WORK/dummy/src/lib.rs"
for t in $TARGETS; do
  step "building std for $t with the official rustc"
  T=$WORK/target-$t
  case $t in
    x86_64-unknown-linux-gnu) CRATES=std,panic_abort,panic_unwind,proc_macro,test; FEAT=(-Zbuild-std-features=panic-unwind,backtrace); TFLAGS="$CPUFLAGS" ;;
    wasm32-unknown-unknown)   CRATES=std,panic_abort,panic_unwind,proc_macro,test; FEAT=(); TFLAGS="" ;;
  esac
  ( cd "$WORK/dummy" && env -u RUSTUP_TOOLCHAIN PATH="$OFF/bin:/usr/bin:/bin" RUSTC="$OFF/bin/rustc" RUSTC_WRAPPER="$WRAP" \
      RUSTC_BOOTSTRAP=1 __CARGO_TESTS_ONLY_SRC_ROOT="$LIB" WEAVE_STD_ID="$STD_ID" \
      CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_DEBUG=line-tables-only \
      RUSTFLAGS="-Zforce-unstable-if-unmarked -Cembed-bitcode=yes -Zinline-mir $TFLAGS $REMAP" \
      nice -n 19 "$OFF/bin/cargo" build --release -j 8 --target "$t" --target-dir "$T" \
      -Zbuild-std=$CRATES "${FEAT[@]}" ) > "$WORK/build-$t.log" 2>&1 || { tail -30 "$WORK/build-$t.log"; die "std build for $t"; }
  F=$WORK/flat-$t; rm -rf "$F"; mkdir -p "$F"
  find "$T/$t/release/build" -path '*/out/lib*' \( -name '*.rlib' -o -name '*.rmeta' \) ! -name 'libweave_sysroot_build*' -exec cp {} "$F/" \;
  [ -n "$(ls "$F"/libstd-*.rlib 2>/dev/null)" ] && [ -n "$(ls "$F"/libcore-*.rlib 2>/dev/null)" ] || die "no std/core rlib built for $t"
  [ -n "$(ls "$F"/libpanic_abort-*.rlib 2>/dev/null)" ] || die "no panic_abort rlib for $t"

  step "swapping the $t std into $OUT"
  D=$OUT/lib/rustlib/$t/lib
  KEPT=""
  for f in "$D"/*.rlib "$D"/*.rmeta; do
    b=$(basename "$f"); n=${b%%-*}; ext=${b##*.}
    if compgen -G "$F/$n-*.$ext" > /dev/null; then rm "$f"; else KEPT="$KEPT ${n#lib}"; fi
  done
  if compgen -G "$D/libstd-*.so" > /dev/null; then rm "$D"/libstd-*.so; KEPT="$KEPT (official libstd .so removed: no rebuilt dylib)"; fi
  cp "$F"/*.rlib "$F"/*.rmeta "$D/"
  for n in core alloc std; do [ "$(ls "$D"/lib$n-*.rlib | wc -l)" = 1 ] || die "$t: not exactly one lib$n rlib after swap"; done
  echo "$t: rebuilt $(ls "$F"/*.rlib | wc -l) crates; kept official:${KEPT:- none}" >> "$WORK/swap.txt"
done

rm -rf "$OUT/lib/rustlib/src"
if [ "$WITH_SRC" = 1 ]; then
  step "installing rust-src (patched library/) for a developer copy"
  mkdir -p "$OUT/lib/rustlib/src/rust"
  cp -r "$LIB" "$OUT/lib/rustlib/src/rust/library"
  rm -rf "$OUT/lib/rustlib/src/rust/library/backtrace/.git"
  SRCNOTE="installed (developer copy, --with-rust-src): patched library/ of the source commit. WARNING: as with official rustc + rust-src, user binaries may then contain a path into $OUT/lib/rustlib/src"
else
  SRCNOTE="not installed (release default, like the official toolchain without the rust-src component)"
fi

step "smoke tests"
SM=$WORK/smoke; mkdir -p "$SM"
printf 'fn main() { let m: std::collections::HashMap<u32, String> = (0..1000u32).map(|i| (i, i.to_string())).collect();\n  assert_eq!(m[&999], "999"); assert_eq!("hello world".find("wor"), Some(6)); assert_eq!("12345678".parse::<u32>(), Ok(12345678));\n  let mut v: Vec<u32> = (0..1000).collect(); v.retain(|x| x %% 3 != 0); assert_eq!(v.len(), 666);\n  println!("ok"); }\n' > "$SM/hello.rs"
"$OUT/bin/rustc" -O --remap-path-prefix="$SM=/smoke" "$SM/hello.rs" -o "$SM/hello" || die "hello build"
[ "$("$SM/hello")" = ok ] || die "hello run"
AES=$(objdump -d "$SM/hello" | grep -c aesenc || true); [ "$AES" -gt 0 ] || die "x86_64 hello has no aesenc: patched std not linked"
"$OUT/bin/rustc" -O -C panic=abort --remap-path-prefix="$SM=/smoke" "$SM/hello.rs" -o "$SM/hello-abort" || die "panic=abort build"
"$SM/hello-abort" > /dev/null || die "panic=abort run"
printf '#[unsafe(no_mangle)] pub extern "C" fn weave_probe(n: u32) -> u32 { let s = n.to_string(); let m: std::collections::HashMap<String, u32> = [(s.clone(), n)].into(); s.parse::<u32>().unwrap() + m.len() as u32 }\n' > "$SM/w.rs"
"$OUT/bin/rustc" -O --remap-path-prefix="$SM=/smoke" --target wasm32-unknown-unknown --crate-type cdylib "$SM/w.rs" -o "$SM/w.wasm" || die "wasm32 cdylib build"
MX=$(grep -a -c "$MARKER" "$SM/hello" || true); [ "$MX" -gt 0 ] || die "marker $MARKER missing from the x86_64 hello binary"
MW=$(grep -a -c "$MARKER" "$SM/w.wasm" || true); [ "$MW" -gt 0 ] || die "marker $MARKER missing from the wasm32 cdylib"
# No smoke-test binary may name $HOME, the output directory or the work directory. In a --with-rust-src developer
# copy, rustc maps /rustc/<hash>/library back to the installed rust-src for inlined std code (official rustc does the
# same), so only that prefix is tolerated there; the release default tolerates nothing.
leaks() { { grep -a -o -e "$HOME[A-Za-z0-9_./-]*" -e "$OUT[A-Za-z0-9_./-]*" -e "$WORK[A-Za-z0-9_./-]*" "$1" || true; } |
  awk -v p="$OUT/lib/rustlib/src/rust/library/" -v w="$WITH_SRC" '!(w == 1 && index($0, p) == 1)' | wc -l; }
for b in "$SM/hello" "$SM/hello-abort" "$SM/w.wasm"; do
  n=$(leaks "$b"); [ "$n" = 0 ] || die "$b embeds $n local paths ($HOME / $OUT / $WORK): $( { grep -a -o -e "$HOME[A-Za-z0-9_./-]*" "$b" || true; } | sort -u | head -3 | tr '\n' ' ')"
done
PFX=$(grep -a -o '/rustc/[0-9a-f]*/library' "$SM/hello" | sort -u | tr '\n' ' ')
[ "$PFX" = "/rustc/$TAGC/library " ] || die "unexpected std source prefixes in hello: $PFX"

step "writing the manifest"
SHA=$(sha256sum "$OUT"/lib/librustc_driver-*.so | awk '{print $1}')
{
  echo "WEAVE toolchain"
  echo "built:            $(date -Is) on $(uname -n) ($(. /etc/os-release && echo "$PRETTY_NAME"), glibc $(ldd --version | head -1 | awk '{print $NF}'))"
  echo "source branch:    $BRANCH"
  echo "source commit:    $COMMIT (tree $(git -C "$REPO" rev-parse "$COMMIT^{tree}"))"
  echo "std id (marker):  $MARKER  (WEAVE_STD_ID=$STD_ID, embedded in every binary that links this std)"
  echo "source paths:     remapped to the official prefixes: /rustc/$TAGC/library and $OFF_REG; smoke binaries contain no $HOME, output-dir or build-dir paths."
  echo "base release:     $RELEASE (tag commit $TAGC)"
  echo "compiler:         official, unmodified: $("$OUT/bin/rustc" -V)"
  echo "librustc_driver:  $(basename "$OUT"/lib/librustc_driver-*.so) sha256 $SHA"
  echo "targets patched:  $TARGETS (std rebuilt from source commit by the official rustc)"
  echo "targets official: none other installed (only the two above have a std in this directory)"
  echo "x86_64 std flags: ${CPUFLAGS:-none (generic x86-64)}"
  echo "std codegen:      ${WEAVE_STD_CODEGEN:-llvm (the compiler default)}"
  echo "minimum CPU:      $MINCPU"
  echo "rust-src:         $SRCNOTE"
  echo "std build flags:  RUSTC_BOOTSTRAP=1 -Zforce-unstable-if-unmarked -Cembed-bitcode=yes -Zinline-mir, release profile (opt-level 3),"
  echo "                  codegen-units=1, debuginfo=line-tables-only (official std ships line tables too),"
  echo "                  panic_abort crate built with -C panic=abort; x86_64 features panic-unwind,backtrace; wasm32 default features"
  sed 's/^/swap:             /' "$WORK/swap.txt"
  echo "known gaps:       no libstd .so dylib; profiler_builtins and sysroot crates are the official builds;"
  echo "                  compiler_builtins without compiler-rt C implementations; std metadata embedded in the rlibs"
  echo "                  (official ships it split into .rmeta; costs disk only)"
  echo "smoke:            x86_64 hello ok (aesenc in binary: $AES, marker x$MX, no local paths), panic=abort ok,"
  echo "                  wasm32 cdylib ok (marker x$MW)"
} > "$OUT/WEAVE-TOOLCHAIN.txt"
cat "$OUT/WEAVE-TOOLCHAIN.txt"
step "done: $OUT"
