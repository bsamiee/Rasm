# [MONOREPO_STANDARDS]

@README.md
- Run `fd . docs/functional` before writing or reviewing code and read each touched language file in full for functional, expression-oriented design
- Read `docs/FileOrganization.md` for categories, packages, modules, folders, and source file sections in every language

- Every language is functional: pure expression-oriented code over few, rich algebraic types
- Name code for what it does, never after this repository, a product, or a tool: no function, type, macro, or variable holds `rasm` or `forge`
- Projects are alpha below 1.0, so changes break freely with no adapter, deprecation, or migration path
- Tasks and sessions end by deleting session work (scratch files, downloads, extractions, captures, conversions, probes, tabs opened, apps run)
- Apps and windows an agent opens take no focus and stay behind user work, inside or outside the project unless requested
- Checkers report defects, a rule flagging correct code, forcing a declaration, or naming a repo path or product is rebuilt or deleted, never obeyed
- Refactoring and removals delete every mention and adjust each consumer to the absence, nothing stands in for removed content
- Defects and findings in each project the work touches are fixed at their cause, whoever wrote them, never suppressed, lowered, or guarded
- Confirmed fixes of wrong logic in RhinoCommon or Grasshopper 2 code add a `Taraz.Analyzers.Rhino` rule or deepen the rule that missed it
- Tests are written only at user request
- Omit git hooks and local-equivalent CI lint, format, type, unit, or validation gates; keep CI strictly for remote hosts, deploys, and releases

## [01]-[ARCHITECTURE]

[CONCEPT_OVER_INSTANCE]: Libraries are publishable packages any outside project could consume, naming no product or repository, and encode reusable concepts (degrees of freedom, invariants, and behavior) in place of frozen snapshots, hardcoded presentation, or styled shells lacking interaction contracts:
- Derive outcomes from requirements and rules in place of freezing one caller's literal constants, counts, or layout numbers
- Sibling components share one model and read shared dependencies from context in place of threading them inconsistently by argument
- Unify repeated structures into higher-order abstractions and rebuild declaring modules with every consumer in one atomic step
- Capability only grows: each operation, case, option, and setting stays reachable, read today or not, and half-built features get finished
- Lines and surface fall only where logic is rebuilt; moved code, helpers, wrappers, aliases, mutable folds, and checker swaps reduce nothing

[DEPENDENCY_SOURCES]: External dependencies, SDKs, and APIs are primary sources, newest release, every capability integrated, full API depth over shallow wrappers:
- Close dependency gaps with a package, package configuration, a newer release, or a typed decode at the boundary, never a copy of external types
- Target the newest package, host, and language release, prereleases included, an older release from memory is a defect
- Reference a package directly in every project that names its types, a transitive reference supplies no global using, alias, or analyzer

[DERIVATION]: Values and behavior derive from the code, host, or package that already states them:
- Decode boundary strings once into the typed value or union they stand for, never let a string decide behavior or rename strings in an enum
- Call the API providing a capability directly, never a hand-rolled copy or restated tool default
- Reference members by compiler-checked symbol or generated accessor, never a name string, hand-written lookup per member, or custom generator
- Derive values from the operation and its target, a caller passing what the operation knows (value, flag, description) is a defect

## [02]-[TOOLING]

[TOOL_ROUTING]:
- Load `code:rebuild` and each language's coding skill for code, `code:reduce` for a reduction, and `writing:prose` for any text
- Use `claudeCodeDocs`/`openaiDeveloperDocs`/`googleDeveloperDocs` MCP for any fact about Claude Code, Codex, or Antigravity, configuration included
- Use `Atelier` app to drive all work inside Adobe apps (InDesign, Illustrator, Photoshop, Acrobat)
- Use `Rasad` app to drive all work inside any app except Adobe apps
- Use `search:web` skill for any fact outside the repository
- Use `search:code` skill for any fact regarding an external dependency

[CLI_TOOLING]:
- Use `xcrun simctl` and `xcresulttool` for simulators and test results

| [INDEX] | [TOOL]      | [GUIDANCE]                                                                                                         |
| :-----: | :---------- | :----------------------------------------------------------------------------------------------------------------- |
|  [01]   | `outline`   | `ast-grep outline <paths> --view expanded` runs once over a target's paths, as each process loads every catalog    |
|  [02]   | `fd`        | `-g` with a wildcard can miss files `-I` finds, so file lists a compiler or checker reads come from `git ls-files` |
|  [03]   | `rg`        | Literals, comments, and prose, symbol readers coming from a compiler, `-t ts` covering `.mts` and `.cts`           |
|  [04]   | `jq`/`yq`   | `yq` has no `r` subcommand, `jq` needs `-r` for shell values and `[]?` on optional arrays                          |
|  [05]   | `sd`        | `-A` matches across lines, `-F` takes fixed strings, `--` precedes an argument opening with `-`                    |
|  [06]   | `hyperfine` | `-S` runs each command in `sh`, `--metrics time_wall_clock,instructions` counts instructions beside time           |
|  [07]   | `duckdb`    | `duckdb -c '<sql>'` queries CSV, Parquet, and JSON files in place, `-json` for machine output                      |
|  [08]   | `xh`        | `-I` keeps piped stdin out of the body, 4xx and 5xx exit 4 and 5, `Name:value` header, `k==v` query, `k=v` JSON    |
|  [09]   | `gh`        | `gh run watch <id> --exit-status` waits for a workflow run and exits with its result                               |
|  [10]   | `mq`        | `mq '.h2' <file.md>` reads Markdown nodes by selector, `.code("<lang>")` code blocks, `-F json` with positions     |
