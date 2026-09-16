#!/bin/sh

# Ensure the script runs in the folder that contains this script
cd "$(dirname "$0")"

# wasm-pack 0.14.0+ is required for custom profile support
cargo install wasm-pack

CARGO_FLAGS="-Zbuild-std=panic_abort,std"
WASM_PACK_FLAGS=""

# Args (any order): [debug] [--no-opt].
for arg in "$@"; do
    case "$arg" in
        debug)
            # Disable default features to remove tracing/release_max_level_off
            CARGO_FLAGS="--no-default-features $CARGO_FLAGS"
            ;;
        --no-opt)
            # Skip wasm-opt (faster builds, closer-to-source semantics).
            WASM_PACK_FLAGS="--no-opt"
            ;;
    esac
done

rustup run nightly \
    wasm-pack build executor \
        --profile wasm \
        --target web \
        --out-dir=../static/generated \
        $WASM_PACK_FLAGS \
        -- $CARGO_FLAGS
