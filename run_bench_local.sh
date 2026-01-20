#!/bin/bash
set -e

# Local benchmark runner script
# Simulates the CI benchmark workflow for local testing

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Configuration
COMMIT1="${1:-debug-chrome-startup}"
COMMIT2="${2:-main}"
MODE="${3:-quick}"
TLSN_REPO="${TLSN_REPO:-https://github.com/themighty1/tlsn.git}"

echo "========================================="
echo "TLSNotary Benchmark Runner (Local)"
echo "========================================="
echo "Baseline:   $COMMIT1"
echo "Comparison: $COMMIT2"
echo "Mode:       $MODE"
echo "========================================="
echo

# Create temporary directory for benchmark work
WORK_DIR="/tmp/tlsn-bench-$$"
mkdir -p "$WORK_DIR"
cd "$WORK_DIR"

echo "Working directory: $WORK_DIR"
echo

# Function to cleanup
cleanup() {
    echo "Cleaning up..."
    cd /
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# Function to run native benchmark
run_native_bench() {
    local commit=$1
    local output_csv=$2
    local commit_dir="tlsn-${commit//\//-}"

    echo "=== Running NATIVE benchmark for $commit ==="

    # Clone and checkout
    if [ ! -d "$commit_dir" ]; then
        git clone "$TLSN_REPO" "$commit_dir"
    fi
    cd "$commit_dir"
    git checkout "$commit"

    # Build harness
    cd crates/harness
    chmod +x build.sh
    ./build.sh

    # Setup network (only needed once)
    if [ ! -f /tmp/tlsn-network-setup ]; then
        sudo ./bin/runner setup
        touch /tmp/tlsn-network-setup
    fi

    # Run benchmark
    if [ "$MODE" == "quick" ]; then
        echo "Running quick native benchmark (bench_minimal.toml only)..."
        ./bin/runner bench --config bench_minimal.toml
    else
        echo "Running precise native benchmarks (all configs)..."
        ./bin/runner bench --config bench.toml
        cat metrics.csv > metrics-all.csv
        ./bin/runner bench --config bench_bandwidth_sweep.toml
        tail -n +2 metrics.csv >> metrics-all.csv
        ./bin/runner bench --config bench_download_sweep.toml
        tail -n +2 metrics.csv >> metrics-all.csv
        ./bin/runner bench --config bench_latency_sweep.toml
        tail -n +2 metrics.csv >> metrics-all.csv
        mv metrics-all.csv metrics.csv
    fi

    # Save results
    cp metrics.csv "$output_csv"
    echo "✅ Native benchmark complete: $output_csv"

    cd "$WORK_DIR"
    echo
}

# Function to run browser benchmark
run_browser_bench() {
    local commit=$1
    local output_csv=$2
    local commit_dir="tlsn-${commit//\//-}"

    echo "=== Running BROWSER benchmark for $commit ==="

    # Clone and checkout (reuse if exists)
    if [ ! -d "$commit_dir" ]; then
        git clone "$TLSN_REPO" "$commit_dir"
    fi
    cd "$commit_dir"
    git checkout "$commit"

    # Build harness
    cd crates/harness
    chmod +x build.sh
    ./build.sh

    # Setup network (only needed once)
    if [ ! -f /tmp/tlsn-network-setup ]; then
        sudo ./bin/runner setup
        touch /tmp/tlsn-network-setup
    fi

    # Run benchmark
    export RUST_LOG=debug
    export RUST_BACKTRACE=1

    if [ "$MODE" == "quick" ]; then
        echo "Running quick browser benchmark (bench_minimal.toml only)..."
        ./bin/runner --target browser bench --config bench_minimal.toml
    else
        echo "Running precise browser benchmarks (all configs)..."
        ./bin/runner --target browser bench --config bench.toml
        cat metrics.csv > metrics-all.csv
        ./bin/runner --target browser bench --config bench_bandwidth_sweep.toml
        tail -n +2 metrics.csv >> metrics-all.csv
        ./bin/runner --target browser bench --config bench_download_sweep.toml
        tail -n +2 metrics.csv >> metrics-all.csv
        ./bin/runner --target browser bench --config bench_latency_sweep.toml
        tail -n +2 metrics.csv >> metrics-all.csv
        mv metrics-all.csv metrics.csv
    fi

    # Save results
    cp metrics.csv "$output_csv"
    echo "✅ Browser benchmark complete: $output_csv"

    cd "$WORK_DIR"
    echo
}

# Create results directory
RESULTS_DIR="$SCRIPT_DIR/benchmark-results"
mkdir -p "$RESULTS_DIR"

# Run native benchmarks
echo "===================================="
echo "NATIVE BENCHMARKS"
echo "===================================="
run_native_bench "$COMMIT1" "$RESULTS_DIR/commit1-native-metrics.csv"
run_native_bench "$COMMIT2" "$RESULTS_DIR/commit2-native-metrics.csv"

# Run browser benchmarks
echo "===================================="
echo "BROWSER BENCHMARKS"
echo "===================================="
run_browser_bench "$COMMIT1" "$RESULTS_DIR/commit1-browser-metrics.csv"
run_browser_bench "$COMMIT2" "$RESULTS_DIR/commit2-browser-metrics.csv"

# Analyze results
echo "===================================="
echo "ANALYSIS"
echo "===================================="

cd "$SCRIPT_DIR"

echo "Installing Python dependencies..."
pip install -q pandas scipy

echo
echo "=== Native Benchmark Analysis ==="
python3 analyze.py \
    "$RESULTS_DIR/commit1-native-metrics.csv" \
    "$RESULTS_DIR/commit2-native-metrics.csv" \
    --mode "$MODE" \
    --commit1 "$COMMIT1 (native)" \
    --commit2 "$COMMIT2 (native)"

echo
echo "=== Browser Benchmark Analysis ==="
python3 analyze.py \
    "$RESULTS_DIR/commit1-browser-metrics.csv" \
    "$RESULTS_DIR/commit2-browser-metrics.csv" \
    --mode "$MODE" \
    --commit1 "$COMMIT1 (browser)" \
    --commit2 "$COMMIT2 (browser)"

echo
echo "===================================="
echo "✅ All benchmarks complete!"
echo "Results saved to: $RESULTS_DIR"
echo "===================================="
