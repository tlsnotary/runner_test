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
#   BROWSER_MAX_ITERS_PER_SESSION
#                    max measured bench iterations per browser session
#                    (default: 10). The wasm prover leaks threads/workers per
#                    iteration, so browser benches are split into chunks, each
#                    chunk getting a fresh browser; chunk CSVs are then
#                    amalgamated. Total iteration counts are unchanged.

set -euo pipefail

LABEL="$1"
MODE="$2"
TARGET="${3:-all}"
DEBUG_HARNESS="${DEBUG_HARNESS:-0}"
DEBUG_LOG_DIR="${DEBUG_LOG_DIR:-/tmp/prover-debug-logs}"
BROWSER_MAX_ITERS_PER_SESSION="${BROWSER_MAX_ITERS_PER_SESSION:-10}"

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
  SAMPLES=3
elif [[ "$MODE" == "confirm" ]]; then
  SAMPLES=20
else
  SAMPLES=5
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
# Native: single runner invocation per config (unchanged behavior).
# Browser: split into chunks of at most BROWSER_MAX_ITERS_PER_SESSION
# measured iterations, each chunk in a fresh browser session (fresh
# `./bin/runner bench` process), then amalgamate the chunk CSVs. Total
# iteration counts are identical to a single run.
run_bench() {
  local target="$1"
  local config="$2"
  local samples="$3"
  local target_flag=""

  if [[ "$target" == "browser" ]]; then
    target_flag="--target browser"
  fi

  if [[ "$target" != "browser" ]]; then
    ./bin/runner $target_flag bench --config "$config" --samples "$samples" --samples-override
    cp metrics.csv "${RESULTS_DIR}/${LABEL}-${target}-${config%.toml}.csv"
    return 0
  fi

  local groups
  groups=$(grep -c '^\[\[bench\]\]' "$config" || true)
  if [[ "$groups" -lt 1 ]]; then
    groups=1
  fi
  local per_chunk=$((BROWSER_MAX_ITERS_PER_SESSION / groups))
  if [[ "$per_chunk" -lt 1 ]]; then
    per_chunk=1
  fi
  if [[ "$per_chunk" -gt "$samples" ]]; then
    per_chunk="$samples"
  fi
  echo "=== Browser chunking: ${config} groups=${groups} samples=${samples} -> samples-per-chunk=${per_chunk} ==="

  local chunk_dir
  chunk_dir=$(mktemp -d)
  local remaining="$samples"
  local chunk=0
  local chunk_files=()
  while [[ "$remaining" -gt 0 ]]; do
    local n="$per_chunk"
    if [[ "$n" -gt "$remaining" ]]; then
      n="$remaining"
    fi
    chunk=$((chunk + 1))
    echo "=== Chunk ${chunk}: ${target} ${config} samples=${n} (fresh browser session) ==="
    if [[ "$DEBUG_HARNESS" == "1" ]]; then
      local log_file="${DEBUG_LOG_DIR}/${LABEL}-${target}-${config%.toml}-chunk${chunk}.log"
      echo "=== Logging to $log_file (RUST_LOG=$RUST_LOG) ==="
      ./bin/runner $target_flag bench --config "$config" --samples "$n" --samples-override 2>&1 | tee "$log_file"
    else
      ./bin/runner $target_flag bench --config "$config" --samples "$n" --samples-override
    fi
    cp metrics.csv "${chunk_dir}/chunk-${chunk}.csv"
    chunk_files+=("${chunk_dir}/chunk-${chunk}.csv")
    remaining=$((remaining - n))
  done

  # Amalgamate: header from first chunk + data rows from all chunks.
  echo "=== Amalgamating ${#chunk_files[@]} chunks -> ${LABEL}-${target}-${config%.toml}.csv ==="
  head -n 1 "${chunk_files[0]}" > metrics.csv
  local f
  for f in "${chunk_files[@]}"; do
    tail -n +2 "$f" >> metrics.csv
  done
  cp metrics.csv "${RESULTS_DIR}/${LABEL}-${target}-${config%.toml}.csv"
  rm -rf "$chunk_dir"
}

for target in $TARGETS; do
  if [[ "$MODE" == "confirm" ]]; then
    echo "=== Running ${target} bench_confirm_outliers ==="
    run_bench "$target" bench_confirm_outliers.toml "$SAMPLES"
    continue
  fi

  echo "=== Running ${target} benchmarks ==="
  run_bench "$target" bench.toml "$SAMPLES"

  if [[ "$MODE" == "precise" ]]; then
    for config in bench_bandwidth_sweep.toml bench_latency_sweep.toml bench_download_sweep.toml; do
      echo "=== Running ${target} ${config} ==="
      run_bench "$target" "$config" 5
    done
  fi
done
