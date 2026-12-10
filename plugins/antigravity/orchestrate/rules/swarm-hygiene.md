---
trigger: model_decision
description: "Apply whenever coordinating or running a /swarm session."
---

# [SWARM_HYGIENE]

Operational rules layered on top of built-in `/swarm` coordination without shadowing native swarm tools or lifecycle.

## [01]-[PLANNING_AND_MODE_BOUNDARIES]

- On `/plan /swarm`, brief workers read-only (`workspace:"inherit"`, zero edits), write the plan artifact, and stop for explicit approval before edits
- Call `exit_plan_mode` before writing files, writing `plan.json`, or spawning execution workers
- Never spawn a blocking Phase-1 read-only explorer before authors on implementation swarms; each author owns discovery and edits for its slice

## [02]-[CONTEXT_AND_QUOTA_DISCIPLINE]

- Default to fresh workers with crisp briefs; ban `fork:"coordinator"` on parallel fan-out waves (at most 1 warm fork per swarm to avoid races)
- Pin `monitor` to `gemini-4-neon-low` (or `gemini-4-hydrogen-low`) so periodic board polling burns no high-tier Neon quota
- Reuse warm `waiting` workers across sequential slices rather than spawning redundant `share` or `branch` worktrees
- Place `@mentions` on line 1 alone; never write `@member` in body prose or backticks where it wakes an unintended worker
- Keep board posts concise with `@recipient` pointers and `#seq` references; write specs, logs, and diffs to `<artifactDir>/scratch/`
- Recycle bloated workers on observable signals (compaction, repeated check-less turns, board drift): merge verified edits, kill, and respawn
- On quota exhaustion, switch waiting members via `swarm{action:"model"}` or arm `schedule` for cooldown recovery rather than killing work

## [03]-[ADVERSARIAL_PASSES_AND_CHECKS]

- Pipeline waves and run N-pass evolution per `engineering-core.md` (Pass 1 reduce, Pass 2 depth/benchmarks, Pass 3+ converge); skip Councils
- Brief Pass 2/3 workers with `git diff`, owning plan, `docs/functional/<Lang>.md`, and exact `plugins/shared/` `SKILL.md` and `references/*.md` paths
- Reject cosmetic passes that only inline types or constants, trim 1-2% LOC, or hide mutation inside folds without deepening logic
- Authors run light touched-path checks alone; serialize heavy toolchains (type-aware linters, builds, test suites) on coordinator or `@verifier`
- Merge verified `share` or `branch` copies linearly onto target branch and pass consolidated checks before `kill` (which deletes workspaces)
- Kill every task worker before posting one `[done] <summary>` carrying no `@mention` so monitor, board, and `swarm_notifier` mark completion
