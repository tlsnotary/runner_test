#!/bin/bash
# Quick test to validate the bench script structure without running full benchmarks

set -e

echo "Testing benchmark script structure..."
echo

# Check if script exists and is executable
if [ -x "./run_bench_local.sh" ]; then
    echo "✅ run_bench_local.sh exists and is executable"
else
    echo "❌ run_bench_local.sh is not executable"
    exit 1
fi

# Check analyze.py exists
if [ -f "./analyze.py" ]; then
    echo "✅ analyze.py exists"
else
    echo "❌ analyze.py not found"
    exit 1
fi

# Check Python availability
if command -v python3 &> /dev/null; then
    echo "✅ python3 is available: $(python3 --version)"
else
    echo "❌ python3 not found"
    exit 1
fi

# Check if pandas and scipy can be imported
echo -n "Checking Python dependencies... "
python3 -c "import pandas; import scipy" 2>/dev/null && echo "✅ pandas and scipy available" || echo "⚠️  Need to install: pip install pandas scipy"

# Check Rust availability
if command -v cargo &> /dev/null; then
    echo "✅ cargo is available: $(cargo --version)"
else
    echo "⚠️  cargo not found (needed for benchmarks)"
fi

# Check git availability
if command -v git &> /dev/null; then
    echo "✅ git is available: $(git --version)"
else
    echo "❌ git not found"
    exit 1
fi

echo
echo "===================================="
echo "Script validation complete!"
echo "===================================="
echo
echo "To run benchmarks:"
echo "  ./run_bench_local.sh [commit1] [commit2] [mode]"
echo
echo "Examples:"
echo "  ./run_bench_local.sh debug-chrome-startup main quick"
echo "  ./run_bench_local.sh main HEAD quick"
echo
