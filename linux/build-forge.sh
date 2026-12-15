#!/bin/bash
# build-forge.sh: Linux twin of build-forge.ps1. Builds librustc_codegen_forge.so and forge from the
# pinned Forge source (+ patches/forge) against the official rustc 1.100.0 with its official
# rustc-dev component (checked against forge/rustc-dev.psd1), on the WSL disk.
#   linux/build-forge.sh [WORKROOT]          (default ~/weave-forge-tc)
# Prints the plugin and forge paths on the last two lines.
set -euo pipefail
die() { echo "build-forge: FAILED: $*" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")/.." && pwd)
W=${1:-$HOME/weave-forge-tc}
HOSTT=x86_64-unknown-linux-gnu
REL=$(sed -n "s/^ *Release *= *'\(.*\)'.*/\1/p" "$HERE/forge/rustc-dev.psd1")
DATE=$(sed -n "s/^ *Date *= *'\(.*\)'.*/\1/p" "$HERE/forge/rustc-dev.psd1")
LINE=$(grep "'$HOSTT'" "$HERE/forge/rustc-dev.psd1")
FILE=$(echo "$LINE" | sed -n "s/.*File = '\([^']*\)'.*/\1/p")
SHA=$(echo "$LINE" | sed -n "s/.*Sha256 = '\([^']*\)'.*/\1/p")
COMMIT=$(sed -n "s/^ *Commit *= *'\(.*\)'.*/\1/p" "$HERE/forge/forge.lock.psd1")
TAG=$(sed -n "s/^ *Tag *= *'\(.*\)'.*/\1/p" "$HERE/forge/forge.lock.psd1")
REPO=$(sed -n "s/^ *Repo *= *'\(.*\)'.*/\1/p" "$HERE/forge/forge.lock.psd1")
[ -n "$REL" ] && [ -n "$FILE" ] && [ -n "$SHA" ] && [ -n "$COMMIT" ] || die "cannot read forge/*.psd1"
OFF=$HOME/.rustup/toolchains/$REL-$HOSTT
[ -x "$OFF/bin/rustc" ] || die "official $OFF missing"
mkdir -p "$W/dl" "$W/host"

# 1. host toolchain = official copy + rustc-dev
H=$W/host/$REL-dev
if [ ! -x "$H/bin/rustc" ]; then
  T=$W/dl/$FILE
  [ -f "$T" ] || curl -sS -f -o "$T" "https://static.rust-lang.org/dist/$DATE/$FILE" || die "download"
  GOT=$(sha256sum "$T" | awk '{print $1}'); [ "$GOT" = "$SHA" ] || die "$T sha256 $GOT != $SHA"
  rm -rf "$W/dl/x"; mkdir -p "$W/dl/x"; tar -xf "$T" -C "$W/dl/x"
  cp -a "$OFF" "$H.tmp"
  cp -a "$W/dl/x/${FILE%.tar.xz}/rustc-dev/." "$H.tmp/"
  rm -rf "$W/dl/x"; mv "$H.tmp" "$H"
fi
DRV=$(basename "$H"/lib/librustc_driver-*.so .so)
[ -f "$H/lib/rustlib/$HOSTT/lib/$DRV.rmeta" ] || die "rustc-dev does not match $DRV"
# rustc-dev ships a second librustc_driver in lib/rustlib/<host>/lib, and cargo puts that folder on
# LD_LIBRARY_PATH for build scripts, so a build script that runs rustc loads that copy, whose RUNPATH
# ($ORIGIN/../lib) has no libLLVM. Link libLLVM beside it (host build toolchain only, never shipped).
for f in "$H"/lib/libLLVM*; do ln -sfn "../../../$(basename "$f")" "$H/lib/rustlib/$HOSTT/lib/$(basename "$f")"; done
echo "host toolchain: $H ($DRV)"

# 2. source: clone (or reuse) + worktree at the pinned commit + patches/forge via git am
C=$W/forge-src
[ -d "$C/.git" ] || git clone --no-checkout "${FORGE_CLONE_FROM:-$REPO}" "$C"
git -C "$C" cat-file -e "$COMMIT^{commit}" 2>/dev/null || git -C "$C" fetch --no-tags origin "refs/tags/$TAG:refs/tags/$TAG"
# Named after the patch series too: a changed or added patch never reuses another series' worktree.
SERIES=$(for p in "$HERE"/patches/forge/*.patch; do [ -e "$p" ] && echo "$(basename "$p") $(sha256sum < "$p" | cut -c1-64)"; done | sha256sum | cut -c1-8)
S=$W/src-${COMMIT:0:12}-$SERIES
if [ ! -d "$S" ]; then
  git -C "$C" worktree add --detach "$S" "$COMMIT"
  for p in "$HERE"/patches/forge/*.patch; do
    [ -e "$p" ] || continue
    GIT_COMMITTER_NAME=weave-toolchain GIT_COMMITTER_EMAIL=weave-toolchain@localhost GIT_COMMITTER_DATE='1796000000 -0700' \
      git -C "$S" -c user.name=weave-toolchain -c user.email=weave-toolchain@localhost am --3way --quiet "$p" \
      || { git -C "$S" diff --name-only --diff-filter=U; die "conflict applying $(basename "$p") in $S"; }
  done
fi
echo "forge source: $S ($TAG ${COMMIT:0:12}, HEAD $(git -C "$S" rev-parse --short=12 HEAD))"

# 3. build
TG=$W/target-${COMMIT:0:12}
( cd "$S" && env -u RUSTUP_TOOLCHAIN -u RUSTFLAGS -u RUSTC_WRAPPER PATH="$H/bin:/usr/bin:/bin" RUSTC="$H/bin/rustc" RUSTC_BOOTSTRAP=1 CARGO_INCREMENTAL=0 \
    nice -n 10 "$H/bin/cargo" build --release --locked -j 12 -p rustc_codegen_forge -p forge-tool --target-dir "$TG" ) || die "cargo build"
[ -f "$TG/release/librustc_codegen_forge.so" ] && [ -x "$TG/release/forge" ] || die "outputs missing"
echo "$TG/release/librustc_codegen_forge.so"
echo "$TG/release/forge"
