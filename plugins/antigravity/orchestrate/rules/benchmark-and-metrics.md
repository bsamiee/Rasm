---
trigger: model_decision
description: "Apply for perf optimization, proxy yardsticks, code-depth telemetry, durable benchmarks, or teamwork_optimizer."
---

# [BENCHMARK_AND_METRICS]

Performance optimization, code-depth telemetry, anti-gaming ratchets, and Duo-Discover yardstick verification.

## [01]-[CODE_REDUCTION_AND_DEPTH_TELEMETRY]

- Measure `base -> HEAD` on identical file sets so moved or split files never masquerade as reduction
- Record LOC delta, byte delta, and file counts (created, modified, deleted) across exact scope
- Track public exports, internal helpers, max nesting depth, and structural clone counts
- List unified higher-order abstractions, adopted native SDK, package, and language APIs, check or compile wall time, and zero added suppressions

## [02]-[DURABLE_HARNESSES_AND_RIGOR_GATE]

- Store benchmarks as durable versioned suites beside tests (`benches/`, `*.bench.*`, release targets), never throwaway `/tmp` scripts

| [INDEX] | [ECOSYSTEM] | [HARNESS]                                                     | [RUNNER]                                              |
| :-----: | :---------- | :------------------------------------------------------------ | :---------------------------------------------------- |
|  [01]   | Rust        | `divan` or `criterion` (`benches/*.rs`)                       | `cargo bench` (`--save-baseline` / `--baseline`)      |
|  [02]   | TypeScript  | Vitest `*.bench.ts` (`tinybench`)                             | `vitest bench` or workspace bench target              |
|  [03]   | .NET        | BenchmarkDotNet (`--join --artifacts <dir>`)                  | `dotnet run -c Release` and `ResultsComparer`         |
|  [04]   | Python      | `pytest-benchmark` (`--benchmark-save`/`--compare`)           | `pytest --benchmark-only`                             |
|  [05]   | Swift       | XCTest or Swift Testing `measure(metrics:)`                   | `swift test -c release` or performance build          |
|  [06]   | C++         | Google Benchmark or Catch2 `BENCHMARK` (Release preset)       | CMake Release benchmark target                        |
|  [07]   | CLI / Build | `hyperfine --warmup 3 --metrics time_wall_clock,instructions` | JSON export `--export-json` for cross-session history |

- Prove sensitivity before freezing a harness: realistic hard vs easy cases must separate measurably outside noise
- Pass every item of the 7-question `benchmark-checklist` before accepting a result:
    1. Why not double: name measured limiter from profiling
    2. Side parity: confirm baseline and candidate received equal tuning
    3. Physical bounds: verify gains obey Amdahl's law and hardware roofline limits
    4. Error checks: verify zero swallowed errors, crashes, or silent fallbacks
    5. Reproducibility: run alternating A/B/A/B trials and report median and spread
    6. End-to-end impact: confirm micro-gains move the real end-to-end workload
    7. Work verification: prove work ran with zero dead-code elimination, lazy deferral, or unawaited mirage

## [03]-[EXPERIMENT_LEDGER_AND_RATCHETS]

- Record every attempt (kept and reverted) in append-only `decision.tsv`; supersede bad rows without editing history
- Enforce "neutral is a revert": revert edits failing to beat measured variance, keeping only simplifications cutting complexity at equal numbers
- Gate every metric on full functional correctness; change 1 variable per trial and push past the first plateau
- Enforce direction-aware `floor-guard` ratchets (`engineering-core.md`): tightening passes silently, loosening fails loud, non-zero exit fails

## [04]-[DUO_DISCOVER_OPTIMIZATION]

- Profile via Amdahl's law and roofline analysis to co-discover high-headroom targets and `20x-50x` faster rank-preserving proxy yardsticks
- Yardsticks screen edits by rank order alone (not absolute scale); confirm milestones against canonical benchmarks and full correctness suites
- Run anti-Goodhart fidelity checks after every canonical run: filter noise-floor pairs and require Kendall-tau `>= 0.5`
- Rebuild drifted yardsticks in place without stopping workers or discarding branch lessons
- Isolate verification in clean-room Evaluator (`workspace:"branch"`): copy allowlisted mutable files onto untouched baseline and audit for gaming
- Evaluator alone runs canonical correctness and median benchmarks and appends to `EVAL_LEDGER.jsonl`; workers never edit the ledger or claim victory
- Run Victory Auditor before acceptance: re-verify `EVAL_LEDGER.jsonl` provenance, constraints, zero-facade audit, and fresh full rerun
- Zero-facade audit rejects hardcoded outputs, input-keyed LUTs, timer tampering, loosened tolerances, mocks, and cross-run transcript peeking
- Cross-seed confirmed wins onto peer branches; run Combiner passes retaining only gains that compose
- Invoke read-only Analyst on fleet plateaus for structural steering, keeping an Answer-Agnostic Pitfall Registry of refuted routes
