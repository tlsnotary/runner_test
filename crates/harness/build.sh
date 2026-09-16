#!/bin/sh

# Ensure the script runs in the folder that contains this script
cd "$(dirname "$0")"

# Args (any order): [debug] [--no-opt]. Extra args pass through to build.wasm.sh.
MODE=""
WASM_NO_OPT=""

for arg in "$@"; do
    case "$arg" in
        debug) MODE="debug" ;;
        --no-opt) WASM_NO_OPT="--no-opt" ;;
    esac
done

RUNNER_FEATURES=""
EXECUTOR_FEATURES=""

if [ "$MODE" = "debug" ]; then
    RUNNER_FEATURES="--features debug"
    EXECUTOR_FEATURES="--no-default-features --features debug"
fi

cargo build --release \
    --package tlsn-harness-runner $RUNNER_FEATURES \
    --package tlsn-harness-executor $EXECUTOR_FEATURES \
    --package tlsn-server-fixture \
    --package tlsn-harness-plot

mkdir -p bin

cp ../../target/release/tlsn-harness-runner bin/runner
cp ../../target/release/tlsn-harness-executor-native bin/executor-native
cp ../../target/release/tlsn-server-fixture bin/server-fixture
cp ../../target/release/tlsn-harness-wasm-server bin/wasm-server
cp ../../target/release/tlsn-harness-plot bin/tlsn-harness-plot

if [ "$MODE" = "debug" ]; then
    ./build.wasm.sh debug $WASM_NO_OPT
else
    ./build.wasm.sh $WASM_NO_OPT
fi
