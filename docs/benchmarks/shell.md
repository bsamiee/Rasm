# [SHELL_BENCHMARKS]

Project `@rasm/bench-commands` measures published commands and agent hooks as whole processes through `hyperfine`. Use `docs/benchmarks/gate.md` for configurations, baselines, and metric names.

## [01]-[LAYOUT]

```text
tests/benchmarks/shell/commands/
├── package.json   # measured toolchains in metadata.technologies
├── cli.ts         # runBenchmarks over its suites, exported modes
├── suites.ts      # rows: argv, prepare, input, runs, verify
└── inputs/        # recorded protocol and hook messages
```

- `@rasm/bench/runner` runs suites against the gate, and `@rasm/bench/subprocess` measures rows in a scratch folder under a fixed environment
- Rows take `<command>/<operation>` (`orchestrate-guard/pre-invocation`), with `/<axis>=<value>` for a parameter
- Rows check output in `verify` before timing, against a manifest version, a JSON-RPC response, or a state file
- Suite builds its commands before measuring (`cargo build --profile dist`)
- Codegen, signing, and release steps take no row, as network and compilers own their time

## [02]-[RUNS]

`@rasm/nx-typescript` infers `bench` from `modes` of `cli.ts`, and configuration `profile` records one ungated run per row with Python import times:
- Default runs gate `instructions` and `resident_peak_bytes`, with `cache_misses` and `branch_misses` on Linux
- `paired` compares `wall_ns`, `cpu_ns`, and `cycles`, with both builds reading inputs of the head commit

Rejected tools:

| [INDEX] | [TOOL]                              | [REASON]                             |
| :-----: | :---------------------------------- | :----------------------------------- |
|  [01]   | `poop`                              | Linux alone, no export               |
|  [02]   | `perf stat -r`                      | Mean and deviation, no value per run |
|  [03]   | `pytest-benchmark` around a process | Adds an interpreter to every sample  |
