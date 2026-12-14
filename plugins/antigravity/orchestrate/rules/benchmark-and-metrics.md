---
trigger: model_decision
description: "Apply for perf optimization, proxy yardsticks, durable benchmarks, or teamwork_optimizer."
---

# [BENCHMARK_AND_METRICS]

Performance optimization, anti-gaming ratchets, and Duo-Discover yardsticks.

## [01]-[DURABLE_HARNESSES]

- Store benchmarks as durable versioned suites beside tests (`benches/`, `*.bench.*`, release targets), never throwaway `/tmp` scripts

| [INDEX] | [ECOSYSTEM] | [HARNESS]                                                     | [RUNNER]                                              |
| :-----: | :---------- | :------------------------------------------------------------ | :---------------------------------------------------- |
|  [01]   | Rust        | `divan` or `criterion` (`benches/*.rs`)                       | `cargo bench` (`--save-baseline` / `--baseline`)      |
|  [02]   | TypeScript  | Vitest `*.bench.ts` (`tinybench`)                             | `vitest bench` or workspace bench target              |
|  [03]   | .NET        | BenchmarkDotNet (`--join --artifacts <dir>`)                  | `dotnet run -c Release` and `ResultsComparer`         |
|  [04]   | Python      | `pytest-benchmark` (`--benchmark-save`/`--compare`)           | `pytest --benchmark-only`                             |
|  [05]   | Swift       | `ordo-one/benchmark` (`package-benchmark`, Release `-O`)      | `swift package benchmark` or `nx bench`               |
|  [06]   | C++         | Google Benchmark or Catch2 `BENCHMARK` (Release preset)       | CMake Release benchmark target                        |
|  [07]   | CLI / Build | `hyperfine --warmup 3 --metrics time_wall_clock,instructions` | JSON export `--export-json` for cross-session history |

- Freeze a harness once realistic hard and easy cases separate measurably outside noise
- Measure through alternating A/B/A/B trials, reporting median and spread

## [02]-[EXPERIMENT_LEDGER_AND_RATCHETS]

- Record every attempt (kept and reverted) in append-only `decision.tsv`; supersede bad rows without editing history
- Enforce "neutral is a revert": revert edits failing to beat measured variance, keeping only simplifications cutting complexity at equal numbers
- Change 1 variable per trial and push past the first plateau
- Enforce direction-aware `floor-guard` ratchets (`engineering-core.md`): tightening passes silently, loosening fails loud, non-zero exit fails

## [03]-[DUO_DISCOVER_OPTIMIZATION]

- Profile via Amdahl's law and roofline analysis to co-discover high-headroom targets and `20x-50x` faster rank-preserving proxy yardsticks
- Yardsticks screen edits by rank order alone (not absolute scale)
- Rebuild drifted yardsticks in place without stopping workers or discarding branch lessons
- Cross-seed wins onto peer branches; run Combiner passes retaining only gains that compose
- Invoke read-only Analyst when every agent plateaus for structural steering, keeping an Answer-Agnostic Pitfall Registry of refuted routes
