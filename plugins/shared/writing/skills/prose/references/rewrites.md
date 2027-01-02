# [REWRITES]

BEFORE is text as found, AFTER rewrite, WRONG rewrite that looks right and fails, and KEEP text that stays.

## [01]-[COINED_TERM]

- BEFORE: `The payload rides in the runtime pack and lands in the consumer's output`
- AFTER: `Builds copy the native library from the runtime pack to the consumer's output`
- WRONG: `The asset travels in the runtime pack and arrives in the consumer output` (one image swapped for another)

Identifier and file renames update every reference:

```xml
<!-- BEFORE -->
<_NativeAssetPayload Include="@(StagedFile)" Anchor="$(PackageId)" DirectDelivery="build" />

<!-- AFTER -->
<_NativeFile Include="@(StagedFile)" Package="$(PackageId)" SkipDirectConsumers="true" />
```

## [02]-[CONNECTIVE_DELETION]

- BEFORE: `The SDK sets the property after the project body, so a project-level assignment is lost`
- AFTER: `SDK targets overwrite the project-level assignment after the project body`
- WRONG: `Project-level assignments are lost because the SDK sets the property after the project body` (reorder where deletion suffices)
- WRONG: `The SDK sets the property after the project body. Therefore a project-level assignment is lost` (connective survived as a new sentence)

- BEFORE: `The chain becomes an ordered table of pairs, where the first matching predicate wins`
- AFTER: `Replace the chain with an ordered table of pairs and use the first matching predicate`
- WRONG: `The chain becomes an ordered table of pairs, while the first matching predicate wins` (connective swapped for another)

- BEFORE: `It returns counts plus the top hotspots per dimension`
- AFTER: `Returns counts with top hotspots per dimension`

- BEFORE: `Readers such as editors and formatters take settings from the one file`
- AFTER: `Readers (editors, formatters) take settings from one file`

- BEFORE: `Union whose cases are a value and its absence`
- AFTER: `Union of a value and its absence`

- BEFORE: `Several fixtures and a number of markers cover the two cases`
- AFTER: `Fixtures and markers cover both cases`

- BEFORE: `The three tables in this section list the banned words`
- AFTER: `Tables list banned words`

- KEEP: `Every <package> member routes through the lookup, and boundaries between packages name both sides`
- WRONG: `Every <package> member, a boundary between packages names both sides` (verb went with deletion, subject dangles)

## [03]-[RESTATEMENT]

- BEFORE: `Returns the result, which is the value the computation produced, as the return value of the call`
- AFTER: `Returns the computed value`

- BEFORE: `Every dataset open fails until <method> registers the drivers, and no dataset opens before registration`
- AFTER: `Opening a dataset fails until <method> registers the drivers`

- BEFORE: `The build runs the target. The target is part of the build and runs during it. It copies the assets.`
- AFTER: `` `<target>` copies assets during build ``
- WRONG: `The build runs the target, which copies the assets` (second fact hangs off noun as a relative clause)
- WRONG: `The build runs the target that copies the assets` (same clause with `that`)

- BEFORE (layout): `Root <project file> owns resolution and the single lock file`
- BEFORE (dependencies): `Every dependency resolves through the root <project file>, and the lock file at the root is the only one`
- AFTER (dependencies): `Every dependency resolves through root <project file>. One lock file sits at root`
- AFTER (layout): (deleted)

- BEFORE: `This file documents the collection types and how shared state works`
- AFTER: (deleted, heading names topic)

## [04]-[RUN_FACTS]

- BEFORE: `Step 7 names the files in scope, because the expanded outline over <dir> prints over 2,000 lines against under 30 for one module`
- AFTER: `Step 7 names files in scope. Expanded directory outlines print every module`

- BEFORE: `Draw-path hooks pay the module's warm-up on their first frame near 70 ms, later frames settle between 0.5 and 25 ms, one <line> per frame`
- AFTER (report): `In this run, the first frame took about 70 ms with warm-up. Later frames took 0.5 to 25 ms. Each frame produced one <line>`
- WRONG: `Ignore the first frame when measuring performance` (the observation establishes no measurement policy)

- BEFORE: `Keep the workaround from <host> 2.1.263 for now`
- AFTER: `Remove the extra declaration when the host SDK exposes the member` (the missing declaration and its cause are known)

- KEEP: `` `<method>()` returns at most 4096 rows `` (declared limit)
- KEEP: `` `timeout: 600000` `` (value hook sets)
- KEEP: `at least 2 nameservers` (real value)

## [05]-[FACT_PRESERVATION]

- KEEP: `Request may have failed on an outdated client version`
- WRONG: `The request failed on an outdated client version` (suspicion became fact)

- BEFORE: `GPU acceleration for <model> inference` (comment on CPU-only runtime package)
- AFTER: `Default runtime binaries for CPU inference on every platform` (longer, fact was wrong)

## [06]-[JOINED_SENTENCES]

- BEFORE: `<tool> creates <dir> at the root. It cannot be relocated. The gitignore excludes it. Reports go to the configured artifact directory.`
- AFTER: `<tool> creates <dir> at the root with no relocation option. Git ignores it. Reports go to the configured artifact directory`
- WRONG: `<tool> creates <dir>. It is fixed. Gitignore excludes it. Reports go to artifacts.` (fragments, dropped facts)
- WRONG: `<tool> creates <dir>, it cannot be relocated, .gitignore excludes it, and reports go to the artifact directory` (joined, intent unstated)

- BEFORE: `Language idioms may differ, but composition rules do not; define a result type when a language has none instead of another error mechanism`
- AFTER: `Apply the same composition rules across languages. When a language lacks a result type, define one`

- BEFORE: `` `get_diagnostics` with `includeAnalyzers=true` once. That result is the baseline. ``
- AFTER: `` Use the first result from `get_diagnostics` with `includeAnalyzers=true` as the baseline ``

- BEFORE: `Statements open with subjects, instructions with verbs, and runs of generic subjects each lose their opening article`
- AFTER: `Statements and entries open with a subject noun, plural when generic, or with an instruction verb` (one rule covers runs of one noun opener)
- WRONG (sentence sheared into list items, each restating rule):
  - `Statements, list items, and table cells open with the noun that names their subject`
  - `Generic singular subjects become the plural`
  - `Runs of list items with one noun opener restructure around the verb`

- BEFORE: `` `<rule>` silently raises `timeout` to `600000` for slow leaves and backgrounds `<target>` with a completion context line ``
- AFTER:
  - `` `<rule>` raises a foreground call with a slow leaf (`<a>`, `<b>`) to `timeout: 600000` with no context line when call sets none or less ``
  - `` `<rule>` runs `<target>` with `run_in_background: true` and a context line naming completion notification ``
- WRONG: `` `<rule>` raises slow calls to `timeout: 600000` and backgrounds `<target>` `` (conditions and context line went)

## [07]-[ARTICLES]

- BEFORE: `A recursive path calling itself with no base case loops forever`
- AFTER: `Recursive paths with no base case loop forever`
- WRONG: `The recursive path calling itself with no base case loops forever` (article swapped, structure kept)

- BEFORE: `` An `Inputs` or `Outputs` expression that evaluates to empty skips the target ``
- AFTER: `` Empty `Inputs` or `Outputs` expressions skip the target ``

- KEEP: `Keep the input alive until the callback returns` (both nouns name specific parts of the operation)

- BEFORE: `# NuGet sources and the package source mapping` (tree comment)
- AFTER: `# NuGet sources and package source mapping`

- BEFORE: `` `src/` and `test/` hold the language-specific code ``
- AFTER: `` `src/` and `test/` hold language-specific code ``

- BEFORE: `# The instance, an effect under a condition with a None arm` (test case comment)
- AFTER: `# Instance, an effect under a condition with a None arm` (opener deleted, rest as written)

- BEFORE: `` Condition these properties in `Directory.Build.targets` `` (rule under an entry that names properties)
- AFTER: `` Condition properties in `Directory.Build.targets` ``

- BEFORE: `| A composite audit per project over seven dimensions: complexity, naming, unused symbols |`
- AFTER: `| Composite audit per project: complexity, naming, unused symbols |` (count of a visible list goes with article)

- BEFORE: `The composition, text, and host modules export the carriers, the text operations, and the boundary values the policies and events build on`
- AFTER: `Composition, text, and host modules export carriers, text operations, and boundary values that policies and events build on`
- WRONG: `Each composition, text, and host module exports its carriers, its text operations, and its boundary values` (article swapped for possessive)

- BEFORE: `` Read the `<file>` for the list of the available options ``
- AFTER: `` Read `<file>` for the available options ``

## [08]-[INSTRUCTIONS]

- BEFORE: `Committed binaries, because the pipeline rebuilds every artifact from a lock file` (item in a list of what a directory excludes)
- AFTER: `Rebuilds every artifact from a lock file` (fact, under pipeline's heading)
- WRONG: `Never commit binaries, the pipeline rebuilds them` (forbidden form leads)
- WRONG: `Every binary belongs to the pipeline, which rebuilds it from a lock file` (ownership statement in place of fact)

- BEFORE: `Scripts find the repository root at the nearest ancestor with the root lock file, never the working directory or environment variables`
- AFTER: `Find the repository root by locating the nearest ancestor with the root lock file`

- BEFORE: `The target sets cache: false and parallelism: false, provisioning mutates shared directories`
- AFTER: `` When provisioning mutates shared directories, set `cache: false` and `parallelism: false` `` (reason becomes condition for later targets)
- WRONG: `Set cache: false and parallelism: false on the target, because provisioning mutates shared directories` (reason bolted on after instruction)

- BEFORE: `Only the owner can close the session. Other participants cannot close it`
- AFTER: `Only the owner can close the session`
- WRONG: `Owners can close sessions` (exclusive requirement lost)

- KEEP: `Read-only sessions cannot save changes` (restriction stated by the contract)
- WRONG: `Read-only sessions should skip saving` (a restriction became advice)

- KEEP: `Save-only consumers receive the save function` (restriction that is fact)
- WRONG: `A consumer that saves receives the save function` (restriction went with word, fact changed)

- BEFORE: `Return the fix, never apply it` (an agent constraint)
- AFTER: `Return the fix unapplied`
- WRONG: `Return the fix` (constraint went with word)

- BEFORE: `` If the lock file is stale, rerun `<tool> install`. If it is missing, run `<tool> lock` first. `` (paragraph of cases)
- AFTER: `` Stale lock file -> rerun `<tool> install` ``, `` Missing lock file -> run `<tool> lock` first `` (one item per case)
- WRONG: `` If the lock file is stale -> rerun `<tool> install` `` (condition kept as a clause beside the arrow)

- BEFORE: `` Rate limit: wait for `Retry-After` and retry ``, `Expired session → sign in again` (sibling cases in mixed forms)
- AFTER: `` Rate limit with `Retry-After` -> retry at the indicated time ``, `Expired session -> sign in again`
- WRONG: `Retry after a delay` (the response's timing and the session case went)

- KEEP: `` `string -> Option<int>` describes every parse outcome `` (signature in code, no case)

## [09]-[CONTEXT]

- BEFORE: `` `dotnet:dotnet-debugging` owns dumps `` (step in a procedure)
- AFTER: `` Use `dotnet:dotnet-debugging` for crash dumps `` (longer, step was an ownership statement)

- BEFORE: `` See `msbuild:packaging` for the pack items, the `PackagePath` metadata, and the deterministic pack properties ``
- AFTER: `` Use `msbuild:packaging` for packing `` (contents stay in skill)

- BEFORE: `# Nx plugin that infers the packaging projects, their stage and pack targets, and their edges` (tree comment)
- AFTER: `# Nx plugin that adds packaging projects to task graph`

- BEFORE: `## [03]-[GUARDRAILS] (safety rules for irreversible acts)`
- AFTER: `## [03]-[SAFETY_RULES]` (scope, irreversible acts, opens section sentence)

- BEFORE: `` In <library>, `<type>` represents absence `` (page already titled after library)
- AFTER: `` `<type>` represents absence ``

- BEFORE: `'Family styles <host> lists'` (`styles` field of a font family in a `<host>` library)
- AFTER: `'Style names'`
- WRONG: `'Styles of the family'` (host gone, field and owner still restated)

- BEFORE: `"<host>'s path to an object, as results return it"`
- AFTER: `'Object path from results'`

- KEEP: `'Runs code in <host> as <runtime> script, elsewhere through scripting dictionary'` (server drives more than one host, name selects case)

- BEFORE: `` Use the `<skill>` skill for a fact the open web holds, one page or a cited report ``
- AFTER: `` Use `<skill>` for questions the open web answers ``
- WRONG: `` Use `<skill>` for facts, pages, and reports from the open web `` (list moved from tail into scope)

- BEFORE: `` Use `<skill>` for a dependency fact the installed package or its repository answers in place of memory ``
- AFTER: `` Use `<skill>` for dependency facts from the installed package or its repository ``
- WRONG: `` Use `<skill>` for dependency facts `` (required sources lost)

- KEEP: `` Use `<server>` for repository issues, pull requests, and runs `` (each category determines when the route applies)

## [10]-[PARAPHRASED_CODE]

- BEFORE: `` `<script>` reads `<project file>`, downloads the pinned archive, checks its hash, and extracts it under `.cache/` `` (README line)
- AFTER: `` `<script>` places pinned archive under `.cache/` `` (steps stay in script)
- WRONG: `` `<script>` downloads and extracts the pinned archives `` (steps shortened, purpose still unstated)

## [11]-[TABLES]

- BEFORE: `` | `<module>` | Operations | `map`, `flatMap`, `getOrElse`, `toArray` | `` (README table over every export)
- AFTER: (deleted) layout line `` `<module>` # Option with constructors and data-last operations `` names file, outline prints exports

- BEFORE: `` | Description of each file in scope | `[07]-[DESCRIPTION]` of the skill, graded by a fresh agent | `` (role row, procedure step 9 grades)
- AFTER: (deleted) procedure step names grading, role sentence names skill

- BEFORE: `` | Whether the description matches the form | `sed -n 's/^description: //p' <agent> \| wc -w` | `` (sources row repeats procedure command)
- AFTER: (deleted) procedure step holds command

- BEFORE: `| Roslyn analyzers detecting common correctness and performance coding issues. |`
- AFTER: `| Correctness and performance analyzers |`

## [12]-[COMMENTS]

```csharp
// BEFORE
// <host> writes lock and backup files beside opened <ext> files.
// The host exposes no relocation option.

// AFTER
// <host> lock and backup files beside opened <ext> files with no relocation option
```

```xml
<!-- BEFORE: pin list for the shared version guard; stops repo build inheritance -->

<!-- AFTER: Central package versions the check reads (inheritance claim was wrong) -->
```

```csharp
/// <summary>Returns required module names absent from loaded native build</summary>
/// <param name="requiredModules">Module names caller depends on</param>
```

## [13]-[MESSAGES]

- BEFORE: `"<library> native runtime failed to load; reference its runtime package for this RID and restart, CLR caches the failed type initializer"`
- AFTER: `"Add the missing <library> runtime package for this RID and restart"` (the loader identified a missing package)

- BEFORE: `Expected {0}; got {1}.`
- AFTER: `Expected {0}, got {1}`
