---
name: plan
description: "Use when planning a new product, app, or tool from the owner's prompts, or building one from its plan, covering records, reference studies, concept catalogs, panel decisions, wireframes, labs, approach and probes, architecture, plan.json, and runs of the product:build workflow"
---

# [PRODUCT_PLAN]

Products reach code through stages where each coarser decision binds the next, every owner decision recorded in the owner's words, and a `plan.json` that leaves a builder nothing to guess; the `product:build` workflow then builds it.

[REFERENCES]:
- [01]-[PLAN_SCHEMA](references/plan.schema.json): Shape of `plan.json`, the contract between this skill and the workflow

## [01]-[RECORDS]

Records sit in one folder per product, `docs/research/<product>/`, and every stage writes there before it ends:

| [INDEX] | [RECORD]                 | [HOLDS]                                                                          |
| :-----: | :----------------------- | :------------------------------------------------------------------------------- |
|  [01]   | `README.md`              | Start list a new session reads in order, folders, pages with their links         |
|  [02]   | `owner/`                 | Owner prompts verbatim with dates, typos kept, the acceptance source             |
|  [03]   | `LEDGER.md`              | Rulings with the owner's words, state against the owner's plan, what is next     |
|  [04]   | `brief.md`               | Purpose, users, jobs, taste marks, constraints, non-goals, conflicts, absences   |
|  [05]   | `products/<app>/`        | Per reference app: inventory, features, interface, captures                      |
|  [06]   | `platform/`              | What the host and devices allow, each trial with its result and restore proof    |
|  [07]   | `concepts.json`          | Concepts with every reference feature mapped to one or dropped with a reason     |
|  [08]   | `interface/decisions.md` | Panel decisions verbatim; wins over every other file                             |
|  [09]   | `interface/frame.md`     | Each decision as a drawing rule with its number                                  |
|  [10]   | `interface/wireframe/`   | Kit, one part per panel, renders, `check.py`                                     |
|  [11]   | `interface/<part>/lab/`  | Measured logic of a graph or device claim, and the requirement the app builds to |
|  [12]   | `approach.md`            | Decisions `AD-n`, adoption ledger, probes, risks                                 |
|  [13]   | `architecture.md`        | Tree, files, declarations, produces and consumes per file                        |
|  [14]   | `plan.json`, `plan.md`   | Units per the schema, statuses written after each run                            |
|  [15]   | `runs/<run>/`            | `args.json`, one report per unit stage and round, `result.md`                    |
|  [16]   | `interface/rulings/`     | Picks pages, their sources, and `queue-*.md` questions awaiting the owner        |

Facts sit once in the record owning them, and every other record points there; records that disagree are fixed at the record that is not the owner.

## [02]-[STAGES]

Stages run in order, parallel agents inside each, and a stage closes when its owner rulings are recorded:

| [INDEX] | [STAGE]      | [OUTPUT]                                             | [OWNER_RULES_ON]                             |
| :-----: | :----------- | :--------------------------------------------------- | :------------------------------------------- |
|  [01]   | Capture      | `owner/` prompts, `brief.md`                         | Every brief field, conflicts between prompts |
|  [02]   | References   | `products/<app>/`, a reference sheet page with marks | Works, fails, and take marks per capture     |
|  [03]   | Concepts     | `concepts.json`, a matrix page                       | Concept set and drops                        |
|  [04]   | Panels       | `interface/decisions.md`, one panel at a time        | Each panel in discussion, then its rounds    |
|  [05]   | Wireframe    | Kit, parts, `frame.md`, the connected page           | Proposals drawn as alternatives              |
|  [06]   | Labs         | Lab report, requirement JSON, graph modules verified | What the measurement leaves open             |
|  [07]   | Approach     | `approach.md` reviewed by adversaries                | Findings that change a decision              |
|  [08]   | Architecture | `architecture.md`                                    | Names and placement the field leaves open    |
|  [09]   | Plan         | `plan.json` passing validation, `plan.md`            | Open `rulings` units wait on                 |
|  [10]   | Build        | `product:build` runs, ledger rows, commits           | `waitingOwner` questions a run returns       |

Stage rules:
- References: each app's whole member set comes from its own listing (menus, windows, bundle strings, settings) written to a file before any capture
- Drive: apps through Rasad, Adobe apps through Atelier, opened behind the owner's work
- Concepts: a feature of one app becomes the concept beneath it, built once for every device kind, its logic owned by a library
- Panels: a panel is decided in discussion first, its decisions saved verbatim, then drawn
- Reopening: a later session never reopens a decision and takes one it judges wrong to the owner
- Rounds: one agent per variant from its own premise and one shared brief, each writing page, renders, and `report.md` to its folder
- Review: a reviewer that drew nothing scores a round before the owner sees it
- Wireframe: one connected page a person moves through, never isolated frames, and a state is a form, never a word
- Alternatives: a proposal changing a decision is drawn as an alternative, the decision first
- Labs: every graph and device claim is measured on the real device, one reference utility running at a time
- Restore: every value a lab or probe changes is restored and read back, and the requirement JSON cites each measurement
- Approach: Codex and Antigravity review it apart (`delegate:codex`, `delegate:antigravity`), each finding ruled in an adjudication file
- Architecture: names from the field (`writing:names`), placement from `libs/ARCHITECTURE.md`, one owning file per declaration
- Plan: units are one file or one type with its extensions, and probes are `kind: probe` units build units depend on
- Tests: tests the owner asked for are written first, by their own units

## [03]-[OWNER]

Owner questions carry intent or preference alone; facts are found by reading, running, or measuring:
- Questions offer 3 or 4 options, each drawn where it is visual, with a recommendation and its evidence
- Short choices go through `sazandeh:ask`
- Visual choices go on one artifact page with every option drawn, picks saved in the page's database (`picks/<id>`), and the page source kept in `interface/rulings/`
- Picks are read with `db_list` before the next step builds on them, and each pick joins `decisions.md` or the ledger with its date
- Agents add questions to `interface/rulings/queue-<stream>.md` and never ask the owner themselves; the conductor batches them onto one page

## [04]-[AGENTS]

Conductor work follows the memory rules on phased work and briefs:
- Parts: one focused agent per part (a route, a reader, a panel, a file), never one agent for a whole stage
- Briefs: a `codex exec` or `agy` brief carries the memory rules binding its work, as neither reads Claude Code memory or its triggers
- Compiles: agents compile nothing; the conductor, or the workflow's one compile agent per layer, runs builds
- Rebuilds: one fresh agent per file rebuilds behind its builder with `code:rebuild`, reading the builder's report last as claims
- Reports: short labeled facts, each marked measured, sourced, or inferred
- Saving: a report file an agent cannot write returns in its message, and the conductor saves it
- Cleanup: probes, trial apps, menu bar items, and scratch files go once their result is recorded

## [05]-[PLAN]

`plan.json` follows `references/plan.schema.json`, and the workflow refuses a plan breaking any of these rules with `blocked-plan`:
- Ids are safe, write sets are repository-relative and disjoint by case-insensitive prefix, and `deps` are acyclic
- Every `consumes` entry names a unit in its dependency closure that `produces` that name, and each name has one producer
- Every unit holds a requirement and an acceptance row, and a probe's acceptance proves its restore
- No `command` or `ui` row runs a tool the `compile` block names; the compile agent alone compiles, tests, and installs
- Test rows name a `tests[].id` in `run`, written by a unit in the dependency closure; `ui` rows drive the build `compile.install` installed
- Performance tests need `compile.performance`, and `ui` rows need `compile.install`
- Tests number 12 to 20 when present

Fields deciding scheduling:
- `rulings`: open owner picks; the unit and its dependents report `waiting-owner` until `resolved` in the run's `args` names each
- `holds`: devices and apps a unit drives; units sharing a hold run one at a time
- `pilot`: one unit per language and layer kind runs before its layer, and its failing verdict rows join every later builder brief
- `phase`: a run with `args.phase` builds that phase's units alone

## [06]-[RUN]

Each run follows these steps:
1. Tree: write sets clean, the baseline commit is `git rev-parse HEAD`
2. Args: write `runs/<run>/args.json` with `run` (id, ISO start), `baseline`, `paths.runs`, `plan`, `verified`, `resolved`, `phase`, and `roles`
3. Roles: `model` and `effort` per builder, rebuilder, verdict, prober, evaluator, auditor, and reviewer, absent to inherit the session's
4. Launch: `Workflow({name: 'product:build', args})` with the file's object, never a JSON string
5. Read: the return value and the run's `journal.jsonl`; a `blocked-plan` result lists every plan error
6. Record: `plan.json` statuses and evidence, `runs/<run>/result.md`, a ledger section, and `waitingOwner` and `intent` rows to the owner queue
7. Commit: one atomic commit per verified unit with its project scope, after the conductor reruns the compile commands itself
8. Next: an unchanged plan resumes with `Workflow({scriptPath, resumeFromRunId})`; an amended plan starts a new run with `verified` listing finished units

Results by status:
- `verified` -> committed and recorded
- `failed`, `parked` -> the failing rows go to a fresh agent or the plan, never retried as is
- `blocked-plan` -> the plan row is amended and recorded as a decision
- `waiting-owner` -> the question joins the owner queue
- `stopped` with a pass rate under 2/3 -> the briefs or plan rows that layer shared are wrong; fix them before any rerun
- `openFindings` -> review fixes the run reverted or could not close, for the next plan
- `remediation`, `missingAcceptance` -> plan contract changes and acceptance rows the next plan adds
- `ownerQueue` -> intent gaps and audit divergences join the owner queue

## [07]-[FAILURES]

Forms the Hamvar work hit, with the form that replaces each:

| [INDEX] | [FOUND]                                                      | [INSTEAD]                                                         |
| :-----: | :----------------------------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Prototype built before any panel was decided                 | Panels decided, drawn, and proven before a plan exists            |
|  [02]   | Agents spawned before the owner answered the layout question | Work waits on the pick it builds on                               |
|  [03]   | Drawings stating facts as words (`This Mac • current`)       | State by form, `check.py` failing joined text and state words     |
|  [04]   | Isolated frames per variant, judged frame by frame           | One connected wireframe a person moves through                    |
|  [05]   | Graphs from assumed values (screen width, report interval)   | Lab measurement on the real device, requirement JSON cited        |
|  [06]   | Catalog scoped to present use, features dropped as unused    | Concepts built whole; drops rest on a ruling or the platform      |
|  [07]   | Owner terms answered from agent summaries                    | Terms looked up in captures, drawings, and the catalog first      |
|  [08]   | One agent for a whole phase; 32 rebuild agents in 9 minutes  | One agent per part, the conductor aligning parts after            |
|  [09]   | Concurrent compiles exhausting memory and process slots      | One compile per layer by one agent or the conductor               |
|  [10]   | Builder reports read as done                                 | Evaluator with evidence per acceptance row, report read as claims |
|  [11]   | Published pages lost with unread picks                       | Page source in the records, picks read before the next step       |
|  [12]   | Worktree per session                                         | Main checkout; a branch only with the owner's approval            |
