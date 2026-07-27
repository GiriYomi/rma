#!/bin/bash
# ==========================================================================
#  run_experiment.sh — Run OpenEvolve for one RMA algorithm
#
#  Usage:
#    bash run_experiment.sh <algorithm>              # default 100 iterations
#    bash run_experiment.sh <algorithm> 50           # custom iterations
#    bash run_experiment.sh <algorithm> 100 --resume # resume from checkpoint
#
#  Algorithms: btree_pma_v2, btreecc_pma7b, bh07_v2b, apma_int2b
#
#  What it does:
#    1. Verify build works
#    2. Collect baseline metrics (3 runs per workload, median)
#    3. Save baseline.json in the algorithm's evolve directory
#    4. Launch OpenEvolve
# ==========================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
ALGORITHM="${1:?Usage: $0 <algorithm> [iterations] [--resume]}"
ITERATIONS="${2:-100}"
RESUME_FLAG="${3:-}"
BASELINE_RUNS=3
CONDA_ENV="dgap_evolve"

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$PROJECT_ROOT/build"
PMACOMP="$BUILD_DIR/pmacomp"
ALGO_DIR="$SCRIPT_DIR/$ALGORITHM"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
OUTPUT_DIR="$ALGO_DIR/openevolve_output_${TIMESTAMP}"
LOG_FILE="$ALGO_DIR/experiment_${TIMESTAMP}.log"

# Map algorithm → source file (evolved by OpenEvolve)
declare -A ALGO_SOURCE
ALGO_SOURCE[btree_pma_v2]="pma/btree/btreepma_v2.cpp"
ALGO_SOURCE[btreecc_pma7b]="pma/btree/btreepmacc7.cpp"
ALGO_SOURCE[bh07_v2b]="pma/adaptive/bh07_v2/adaptive_rebalancing.cpp"
ALGO_SOURCE[apma_int2b]="pma/adaptive/int2/adaptive_rebalancing.cpp"

SOURCE_FILE="${ALGO_SOURCE[$ALGORITHM]:-}"
if [ -z "$SOURCE_FILE" ]; then
  echo "ERROR: Unknown algorithm '$ALGORITHM'"
  echo "Valid: btree_pma_v2, btreecc_pma7b, bh07_v2b, apma_int2b"
  exit 1
fi

FULL_SOURCE="$PROJECT_ROOT/$SOURCE_FILE"

# Algorithm-specific pmacomp args
declare -A ALGO_EXTRA
ALGO_EXTRA[btree_pma_v2]=""
ALGO_EXTRA[btreecc_pma7b]="--extent_size 1"
ALGO_EXTRA[bh07_v2b]="--extent_size 1"
ALGO_EXTRA[apma_int2b]="--extent_size 1"
EXTRA_ARGS="${ALGO_EXTRA[$ALGORITHM]}"

# ---------------------------------------------------------------------------
# Workloads for baseline
# ---------------------------------------------------------------------------
WORKLOADS=(
  "uniform_10M|10000000|1000000|uniform|"
  "sequential_10M|10000000|1000000|apma_sequential|"
  "zipf1_10M|10000000|1000000|zipf|--alpha 1 --beta 13421773"
)

# Ensure algo dir and log
mkdir -p "$ALGO_DIR"
exec > >(tee -a "$LOG_FILE") 2>&1
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# ---------------------------------------------------------------------------
# Step 0: Activate environment & verify build
# ---------------------------------------------------------------------------
log "=========================================="
log " RMA OpenEvolve: $ALGORITHM"
log " Iterations: $ITERATIONS"
log " Source: $SOURCE_FILE"
log " Log: $LOG_FILE"
log "=========================================="
echo ""

log "Step 0: Activating conda environment '$CONDA_ENV'"
eval "$(conda shell.bash hook 2>/dev/null)"
conda activate "$CONDA_ENV"
log "  Python: $(which python)"
log "  OpenEvolve: $(which openevolve-run)"
echo ""

# Verify pmacomp is built
if [ ! -f "$PMACOMP" ]; then
  log "Step 0b: Building pmacomp"
  cd "$BUILD_DIR"
  make -j$(nproc) 2>&1 | tail -3
  if [ ! -f "$PMACOMP" ]; then
    log "ERROR: Build failed"
    exit 1
  fi
fi
log "  pmacomp: $PMACOMP"
echo ""

# ---------------------------------------------------------------------------
# Step 1: Collect baseline
# ---------------------------------------------------------------------------
log "Step 1: Collecting baseline ($BASELINE_RUNS runs per workload)"

json_entries=()

for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r wl_name num_inserts num_lookups dist extra_args <<< "$entry"

  insert_times=()
  lookup_times=()

  for ((r=1; r<=BASELINE_RUNS; r++)); do
    output=$($PMACOMP -a "$ALGORITHM" -I "$num_inserts" -L "$num_lookups" \
             -e insert_lookup -d "$dist" $EXTRA_ARGS $extra_args -v 2>&1) || {
      log "WARNING: pmacomp crashed for $wl_name run $r"
      continue
    }
    ins=$(echo "$output" | grep "# Insertion time:" | grep -oP '\d+' || true)
    lkp=$(echo "$output" | grep "# Lookup time:" | grep -oP '\d+' || true)
    if [ -n "$ins" ]; then
      insert_times+=("$ins")
    fi
    if [ -n "$lkp" ]; then
      lookup_times+=("$lkp")
    fi
    # Extract deterministic metrics (same every run, take from last)
    n_rebal=$(echo "$output" | grep "^num_rebalance " | awk '{print $2}' || true)
    n_resize=$(echo "$output" | grep "^num_resize " | awk '{print $2}' || true)
    n_moved=$(echo "$output" | grep "^elements_moved " | awk '{print $2}' || true)
    printf "\r  [%-20s] run %d/%d  insert=%sms lookup=%sms rebal=%s moved=%s" "$wl_name" "$r" "$BASELINE_RUNS" "$ins" "$lkp" "$n_rebal" "$n_moved"
  done
  echo ""

  if [ ${#insert_times[@]} -eq 0 ]; then
    log "ERROR: All runs failed for $wl_name"
    exit 1
  fi

  # Median times
  sorted_ins=($(printf '%s\n' "${insert_times[@]}" | sort -g))
  mid=$(( (${#sorted_ins[@]} - 1) / 2 ))
  median_ins=${sorted_ins[$mid]}

  sorted_lkp=($(printf '%s\n' "${lookup_times[@]}" | sort -g))
  mid=$(( (${#sorted_lkp[@]} - 1) / 2 ))
  median_lkp=${sorted_lkp[$mid]}

  # Throughput: elements/sec
  ins_tp=$(python3 -c "print(${num_inserts} / max(${median_ins},1) * 1000)")
  lkp_tp=$(python3 -c "print(${num_lookups} / max(${median_lkp},1) * 1000)")

  log "  $wl_name: insert=${median_ins}ms lookup=${median_lkp}ms rebal=${n_rebal:-0} moved=${n_moved:-0}"

  json_entries+=("\"${wl_name}_insert_ms\": ${median_ins}")
  json_entries+=("\"${wl_name}_lookup_ms\": ${median_lkp}")
  json_entries+=("\"${wl_name}_insert_throughput\": ${ins_tp}")
  json_entries+=("\"${wl_name}_lookup_throughput\": ${lkp_tp}")
  json_entries+=("\"${wl_name}_num_rebalance\": ${n_rebal:-0}")
  json_entries+=("\"${wl_name}_num_resize\": ${n_resize:-0}")
  json_entries+=("\"${wl_name}_elements_moved\": ${n_moved:-0}")
done

# Scan baseline (uniform 10M, 3 scans)
log "  Collecting scan baseline..."
scan_times=()
for ((r=1; r<=BASELINE_RUNS; r++)); do
  output=$($PMACOMP -a "$ALGORITHM" -I 10000000 -S 3 \
           -e step_insert_scan --initial_size 10000000 --idls_group_size 10000000 \
           -d uniform $EXTRA_ARGS -v 2>&1) || continue
  scan_t=$(echo "$output" | grep "# Scan time (total):" | grep -oP '\d+' || true)
  if [ -n "$scan_t" ]; then
    scan_times+=("$scan_t")
  fi
done

if [ ${#scan_times[@]} -gt 0 ]; then
  sorted_scan=($(printf '%s\n' "${scan_times[@]}" | sort -g))
  mid=$(( (${#sorted_scan[@]} - 1) / 2 ))
  median_scan=${sorted_scan[$mid]}
  scan_tp=$(python3 -c "print(10000000 / max(${median_scan},1) * 1000)")
  log "  scan: ${median_scan}ms"
else
  median_scan=1
  scan_tp=0
fi

# Add scan throughput for all workloads (scan is distribution-independent)
for entry in "${WORKLOADS[@]}"; do
  IFS='|' read -r wl_name rest <<< "$entry"
  json_entries+=("\"${wl_name}_scan_ms\": ${median_scan}")
  json_entries+=("\"${wl_name}_scan_throughput\": ${scan_tp}")
done

# Write baseline.json
baseline_json="$ALGO_DIR/baseline.json"
{
  echo "{"
  for ((i=0; i<${#json_entries[@]}; i++)); do
    if [ $i -lt $(( ${#json_entries[@]} - 1 )) ]; then
      echo "  ${json_entries[$i]},"
    else
      echo "  ${json_entries[$i]}"
    fi
  done
  echo "}"
} > "$baseline_json"

echo ""
log "Baseline saved to: $baseline_json"
cat "$baseline_json"
echo ""

# ---------------------------------------------------------------------------
# Step 2: Launch OpenEvolve
# ---------------------------------------------------------------------------
log "Step 2: Launching OpenEvolve ($ITERATIONS iterations)"

# Export algorithm for evaluator
export RMA_ALGORITHM="$ALGORITHM"

EVOLVE_ARGS=(
  "$FULL_SOURCE"
  "$SCRIPT_DIR/evaluator.py"
  --config "$ALGO_DIR/config.yaml"
  --output "$OUTPUT_DIR"
  --iterations "$ITERATIONS"
  --log-level INFO
)

if [ "$RESUME_FLAG" = "--resume" ]; then
  latest_output=$(ls -d "$ALGO_DIR"/openevolve_output_* 2>/dev/null | sort | tail -1)
  if [ -n "$latest_output" ]; then
    latest_ckpt=$(ls -d "$latest_output"/checkpoints/checkpoint_* 2>/dev/null | sort -t_ -k2 -n | tail -1)
    if [ -n "$latest_ckpt" ]; then
      OUTPUT_DIR="$latest_output"
      log "  Resuming from: $latest_ckpt"
      EVOLVE_ARGS=(
        "$FULL_SOURCE"
        "$SCRIPT_DIR/evaluator.py"
        --config "$ALGO_DIR/config.yaml"
        --output "$OUTPUT_DIR"
        --iterations "$ITERATIONS"
        --log-level INFO
        --checkpoint "$latest_ckpt"
      )
    fi
  fi
fi

log "  Source:    $FULL_SOURCE"
log "  Evaluator: $SCRIPT_DIR/evaluator.py"
log "  Config:    $ALGO_DIR/config.yaml"
log "  Output:    $OUTPUT_DIR"
echo ""

openevolve-run "${EVOLVE_ARGS[@]}"

# ---------------------------------------------------------------------------
# Step 3: Summary
# ---------------------------------------------------------------------------
echo ""
log "=========================================="
log " Experiment Complete: $ALGORITHM"
log "=========================================="

BEST_INFO="$OUTPUT_DIR/best/best_program_info.json"
if [ -f "$BEST_INFO" ]; then
  log "Best program info:"
  python3 -c "
import json
with open('$BEST_INFO') as f:
    info = json.load(f)
metrics = info.get('metrics', {})
print(f'  Combined score: {metrics.get(\"combined_score\", \"N/A\")}')
for wl in ['uniform_10M', 'sequential_10M', 'zipf1_10M']:
    sc = metrics.get(f'{wl}_score', None)
    if sc is not None:
        print(f'  {wl}: {sc:.4f}')
"
fi

log "Full log: $LOG_FILE"
log "To resume: bash $0 $ALGORITHM $ITERATIONS --resume"
