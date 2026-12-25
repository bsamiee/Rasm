# [SHELL_BENCHMARKS]

Project `@rasm/bench-commands` measures published commands and agent hooks as whole processes through `hyperfine`. Use `docs/benchmarks/gate.md` for commands, the report, and metric names.

## [01]-[LAYOUT]

```text
tests/benchmarks/shell/commands/
├── package.json  # Measured toolchains in metadata.technologies
├── cli.ts        # runBenchmarks over its suites, exported modes
├── suites.ts     # Rows: argv, prepare, input, runs, verify
└── inputs/       # Recorded protocol and hook messages
```

- `@rasm/bench/run-benchmarks` compares suites with the merge base, and `@rasm/bench/measure-commands` measures rows in a scratch folder under a fixed environment
- Rows take `<command>/<operation>` (`orchestrate-guard/pre-invocation`), with `/<axis>=<value>` for a parameter
- Rows check output in `verify` before timing, against a manifest version, a JSON-RPC response, or a state file
- Suite builds `derang` in each tree before measuring (`cargo build --profile dist`), as Nx `dependsOn` selects no configuration of a dependency task
- Base checkouts install their Python environment with `uv sync --locked --all-packages` before the first round
- Codegen, signing, and release steps take no row, as network and compilers own their time

## [02]-[RUNS]

`@rasm/nx-typescript` infers `bench` from `modes` of `cli.ts`, and configuration `profile` records one run per row with Python import times and no verdict:
- Runs compare `wall_ns`, `instructions`, and `resident_peak_bytes`, and report `cpu_ns` and `cycles`, with `cache_misses` and `branch_misses` on Linux, as context
- Both builds read inputs of the head commit

Rejected tools:

| [INDEX] | [TOOL]                              | [REASON]                             |
| :-----: | :---------------------------------- | :----------------------------------- |
|  [01]   | `poop`                              | Linux alone, no export               |
|  [02]   | `perf stat -r`                      | Mean and deviation, no value per run |
|  [03]   | `pytest-benchmark` around a process | Adds an interpreter to every sample  |

## [03]-[BREAKS]

Each row names the production change that turns it red and the metric that change moves:
- `foundry/version`, `foundry/help`: import-time work added to the `rasm-foundry` script (top-level imports, eager commands) (`wall_ns`)
- `derang/initialize`, `derang/tools-list`: startup work before `derang` answers (eager indexing, per-request schemas) (`wall_ns`)
- `orchestrate-guard/pre-invocation`: imports or file reads added to the hot path of `orchestrate_guard.py` (`wall_ns`, `resident_peak_bytes`)
