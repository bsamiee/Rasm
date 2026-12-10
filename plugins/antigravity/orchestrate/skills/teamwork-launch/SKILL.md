---
name: teamwork-launch
description: "Launch /teamwork (6 active Sentinel routes, Hydrogen-forced on personal accounts) and Neon-inheriting /boost, pre-flights, and integrity modes. Don't use for sprints (/swarm) or scripted fan-out (run_workflow)."
---

# [TEAMWORK_LAUNCH]

Model routing reality, launch rules, Sentinel route matrix, pre-flights, integrity modes, and quality contract for `/teamwork` and `/boost` across CLI, App, IDE extensions, and Remote Control. Cloud Remote Agents do not host `/teamwork`; use `/swarm` inside cloud containers or switch to Remote Control.

## [01]-[MODEL_REALITY_GATE]

Personal Google AI Pro and Ultra accounts force every `teamwork` and `teamwork_*` agent onto Hydrogen High regardless of prompts, `settings.json`, or `PreToolUse` rewrites. Passing `model: "pro"` on other subagents also maps to Hydrogen XHigh.

| [INDEX] | [MODE]         | [ACTIVE_MODEL]                | [USE_WHEN]                                                             |
| :-----: | :------------- | :---------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `/swarm`       | Gemini 4 Neon (explicit slug) | Parallel architectural, FP, or library builds needing live steering    |
|  [02]   | `run_workflow` | Gemini 4 Neon (`inherit`)     | Deterministic Python multi-phase implement, review, and fix loops      |
|  [03]   | `/boost`       | Gemini 4 Neon (`inherit`)     | Single hard bug, race condition, or deep investigation (`DeepCoder`)   |
|  [04]   | `/teamwork`    | Hydrogen High (forced)        | Oracle-backed campaigns (`optimizer`, `document`, `lean`, bulk sweeps) |

Route Neon-required architecture, library design, and expression-oriented FP work to `/swarm`, `run_workflow`, or `/boost`; reserve `/teamwork` for workloads governed by objective automated checks or benchmarks.

## [02]-[THREE_CASE_LAUNCH_RULE]

Slash commands are user-only, and `<TEAMWORK>` forbids adding leading bracket parameters the user did not type:

| [INDEX] | [CASE]                                               | [EXACT_ACTION]                                                                  |
| :-----: | :--------------------------------------------------- | :------------------------------------------------------------------------------ |
|  [01]   | Recommending `/teamwork` after `/plan` or spec       | Print ready-to-paste `/teamwork [skip-interview] ...` block for user            |
|  [02]   | User invoked `/teamwork` directly                    | Obey `<TEAMWORK>` verbatim; add zero untyped brackets; pass contract in context |
|  [03]   | User asks agent to launch Teamwork without slash cmd | Call `invoke_subagent(TypeName="teamwork", Prompt="[skip-interview] ...")`      |

Case 01 block (only opening turn carries bracket parameters; omit `[skip-interview]` when Phase-1 interviewing is needed):

```text
/teamwork [skip-interview] Workspace: <abs-path>. Integrity mode: <development|demo|benchmark>.
Goal: <concise objective + exact acceptance checks or runnable benchmark command>.
Quality Contract: <paste Section 06 contract>.
```

## [03]-[SENTINEL_ROUTES_AND_PREFLIGHT]

Sentinel inspects the opening prompt before spawning subagents and selects one of 6 active backends (`teamwork_swe` and `teamwork_legacy_orchestrator` are legacy-only and separate from Neon-inheriting `/boost`):

| [INDEX] | [ROUTE]                 | [BACKEND]               | [TRIGGER_SIGNAL]                                                      |
| :-----: | :---------------------- | :---------------------- | :-------------------------------------------------------------------- |
|  [01]   | Codebase Optimization   | `teamwork_optimizer`    | Active workspace, quantitative metric, and runnable benchmark command |
|  [02]   | Document Review         | `teamwork_document`     | Paper, RFC, or architecture doc (path or URL) for multi-angle audit   |
|  [03]   | Formal Math / Lean 4    | `teamwork_lean`         | Explicit Lean 4 theorem proving (`leap-tools` and `leap lean`)        |
|  [04]   | Math / Proof Large Team | `teamwork_proof`        | Mathematical conjecture with `"use a very large team of agents"`      |
|  [05]   | Math / Proof            | `teamwork_pipeline`     | Informal mathematical problem solving, bounds, or proofs              |
|  [06]   | General Distributed     | `teamwork_orchestrator` | Default for multi-milestone builds, migrations, simulations, research |

Verify `teamwork_dependency` pre-flights before launching or recommending a specialized route:

| [INDEX] | [BACKEND]               | [PREFLIGHT_REQUIREMENTS]                                                             |
| :-----: | :---------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `teamwork_optimizer`    | `python >= 3.10`, `cleanroom_eval.py`, target repo open in `Active Workspaces`       |
|  [02]   | `teamwork_document`     | `pypdfium2` and `Pillow` installed when reviewing PDF files                          |
|  [03]   | `teamwork_lean`         | `leap` and `leap-tools` installed with passing `leap doctor`                         |
|  [04]   | `teamwork_orchestrator` | Defaults to `~/teamwork_projects/{PROJECT_NAME}` unless prompt states workspace path |

`teamwork_optimizer` requires an open workspace in `Active Workspaces` (never `~/teamwork_projects/`); state target workspace paths explicitly for `teamwork_orchestrator` whenever modifying an existing repository.

## [04]-[DUO_DISCOVER_OPTIMIZATION]

Use `benchmark-and-metrics.md` for Duo-Discover yardstick co-discovery, Kendall-tau re-checks, clean-room `teamwork_evaluator` isolation, Victory Auditor zero-facade checks, and fleet compounding. Ready-to-paste `teamwork_optimizer` prompt:

```text
/teamwork [skip-interview] Workspace: <abs-path>. Integrity mode: development.
Optimize <exact quantitative metric: wall time, throughput, allocations, or check latency>
against canonical benchmark command: `<exact runnable command>`.
Allowlisted mutable paths: <paths>. Correctness gate: `<exact check/test command>`.
```

## [05]-[INTEGRITY_MODES]

| [INDEX] | [MODE]        | [BEHAVIOR]                                                                        |
| :-----: | :------------ | :-------------------------------------------------------------------------------- |
|  [01]   | `development` | Default; real packages permitted; flags facades, stubs, and fabricated outputs    |
|  [02]   | `demo`        | Reproducible presentation; forbids copying OSS core logic or reading test source  |
|  [03]   | `benchmark`   | Strictest; from-scratch stdlib-only code, zero mocks, live ground-truth execution |

## [06]-[N_PASS_QUALITY_CONTRACT]

Attach this contract in project context (or Phase-1 confirmation) so every Teamwork role enforces `engineering-core.md` and plugin skills:
- Enforce `engineering-core.md` per milestone: `libs/<lang>/<domain>/` design, `ls -la` hygiene, N-pass convergence, consolidated checks
- Run `fd . docs/functional` and read each touched language file beside `plugins/shared/<lang>/skills/coding/SKILL.md` and `references/*.md`
- Read `plugins/shared/code/skills/{rebuild,reduce}/SKILL.md` and `plugins/shared/writing/skills/names/SKILL.md` for rebuilds and naming
- Read `plugins/shared/writing/skills/prose/SKILL.md` only on Markdown, docs, comments, or user-facing prose
- Write tests only when requested, as outside-oracle detectors per `plugins/shared/code/skills/test/SKILL.md`

## [07]-[ORCHESTRATOR_PAIRING]

Use `engineering-core.md` for mode selection (`direct`, `/boost`, `run_workflow`, `/swarm`, `/teamwork`). Pair orchestrators sequentially, never nested: run `teamwork_document` or `teamwork_optimizer` to lock architecture or algorithms before parallel `/swarm` or `run_workflow` rollout, or build on Neon with `/swarm` before launching an overnight `teamwork_optimizer` campaign against the new durable benchmark suite.
