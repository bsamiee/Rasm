# [LINT_PLUGINS]

Rules this repository writes for Oxlint, Stylelint, Roslyn, Dylint and Refurb, and the plugins publishing them. Use [Quality](Quality.md) for which tool owns a defect and when a rule turns on.

## [01]-[PLUGINS]

Each plugin extends one host and meets the bar of any published plugin:
- Plugins sit under `products/developer/<host>/<plugin>`, with room for more than one in a host folder
- Registry IDs, rule namespaces, and diagnostic prefixes derive from one family name
- Rule pages sit at `rules/<Category>/<ID>.md` for Roslyn, `rules/<category>/<rule>.md` for Oxlint, and `rules/<rule>.md` for Dylint and Stylelint
- Documentation URLs open each rule page at its release tag. Refurb serves rule docstrings through `refurb --explain`
- Plugins hold no README or CHANGELOG. Release notes go to GitHub releases
- Releases publish to the registry their host resolves, and repository configs consume each by a root catalog version, as any third-party plugin
- Rule changes reach repository code through a published release alone, and the change raising a pin deletes each row the release supersedes
- Unpublished plugins load from source until their [first release](#10-first_release)

## [02]-[RULE_SET]

Each plugin publishes one rule set, every rule on at the level failing its host's run:
- One config derives a row for every rule from the plugin's own registry, with no preset, tier, or recommended flag
- Oxlint enables a plugin rule only through a row naming it, so the plugin exports that config, its plugin path absolute
- Roslyn descriptors are `Error` and enabled by default, and the package includes no `.globalconfig`, preset, or option
- Dylint lints declare `Warn`, which the consuming workspace's Cargo `build.warnings = "deny"` fails
- Plugin configs hold host rows their rules supersede or depend on, and repository policy stays in the repository config
- Capability only grows: a rule merges where it shares another's algorithm and deletes with its replacing check named

## [03]-[RULE_IDS]

Rule identifiers name the defect shape their checker reports, in the form each host takes:
- Oxlint rules take `taraz/<kebab-case>` from their row in a module's rule table (`taraz/error-class-name`)
- Stylelint rules take `taraz/<kebab-case>` from their `defineRule` call (`taraz/no-nested-calc`)
- Roslyn descriptors take an ID in their category's range, `TNET<NNNN>` for C# and `TRH<NNNN>` for Rhino, which names their page (`TNET0501.md`)
- Dylint lints take the `UPPER_SNAKE_CASE` constant their module declares, reported in `snake_case` (`nested_logic`)
- Refurb checks take a `TRZ<NNN>` code and a `kebab-case` name from their module (`module-cells`)

## [04]-[DEFINITION]

Rules share one definition shape per plugin:
- Rule names derive from their module or descriptor, stated once
- Checks are pure: node and context in, findings out, and one place in the plugin reports them
- Message ids type-check against the messages record, and finding arguments are typed per message
- Options decode through a schema holding their defaults, patterns decoding into predicates once
- Decisions read nodes, symbols, and types, and source text reaches messages and fix text alone
- Names resolve to symbols once per compilation or file, Roslyn members by documentation id, and a per-node name comparison is a defect
- Roslyn ID ranges follow categories, a rule moving category takes a new ID, and compilation-end reports take their own descriptor
- Roslyn release tracking files (`AnalyzerReleases.Shipped.md`, `AnalyzerReleases.Unshipped.md`) and rule pages cover every ID a plugin reports
- Roslyn template rows take a descriptor, a tracking row, and a rule page as any other rule

## [05]-[SHARED_LAYER]

Each plugin holds one shared layer its rules read:
- Node guards, call heads, static values, token equality, and precedence-aware wrapping sit in the layer once
- Package type catalogs resolve once per compilation through one generic cache
- Caches revalidate against the current node text, so a fix leaves no later rule on a stale parse
- Stylelint shares parsed references by lexer and `referenceRoots` array. The current sheet comes first and appears once
- Stylelint takes theme files or globs through `themeReference`. Renderers receive the resolved path and source and return CSS or a promise of CSS
- Inline redundant forwarding. Group handlers by node type when a rule covers more than one form

## [06]-[DEPENDENCIES]

Plugins build on host APIs and specification parsers:
- Host APIs come first: oxlint `SourceCode` tokens and scopes, Stylelint's patched lexer, Roslyn `IOperation` and `DocumentationCommentId`
- CSS values parse through `@csstools` component values, and lists the specification states (math functions) come from their package
- Packages whose types fail to match the host tree (every call needing a cast) stay out, and the layer states the capability over host APIs
- Before a rule, the host's built-in rules and enabled plugins at the installed release are listed, and a rule stays only where none reports

## [07]-[FIXES]

Fixes keep meaning in every case they apply to:
- Rewrites keeping meaning in every reported case are fixes, and every other rewrite is a suggestion
- Fix budgets keep names, imports, casts, parentheses, and type arguments at or below replaced code, and a finding past one reports with no fix
- Fixes keep authored formatting and compose: a fix re-reads current text, and later fixes and rules see the result
- Suggestions stay within the consumer's stated language version, as Dylint reads each crate's `rust-version` before naming a nightly feature
- Findings with no fix hold none, in place of a fix returning nothing
- Roslyn analyzers write fix text within its budget and store it in the diagnostic, and code fixes apply stored text with batch FixAll

## [08]-[COST]

Rules run in editors file by file and in every check:
- Roslyn rules register on the narrowest kind, filter by syntax before any semantic model call, and allocate nothing per callback
- Roslyn caches are state of one compilation start action, as a static cache outlives its compilation

Oxlint runs JavaScript rules under its own costs and limits:

| [INDEX] | [FACT]                                                           | [RULE_FORM]                                                  |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Entering JavaScript for a node costs more than a rule's own code | Visit `Program` and read an index, or one uncommon node type |
|  [02]   | Wildcard and field selectors visit every node                    | Selectors ending in a node type                              |
|  [03]   | Scope analysis runs once per file, at first read                 | Scopes read after a syntax test passes                       |
|  [04]   | `createOnce` reuses visitors across files                        | Read file-bound context in visitor callbacks                 |
|  [05]   | Plugin modules load in every run, and editors lint file by file  | No `effect` import, whose load outweighs most rules          |

## [09]-[EVIDENCE]

New rules enter from evidence and leave nothing correct reported:
- Candidates come from defects the repository's history fixed by hand, which no enabled check reports
- Host traps come from what the installed reference documentation of each SDK marks wrong
- Rules state the false belief behind a defect (ambient document, thread affinity, unset value) and report every member holding it
- Members a belief covers derive from SDK metadata or one data row each, never from a consumer's own types, call sites, or one member
- Candidates reporting a correct look-alike, or whose replacement changes semantics (LINQ `Max` throwing on empty input), stay out
- Rule cases are each rule's specification: defect forms written red before the rule, and the nearest correct look-alikes as accept cases
- Cases run through the host's tester (`RuleTester` of `oxlint/plugins-dev`, Roslyn verifiers, Stylelint's harness), fix cases asserting output
- Oxlint cases also run through the installed `oxlint`, which resolves known globals before a plugin reads the scopes, as `RuleTester` does not

## [10]-[FIRST_RELEASE]

Publish the first release under `<project>@<version>` and replace every source reference with that version in one change. Tests and benchmarks keep building source.

Pin `oxlint-plugin-taraz` and `stylelint-taraz` in the `pnpm-workspace.yaml` catalog. Replace `workspace:*` with `catalog:` in the root `package.json`.

Pin NuGet versions in `Directory.Packages.props`. Keep the analyzer suite and Roslyn components outside the package references.
- `Taraz.CSharp` uses a `GlobalPackageReference` for general rules, code fixes and banned APIs. Remove their references and the targets import
- `Taraz.Rhino` uses a private `PackageReference` under its reference's conditions, in place of that project reference and the targets import
- `Darbast` replaces the writer reference and targets import in `products/apps/rhino/Directory.Build.targets` with `<Project Sdk="Darbast/<version>">`

Set `libraries = [{ git = "https://github.com/bsamiee/Rasm", tag = "taraz@<version>", pattern = "products/developer/dylint/taraz" }]` in `Cargo.toml` under `[workspace.metadata.dylint]`.

Build and test `refurb-taraz` in a separate uv workspace before consumers pin the PyPI release in their `dev` groups.
