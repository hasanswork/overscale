#!/bin/sh
# Builds the Windows app (which is also its own setup program) on a Mac with cargo-xwin.
# Build paths are replaced so the .exe does not carry this machine's folder names.
set -e
cd "$(dirname "$0")"
ROOT="$(cd .. && pwd)"
US=$(printf '\037')
export CARGO_ENCODED_RUSTFLAGS="-C${US}target-feature=+crt-static${US}--remap-path-prefix=$HOME=/build${US}--remap-path-prefix=$ROOT=/overscale"
cargo xwin build --release --target x86_64-pc-windows-msvc
mkdir -p ../dist
OUT="../dist/$(date +%F)_Overscale_Setup.exe"
N=2
while [ -e "$OUT" ]; do OUT="../dist/$(date +%F)_Overscale_Setup_v$N.exe"; N=$((N + 1)); done   # never overwrite an earlier build
cp target/x86_64-pc-windows-msvc/release/rdclient.exe "$OUT"
echo "built $OUT"
