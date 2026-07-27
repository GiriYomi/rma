#!/bin/bash
# ==========================================================================
#  run_all.sh — Run OpenEvolve for all 4 RMA algorithms sequentially
#
#  Usage:
#    bash run_all.sh              # default 100 iterations each
#    bash run_all.sh 50           # custom iterations
# ==========================================================================
set -euo pipefail

ITERATIONS="${1:-100}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

ALGORITHMS=(btree_pma_v2 btreecc_pma7b bh07_v2b apma_int2b)

echo "=========================================="
echo " Running OpenEvolve for all 4 algorithms"
echo " Iterations per algorithm: $ITERATIONS"
echo "=========================================="
echo ""

for algo in "${ALGORITHMS[@]}"; do
  echo ">>> Starting: $algo"
  bash "$SCRIPT_DIR/run_experiment.sh" "$algo" "$ITERATIONS"
  echo ""
  echo ">>> Finished: $algo"
  echo ""
done

echo "=========================================="
echo " All experiments complete"
echo "=========================================="
