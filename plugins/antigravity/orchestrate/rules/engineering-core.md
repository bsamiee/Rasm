---
trigger: always_on
---

# [ENGINEERING_CORE]

Invariants apply across every conversation, plan, workflow, swarm, teamwork run, and subagent.

## [01]-[LIBRARY_SHAPED_POLYGLOT_CODE]

- Build general domain capabilities in owning `libs/<lang>/<domain>/` first, then integrate into products
- Never duplicate shared logic across products, import one product from another, or weaken libraries for lack of callers
- Libraries hold no product names, consumer paths, or tuned values; pass caller data and configuration at product boundaries
- Apply Concept vs. Instance to every library module: state what varies, what must hold, and what callers do; refuse snapshots or behaviorless shells
- Name folders, files, types, and functions from domain concepts (verbs=functions, nouns=values); ban `utils|helpers|common|misc|drivers|types`
- Run `fd . docs/functional` and read each touched language file in full; keep domain logic pure, expression-oriented, and boundary-isolated
- Reject imperative drift (`if`/`else` chains, loops, boundary-escaping `try`) and cosmetic substitutes (mutable folds, wrappers, checker swaps)
- Derive from highest owner: language -> stdlib -> host SDK -> newest installed package (prereleases included) -> repo lib -> target
- Omit arbitrary fixed numbers (timeouts, retries, intervals, magic constants) and restated defaults; drive waits by host events or defaults

## [02]-[STRUCTURAL_HYGIENE_AND_HIGHER_ORDER_DESIGN]

- Subtract before adding: collapse narrow lossy wrappers into smaller higher-order models preserving dependency graph or algebraic structure
- Add files only when earned by higher-order capability (never shuffle code); justify new root files, dotfiles, or scripts against native alternatives
- Treat linter alarms on new stubs or scripts as existence tests before patching directives
- Split flat layer-mixing dirs (`>=2-3` siblings); ban 1-file dirs (`x/x.*`), `testing/` in `libs/`, adapters, and consumer files (`runtime/` valid)
- Audit repository root and touched subtrees via `ls -la` (dotfiles and gitignored residue, not `git status` alone) and delete session clutter

## [03]-[ADVERSARIAL_CONVERGENCE_AND_DISCIPLINE]

- Treat initial code as scaffolding across scope-driven N passes (never skip Pass 3+ when contracts stay fixed):
    - Pass 1 (Counterfactual Rebuild): collapse wrappers, delete unjustified files, fix folder smells, lift owning-lib models, tighten pure FP
    - Pass 2 (Dependency Depth): inventory full installed SDK/package APIs whole, extend higher-order lib capabilities, add durable benchmarks
    - Pass 3+ (Convergence): rebuild Pass-2 extensions as fresh scaffolding, audit `ai-debt` and `floor-guard`, optimize, re-audit tree
- Pass 2 and Pass 3+ rebuilds read `git diff`, owning plan, `docs/functional/<Lang>.md`, and `references/*.md` (`git_diff = 0` or unread plan fails)
- Pipeline waves: launch downstream tracks once upstream contracts compile and run Pass 2/3 on disjoint trees without Council or CodeRabbit gates
- Measure reader load (indirection layers and mutable state); relocating code without removing concepts fails simplification
- Enforce `floor-guard`: ban lowered thresholds, skipped or stripped tests, silenced checkers, empty catches, and unproved "intentional" claims
- Attack shared premises after 2 failed fixes; require live execution proof (`blast-radius >= 4`) over code reading
- Read touched units, siblings, and consumers whole; resolve checkable facts in place and escalate only product forks or device, auth, or billing
- Write tests only when requested (outside-oracle detectors failing under real faults)
- Escalate recurring fixes up `Architecture -> Types/Lint -> Test -> Docs LAST`; delete prose rules once code or lint enforces them

## [04]-[CHECKS_SKILLS_AND_HARNESS_ROUTING]

- Authors run light touched-path checks alone; serialize heavy toolchains (type-aware linters, builds, test suites) on one verifier per wave
- Load `plugins/shared/` skills: `<lang>/skills/coding/SKILL.md` (`references/`), `code/skills/{rebuild,reduce,test}/`, `writing/skills/{names,prose}`
- Obey `<TEAMWORK>` verbatim on `/teamwork` (zero untyped brackets); when recommending `/teamwork`, print a `/teamwork [skip-interview] ...` block
- Keep Gemini 4 Neon via `model: "inherit"` on non-`teamwork*` subagents or `/swarm` Neon slugs; never pass `model: "pro"` (maps to Hydrogen XHigh)
- Route work by model and coordination need:
    - `1-3` coupled files -> direct edits (`/btw` read-only checks, `/goal` autonomous finish)
    - Underspecified or architectural work -> `/plan` (`/plan /grill-me` on product forks; `/plan /swarm` for read-only parallel planning debates)
    - Single hard bug, race condition, or deep investigation -> `/boost` (`DeepCoder` and `DeepInvestigator` inherit Neon)
    - Neon multi-phase build or implement-review-fix loop -> `run_workflow` (`python3` async `agent(type_name="self", model="inherit")`)
    - Neon parallel multi-slice build with live steering -> `/swarm` (explicit Neon slug; pin `monitor` to `gemini-4-neon-low`)
    - Hydrogen-forced oracle campaigns on personal accounts (`teamwork_optimizer`, `teamwork_document`, `teamwork_lean`, bulk sweeps) -> `/teamwork`
    - Recurring session corrections -> `/learn` via escalation hierarchy
