---
trigger: model_decision
description: "Apply during /plan, /grill-me, or non-trivial architectural design, refactor, or spec."
---

# [PLAN_PROTOCOL]

Phased discovery, focused interview, and zero-decision specification before writing code.

## [01]-[WHOLE_SOURCE_DISCOVERY]

- Read target files, siblings, consumers, and full installed SDK, package, and host public APIs whole (newest release, prereleases included)
- On `/plan /swarm`, map with 4 to 12 read-only workers, one a question: part of the code with its callers, a package API, outside designs
- Fan out other multi-package or external ecosystem discovery in parallel via `run_workflow` or direct read-only `invoke_subagent` calls
- Examine strongest external peers and primary standards before selecting architecture
- Audit repository root and touched trees per `engineering-core.md` (`ls -la`, dotfiles, residue, folder smells)
- Settle each constraint and refuted approach as a decision line in the plan file a builder reads, in place of a registry, journal, or notes file

## [02]-[FOCUSED_INTERVIEW]

- Interview only on unresolved product-shaping forks; resolve readable code, API, and doc facts in place
- Support `/plan /grill-me <task>` stacking for Socratic clarification before drafting
- Open each turn with a 1-sentence hypothesis, confidence (`0-100%`), and named gaps whenever confidence sits below `70%`
- Ask 1 plain-text numbered question per turn with best guess and rationale (avoid `ask_question` tool while CLI wait hang persists)
- Probe buzzwords via "want vs. should want": ask what concrete behavior is wanted without needing to justify the term
- Reject hollow confirmations ("whatever you think", "sounds good") until concrete tradeoffs are confirmed
- Stop once the 3-question predictability test passes (`>=95%` confidence predicting user answers to next 3 product questions)
- Capture an explicit `Out of scope` list before drafting

## [03]-[CONCRETE_PLAN_AND_CONTRACTS]

- Enforce Zero-Decision Rule: plans fail if implementers must invent schemas, public APIs, dependencies, file paths, or edge cases
- Refuse frozen snapshots, hardcoded library presentation, or behaviorless shells (quality guides the repository instruction file names)
- Declare a `Create | Modify | Delete` allowlist: each `Create` proves no native host, CLI, or declarative tool eliminates it and fits folder layout
- Specify exact symbol contracts, owning library vs product placement, and higher-order abstractions unifying sibling operations
- Split the plan into one core file and one sub-plan a concept, each sub-plan enough to build from with the core alone open
- Write only lines a builder acts on: signatures, calls, files, callers, cases, and binding decisions with their reason in the same line
- Omit provenance, citations, reading lists, weighed options, summaries of today's code, and progress notes
- Attack the finished plan through one worker who wrote none of it, then rebuild what falls
- Close with a 1-line handoff naming Neon routes (`direct`, `/boost`, `run_workflow`, `/swarm`) or a Hydrogen-forced `/teamwork [skip-interview] ...`
