"""
Evaluator for RMA (Rewired Memory Array) OpenEvolve experiments.

Compiles evolved source, benchmarks insert/lookup/scan throughput across
multiple distributions, and compares against pre-collected baseline.

Scoring:
    score = 0.5 * (candidate_insert_throughput / baseline_insert_throughput)
          + 0.3 * (candidate_scan_throughput   / baseline_scan_throughput)
          + 0.2 * (candidate_lookup_throughput  / baseline_lookup_throughput)

    score > 1.0 means candidate is better than baseline.

Time noise is handled by taking the median of multiple runs.
"""

import json
import os
import re
import subprocess
import statistics
import sys
import tempfile
import time as time_mod
from typing import Any, Dict, List, Optional, Tuple

from openevolve.evaluation_result import EvaluationResult

# ---------------------------------------------------------------------------
# Paths — resolved relative to THIS evaluator file
# ---------------------------------------------------------------------------
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_PROJECT_ROOT = os.path.dirname(_SCRIPT_DIR)
_BUILD_DIR = os.path.join(_PROJECT_ROOT, "build")
_PMACOMP = os.path.join(_BUILD_DIR, "pmacomp")
# Baseline is stored per-algorithm: evolve/<algorithm>/baseline.json
_ALGO_NAME = os.environ.get("RMA_ALGORITHM", "apma_int2b")
_BASELINE_JSON = os.path.join(_SCRIPT_DIR, _ALGO_NAME, "baseline.json")

# ---------------------------------------------------------------------------
# Which algorithm this evaluator is for — set by per-algorithm wrapper
# ---------------------------------------------------------------------------
ALGORITHM = _ALGO_NAME
ALGO_EXTRA_ARGS = {
    "btree_pma_v2":  [],
    "btreecc_pma7b": ["--extent_size", "1"],
    "bh07_v2b":      ["--extent_size", "1"],
    "apma_int2b":    ["--extent_size", "1"],
}

# ---------------------------------------------------------------------------
# Workloads — distribution × size combinations
# ---------------------------------------------------------------------------
WORKLOADS = [
    # (name, num_inserts, num_lookups, distribution, extra_args)
    ("uniform_10M",     10_000_000, 1_000_000, "uniform",          []),
    ("sequential_10M",  10_000_000, 1_000_000, "apma_sequential",  []),
    ("zipf1_10M",       10_000_000, 1_000_000, "zipf",             ["--alpha", "1", "--beta", "13421773"]),
]

# Quick-reject workload (first in WORKLOADS)
QUICK_WORKLOAD_IDX = 0

# ---------------------------------------------------------------------------
# Scoring weights
# Time-based: 70% total  (noisy but captures real-world speedup)
# Deterministic: 30% total (stable, reproducible across runs)
# ---------------------------------------------------------------------------
TIME_COMPONENTS = [
    ("insert_throughput", 0.40),   # insert is the main bottleneck
    ("scan_throughput",   0.20),   # scan benefits from clustering
    ("lookup_throughput", 0.10),   # lookup is usually fast
]
# Deterministic: lower is better → baseline/candidate ratio
DETERMINISTIC_COMPONENTS = [
    ("elements_moved",  0.20),    # total elements moved in rebalance+resize
    ("num_rebalance",   0.10),    # number of rebalance events
]

EVAL_RUNS = 3           # runs per workload for median
COMPILE_TIMEOUT = 120    # seconds
RUN_TIMEOUT = 600        # seconds per single pmacomp run
TOTAL_TIMEOUT = 1200     # total budget for full eval
MAX_RETRIES = 2          # retries per run on transient crash
QUICK_REJECT = 0.3       # stage1 score below this → skip full eval

# ---------------------------------------------------------------------------
# Source file mapping: algorithm → list of source files to patch
# ---------------------------------------------------------------------------
ALGO_SOURCE_FILES = {
    "btree_pma_v2": [
        "pma/btree/btreepma_v2.cpp",
    ],
    "btreecc_pma7b": [
        "pma/btree/btreepmacc7.cpp",
    ],
    "bh07_v2b": [
        "pma/adaptive/bh07_v2/adaptive_rebalancing.cpp",
    ],
    "apma_int2b": [
        "pma/adaptive/int2/adaptive_rebalancing.cpp",
    ],
}


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def _load_baseline() -> Dict[str, Any]:
    if not os.path.exists(_BASELINE_JSON):
        raise FileNotFoundError(
            f"Baseline file not found: {_BASELINE_JSON}\n"
            "Run the run_experiment.sh for this algorithm first."
        )
    with open(_BASELINE_JSON) as f:
        return json.load(f)


def _parse_pmacomp_output(output: str) -> Dict[str, Any]:
    """Extract insertion/lookup times and deterministic metrics from pmacomp output."""
    result: Dict[str, Any] = {}
    m = re.search(r"# Insertion time:\s*(\d+)\s*millisecs", output)
    if m:
        result["insert_ms"] = int(m.group(1))
    m = re.search(r"# Lookup time:\s*(\d+)\s*millisecs", output)
    if m:
        result["lookup_ms"] = int(m.group(1))
    # Scan time from step_insert_scan experiment
    m = re.search(r"# Scan time \(total\):\s*(\d+)\s*milliseconds", output)
    if m:
        result["scan_ms"] = int(m.group(1))
    # Deterministic metrics from METRICS_START/METRICS_END block
    m = re.search(r"METRICS_START\n(.*?)METRICS_END", output, re.DOTALL)
    if m:
        for line in m.group(1).strip().split("\n"):
            parts = line.strip().split()
            if len(parts) == 2:
                result[parts[0]] = int(parts[1])
    return result


def _compile(program_path: str) -> Optional[str]:
    """
    Patch the evolved source file into the project and recompile.
    Returns path to pmacomp binary or None on failure.
    """
    # Copy evolved file to its target location
    source_files = ALGO_SOURCE_FILES.get(ALGORITHM, [])
    if not source_files:
        return None

    target = os.path.join(_PROJECT_ROOT, source_files[0])

    # Backup original
    backup = target + ".bak"
    if not os.path.exists(backup):
        try:
            with open(target, 'r') as f:
                original = f.read()
            with open(backup, 'w') as f:
                f.write(original)
        except Exception:
            pass

    # Patch evolved file
    try:
        with open(program_path, 'r') as f:
            evolved = f.read()
        with open(target, 'w') as f:
            f.write(evolved)
    except Exception:
        return None

    # Compile
    try:
        result = subprocess.run(
            ["make", "-j4"],
            cwd=_BUILD_DIR,
            capture_output=True, text=True, timeout=COMPILE_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        _restore_source()
        return None

    if result.returncode != 0 or not os.path.exists(_PMACOMP):
        _restore_source()
        return None

    return _PMACOMP


def _restore_source():
    """Restore original source file from backup."""
    source_files = ALGO_SOURCE_FILES.get(ALGORITHM, [])
    if not source_files:
        return
    target = os.path.join(_PROJECT_ROOT, source_files[0])
    backup = target + ".bak"
    if os.path.exists(backup):
        with open(backup, 'r') as f:
            original = f.read()
        with open(target, 'w') as f:
            f.write(original)


def _run_insert_lookup(workload) -> Optional[Dict[str, Any]]:
    """Run insert_lookup experiment once."""
    name, num_inserts, num_lookups, dist, extra = workload
    cmd = [
        _PMACOMP,
        "-a", ALGORITHM,
        "-I", str(num_inserts),
        "-L", str(num_lookups),
        "-e", "insert_lookup",
        "-d", dist,
        "-v",
    ] + ALGO_EXTRA_ARGS.get(ALGORITHM, []) + extra

    try:
        result = subprocess.run(
            cmd, capture_output=True, text=True, timeout=RUN_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return None
    if result.returncode != 0:
        return None

    parsed = _parse_pmacomp_output(result.stdout)
    if "insert_ms" not in parsed:
        return None
    return parsed


def _run_scan(num_elements: int) -> Optional[Dict[str, Any]]:
    """Run scan experiment: insert num_elements then do 3 full scans."""
    cmd = [
        _PMACOMP,
        "-a", ALGORITHM,
        "-I", str(num_elements),
        "-S", "3",
        "-e", "step_insert_scan",
        "--initial_size", str(num_elements),
        "--idls_group_size", str(num_elements),
        "-d", "uniform",
        "-v",
    ] + ALGO_EXTRA_ARGS.get(ALGORITHM, [])

    try:
        result = subprocess.run(
            cmd, capture_output=True, text=True, timeout=RUN_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        return None
    if result.returncode != 0:
        return None

    parsed = _parse_pmacomp_output(result.stdout)
    if "scan_ms" not in parsed:
        return None
    return parsed


def _benchmark_workload(workload, runs: int) -> Optional[Dict[str, Any]]:
    """Run a workload multiple times, return median times + deterministic metrics."""
    insert_times = []
    lookup_times = []
    last_run = None

    for _ in range(runs):
        parsed = None
        for _ in range(MAX_RETRIES):
            parsed = _run_insert_lookup(workload)
            if parsed is not None:
                break
        if parsed is None:
            return None
        insert_times.append(parsed["insert_ms"])
        lookup_times.append(parsed.get("lookup_ms", 0))
        last_run = parsed

    return {
        "insert_ms": statistics.median(insert_times),
        "lookup_ms": statistics.median(lookup_times),
        # Deterministic metrics (same every run, take from last)
        "num_rebalance": last_run.get("num_rebalance", 0),
        "num_resize": last_run.get("num_resize", 0),
        "elements_moved": last_run.get("elements_moved", 0),
    }


def _benchmark_scan(num_elements: int, runs: int) -> Optional[float]:
    """Run scan multiple times, return median scan_ms or None."""
    times = []
    for _ in range(runs):
        parsed = None
        for _ in range(MAX_RETRIES):
            parsed = _run_scan(num_elements)
            if parsed is not None:
                break
        if parsed is None:
            return None
        times.append(parsed["scan_ms"])
    return statistics.median(times)


def _compute_score(
    baseline: Dict[str, Any], candidate: Dict[str, Any], workload_name: str
) -> Tuple[float, Dict[str, float]]:
    """Compute weighted score for one workload.

    Time components (70%): candidate_throughput / baseline_throughput (higher=better)
    Deterministic components (30%): baseline_count / candidate_count (lower=better)
    """
    details: Dict[str, float] = {}
    combined = 0.0

    # Time-based: throughput ratio (higher candidate = better)
    for component, weight in TIME_COMPONENTS:
        bl_key = f"{workload_name}_{component}"
        bl_val = baseline.get(bl_key, 0)
        cand_val = candidate.get(component, 0)
        if bl_val <= 0 or cand_val <= 0:
            ratio = 1.0
        else:
            ratio = cand_val / bl_val
        details[f"{component}_improvement"] = ratio
        combined += weight * ratio

    # Deterministic: count ratio (lower candidate = better)
    for component, weight in DETERMINISTIC_COMPONENTS:
        bl_key = f"{workload_name}_{component}"
        bl_val = baseline.get(bl_key, 0)
        cand_val = candidate.get(component, 0)
        if bl_val <= 0 or cand_val <= 0:
            ratio = 1.0
        else:
            ratio = bl_val / max(cand_val, 1)  # baseline/candidate
        details[f"{component}_improvement"] = ratio
        combined += weight * ratio

    details["combined"] = combined
    return combined, details


# ---------------------------------------------------------------------------
# Main evaluate function
# ---------------------------------------------------------------------------
def evaluate(program_path: str) -> EvaluationResult:
    metrics: Dict[str, Any] = {}
    artifacts: Dict[str, Any] = {}
    t_start = time_mod.monotonic()

    # ---- Step 1: Compile ----
    bfs_path = _compile(program_path)
    if bfs_path is None:
        metrics["compiles"] = 0.0
        metrics["combined_score"] = 0.0
        artifacts["error"] = "compilation failed"
        artifacts["feedback"] = (
            "Code failed to compile. Check for syntax errors, missing "
            "includes, or type mismatches. The code must be valid C++17."
        )
        _restore_source()
        return EvaluationResult(metrics=metrics, artifacts=artifacts)
    metrics["compiles"] = 1.0

    try:
        baseline = _load_baseline()
    except FileNotFoundError as e:
        metrics["combined_score"] = 0.0
        artifacts["error"] = str(e)
        _restore_source()
        return EvaluationResult(metrics=metrics, artifacts=artifacts)

    try:
        # ---- Step 2: Quick check on first workload (1 run) ----
        quick_wl = WORKLOADS[QUICK_WORKLOAD_IDX]
        quick = _benchmark_workload(quick_wl, runs=1)
        if quick is None:
            metrics["runs_successfully"] = 0.0
            metrics["combined_score"] = 0.0
            artifacts["error"] = f"{quick_wl[0]}: runtime failure"
            artifacts["feedback"] = (
                "Code compiled but crashed or timed out at runtime. "
                "Check for infinite loops, segfaults, or assertion failures."
            )
            return EvaluationResult(metrics=metrics, artifacts=artifacts)

        # Quick scan check
        quick_scan = _benchmark_scan(10_000_000, runs=1)
        if quick_scan is not None:
            quick["scan_ms"] = quick_scan

        # Compute quick throughputs + deterministic metrics
        num_i = quick_wl[1]
        num_l = quick_wl[2]
        quick_throughputs = {
            "insert_throughput": num_i / max(quick["insert_ms"], 1) * 1000,
            "lookup_throughput": num_l / max(quick["lookup_ms"], 1) * 1000 if quick["lookup_ms"] > 0 else 0,
            "scan_throughput": 10_000_000 / max(quick.get("scan_ms", 1), 1) * 1000 if quick_scan else 0,
            "num_rebalance": quick.get("num_rebalance", 0),
            "num_resize": quick.get("num_resize", 0),
            "elements_moved": quick.get("elements_moved", 0),
        }
        quick_score, quick_details = _compute_score(baseline, quick_throughputs, quick_wl[0])
        metrics["stage1_score"] = quick_score

        if quick_score < QUICK_REJECT:
            metrics["combined_score"] = 0.0
            metrics["quick_rejected"] = 1.0
            artifacts["rejected"] = f"stage1 score {quick_score:.4f} < {QUICK_REJECT}"
            artifacts["feedback"] = (
                f"Quick check scored {quick_score:.4f} (threshold {QUICK_REJECT}). "
                "The evolved code is much slower than baseline. "
                "The rebalancing/insertion strategy needs rethinking."
            )
            return EvaluationResult(metrics=metrics, artifacts=artifacts)
        metrics["quick_rejected"] = 0.0

        # ---- Step 3: Full evaluation ----
        scores = []
        workloads_passed = 0

        for wl in WORKLOADS:
            wl_name = wl[0]
            num_i = wl[1]
            num_l = wl[2]

            # Check time budget
            elapsed = time_mod.monotonic() - t_start
            if elapsed > TOTAL_TIMEOUT:
                metrics[f"{wl_name}_score"] = 0.0
                scores.append(0.0)
                continue

            result = _benchmark_workload(wl, runs=EVAL_RUNS)
            if result is None:
                metrics[f"{wl_name}_score"] = 0.0
                scores.append(0.0)
                continue

            # Scan benchmark (only once, uniform 10M)
            scan_ms = _benchmark_scan(10_000_000, runs=EVAL_RUNS)

            # Compute throughputs + pass deterministic metrics
            throughputs = {
                "insert_throughput": num_i / max(result["insert_ms"], 1) * 1000,
                "lookup_throughput": num_l / max(result["lookup_ms"], 1) * 1000 if result["lookup_ms"] > 0 else 0,
                "scan_throughput": 10_000_000 / max(scan_ms, 1) * 1000 if scan_ms else 0,
                "num_rebalance": result.get("num_rebalance", 0),
                "num_resize": result.get("num_resize", 0),
                "elements_moved": result.get("elements_moved", 0),
            }

            workloads_passed += 1

            # Record raw metrics
            metrics[f"{wl_name}_insert_ms"] = result["insert_ms"]
            metrics[f"{wl_name}_lookup_ms"] = result["lookup_ms"]
            if scan_ms is not None:
                metrics[f"{wl_name}_scan_ms"] = scan_ms
            metrics[f"{wl_name}_num_rebalance"] = result.get("num_rebalance", 0)
            metrics[f"{wl_name}_num_resize"] = result.get("num_resize", 0)
            metrics[f"{wl_name}_elements_moved"] = result.get("elements_moved", 0)
            for k, v in throughputs.items():
                metrics[f"{wl_name}_candidate_{k}"] = v
                metrics[f"{wl_name}_baseline_{k}"] = baseline.get(f"{wl_name}_{k}", 0)

            # Per-workload score
            combined, details = _compute_score(baseline, throughputs, wl_name)
            for k, v in details.items():
                metrics[f"{wl_name}_{k}"] = v
            metrics[f"{wl_name}_score"] = combined
            scores.append(combined)

        # Combined score: average across all workloads
        metrics["combined_score"] = sum(scores) / len(WORKLOADS) if WORKLOADS else 0.0
        metrics["workloads_passed"] = float(workloads_passed)

        if workloads_passed < len(WORKLOADS):
            artifacts["feedback"] = (
                f"Only {workloads_passed}/{len(WORKLOADS)} workloads completed. "
                "The algorithm is too slow on some distributions."
            )

        artifacts["eval_time"] = f"{time_mod.monotonic() - t_start:.1f}s"

    finally:
        _restore_source()

    return EvaluationResult(metrics=metrics, artifacts=artifacts)


# ---------------------------------------------------------------------------
# Standalone testing
# ---------------------------------------------------------------------------
def main():
    import argparse
    parser = argparse.ArgumentParser(description="RMA evaluator")
    parser.add_argument("program_path", nargs="?", default=None)
    parser.add_argument("--algorithm", "-a", default=None)
    args = parser.parse_args()

    if args.algorithm:
        os.environ["RMA_ALGORITHM"] = args.algorithm
        global ALGORITHM
        ALGORITHM = args.algorithm

    # If no program path, use the current source file
    if args.program_path is None:
        source_files = ALGO_SOURCE_FILES.get(ALGORITHM, [])
        if source_files:
            args.program_path = os.path.join(_PROJECT_ROOT, source_files[0])

    print(f"=== Evaluating {ALGORITHM} ({EVAL_RUNS} runs per workload) ===")
    result = evaluate(args.program_path)

    print("\n--- Metrics ---")
    for k, v in sorted(result.metrics.items()):
        print(f"  {k}: {v}")
    if result.artifacts:
        print("\n--- Artifacts ---")
        for k, v in sorted(result.artifacts.items()):
            print(f"  {k}: {v}")


if __name__ == "__main__":
    main()
