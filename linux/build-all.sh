#!/bin/bash
# build-all.sh: Linux (WSL) twin of build-all.ps1. weave-1.100.0-v3-forge for x86_64-unknown-linux-gnu.
#   linux/build-all.sh [--rustup-name NAME] [--skip-control]
# 1. worktree of ~/weave/rust at the upstream tag + patches/weave via git am (committer data from series.tsv)
# 2. build-forge.sh (plugin + forge against official 1.100.0 + rustc-dev)
# 3. control: make-toolchain.sh (LLVM std) -> compare with the existing ~/weave/tc-1.100-weave3-v3
# 4. make-toolchain.sh with forgewrap.sh: std compiled by Forge
# 5. assemble weave-1.100.0-v3-forge (plugin in codegen-backends, forge + weave-forge in bin)
set -euo pipefail
die() { echo "build-all: FAILED: $*" >&2; exit 1; }
step() { echo "== $(date '+%H:%M:%S') $*"; }
HERE=$(cd "$(dirname "$0")/.." && pwd)
W=$HOME/weave-forge-tc
RUSTREPO=${WEAVE_RUST_REPO:-$HOME/weave/rust}
TAG=$(sed -n "s/^ *UpstreamTag *= *'\(.*\)'.*/\1/p" "$HERE/config/weave-v3.psd1")
NAME=""; CONTROL=1
while [ $# -gt 0 ]; do case $1 in --rustup-name) NAME=$2; shift 2 ;; --skip-control) CONTROL=0; shift ;; *) die "bad arg $1" ;; esac; done
FREE=$(df -BG --output=avail "$HOME" | tail -1 | tr -dc 0-9); [ "$FREE" -gt 40 ] || die "only ${FREE}G free on the WSL disk"
mkdir -p "$W/tc"

step "1 weave series on $TAG"
WT=$W/wt-weave-$TAG
if [ ! -d "$WT" ]; then
  BASE=$(git -C "$RUSTREPO" rev-parse "$TAG^{commit}")
  git -C "$RUSTREPO" worktree add --detach "$WT" "$BASE" > /dev/null
  while IFS=$'\t' read -r p orig cn ce cd; do
    case $p in '#'*|'') continue ;; esac
    GIT_COMMITTER_NAME=$cn GIT_COMMITTER_EMAIL=$ce GIT_COMMITTER_DATE=$cd git -C "$WT" am --3way --keep-non-patch --quiet "$HERE/patches/weave/$p" \
      || { echo "CONFLICT in $p:"; git -C "$WT" diff --name-only --diff-filter=U; die "resolve in $WT, then export-weave.ps1"; }
  done < <(tr -d '\r' < "$HERE/patches/weave/series.tsv")
fi
HEAD=$(git -C "$WT" rev-parse HEAD)
LAST=$(tr -d '\r' < "$HERE/patches/weave/series.tsv" | tail -1 | cut -f2)
echo "series HEAD $HEAD (original weave head $LAST: $([ "$HEAD" = "$LAST" ] && echo reproduced exactly || echo DIFFERENT))"
STDID=${HEAD:0:12}

step "2 build-forge"
OUTL=$(bash "$HERE/linux/build-forge.sh" "$W" | tee "$W/build-forge.out")
PLUGIN=$(echo "$OUTL" | tail -2 | head -1); FORGE=$(echo "$OUTL" | tail -1)
[ -f "$PLUGIN" ] && [ -x "$FORGE" ] || die "build-forge outputs"

MT=$HERE/linux/make-toolchain.sh
if [ "$CONTROL" = 1 ]; then
  step "3 control (LLVM std)"
  rm -rf "$W/tc/weave-$TAG-v3"
  bash "$MT" "$HEAD" "$W/tc/weave-$TAG-v3" --std-id "$STDID" --x86-64-v3 > "$W/control.log" 2>&1 || { tail -20 "$W/control.log"; die control; }
fi

step "4 std compiled by Forge"
rm -rf "$W/tc/weave-$TAG-v3-forgestd"
WEAVE_RUSTC_WRAPPER=$HERE/linux/forgewrap.sh FORGE_PLUGIN=$PLUGIN FORGE_EXPERIMENTAL_WINDOWS=1 \
FORGE_LLVM_CRATES_wasm32_unknown_unknown="compiler_builtins proc_macro" \
WEAVE_STD_CODEGEN="forge ($PLUGIN) for every std crate; llvm only for wasm32 compiler_builtins and proc_macro" \
  bash "$MT" "$HEAD" "$W/tc/weave-$TAG-v3-forgestd" --std-id "$STDID" --x86-64-v3 > "$W/forgestd.log" 2>&1 || { tail -30 "$W/forgestd.log"; die forgestd; }

step "5 assemble weave-$TAG-v3-forge"
O=$W/tc/weave-$TAG-v3-forge
rm -rf "$O.staging"; cp -a "$W/tc/weave-$TAG-v3-forgestd" "$O.staging"
REL=$("$O.staging/bin/rustc" -vV | awk '/^release:/{print $2}')
CB=$O.staging/lib/rustlib/x86_64-unknown-linux-gnu/codegen-backends; mkdir -p "$CB"
cp "$PLUGIN" "$CB/librustc_codegen_forge-$REL.so"
"$O.staging/bin/rustc" -vV > "$CB/librustc_codegen_forge-$REL.rustc-version"
cp "$FORGE" "$O.staging/bin/forge"
cat > "$O.staging/bin/weave-forge" <<'EOF'
#!/bin/sh
# weave-forge: Forge's cargo front end pinned to this toolchain; LLVM fallback off. FORGE_* you set win.
TC=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
REL=$("$TC/bin/rustc" -vV | awk '/^release:/{print $2}')
: "${FORGE_CARGO:=$TC/bin/cargo}" "${FORGE_RUSTC:=$TC/bin/rustc}" "${FORGE_HOME:=$HOME/.forge-weave}" "${FORGE_NO_LLVM_FALLBACK:=1}"
: "${FORGE_BACKEND:=$TC/lib/rustlib/x86_64-unknown-linux-gnu/codegen-backends/librustc_codegen_forge-$REL.so}"
export FORGE_CARGO FORGE_RUSTC FORGE_HOME FORGE_NO_LLVM_FALLBACK FORGE_BACKEND
unset RUSTUP_TOOLCHAIN
exec "$TC/bin/forge" "$@"
EOF
chmod +x "$O.staging/bin/weave-forge"
{ echo "WEAVE + FORGE TOOLCHAIN (Linux)"; echo "built: $(date -Is)"; echo "forge plugin sha256: $(sha256sum "$PLUGIN" | cut -d' ' -f1)"; echo "forge sha256: $(sha256sum "$FORGE" | cut -d' ' -f1)"; cat "$HERE/forge/forge.lock.psd1" | grep -E 'Tag|Commit'; } > "$O.staging/WEAVE-FORGE.txt"
rm -rf "$O"; mv "$O.staging" "$O"; rm -rf "$W/tc/weave-$TAG-v3-forgestd"
if [ -n "$NAME" ]; then
  rustup toolchain list -v | grep -q "^$NAME " && die "rustup already has $NAME"
  rustup toolchain link "$NAME" "$O"
fi
step "done: $O"
