---
trigger: model_decision
description: "Apply during /plan, /grill-me, or non-trivial architectural design, refactor, or spec."
---

# [PLAN_PROTOCOL]

Phased discovery, focused interview, zero-decision specification, and Elephant-Goldfish audit before writing code.

## [01]-[WHOLE_SOURCE_DISCOVERY]

- Read target files, siblings, consumers, and full installed SDK, package, and host public APIs whole (newest release, prereleases included)
- Fan out multi-package or external ecosystem discovery in parallel via `run_workflow` or direct read-only `invoke_subagent` calls
- Examine strongest external peers and primary standards before selecting architecture
- Audit repository root and touched trees per `engineering-core.md` (`ls -la`, dotfiles, residue, folder smells)
- Record verified constraints and refuted approaches in an Answer-Agnostic Pitfall Registry for downstream phases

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
- Refuse contracts describing frozen snapshots, hardcoded library presentation, or behaviorless shells (`docs/research/typescript/AntiPatterns.md`)
- Declare a `Create | Modify | Delete` allowlist: each `Create` proves no native host, CLI, or declarative tool eliminates it and fits folder layout
- Specify exact symbol contracts, owning library vs product placement, and higher-order abstractions unifying sibling operations
- Include Answer-Agnostic Pitfall Registry (constraints, invariants, refuted routes) and explicit `Out of scope`
- Tag unverifiable external contracts `[UNVERIFIED]` with an empirical verification step; delete tags once proven
- Close with a 1-line handoff naming Neon routes (`direct`, `/boost`, `run_workflow`, `/swarm`) or a Hydrogen-forced `/teamwork [skip-interview] ...`

## [04]-[GOLDFISH_AUDIT_AND_CONVERGENCE]

Apply Elephant-Goldfish isolation: cold read-only reviewers (`plan-critic`) hold zero conversation history, while primary Elephant context evaluates and resolves findings.

- Dispatch `plan-critic` directly from the root agent (never through a nested orchestrator subagent, which Antigravity restricts to read-only)
- Scale concurrent lenses per round: 1 `plan-critic` on contained plans, orthogonal lenses (Concept, Contract, TRIZ) on broad architecture
- Pass `PLAN + CONTRACT` and verified file manifest (`GoldfishContext`) alone; strip `CLAIM` summaries, chat history, and rationale
- Consolidate findings across parallel lenses into one flat list before applying fixes in one batch
- Diff each critic's paraphrase against author intent; any unparaphrasable section is a `Blocker`
- Mark any `Blocker` or `Major` without a live `file:line` or primary citation `unverified`; verify against live files before blocking `[LGTM]`
- Resolve every finding in one batch with one evidence-gated action:

| [INDEX] | [ACTION]      | [RULE]                                                                               |
| :-----: | :------------ | :----------------------------------------------------------------------------------- |
|  [01]   | `PROPOSE FIX` | Apply fix directly to plan with updated contracts and write-allowlist                |
|  [02]   | `CONTEST`     | Cite checkable file+symbol or recorded decision; claiming "intentional" is forbidden |
|  [03]   | `ESCALATE`    | Raise to user when required evidence sits outside readable files                     |
|  [04]   | `DECLINE`     | Reject noise or stylistic bloat without downgrading severity; never contest gaps     |

- Persist resolved findings in `<artifactDir>/scratch/settled_findings.jsonl` (ID, scope, action, evidence) so compactions never reopen them
- Enforce `Settled vs Fixed`: contested or accepted-risk findings stay closed; applied fixes reopen only when flagged at that exact scope and issue
- Enforce `Failed Reviewer != Zero Findings`: timeout, crash, or empty output retries once then logs `not run`, keeping that round non-clean
- Judge cleanliness before fixes: a round is clean on zero unsettled `Blocker` or `Major` findings with every reviewer completed (`Nits` never block)
- Converge and stop by principle rather than looping silently (zero arbitrary fixed round caps):
    - Stop when a round is clean, or when one fix batch tightened text without altering architecture, contracts, or write-allowlists
    - Re-run targeted cold reviewers only on scopes whose architecture, contracts, or file allowlists materially changed after fixes
    - Halt on Churn (a new finding hits an applied fix and reverting resolves it) or Contradiction-Audit Freeze, then checkpoint with the user
