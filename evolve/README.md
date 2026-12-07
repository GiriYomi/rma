# OpenEvolve for packed memory arrays

This branch uses [OpenEvolve](https://github.com/algorithmicsuperintelligence/openevolve) to explore changes to four packed memory array (PMA) implementations. The benchmark measures insert, lookup, and scan throughput on uniform, sequential, and Zipf workloads.

## Results and status

The only documented OpenEvolve batch ran on March 23–24, 2026. The July audit reports eight run outputs. Seven selected programs matched the original source, and the remaining candidate scored 11.24 while storing zero elements. The detailed per-variant run counts do not reconcile with the audit total. The raw outputs are absent from Git, so the exact run order and count remain unverified.

The July 26 audit documents the fixed-core retests, DGX Spark calibration, and ARM smoke tests. The original Intel machine took 2.34× as long to run the same binary on an efficiency core as on a performance core. These checks produced no validated speedup. The evaluator still needs to check correctness before timing, pin measurements to a consistent core, and compare candidates against freshly measured baselines before the evolution experiments are rerun.

See the [full audit and handoff](HANDOFF.md) for the evidence (sections 7 and 10), the validation checklist (section 9), and the repair and rerun plan (section 11).

The three newest `evolve` revisions all landed on July 27, 2026.

| Revision | Change |
| --- | --- |
| [`9eff2ba`](https://github.com/GiriYomi/rma/commit/9eff2baab6bfc1fcba68bf96dd5f9e6fe67cc5cd) | Added the OpenEvolve harness, machine tools, and audit. |
| [`2760e68`](https://github.com/GiriYomi/rma/commit/2760e68bf2c11ccbef4908fe9f02ae439e7560f5) | Added rebalance, resize, and element-move counters. |
| [`e21ead0`](https://github.com/GiriYomi/rma/commit/e21ead018ebd3baaabb2cbc520371b4159317304) | Made benchmark exceptions return a nonzero exit code. |

## What to read

| File or directory | Purpose |
| --- | --- |
| [evaluator.py](evaluator.py) | Builds and scores candidates for all four algorithms. |
| [run_experiment.sh](run_experiment.sh) and [run_all.sh](run_all.sh) | Collect baselines and run OpenEvolve for one or all variants. |
| [btree_pma_v2](btree_pma_v2/), [btreecc_pma7b](btreecc_pma7b/), [bh07_v2b](bh07_v2b/), [apma_int2b](apma_int2b/) | Algorithm-specific OpenEvolve configurations. |
| [machine](machine/) | Linux build, host checks, CPU detection, and calibration. |

Baselines, run logs, checkpoints, and the March archive are local artifacts. The repository tracks the code and audit.

## Historical evolution environment

Start with the [baseline build and smoke test](../README.md#build-and-smoke-test). The [host check](machine/prepare_machine.sh) and [calibration script](machine/calibrate.sh) document the per-machine setup. See sections 8.7 and 12 of the handoff for the original timing and host settings.

The historical runner expects the `dgap_evolve` Conda environment with Python 3.10 and [OpenEvolve 0.2.26](https://pypi.org/project/openevolve/0.2.26/). From the repository root, create the environment and check the CLI.

```bash
conda env create -f evolve/environment.yml
conda activate dgap_evolve
openevolve-run --help
```

The four configurations preserve the historical experiment settings. Before collecting new evidence, complete the evaluator fixes and validation in [section 11 of the handoff](HANDOFF.md). The runner writes to the worktree and may call a paid LLM API. In a clean working copy with `OPENAI_API_KEY` set in the environment, the planned first rerun from the repository root is:

```bash
bash evolve/run_experiment.sh bh07_v2b 150
```

On the ARM DGX Spark, `apma_int2b` and `btreecc_pma7b` still hang or crash. The other two variants passed the range-query smoke test there. See section 12.4 of the handoff for details.
