#!/usr/bin/env python3
"""
Benchmark comparison script for TLSNotary performance analysis.

Compares two benchmark CSV files and detects performance regressions.
Supports two modes:
- quick: Fast feedback with coarse thresholds (10% regression)
- precise: Detailed statistical analysis with fine thresholds (5% regression)
"""

import argparse
import os
import sys
import pandas as pd
from scipy import stats


def parse_args():
    parser = argparse.ArgumentParser(description='Compare benchmark results')
    parser.add_argument('baseline', help='Path to baseline metrics CSV')
    parser.add_argument('comparison', help='Path to comparison metrics CSV')
    parser.add_argument('--mode', choices=['quick', 'precise'], required=True,
                        help='Analysis mode: quick (fast feedback) or precise (statistical)')
    parser.add_argument('--commit1', required=True, help='Baseline commit identifier')
    parser.add_argument('--commit2', required=True, help='Comparison commit identifier')
    return parser.parse_args()


def load_csv(path):
    """Load benchmark CSV file."""
    try:
        df = pd.read_csv(path)
        return df
    except Exception as e:
        print(f"::error::Failed to load CSV {path}: {e}")
        sys.exit(1)


def analyze_quick(df1, df2, threshold=10.0):
    """
    Quick analysis: Simple mean comparison with coarse threshold.
    Fast feedback for obvious regressions.
    """
    results = []
    regression_detected = False

    # Identify metric columns (exclude non-numeric columns)
    metric_cols = df1.select_dtypes(include=['float64', 'int64']).columns

    for metric in metric_cols:
        if metric not in df2.columns:
            continue

        baseline_mean = df1[metric].mean()
        comparison_mean = df2[metric].mean()

        # Calculate percentage change (positive = slower/worse for timing metrics)
        if baseline_mean != 0:
            pct_change = ((comparison_mean - baseline_mean) / baseline_mean) * 100
        else:
            pct_change = 0

        # Check if regression exceeds threshold
        if abs(pct_change) > threshold:
            if pct_change > 0:
                regression_detected = True
                status = "⚠️ REGRESSION"
            else:
                status = "✅ IMPROVEMENT"
        else:
            status = "✅ No significant change"

        results.append({
            'metric': metric,
            'baseline': baseline_mean,
            'comparison': comparison_mean,
            'pct_change': pct_change,
            'status': status
        })

    return results, regression_detected


def analyze_precise(df1, df2, threshold=5.0):
    """
    Precise analysis: Statistical comparison with t-tests and confidence intervals.
    Provides detailed statistical significance testing.
    """
    results = []
    regression_detected = False

    # Identify metric columns
    metric_cols = df1.select_dtypes(include=['float64', 'int64']).columns

    for metric in metric_cols:
        if metric not in df2.columns:
            continue

        baseline_vals = df1[metric].dropna()
        comparison_vals = df2[metric].dropna()

        if len(baseline_vals) < 2 or len(comparison_vals) < 2:
            # Not enough samples for statistical test
            continue

        baseline_mean = baseline_vals.mean()
        comparison_mean = comparison_vals.mean()

        # Calculate percentage change
        if baseline_mean != 0:
            pct_change = ((comparison_mean - baseline_mean) / baseline_mean) * 100
        else:
            pct_change = 0

        # Perform t-test
        t_stat, p_value = stats.ttest_ind(baseline_vals, comparison_vals)

        # Check statistical significance (p < 0.05) and practical significance (exceeds threshold)
        is_significant = p_value < 0.05
        exceeds_threshold = abs(pct_change) > threshold

        if is_significant and exceeds_threshold:
            if pct_change > 0:
                regression_detected = True
                status = "⚠️ SIGNIFICANT REGRESSION"
            else:
                status = "✅ SIGNIFICANT IMPROVEMENT"
        elif exceeds_threshold:
            status = "⚠️ Change detected (not statistically significant)"
        else:
            status = "✅ No significant change"

        results.append({
            'metric': metric,
            'baseline': baseline_mean,
            'comparison': comparison_mean,
            'pct_change': pct_change,
            'p_value': p_value,
            'status': status
        })

    return results, regression_detected


def write_summary(results, mode, commit1, commit2, regression_detected):
    """Write results to GitHub Actions step summary."""
    summary_file = os.environ.get('GITHUB_STEP_SUMMARY')

    if not summary_file:
        # Not running in GitHub Actions, print to stdout
        import sys
        f = sys.stdout
    else:
        f = open(summary_file, 'a')

    try:
        f.write(f"# Benchmark Comparison Results\n\n")
        f.write(f"**Mode:** {mode}\n\n")
        f.write(f"**Baseline:** `{commit1}`\n\n")
        f.write(f"**Comparison:** `{commit2}`\n\n")

        if regression_detected:
            f.write("## ⚠️ Performance Regression Detected\n\n")
        else:
            f.write("## ✅ No Regression Detected\n\n")

        f.write("### Detailed Results\n\n")
        f.write("| Metric | Baseline | Comparison | Change | Status |\n")
        f.write("|--------|----------|------------|--------|--------|\n")

        for result in results:
            metric = result['metric']
            baseline = f"{result['baseline']:.2f}"
            comparison = f"{result['comparison']:.2f}"
            change = f"{result['pct_change']:+.2f}%"
            status = result['status']

            f.write(f"| {metric} | {baseline} | {comparison} | {change} | {status} |\n")

        if mode == 'precise':
            f.write("\n### Statistical Details\n\n")
            f.write("| Metric | p-value | Significance |\n")
            f.write("|--------|---------|-------------|\n")
            for result in results:
                if 'p_value' in result:
                    metric = result['metric']
                    p_val = f"{result['p_value']:.4f}"
                    sig = "Yes" if result['p_value'] < 0.05 else "No"
                    f.write(f"| {metric} | {p_val} | {sig} |\n")
    finally:
        if os.environ.get('GITHUB_STEP_SUMMARY'):
            f.close()


def main():
    args = parse_args()

    print(f"Loading baseline from {args.baseline}...")
    df1 = load_csv(args.baseline)

    print(f"Loading comparison from {args.comparison}...")
    df2 = load_csv(args.comparison)

    print(f"Running {args.mode} analysis...")

    if args.mode == 'quick':
        results, regression_detected = analyze_quick(df1, df2, threshold=10.0)
    else:
        results, regression_detected = analyze_precise(df1, df2, threshold=5.0)

    write_summary(results, args.mode, args.commit1, args.commit2, regression_detected)

    if regression_detected:
        print("::error::Performance regression detected!")
        sys.exit(1)
    else:
        print("::notice::No performance regression detected")
        sys.exit(0)


if __name__ == '__main__':
    main()
