# [MONOREPO_STANDARDS]

@README.md
- List all files in `docs/` at the start of each session, read, follow and correct the guidance for the work
- Every language is functional: pure expression-oriented code over few, rich algebraic types
- Projects are alpha below 1.0, so changes break freely with no adapter, deprecation, or migration path
- Support only the newest OS, browser, app, runtime, SDK, and package releases, keep no content in any form for older versions, remove if found
- Tasks and sessions end by deleting session work (scratch files, downloads, extractions, captures, conversions, probes, tabs opened, apps run)
- Apps and windows an agent opens take no focus and stay behind user work, inside or outside the project unless requested
- Checkers report defects, a rule flagging correct code, forcing a declaration, or naming a repo path or product is rebuilt or deleted, never obeyed
- Keep every rule that enforces a valid standard, even when it has never reported a violation
- Refactoring and removals delete every mention and adjust each consumer to the absence, nothing stands in for removed content
- Defects and findings in each project the work touches are fixed at their cause, whoever wrote them, never suppressed, lowered, or guarded
- Tests are written only at user request
- In shared work, writers and adversaries deliver source changes, one owner integrates them and runs project commands on the combined revision
- Run `hk check` once on edited files to apply repairs, format them and report remaining file issues
- Run `nx check <project>` for project diagnostics or `nx affected -t check` when other projects read the change
- Use `nx fix <project>` for project repairs. Only `check` reports the full set of C# diagnostics, including name simplification
- Use `nx test <project>` for tests. Never call `dotnet`, `cmake`, `cargo`, `swift`, `xcodebuild` or `clang-tidy` directly on project code
- Omit git hooks and local-equivalent CI lint, format, type, unit, or validation gates; keep CI strictly for remote hosts, deploys, and releases
- Tests, benchmarks and automation supply time, input, records and preferences to pure decisions
- Native fixtures own their app, profile, HOME, document or container. Leave the owner's desktop, input, accounts and running apps alone

## [01]-[ARCHITECTURE]

[CONCEPT_OVER_INSTANCE]: Libraries are publishable packages any outside project could consume, naming no product or repository past their package ID, and encode reusable concepts (degrees of freedom, invariants, and behavior) in place of frozen snapshots, hardcoded presentation, or styled shells lacking interaction contracts:
- Derive outcomes from requirements and rules in place of freezing one caller's literal constants, counts, or layout numbers
- Sibling components share one model and read shared dependencies from context in place of threading them inconsistently by argument
- Unify repeated structures into higher-order abstractions and rebuild declaring modules with every consumer in one atomic step
- Capability only grows: each operation, case, option, and setting stays reachable, read today or not, and half-built features get finished
- Put the general operation in the library that owns it. Keep product names, constants and decisions in the product
- Let products choose appearance through library parameters. Carry each choice to the renderer and keep earlier options available

[DEPENDENCY_SOURCES]: External dependencies, SDKs, and APIs are primary sources, newest release, every capability integrated, full API depth over shallow wrappers:
- Close dependency gaps with a package, package configuration, a newer release, or a typed decode at the boundary, never a copy of external types
- Target the newest package, host, and language release, prereleases included, an older release from memory is a defect
- Reference a package directly in every project that names its types, a transitive reference supplies no global using, alias, or analyzer
- Cite host limits from the latest SDK, release notes or source. Fix our blockers without approximations or older pins

[DERIVATION]: Values and behavior derive from the code, host, or package that already states them:
- Decode boundary strings once into the typed value or union they stand for, never let a string decide behavior or rename strings in an enum
- Call the API providing a capability directly, never a hand-rolled copy or restated tool default
- Reference members by compiler-checked symbol or generated accessor, never a name string, hand-written lookup per member, or custom generator
- Derive values from the operation and its target, a caller passing what the operation knows (value, flag, description) is a defect

## [02]-[TOOLING]

- Use `Rasad` to drive all work inside any app except Adobe apps
- Use `Atelier` to drive all work inside Adobe apps (InDesign, Illustrator, Photoshop, Acrobat)
- Use `claudeCodeDocs`/`openaiDeveloperDocs`/`googleDeveloperDocs` MCP for any fact about Claude Code, Codex, or Antigravity, configuration included
- Use `search:web` for any fact outside the repository
- Use `search:code` for any fact regarding an external dependency

[CLI_TOOLING]:
- Use `xcrun simctl` and `xcresulttool` for simulators and test results
