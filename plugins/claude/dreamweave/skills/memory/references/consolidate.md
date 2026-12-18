# [CONSOLIDATE]

Consolidation audits and restructures the memory set silently without prompting the owner, applying `SKILL.md` `[01]` through `[05]` rules across files.

## [01]-[ORIENT]

Read `MEMORY.md` and collect deterministic diagnostics before changing any file:
1. Read the diagnostics given with the task, or without them run `scripts/index.py --check <memory-dir>`, for frontmatter, links, `> 4,096`-byte files, and `MEMORY.md` line and UTF-16 budgets
2. Scan corpus probes for structural and staleness defects:
   - Broken, aliased (`[[stem|alias]]`), or fragment (`[[stem#heading]]`) wikilinks
   - Dead repository paths cited in `(sourced: <path>)` absent from the workspace
   - Files exceeding 4,096 bytes
   - Missing harness metadata (`metadata.{node_type,modified,originSessionId}`), top-level `type`, or retired `triggers:` keys
   - Vacuous `Holds until:` clauses naming generic owner changes
   - Stale `(tried YYYY-MM-DD)` marks older than 60 days
   - Unlinked prefix clusters sharing backticked identifiers or repeated facts
   - Unused stems with 0 recalls, evaluated only once recall telemetry holds recorded observations
3. Build connected clusters from shared hyphen prefixes and `[[<stem>]]` links
4. For corpora over 20 files or 64 KB, run an index-level cross-cluster duplicate and budget scan first, then process cluster batches with `MEMORY.md`

## [02]-[REWRITE_AND_NORMALIZE]

Normalize frontmatter, bounds, descriptions, and conflicts in place while preserving valid facts:
- Bounds placement: move bottom-placed `Allowed:` and `Holds until:` lines immediately beneath the opening lead line, above examples and incidents
- Expiry quality: replace vacuous owner-change wording with an observable code, tool, version, or date condition
- Standing rules: promote explicit standing-scope owner rules by `[04]` in place of keeping them under `standing` bounds
- Description tails: replace opaque tails (`; signals`, `; the fix per case`, `; notes`) on all 5 kinds with concrete body answers in request words
- Metadata hygiene: normalize top-level `type` to `metadata.type` and delete retired `triggers:` keys
- Preserved keys: retain harness keys (`metadata.node_type`, `metadata.modified`, `metadata.originSessionId`) and unknown keys across edits
- Fact pruning: delete lines failing `SKILL.md` `[02]` or derivable from tracked files; recheck stale `(tried ...)` and `(sourced: ...)` entries
- Silent conflicts: newer verified evidence replaces stale values; loaded instruction files win contradictions
- Unresolved conflicts: mark both disagreeing memories inline with `Conflict:` naming rival stem and evidence without prompting the owner

## [03]-[RESTRUCTURE]

Apply structural moves atomically across affected files, keeping every link resolved and every shared fact in 1 home:

| [INDEX] | [MOVE]  | [TRIGGER]                                          | [ACTION]                                                                  |
| :-----: | :------ | :------------------------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | Extract | Shared facts repeated across 2 or more siblings    | Write `<field>-<concern>` general first, trim specifics, add inline links |
|  [02]   | Rename  | Stem misnames content or violates naming rules     | Check collision, repoint every incoming `[[<old>]]` in same pass          |
|  [03]   | Delete  | Zero surviving facts or every fact moved elsewhere | Require zero live incoming `[[<stem>]]`, else update linkers together     |
|  [04]   | Merge   | Sibling requests each require the other's body     | Combine into stronger stem, keep surviving harness metadata, delete other |
|  [05]   | Split   | File passes 4,096 bytes or serves disjoint groups  | Split at subject or concern boundary into named files, never numbered     |
|  [06]   | Fold    | Specific adds nothing, or general serves 1 child   | Fold facts into single remaining file and repoint incoming links          |

Link and graph constraints:
- Deletion guard: refuse deleting any stem with live incoming `[[<stem>]]` references unless every linker updates or deletes in the same batch
- Hop depth: keep link chains within 2 hops from any file, preventing sessions from skipping multi-hop reads
- Extraction completeness: delete extracted lines from every specific memory in the same pass, keeping shared facts in 1 file

## [04]-[PROMOTION]

Memory is background context and instruction files carry rules, so each standing rule leaves auto-memory for the file that binds it:
- Live duplicates: compare memories against loaded instruction files (`CLAUDE.md`, `AGENTS.md`, active skills) and lint configs
- Duplicate deletion: delete memories duplicating rules verified present in a live loaded instruction file on disk
- Standing rules: promote each memory stating an explicit standing-scope owner rule with `memory_promote`, passing its `stem`
- Targets: `user_instruction` for a rule holding in every repository, `project_instruction` for a rule holding in this repository alone
- Anchor: name the exact text of 1 line of that file, the heading or lead-in sentence of the section the rule belongs under
- Line: write the rule as 1 list item in the voice and form of its neighbours, leaving bounds, incidents, and evidence marks behind
- Kept memories: trap-derived practices, inferred rules, and rules a linter or code enforces better stay memories, named in the summary line
- Refusals: a refused promotion leaves the memory in place; correct the anchor once, then keep the memory
- Boundary: `memory_promote` is the only path into an instruction file, adding 1 line and rewriting nothing

## [05]-[LIMITS]

- `MEMORY.md` stays under 160 lines and 20,000 UTF-16 code units (hard block over 200 lines or 25,000 units), topic files within 4,096 bytes
- `/dream undo` runs `scripts/index.py --undo <memory-dir>` to revert the latest dream commit when no files drifted
