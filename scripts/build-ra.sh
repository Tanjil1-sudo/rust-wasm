#!/usr/bin/env bash
set -e

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

apply_patches $RA_SRC 'rust-analyzer-*.patch'
apply_rules $RA_SRC $REPO/rules/rust-analyzer.yml $REPO/files/rust-analyzer
apply_patches $RUST_SRC 'rustfmt-*.patch'
apply_rules $RUST_SRC $REPO/rules/rustfmt.yml $REPO/files/rustfmt
for crate in rustc_ast rustc_ast_pretty rustc_data_structures rustc_errors rustc_expand rustc_parse rustc_session rustc_span; do
  cargo add --manifest-path $RUST_SRC/src/tools/rustfmt/Cargo.toml --path $RUST_SRC/compiler/$crate
done
cargo add --manifest-path $RUST_SRC/src/tools/rustfmt/Cargo.toml thin-vec@0.2.18
apply_rules $RA_SRC $REPO/rules/rust-analyzer-format.yml

cd $RA_SRC

# parking_lot_core's wasm threads parker needs an unstable feature (rust-analyzer only enables the default ones)
cargo add --package rust-analyzer "parking_lot_core@0.9" --features nightly
cargo add --package rust-analyzer --path $RUST_SRC/src/tools/rustfmt --no-default-features
export RUSTC_BOOTSTRAP=1
export CFG_RELEASE=$RUST_REV CFG_RELEASE_CHANNEL=stable CFG_COMPILER_HOST_TRIPLE=$HOST

# salsa cancels in-flight queries by unwinding, and wasm32-wasip1 has no unwinding (panic=abort), so any edit that
# lands during analysis aborted the server. rules/salsa.yml stops setting the flag: the writer waits instead.
cargo fetch --target $HOST
SALSA_VER=$(grep -A1 '^name = "salsa"$' Cargo.lock | grep -m1 version | cut -d'"' -f2)
rm -rf $ROOT/salsa
cp -r "$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/salsa-$SALSA_VER)" $ROOT/salsa
apply_rules $ROOT/salsa $REPO/rules/salsa.yml
sed -i "s|^\[patch.'crates-io'\]|&\nsalsa = { path = \"$ROOT/salsa\" }|" Cargo.toml

# strip=debuginfo keeps the target_features section, so wasm-opt can detect features itself
export CARGO_PROFILE_RELEASE_DEBUG=false CARGO_PROFILE_RELEASE_STRIP=debuginfo CARGO_PROFILE_RELEASE_OPT_LEVEL=s \
  CARGO_PROFILE_RELEASE_LTO=true CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_PANIC=abort

# mimalloc replaces wasi-libc's dlmalloc: -20% CPU on a cold std analysis, -32% over an edit session, +20% peak RSS, +0.1 MB.
# Its C sources need the wasi-sdk compiler.
export CC_wasm32_wasip1_threads=$WASI_SDK/bin/wasm32-wasip1-threads-clang AR_wasm32_wasip1_threads=$WASI_SDK/bin/ar

# rustc_parse asserts rustc_lexer::UNICODE_VERSION == rustc_span::UNICODE_VERSION. rustc_lexer re-exports that
# from the unicode-ident crate, rustc_span from unicode-width, and rustc_lexer also checks unicode-properties
# against unicode-ident. rust-analyzer resolves its own workspace, so crates.io releases newer than rust
# $RUST_REV's Cargo.lock (unicode-ident 1.0.27, unicode-width 0.2.3, unicode-normalization 0.1.26) bump the Unicode version and trip the
# assert. Pin all four to rust $RUST_REV's locked versions so every Unicode table rustc_parse checks agrees.
cargo update -p unicode-ident --precise 1.0.24
cargo update -p unicode-properties --precise 0.1.4
cargo update -p unicode-normalization --precise 0.1.25
UW=$(grep -A1 '^name = "unicode-width"$' Cargo.lock | grep -m1 -oE '0\.2\.[0-9]+')
cargo update "unicode-width@${UW}" --precise 0.2.2

echo "building rust-analyzer"
cargo build --release --target $HOST --bin rust-analyzer --features mimalloc
mkdir -p $OUT
cp target/$HOST/release/rust-analyzer.wasm $OUT/rust-analyzer.names.wasm
wasm-opt -Os --strip-debug $OUT/rust-analyzer.names.wasm -o $OUT/rust-analyzer.wasm

echo "BUILD DONE"
