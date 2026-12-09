# [CONSOLIDATE]

Consolidation audits and restructures the memory set silently without prompting the owner, applying `SKILL.md` `[01]` through `[05]` rules across files.

## [01]-[ORIENT]

Read `MEMORY.md` and collect deterministic diagnostics before changing any file:
1. Run `scripts/index.py --check <memory-dir>` to inspect frontmatter, links, `> 4,096`-byte files, and `MEMORY.md` line and UTF-16 budgets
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
- Standing rules: keep `standing` only on explicit standing-scope owner rules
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

## [04]-[GRADUATION]

Separate duplicated rules from standing rules ready to promote out of auto-memory:
- Live duplicates: compare memories against loaded instruction files (`CLAUDE.md`, `AGENTS.md`, active skills) and lint configs
- Duplicate deletion: delete memories duplicating rules verified present in a live loaded instruction file on disk
- Graduation candidates: flag standing cross-repo owner rules, architectural policies, or tool invariants for promotion
- Graduation targets: classify each candidate as `project_instruction` (repo instructions), `user_instruction` (user `CLAUDE.md`), or `linter_or_code`
- Read-only boundary: report candidates in `graduationCandidates` (stem, target, rationale) in `/dream` output without editing repo or user files

## [05]-[VERIFY]

Verify every consolidation pass before finishing:
1. Run `scripts/index.py <memory-dir>` (or `--check` for read-only audit) and fix every blocking finding until exit `0`
2. Keep `MEMORY.md` under 160 lines and 20,000 UTF-16 code units (hard block over 200 lines or 25,000 units) and topic files within 4,096 bytes
3. Recall rollback safety: `/dream undo` runs `scripts/index.py --undo <memory-dir>` to revert the latest dream commit when no files drifted
