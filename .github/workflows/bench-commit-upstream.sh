#!/usr/bin/env bash
#
# VENDORED from tlsnotary/tlsn .github/workflows/bench-commit.sh
#   repo: https://github.com/tlsnotary/tlsn
#   ref:  b9b2e9e2644810207938274dd918bafbd65877a7 (main)
#   vendored: 2026-09-26
#
# This is upstream's un-chunked bench-commit.sh (deliberately NOT runner_test's
# chunked variant, which papers over the browser/wasm hang under investigation)
# with LOCAL MODIFICATIONS marked "LOCAL:". Vendored so
# regression-upstream-sized.yml can run it as-is, without sed/awk patching a
# live upstream checkout (which is fragile and once stripped the +x bit).
#
# Re-sync manually when upstream changes; re-check the two LOCAL blocks.
#
# LOCAL MOD 1: `SWEEP` env var restricts the precise sweep loop to one config
#              (bandwidth|latency|download|all). Default `all` == upstream.
# LOCAL MOD 2: after each browser bench, kill any leftover harness Chrome and
#              verify it is gone. Non-fatal: logs to browser-teardown.txt and
#              moves on either way.
# LOCAL MOD 3: `RUN_BENCH_TOML=0` skips the representative bench.toml run.
#              Used for sweep-only jobs so bench.toml isn't duplicated across
#              every sweep denomination. Default `1` == upstream.
#
# Usage: bench-commit.sh <label> <mode>   (run from crates/harness)
#   label   identifier used for output filenames (e.g. commit1, commit2)
#   mode    "quick" (3 samples, bench.toml only) or "precise" (5 samples + sweeps)
# Outputs CSV files to /tmp/benchmark-results/<label>-<target>-<config>.csv

set -euo pipefail

LABEL="$1"
MODE="$2"

RESULTS_DIR="/tmp/benchmark-results"
mkdir -p "$RESULTS_DIR"

if [[ "$MODE" == "quick" ]]; then
  SAMPLES_ARGS="--samples 3 --samples-override"
else
  SAMPLES_ARGS="--samples 5 --samples-override"
fi

# LOCAL MOD 3: whether to run the representative bench.toml (default: yes).
RUN_BENCH_TOML="${RUN_BENCH_TOML:-1}"

# LOCAL MOD 1: configurable sweep subset (default: all, matching upstream).
SWEEP="${SWEEP:-all}"
case "$SWEEP" in
  all)       SWEEP_CFGS="bench_bandwidth_sweep.toml bench_latency_sweep.toml bench_download_sweep.toml" ;;
  bandwidth) SWEEP_CFGS="bench_bandwidth_sweep.toml" ;;
  latency)   SWEEP_CFGS="bench_latency_sweep.toml" ;;
  download)  SWEEP_CFGS="bench_download_sweep.toml" ;;
  *) echo "::error::unknown SWEEP: $SWEEP"; exit 1 ;;
esac

# --- Build ------------------------------------------------------
echo "=== Building harness ==="
chmod +x build.sh
./build.sh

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
  ./bin/runner $target_flag bench --config "$config" $samples_args
  cp metrics.csv "${RESULTS_DIR}/${LABEL}-${target}-${config%.toml}.csv"

  # LOCAL MOD 2: browser teardown (non-fatal). The harness's own shutdown is
  # best-effort (5s cap, and it only reaps the `sudo` wrapper, not Chrome), so
  # kill any leftover harness Chrome and verify it is gone. Never fails.
  if [[ "$target" == "browser" ]]; then
    report="$RESULTS_DIR/browser-teardown.txt"
    pat='--user-data-dir=/tmp/tmp\.'
    if pgrep -f -- "$pat" >/dev/null 2>&1; then
      echo "[$(date -u +%T)] leftover after ${LABEL}/browser/${config}; killing + verifying" >> "$report" || true
      pgrep -af -- "$pat" >> "$report" || true
      pkill -KILL -f -- "$pat" 2>/dev/null || true
      deadline=$((SECONDS + 10))
      while pgrep -f -- "$pat" >/dev/null 2>&1 && [[ "$SECONDS" -lt "$deadline" ]]; do sleep 1; done
      if pgrep -f -- "$pat" >/dev/null 2>&1; then
        echo "[$(date -u +%T)] STILL ALIVE after kill (${LABEL}/browser/${config}):" >> "$report" || true
        pgrep -af -- "$pat" >> "$report" || true
        for p in $(pgrep -f -- "$pat"); do
          printf '  pid %s state %s\n' "$p" "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)" >> "$report" || true
        done
        echo "::warning::chrome survived kill after ${LABEL}/browser/${config} (see browser-teardown.txt)"
      else
        echo "[$(date -u +%T)] killed+confirmed clean after ${LABEL}/browser/${config}" >> "$report" || true
      fi
    else
      echo "[$(date -u +%T)] clean after ${LABEL}/browser/${config}" >> "$report" || true
    fi
  fi
}

for target in native browser; do
  if [[ "$RUN_BENCH_TOML" == "1" ]]; then
    echo "=== Running ${target} benchmarks ==="
    run_bench "$target" bench.toml "$SAMPLES_ARGS"
  else
    echo "=== Skipping ${target} bench.toml (RUN_BENCH_TOML=0) ==="
  fi

  if [[ "$MODE" == "precise" ]]; then
    # shellcheck disable=SC2086
    for config in $SWEEP_CFGS; do
      echo "=== Running ${target} ${config} ==="
      run_bench "$target" "$config" "--samples 5 --samples-override"
    done
  fi
done
