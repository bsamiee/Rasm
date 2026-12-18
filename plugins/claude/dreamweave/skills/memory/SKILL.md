---
name: memory
description: "Use when saving, editing, or consolidating Claude Code auto-memory files, covering acceptance criteria, kinds, layers, links, names, descriptions, and the index"
---

# [DREAMWEAVE_MEMORY]

Memory is background context a session weighs beside the prompt, never an instruction it must follow, so a standing owner rule goes to an instruction file and a memory holds what informs judgment. Memory writes run silently without asking the owner, and `scripts/index.py <memory-dir>` regenerates `MEMORY.md` from file descriptions without manual edits to `MEMORY.md`. Route work by scope before reading or editing files:
- Creating 1 memory, creating N linked memories, or editing 1 memory -> follow `[01]` through `[07]` directly in this file
- Auditing, merging, splitting, renaming, deleting, or consolidating the set -> Read `references/consolidate.md` first and again after compaction

[REFERENCES]:
- [01]-[CONSOLIDATE](references/consolidate.md): Auditing the memory set, merging, splitting, renaming, deleting, and promoting standing rules

[SCRIPTS]:
- [01]-[INDEX](scripts/index.py): Validates memory files, regenerates `MEMORY.md`, commits changes, and reverts dream passes

## [01]-[RECALL]

Claude Code recalls auto-memory in index mode or selector mode, and every memory file serves both modes:
- Standing: recalled memory reaches the model as background context, weighed against the prompt and loaded instruction files and binding in neither mode
- Mode selection: `jq '.cachedGrowthBookFeatures.tengu_moth_copse' ~/.claude.json` true or `CLAUDE_MEMORY_STORES` set selects selector mode
- Index mode: session start loads `MEMORY.md` up to 200 lines or 25,000 UTF-16 code units after stripping frontmatter
- Index reads: sessions open a topic file only when its `MEMORY.md` line directs them there, making index lines the primary recall filter
- Selector mode: `MEMORY.md` stays unloaded, and per prompt a selector model picks up to 5 files from `- [<type>] <file> (<mtime>): <description>`
- Shared description: `description` is the single field read by both modes, serving as selector manifest text and generated `MEMORY.md` line
- Body cap: selector mode cuts each injected body at 4,096 bytes, placing leads, bounds, and primary answers at the top of every file
- Links: neither mode resolves `[[<stem>]]` automatically; sessions open a target only when the inline link clause names what that file answers
- Caching: sessions retain their starting index until compaction, `/clear`, or plugin hook refresh, and subagents inherit their parent's index
- External writers: harness save steps and external edits bypass this skill, and the plugin hook regenerates `MEMORY.md` after each write

## [02]-[ACCEPTANCE]

Candidate facts pass 6 ordered gates, and the first failure decides disposition:

| [INDEX] | [GATE]        | [CRITERION]                                                                   | [ON_FAIL]                       |
| :-----: | :------------ | :---------------------------------------------------------------------------- | :------------------------------ |
|  [01]   | Target-Repo   | Pertains to this workspace or repository                                      | Delete foreign-repo fact        |
|  [02]   | Non-Derivable | Unavailable from 1 read of tracked files, loaded instructions, or lint config | Delete, keep traps defying docs |
|  [03]   | Durable       | Useful across unrelated future tasks                                          | Task list, plan, or commit body |
|  [04]   | Actionable    | States future action changed in 1 clause                                      | Delete                          |
|  [05]   | Evidenced     | Grounded in durable owner words or a verified run or source trap              | Verify first, or delete         |
|  [06]   | Home          | Belongs to no existing general or specific memory                             | Edit existing memory in place   |

Gate rules and silent conflict resolution:
- Clause splitting: statements with clauses taking different verdicts split into 1 line per clause before checking `[01]` through `[06]`
- Foreign repos: paths, configs, symbols, and incidents from another repository fail `[01]`
- Standing owner rules: a rule the owner states for all future work is promoted into an instruction file, never saved as a memory
- Promotion: `memory_promote` adds the rule as 1 list item under the anchor line of a loaded instruction file and removes its memory; without the tool, 1 Edit adds that line
- Promotion targets: `user_instruction` for a rule holding in every repository, `project_instruction` for a rule holding in this repository alone
- Cross-repo traits: `user` traits without foreign-repo paths pass `[01]`
- Derivable sources: tracked files, loaded `CLAUDE.md` and `AGENTS.md`, loaded skills, and lint configs fail `[02]`
- Derivable exceptions: gitignored dependencies (`node_modules`, build caches) and runtime traps contradicting tracked docs pass `[02]`
- Ephemeral rejection: status, progress, completed work, unapproved plans, single-run outputs, and rules drawn from 1 output fail `[03]`
- Standing scope: task approval (`"LGTM"`, `"do X here"`) stays on that task and never ratifies a standing rule or a practice
- Unverified claims: agent-invented architecture and unverified inference fail `[05]`
- Expiry bounds: practices and decisions require `Allowed:` or `Holds until:` naming an observable code, tool, version, or date condition
- Vacuous bounds: generic owner-change expiry wording fails `[05]`; an owner rule whose promotion was refused holds until it stands in its instruction file
- Newer evidence: newer verified evidence replaces stale values in place without keeping obsolete text
- Instruction precedence: loaded instruction files (`CLAUDE.md`, `AGENTS.md`, active skills) win contradictions until evidence updates them
- Unresolved conflicts: mark both memories inline with `Conflict:` naming rival stem and evidence for consolidation without prompting the owner

## [03]-[KINDS_AND_PROSE]

File kind follows what the knowledge is, and the lead line states what `description` compresses:

| [INDEX] | [KIND]     | [TYPE]      | [LEAD_LINE]                 | [PARTS]                           |
| :-----: | :--------- | :---------- | :-------------------------- | :-------------------------------- |
|  [01]   | Practice   | `feedback`  | `<condition>: <imperative>` | Bounds, Why, How to apply, `Not:` |
|  [02]   | Profile    | `user`      | Trait in scope owner gave   | Work it changes                   |
|  [03]   | Decision   | `project`   | `<choice>` and its date     | Bounds, Why                       |
|  [04]   | Fact sheet | `reference` | Answer most requests need   | Groups in work order              |
|  [05]   | Pointer    | `reference` | Location and what it holds  | When to open it                   |

Frontmatter and metadata rules:
- Required fields: `name` equal to file stem, single-line `description` up to 150 characters, and `metadata.type`, closing by line 30
- Valid types: `metadata.type` holds `user`, `feedback`, `project`, or `reference`
- Normalization: write `metadata.type` in place of top-level `type` and omit retired `triggers:` keys
- Preserved keys: retain harness keys (`metadata.node_type`, `metadata.modified`, `metadata.originSessionId`) and unknown keys on every edit
- Selector effect: `user` and `project` files restrict selector recall to matching scopes, while `feedback` practices match broader task requests

Behavior-driving prose standards:
- Standalone lead: opening line gives direct trigger-to-action (`<condition>: <imperative>`); a 1-line practice needing no detail is complete
- Front-loaded bounds: place `Allowed:` or `Holds until:` right beneath the lead line, above examples and incidents, before 4,096-byte cuts
- Concrete subjects: name subjects explicitly in place of pronouns and write dead ends as `<form> fails -> <cause>`
- Recurrence examples: include at most 2 `Not: <wrong> -> <right>` lines only after a mistake recurs under the practice
- Signal density: omit filler, session or memory meta-commentary, `"Owner runs X"` framing, and hedging
- Why lines: name an incident, constraint, or mechanism and omit Why when none exists
- In-place state: rewrite current understanding in place without appending history logs; mixed files take their lead's kind

[EVIDENCE]:
- `(tried YYYY-MM-DD)`: verified command and build for host behavior, updated together on recheck
- `(sourced: <path[:line] | URL@version>)`: read from a tracked file, doc, binary, or package at a stated version
- `Inferred:`: writer's deduction with no mark, naming the disconfirming check that verifies or refutes it
- Unmarked lines: owner statements carry no mark, and a mark opening a group covers unmarked lines beneath it

## [04]-[STRUCTURE_AND_BATCHES]

Knowledge splits into general and specific layers, keeping each fact in 1 file opened by requests needing it:

[LAYERS]:
- General memory: holds facts invariant across subjects of 1 field or concern (mechanism, probe form, rule), using `<placeholder>` for varying values
- Subset conditions: facts shared by some subjects sit in the general memory under a shared-trait condition, never a subject list
- Specific memory: holds 1 subject's exact values, `<placeholder>` substitutions, and departures from its general memory, silent on general facts
- Per-subject storage: Anthropic's memory trial kept 57 of 57 facts on per-subject pages against 41 of 57 on shared summary tables
- Warrant: 2 or more specific memories needing shared facts earn 1 general memory; 1 specific memory keeps those facts until a second arrives
- No directory lists: general memories hold facts alone and omit lists of specific memories, as `MEMORY.md` groups stems under 1 field heading

[NAMES]: Stems equal `name` in lowercase kebab-case from the field's terms:

| [INDEX] | [LAYER]              | [STEM]                        |
| :-----: | :------------------- | :---------------------------- |
|  [01]   | General              | `<field>-<concern>`           |
|  [02]   | Specific             | `<field>-<subject>-<concern>` |
|  [03]   | Whole subject        | `<field>-<subject>`           |
|  [04]   | Practice or decision | `[<field>-]<phrase>`          |

- Field and concern: `<field>` names 1 vendor, tool, or OS; `<concern>` stays identical across general and specifics; cross-field practices omit `<field>`
- Subject: `<subject>` names 1 app, tool, or service and stays absent from general stems
- Forbidden tokens: types, dates, statuses, numbers, method catch-alls (`tooling`, `notes`, `facts`), and stand-ins (`host`, `common`, `core`)

[LINKS]:
- Inline clause: write `[[<stem>]]` followed by words naming the question that file answers, placed at the line needing the linked fact
- Forbidden forms: aliased links (`[[stem|alias]]`), fragment links (`[[stem#heading]]`), opening routing blocks, and closing `Related:` lists
- Silence: specific memories omit summaries, values, cautions, and examples held by their general memory, linking inline instead

[SIZE]:
- Byte cap: keep files within 4,096 bytes; split oversized files or disjoint request groups at subject or concern boundaries into named files
- Naming splits: split files take descriptive stems, never numbered suffixes
- Consolidation moves: merge files where each request requires the other's body; fold a specific adding nothing, or a general serving 1 specific

[BATCHES]: Multi-memory creation (`Create N`) runs in strict order:
1. Partition candidate facts into shared general facts against per-subject specifics before writing any file
2. Create or update the general memory before writing specifics that link it
3. Write each specific memory silent on shared facts, linking inline via `[[<general-stem>]]` naming what that file answers

## [05]-[DESCRIPTIONS]

Descriptions stay on 1 line of at most 150 characters with the situation inside the first 90 characters:
1. Prompts: draft 3 should-load prompts in owner words (direct, symptom, unnamed need) beside 1 nearest-sibling prompt excluded by the line
2. Situation: open with the verb, tool, or error text shared by all should-load prompts inside the first 90 characters
3. Layer bound: generals name concern identifiers (never whole field); specifics name their subject and omit general identifiers
4. Sibling bound: include the host, scope, or identifier absent from the nearest sibling's requests
5. Practice form: format `feedback` and `user` lines as `<situation>: <imperative>; <concrete body answers>` for immediate action and body opens
6. Concrete tail: close every kind with body answers in request words; ban opaque tails (`; signals`, `; the fix per case`, `; notes`) on all 5 kinds
7. Strip noise: omit counts, history, keyword dumps, `"Owner runs <X>"` framing, and generic words (`work`, `status`, `notes`)

Contrast examples showing concrete answers replacing opaque tails and owner framing:
- BEFORE: `Linting Python scripts: run ruff; signals and notes`
- AFTER: `Linting Python scripts: run ruff; lazy import bans, Path checks, and keyword-only bool rules`
- BEFORE: `Debugging native crashes: read ips reports; the fix per case`
- AFTER: `Debugging native crashes: read ips reports; dSYM UUID checks, hardened binary signing, and core attach`
- BEFORE: `Owner runs local Postgres containers and notes on test database resets`
- AFTER: `Local Postgres test runs: container port, schema reset command, and seed fixture path`

## [06]-[MODES]

Select the workflow matching the scope of changes:

[CREATE_1]:
1. Filter candidate facts through `[02]` acceptance gates, promoting a standing owner rule in place of saving it; stop when no fact passes
2. Search `<memory-dir>` with `rg -il` for subject, tool, and error text, and list `<field>-*` stems; switch to `Edit 1` if an existing memory owns it
3. Pick kind, `metadata.type`, and stem by `[03]` and `[04]`; write lead, bounds (`Allowed:` / `Holds until:`), body with marks, and inline links
4. Draft `description` by `[05]`
5. Write the file silently

[CREATE_N]:
1. Filter all candidate facts through `[02]` and partition shared general facts from per-subject specifics by `[04]`
2. Write or update the general memory first, then each specific memory silent on shared facts with inline `[[<general-stem>]]` link clauses

[EDIT_1]:
1. Read target file, its `MEMORY.md` line, its general memory, nearest siblings, and linkers (`rg -l '\[\[<stem>\]\]' <memory-dir>`)
2. Rewrite current understanding in place with Edit, preserving unknown frontmatter keys and harness `metadata.{node_type,modified,originSessionId}`
3. Move cross-sibling facts to the general memory and fix broken, aliased, fragment, or context-free links in touched files
4. Update `description` when lead, scope, or body answers changed
5. Switch to `Consolidate` when the file passes 4,096 bytes, serves disjoint request groups, or repeats facts shared with siblings lacking a general

[CONSOLIDATE]:
- Read `references/consolidate.md` for auditing, merging, splitting, renaming, deleting, and promoting standing rules across the memory set

## [07]-[INDEX]

`scripts/index.py` validates topic files, regenerates `MEMORY.md`, commits changes, and reverts dream passes:

| [INDEX] | [INVOCATION]                            | [EFFECT]                                                        |
| :-----: | :-------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | `scripts/index.py <memory-dir>`         | Validates files, regenerates `MEMORY.md`, commits under OS lock |
|  [02]   | `scripts/index.py --check <memory-dir>` | Read-only audit across all files with no lock, write, or commit |
|  [03]   | `scripts/index.py --undo <memory-dir>`  | Reverts latest un-reverted dream commit after byte drift check  |
|  [04]   | `--source <name>`                       | Sets `Source:` commit trailer (`manual`, `fork`, `dream`)       |
|  [05]   | `--since <commit>`                      | Diffs `Change` rows from that commit in place of `HEAD`         |

Output, validation, and budget rules:
- Rows: stdout holds one JSON object per line, tagged `Finding`, `Change`, `Head`, `Reverted`, or `Refusal` in its `_tag` key
- Findings: `severity` is `error` or `warning`, beside `path`, `line`, and `message`
- Changes: topic `path` and `stem`, `status` (`added`, `modified`, `deleted`), `insertions`, `deletions`, `bytes`, and `held` when uncommitted
- Exit contract: errors on changed files (any file under `--check`) exit `1` and stay uncommitted, other changes commit, warnings alone exit `0`
- Undo contract: `--undo` checks unmodified tree and byte-exact files and prints `Change` and `Reverted` rows, or a `Refusal` row with exit `1`
- Frontmatter checks: validates UTF-8, lines 1–30 YAML bounds, `name == stem`, single-line `description <= 150`, and non-conflicting `metadata.type`
- Link and key checks: rejects broken, aliased, or fragment `[[<stem>]]` links and preserves unknown frontmatter and `metadata` keys
- Fallback lines: refused files retain their prior `MEMORY.md` line or fall back to `- [<stem>](<stem>.md)`
- Grouping: `## <field>` groups 2 or more stems sharing a hyphen prefix when at least 1 is `project` or `reference`, ungrouped first
- Index budgets: warn at 160 lines or 20,000 UTF-16 code units, block at over 200 lines or 25,000 UTF-16 code units, warn per file above 4,096 bytes
