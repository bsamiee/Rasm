---
trigger: model_decision
description: "Apply whenever coordinating or running a /swarm session."
---

# [SWARM_HYGIENE]

Operational rules layered on top of built-in `/swarm` coordination without shadowing native swarm tools or lifecycle.

## [01]-[PLANNING_AND_MODE_BOUNDARIES]

- On `/plan /swarm`, brief workers read-only (`workspace:"inherit"`, zero edits), write the plan artifact, and stop for explicit approval before edits
- On 2-model Orchestrator runs, call `exit_plan_mode` before spawning execution workers or writing `plan.json`
- Never spawn a blocking Phase-1 read-only explorer before authors on implementation swarms; each author owns discovery and edits for its slice

## [02]-[CONTEXT_AND_QUOTA_DISCIPLINE]

- Default to fresh workers with crisp briefs; skip `fork:"coordinator"` on routine slices (reserve `fork` for one branch needing warm history)
- Place `@mentions` on line 1 alone; never write `@member` in body prose or backticks where it wakes an unintended worker
- Keep board posts concise and cite earlier posts by `#seq` rather than pasting summaries; offload large specs to `<artifact-dir>/scratch/`
- Recycle bloated workers (`>=200K` tokens or post-compaction): checkpoint, commit verified edits, kill, and respawn fresh before cooldown
- On quota exhaustion, switch waiting members via `swarm{action:"model"}` or arm `schedule` for cooldown recovery rather than killing work

## [03]-[ADVERSARIAL_PASSES_AND_CHECKS]

- Run scope-driven N-pass evolution per `engineering-core.md`: Pass 1 reduction, Pass 2 SDK depth and benchmarks, Pass 3+ convergence and hygiene
- Authors run light touched-path checks alone; serialize heavy toolchains (type-aware linters, builds, test suites) on coordinator or `@verifier`
- Name exact required skills in fresh worker briefs (`<lang>:coding`, `code:rebuild`, `code:reduce`, `code:test`, `writing:names`, `writing:prose`)
- Merge verified `share` or `branch` copies linearly onto target branch and pass consolidated checks before `kill` (which deletes workspaces)
- Close with one `[done] <summary>` post carrying no `@mention` so monitor, board, and `swarm_notifier` mark completion
