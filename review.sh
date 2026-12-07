#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: bash review.sh [smoke]\n'
}

if (( $# > 1 )); then
  usage >&2
  exit 2
fi
case "${1-}" in
  ''|smoke) ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
for file in README.md main.cpp pma/experiments/range_query.cpp \
  evolve/README.md evolve/HANDOFF.md evolve/environment.yml evolve/evaluator.py \
  evolve/run_experiment.sh evolve/{btree_pma_v2,btreecc_pma7b,bh07_v2b,apma_int2b}/config.yaml; do
  if [[ ! -s "$file" ]]; then
    printf 'Missing or empty review file: %s\n' "$file" >&2
    exit 1
  fi
done
bash -n evolve/run_experiment.sh

cat <<'SUMMARY'
PMA and OpenEvolve review
  Present: benchmark source, four experiment configs, evaluator, and audit.
  March 2026: of eight audited outputs, seven matched the original source.
  The remaining candidate scored 11.24 while storing zero elements.
  Result: no validated speedup. Sections 7 and 10 of evolve/HANDOFF.md
  document the July audit. Section 11 describes the evaluator fixes required
  before rerunning. Start with evolve/README.md for the experiment overview.
SUMMARY

if [[ "${1-}" != smoke ]]; then
  printf '\nFor a local correctness check, see Build and smoke test in README.md.\n'
  exit 0
fi

benchmark="$PWD/build/pmacomp"
if [[ ! -x "$benchmark" ]]; then
  printf '\nBuilding pmacomp. See build/review-build.log for the build output.\n'
  mkdir -p build
  if ! (autoreconf -iv && cd build && ../configure --enable-optimize && make -j4) \
      >build/review-build.log 2>&1 || [[ ! -x "$benchmark" ]]; then
    tail -n 40 build/review-build.log >&2
    printf 'Build failed. See Build and smoke test in README.md.\n' >&2
    exit 1
  fi
fi

scratch=$(mktemp -d)
trap 'rm -f -- "$scratch"/results.sqlite3{,-journal,-shm,-wal}; rmdir -- "$scratch"' EXIT
if ! output=$(cd -- "$scratch" && timeout 60 "$benchmark" \
    -a btree_pma_v2 -e range_query -d uniform -I 10000 -L 50 -v 2>&1) ||
   ! grep -qx 'Done' <<<"$output" ||
   grep -Eq 'ERROR:|SANITY CHECK FAILED' <<<"$output"; then
  printf '\nPMA smoke test failed.\n%s\n' "$output" >&2
  exit 1
fi
printf '\nPASS: btree_pma_v2 range-query checks on 10,000 generated keys.\n'
