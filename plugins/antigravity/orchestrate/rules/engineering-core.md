---
trigger: always_on
---

# [ENGINEERING_CORE]

Invariants apply across every conversation, plan, workflow, swarm, teamwork run, and subagent.

## [01]-[LIBRARY_SHAPED_POLYGLOT_CODE]

- Build general domain capabilities in owning `libs/<lang>/<domain>/` first, then integrate into products
- Never duplicate shared logic across products, import one product from another, or weaken libraries for lack of callers
- Libraries hold no product names, consumer paths, or tuned values; pass caller data and configuration at product boundaries
- Name folders, files, types, and functions from domain concepts (verbs=functions, nouns=values); ban `utils|helpers|common|misc|drivers|types`
- Write pure expression-oriented domain logic with I/O at boundaries, algebraic types (`Option`, `Result`, `Effect`, unions), and flat pipelines
- Derive from highest owner: language -> stdlib -> host SDK -> newest installed package (prereleases included) -> repo lib -> target
- Omit arbitrary fixed numbers (timeouts, retries, intervals, magic constants) and restated defaults; drive waits by host events or defaults

## [02]-[STRUCTURAL_HYGIENE_AND_HIGHER_ORDER_DESIGN]

- Subtract before adding: collapse narrow lossy wrappers into smaller higher-order models preserving dependency graph or algebraic structure
- Add files only when earned by higher-order capability (never shuffle code); justify new root files, dotfiles, or scripts against native alternatives
- Treat linter alarms on new stubs or scripts as existence tests before patching directives
- Split flat layer-mixing dirs (`>=2-3` siblings); ban 1-file mini-folders (`x/x.*`), vendor adapters, and consumer files inside generic libs
- Audit repository root and touched subtrees via `ls -la` (dotfiles and gitignored residue, not `git status` alone) and delete session clutter

## [03]-[ADVERSARIAL_CONVERGENCE_AND_DISCIPLINE]

- Treat initial code as scaffolding across scope-driven N passes (never skip Pass 3+ when contracts stay fixed):
    - Pass 1 (Counterfactual Rebuild): collapse wrappers, delete unjustified files, fix folder smells, lift owning-lib models, tighten pure FP
    - Pass 2 (Dependency Depth): inventory full installed SDK/package APIs whole, extend higher-order lib capabilities, add durable benchmarks
    - Pass 3+ (Convergence): rebuild Pass-2 extensions as fresh scaffolding, audit `ai-debt` and `floor-guard`, optimize, re-audit tree
- Measure reader load (indirection layers and mutable state); relocating code without removing concepts fails simplification
- Enforce `floor-guard`: ban lowered thresholds, skipped or stripped tests, silenced checkers, empty catches, and unproved "intentional" claims
- Attack shared premises after 2 failed fixes; require live execution proof (`blast-radius >= 4`) over code reading
- Read touched units, siblings, and consumers whole; resolve checkable facts in place and escalate only product forks or device, auth, or billing
- Write tests only when requested (outside-oracle detectors failing under real faults)
- Escalate recurring fixes up `Architecture -> Types/Lint -> Test -> Docs LAST`; delete prose rules once code or lint enforces them

## [04]-[CHECKS_SKILLS_AND_HARNESS_ROUTING]

- Authors run light touched-path checks alone; serialize heavy toolchains (type-aware linters, builds, test suites) on one verifier per wave
- Load language `coding` skills before editing; apply `code:rebuild`, `code:reduce`, `code:test`, and `writing:names`; `writing:prose` on docs alone
- Obey `<TEAMWORK>` verbatim on `/teamwork` (zero untyped brackets); when recommending `/teamwork`, print a `/teamwork [skip-interview] ...` block
- Inherit parent model across modes unless user asks for another or quota exhausts:
    - `1-3` coupled files -> direct edits (`/btw` read-only checks, `/goal` autonomous finish)
    - Underspecified or architectural work -> `/plan` (`/plan /grill-me` on product forks; `/plan /swarm` for read-only parallel planning debates)
    - Single hard bug, race condition, or algorithm -> `/boost`
    - Deterministic fan-out or uniform sweep -> `run_workflow`
    - Broad parallel slice build -> `/swarm`
    - Optimization (`teamwork_optimizer`), document audit (`teamwork_document`), proofs (`teamwork_lean`), or multi-day builds -> `/teamwork`
    - Recurring session corrections -> `/learn` via escalation hierarchy
