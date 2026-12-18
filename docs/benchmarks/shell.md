# [SHELL_BENCHMARKS]

Project `@rasm/bench-commands` measures published commands and agent hooks as whole processes through `hyperfine`. Use `docs/benchmarks/gate.md` for commands, the report, and metric names.

## [01]-[LAYOUT]

```text
tests/benchmarks/shell/commands/
├── package.json   # measured toolchains in metadata.technologies
├── cli.ts         # runBenchmarks over its suites, exported modes
├── suites.ts      # rows: argv, prepare, input, runs, verify
└── inputs/        # recorded protocol and hook messages
```

- `@rasm/bench/runner` compares suites with the merge base, and `@rasm/bench/subprocess` measures rows in a scratch folder under a fixed environment
- Rows take `<command>/<operation>` (`orchestrate-guard/pre-invocation`), with `/<axis>=<value>` for a parameter
- Rows check output in `verify` before timing, against a manifest version, a JSON-RPC response, or a state file
- Suite builds `derang` in each tree before measuring (`cargo build --profile dist`), as Nx `dependsOn` selects no configuration of a dependency task
- Merge-base checkouts install their Python environment with `uv sync --locked --offline` once Nx restores them
- Codegen, signing, and release steps take no row, as network and compilers own their time

## [02]-[RUNS]

`@rasm/nx-typescript` infers `bench` from `modes` of `cli.ts`, and configuration `profile` records one run per row with Python import times and no verdict:
- Runs compare `wall_ns`, `cpu_ns`, `cycles`, `instructions`, and `resident_peak_bytes`, and `cache_misses` and `branch_misses` on Linux
- Both builds read inputs of the head commit, and `-c smoke` runs each row once

Rejected tools:

| [INDEX] | [TOOL]                              | [REASON]                             |
| :-----: | :---------------------------------- | :----------------------------------- |
|  [01]   | `poop`                              | Linux alone, no export               |
|  [02]   | `perf stat -r`                      | Mean and deviation, no value per run |
|  [03]   | `pytest-benchmark` around a process | Adds an interpreter to every sample  |

## [03]-[BREAKS]

Each row names the production change that turns it red and the metric that change moves:

- `foundry/version`, `foundry/help`: import-time work added to the `rasm-foundry` console script (a module imported at top level, commands built eagerly) (`wall_ns`, `resident_peak_bytes`)
- `derang/initialize`, `derang/tools-list`: startup work added to `derang` before it answers (eager indexing, tool schemas built per request) (`wall_ns`, `instructions`, `resident_peak_bytes`)
- `orchestrate-guard/pre-invocation`: imports or file reads added to the hot path of `orchestrate_guard.py` (`wall_ns`, `resident_peak_bytes`)
