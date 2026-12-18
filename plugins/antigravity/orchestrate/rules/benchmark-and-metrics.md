---
trigger: model_decision
description: "Apply for perf optimization, proxy yardsticks, durable benchmarks, or teamwork_optimizer."
---

# [BENCHMARK_AND_METRICS]

Performance optimization, anti-gaming ratchets, and Duo-Discover yardsticks.

- Use `code:benchmark` for benchmark design, runners, and comparison

## [01]-[EXPERIMENT_LEDGER_AND_RATCHETS]

- Record every attempt (kept and reverted) in append-only `decision.tsv`; supersede bad rows without editing history
- Enforce "neutral is a revert": revert edits failing to beat measured variance, keeping only simplifications cutting complexity at equal numbers
- Change 1 variable per trial and push past the first plateau
- Enforce direction-aware `floor-guard` ratchets (`engineering-core.md`): tightening passes silently, loosening fails loud, non-zero exit fails

## [02]-[DUO_DISCOVER_OPTIMIZATION]

- Profile via Amdahl's law and roofline analysis to co-discover high-headroom targets and `20x-50x` faster rank-preserving proxy yardsticks
- Yardsticks screen edits by rank order alone (not absolute scale)
- Rebuild drifted yardsticks in place without stopping workers or discarding branch lessons
- Cross-seed wins onto peer branches; run Combiner passes retaining only gains that compose
- Invoke read-only Analyst when every agent plateaus for structural steering, keeping an Answer-Agnostic Pitfall Registry of refuted routes
