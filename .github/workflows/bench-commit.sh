#!/usr/bin/env bash
#
# Build and benchmark a single commit checkout.
#
# Usage: bench-commit.sh <label> <mode> [target]
#
#   label   identifier used for output filenames (e.g. commit1, commit2)
#   mode    "quick" (3 samples, bench.toml only), "precise" (5 samples +
#           sweeps), or "confirm" (20 samples, bench_confirm_outliers.toml
#           only -- for re-checking specific sweep points flagged by a prior
#           precise run)
#   target  "all" (default), "native", "browser", or "wasm" (alias of browser,
#           which runs the wasm build inside headless Chrome)
#
# Must be run from the harness directory (e.g. tlsn-commit1/crates/harness).
# Outputs CSV files to /tmp/benchmark-results/<label>-<target>-<config>.csv
#
# Env knobs (all optional, defaults preserve release behavior):
#   DEBUG_HARNESS=1  build with `./build.sh debug` (debug logging compiled in)
#   RUST_LOG         log filter for the debug build (default: debug when
#                    DEBUG_HARNESS=1, unset otherwise)
#   DEBUG_LOG_DIR    directory receiving per-bench log tees
#                    (default: /tmp/prover-debug-logs, only when DEBUG_HARNESS=1)

set -euo pipefail

LABEL="$1"
MODE="$2"
TARGET="${3:-all}"
DEBUG_HARNESS="${DEBUG_HARNESS:-0}"
DEBUG_LOG_DIR="${DEBUG_LOG_DIR:-/tmp/prover-debug-logs}"

# normalize: wasm is the browser target (wasm-in-Chrome)
if [[ "$TARGET" == "wasm" ]]; then
  TARGET="browser"
fi

case "$TARGET" in
  all) TARGETS="native browser" ;;
  native|browser) TARGETS="$TARGET" ;;
  *)
    echo "Invalid target: $TARGET (use all|native|browser|wasm)" >&2
    exit 1
    ;;
esac

RESULTS_DIR="/tmp/benchmark-results"
mkdir -p "$RESULTS_DIR"

if [[ "$MODE" == "quick" ]]; then
  SAMPLES_ARGS="--samples 3 --samples-override"
elif [[ "$MODE" == "confirm" ]]; then
  SAMPLES_ARGS="--samples 20 --samples-override"
else
  SAMPLES_ARGS="--samples 5 --samples-override"
fi

# --- Build ------------------------------------------------------
echo "=== Building harness (DEBUG_HARNESS=${DEBUG_HARNESS}) ==="
chmod +x build.sh
if [[ "$DEBUG_HARNESS" == "1" ]]; then
  chmod +x build.wasm.sh
  ./build.sh debug
  export RUST_LOG="${RUST_LOG:-debug}"
  mkdir -p "$DEBUG_LOG_DIR"
  echo "=== Debug build, RUST_LOG=$RUST_LOG, logs tee to $DEBUG_LOG_DIR ==="
else
  ./build.sh
fi

# --- Setup network ----------------------------------------------
echo "=== Setting up network ==="
sudo ./bin/runner setup

# --- Benchmarks -------------------------------------------------
run_bench() {
  local target="$1"
  local config="$2"
  local samples_args="$3"
  local target_flag=""

  if [[ "$target" == "browser" ]]; then
    target_flag="--target browser"
  fi

  # shellcheck disable=SC2086
  if [[ "$DEBUG_HARNESS" == "1" ]]; then
    local log_file="${DEBUG_LOG_DIR}/${LABEL}-${target}-${config%.toml}.log"
    echo "=== Logging to $log_file (RUST_LOG=$RUST_LOG) ==="
    ./bin/runner $target_flag bench --config "$config" $samples_args 2>&1 | tee "$log_file"
  else
    ./bin/runner $target_flag bench --config "$config" $samples_args
  fi
  cp metrics.csv "${RESULTS_DIR}/${LABEL}-${target}-${config%.toml}.csv"
}

for target in $TARGETS; do
  if [[ "$MODE" == "confirm" ]]; then
    echo "=== Running ${target} bench_confirm_outliers ==="
    run_bench "$target" bench_confirm_outliers.toml "$SAMPLES_ARGS"
    continue
  fi

  echo "=== Running ${target} benchmarks ==="
  run_bench "$target" bench.toml "$SAMPLES_ARGS"

  if [[ "$MODE" == "precise" ]]; then
    for config in bench_bandwidth_sweep.toml bench_latency_sweep.toml bench_download_sweep.toml; do
      echo "=== Running ${target} ${config} ==="
      run_bench "$target" "$config" "--samples 5 --samples-override"
    done
  fi
done
