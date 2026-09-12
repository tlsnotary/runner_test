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
#                    (default: 5). The browser prover stalls after a handful
#                    of iterations, so browser benches are split into chunks,
#                    each chunk getting a fresh browser; chunk CSVs are then
#                    amalgamated. Total iteration counts are unchanged.
#   BENCH_CONFIGS    space-separated config override for the precise sweeps
#                    (default: bandwidth/latency/download sweeps). Used to
#                    target a single sweep in smoke tests.

set -euo pipefail

LABEL="$1"
MODE="$2"
TARGET="${3:-all}"
DEBUG_HARNESS="${DEBUG_HARNESS:-0}"
DEBUG_LOG_DIR="${DEBUG_LOG_DIR:-/tmp/prover-debug-logs}"
BROWSER_MAX_ITERS_PER_SESSION="${BROWSER_MAX_ITERS_PER_SESSION:-5}"
BENCH_CONFIGS="${BENCH_CONFIGS:-bench_bandwidth_sweep.toml bench_latency_sweep.toml bench_download_sweep.toml}"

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
#
# Tiling: sample rounds outer, bench-entry slices inner. Each chunk run uses
# --samples 1 on a generated config holding a slice of [[bench]] entries
# (all [[group]] definitions are kept), so every chunk runs at most
# BROWSER_MAX_ITERS_PER_SESSION measured iterations regardless of group
# count. Each chunk still runs its own warmup.
make_chunk_config() {
  local config="$1" start="$2" count="$3" outfile="$4"
  awk -v s="$start" -v n="$count" '
    /^\[\[bench\]\]/ { idx++; inbench=1 }
    !inbench { header = header $0 "\n"; next }
    { blocks[idx] = blocks[idx] $0 "\n" }
    END {
      printf "%s", header;
      for (i = s; i < s + n && i <= idx; i++) printf "%s", blocks[i];
    }' "$config" > "$outfile"
}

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

  local entries
  entries=$(grep -c '^\[\[bench\]\]' "$config" || true)
  if [[ "$entries" -lt 1 ]]; then
    entries=1
  fi
  local cap="$BROWSER_MAX_ITERS_PER_SESSION"
  if [[ "$cap" -lt 1 ]]; then
    cap=1
  fi
  # bench entries per chunk run (each run uses --samples 1)
  local slice="$cap"
  if [[ "$slice" -gt "$entries" ]]; then
    slice="$entries"
  fi
  echo "=== Browser chunking: ${config} entries=${entries} samples=${samples} -> slice=${slice} bench(es) x 1 sample per chunk (cap ${cap}/session) ==="

  local chunk_dir
  chunk_dir=$(mktemp -d)
  local chunk=0
  local chunk_files=()
  local round start
  for ((round = 1; round <= samples; round++)); do
    for ((start = 1; start <= entries; start += slice)); do
      local count="$slice"
      if [[ $((start + count - 1)) -gt "$entries" ]]; then
        count=$((entries - start + 1))
      fi
      chunk=$((chunk + 1))
      local chunk_config="${chunk_dir}/chunk-${chunk}.toml"
      make_chunk_config "$config" "$start" "$count" "$chunk_config"
      echo "=== Chunk ${chunk}: ${target} ${config} round ${round}/${samples} benches ${start}-$((start + count - 1))/${entries} (fresh browser session) ==="
      if [[ "$DEBUG_HARNESS" == "1" ]]; then
        local log_file="${DEBUG_LOG_DIR}/${LABEL}-${target}-${config%.toml}-chunk${chunk}.log"
        echo "=== Logging to $log_file (RUST_LOG=$RUST_LOG) ==="
        ./bin/runner $target_flag bench --config "$chunk_config" --samples 1 --samples-override 2>&1 | tee "$log_file"
      else
        ./bin/runner $target_flag bench --config "$chunk_config" --samples 1 --samples-override
      fi
      cp metrics.csv "${chunk_dir}/chunk-${chunk}.csv"
      chunk_files+=("${chunk_dir}/chunk-${chunk}.csv")
    done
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
    # shellcheck disable=SC2086
    for config in $BENCH_CONFIGS; do
      echo "=== Running ${target} ${config} ==="
      run_bench "$target" "$config" 5
    done
  fi
done
