# [QUALITY]

Code quality standard: defects checkers own and defects review owns, the tool owning each defect per language, where each rule lives, and the bar for checker products.

## [01]-[OWNERSHIP]

Checkers own every defect a tool separates from correct code in every case, and review owns what needs intent:
- Checkers: wrong types, unsafe or unreachable code, layout, banned members, syntax shapes, unused or copied code, manifest and graph facts
- Review: module cohesion, a name's fit to its concept, whether an abstraction is real, placement across packages, which no syntax or type decides
- Review findings a tool separates from correct code in every case become a rule in their owning tool

Each defect has one owning tool, the first below able to express it, as each later owner reads more input or knows less of the language:

| [INDEX] | [DEFECT]                                          | [OWNER]                   | [FORM]                                                  |
| :-----: | :------------------------------------------------ | :------------------------ | :------------------------------------------------------ |
|  [01]   | Wrong type, unreachable or unsafe code            | Compiler                  | Option or lint level, or a type that refuses the value  |
|  [02]   | Spacing, wrapping, import order                   | Formatter                 | Formatter option                                        |
|  [03]   | Defect a linter or its plugin names               | Linter                    | Configuration row                                       |
|  [04]   | Import, global, call, or macro with a peer        | Linter's restriction rule | Restricted name with a message stating its replacement  |
|  [05]   | Defect a rule API can express                     | Host's custom rule        | Checker product rule, `CustomChecks` or `XPathRule` row |
|  [06]   | Syntax shape no rule API reaches                  | `ast-grep`                | YAML rule over one construct                            |
|  [07]   | File mode, path, or folder name                   | `hk`                      | Builtin or step with a glob matching refused paths      |
|  [08]   | Unused or copied code across files                | Usage and clone checkers  | Entry points and thresholds                             |
|  [09]   | Manifest, graph, or task fact Nx accepts silently | Conformance rule          | Rule over the Nx project graph                          |

Ownership holds in every checker:
- Rows of every other checker reporting an owned defect are off, each naming the owner
- Every finding fails its run, through error severity or a tool switch failing on warnings, and a rule kept from failing is off
- Rule groups turn on whole as errors, so new upstream rules report at their first upgrade and each off row records a decision
- Configs set only what departs from a tool's default, and a map replacing defaults whole lists every row it keeps
- Off rows name their owner or false report in a comment on their line, and off rows of code-file configs (`*.config.ts`) fall under one reason below

Rows turn off for one reason each, in every language:

| [INDEX] | [REASON]                                        | [ROWS]                                                                    |
| :-----: | :---------------------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | Size, count, or complexity limit                | `max-*`, Ruff `too-many-*`, Clippy `too_many_lines`, `CA1502`             |
|  [02]   | Another tool owns the defect                    | `no-undef` (tsc), Ruff `undefined-name` (ty), `*-no-vendor-prefix`        |
|  [03]   | Refuses expression forms code is written in     | `no-ternary`, `unicorn/no-array-reduce`, Clippy `option_if_let_else`      |
|  [04]   | Moves code away from its one caller             | `unicorn/consistent-function-scoping`, Ruff `f-string-in-exception`       |
|  [05]   | Demands a declaration or comment no reader uses | `CS1591`, Clippy `missing_errors_doc`, `explicit-function-return-type`    |
|  [06]   | Asks for a form another owner refuses           | Clippy `type_complexity` (Dylint `TYPE_ALIAS`), `redundant_pub_crate`     |
|  [07]   | Replaces native members with longer equals      | `effecttsgo/prefer-effect-array`, `effecttsgo/prefer-effect-string`       |
|  [08]   | Reports correct code                            | `typescript/unbound-method`, `selector-class-pattern`, `CA2213`, `CA1517` |

## [02]-[PRECISION]

Rules meet each condition before they turn on, whether custom or native:
1. Reports hold a defect in every case
2. Shortest edit silencing a report improves code with no added line or name, unless the growth buys a stronger language feature
3. No second checker reports the same lines, and no rule asks for the opposite form
4. Messages state the replacement, beyond naming the violation
5. Rules name no project, path, or package of one repository, which arrive through configuration

False positives change the rule, and code stays as written:
- One report on correct code narrows the rule to the cases that are defects, or deletes it when nothing separates them
- Vendors reporting one defect keep the superset rule on and turn the other's row off naming it
- Vendor rules a product rule owns whole take a `none` row naming that owner, and a `DiagnosticSuppressor` serves sites of a vendor rule that stays on

Suppression comments are findings outside the scoped forms each language accepts:

| [INDEX] | [LANGUAGE] | [REFUSED_BY]                                                                | [ACCEPTED]                                   |
| :-----: | :--------- | :-------------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | TypeScript | `no-warning-comments`, `respectEslintDisableDirectives`                     | None                                         |
|  [02]   | CSS        | `ignoreDisables`                                                            | None                                         |
|  [03]   | C#         | `TRZ3120` over `#pragma warning` and `SuppressMessage`                      | None                                         |
|  [04]   | Rust       | Clippy `allow_attributes`, `allow_attributes_without_reason`                | `#[expect(<lint>, reason = "..")]`           |
|  [05]   | Python     | Ruff `PGH003`, `RUF100`, `RUF105`, `RUF106`, `respect-type-ignore-comments` | `ruff: ignore[<rule>]`, `ty: ignore[<rule>]` |
|  [06]   | Swift      | SwiftLint `blanket_disable_command`, `superfluous_disable_command`          | `swiftlint:disable:next <rule>`              |
|  [07]   | C++        | None                                                                        | `NOLINT` comments                            |
|  [08]   | `ast-grep` | `--error=no-suppress-all`, `--error=unused-suppression`                     | `ast-grep-ignore: <rule>`                    |

Rules failing a condition, each found by asking what an author does to silence it:

| [INDEX] | [RULE]                                                   | [SILENCED_BY]                     | [REBUILD]                              |
| :-----: | :------------------------------------------------------- | :-------------------------------- | :------------------------------------- |
|  [01]   | Limit on lines, depth, parameters, or a complexity score | Functions with one caller         | Rule reporting one-reader declarations |
|  [02]   | Ban on a construct with a wrapper form (`if`, `null`)    | Same decision inside a combinator | Rule naming wrapped form as defect     |
|  [03]   | Ban whose shortest escape is a sibling form              | `switch` replacing a refused `if` | Rule covering every sibling form       |
|  [04]   | Pattern over names another scope can define              | Renamed binding                   | Rule reading scopes and import source  |
|  [05]   | Rule for one past mistake at one site                    | Nothing, its site is gone         | Deletion                               |
|  [06]   | Copy of a native rule                                    | Native rule's fix                 | Native row                             |
|  [07]   | Rule requiring a declaration, annotation, or comment     | Text no reader needs              | Type failing without the fact          |
|  [08]   | Rule below error severity, or with suppressions          | Nothing, its report stays         | Error, or row off with its reason      |
|  [09]   | Rule whose fix adds lines or names                       | Longer code passing the rule      | Fix that shortens, or no fix           |

Nesting depth counts levels of logic: branch, loop, conditional expression, and closure, a C# closure only where it branches itself. Depth rules turn on only beside a one-reader rule of their language refusing the extracted function. Native depth rows counting blocks alone stay off (`max-depth`, Ruff `too-many-nested-blocks`, PMD `AvoidDeeplyNestedIfStmts`), and each depth rule has its pair:

| [INDEX] | [LANGUAGE] | [DEPTH]               | [ONE_READER]           |
| :-----: | :--------- | :-------------------- | :--------------------- |
|  [01]   | C#         | `TRZ3047`             | `TRZ3001`, `TRZ3015`   |
|  [02]   | Rust       | Dylint `NESTED_LOGIC` | Dylint `SINGLE_READER` |

## [03]-[AST_GREP]

`ast-grep` matches syntax trees with no scope, symbol, or type resolution, and owns syntax shapes no rule API reaches:
- Statement control flow in Swift, Bash, and C++ (Objective-C++ and Metal included), and type aliases in Swift and C++
- SDK traps of Swift frameworks, grouped by framework
- Metal shaders and the headers they include, type names among them, as `clang-tidy` parses no MSL
- Bash that ShellCheck never reads, in JSON command strings `languageInjections` hand to Bash rules
- Duplicate JSON keys, and rule files of `ast-grep` itself

`ast-grep` never checks prose, comments, string content, Markdown, or names outside MSL, as the `prose` step, compilers, native linters, and checker products read them with more context. Checks reading types, symbols, or resolved names go to a rule API, as a syntax pattern misreads aliased imports, re-exports, and shadowed names:
- Languages with a rule API (TypeScript, CSS, C#, Rust, Python, Java) take new rules there, and `ast-grep` keeps what that API misses
- Rules state one construct with a `message` naming the replacement and no `note`, which SARIF and short reports drop (`no-note`)
- Shared matchers sit in `utilDirs` per language, and `nx run rasm:test--ast-grep` runs each rule's cases under `testConfigs`
- `sgconfig.yml` languages pick each rule's files from every file `hk` passes, and SARIF output brings rule ids to diagnostics
- `hk fix` writes rule fixes through `ast-grep scan --update-all`, so each `fix` holds in every file its rule reads, embedded Bash included
- `outlineRules` catalogs serve `ast-grep outline` reads apart from checks, extending built-in `cpp`, `java`, and `yaml` and each custom language
- Custom languages load grammars newer than ast-grep bundles, as Bash 5.3 substitutions parse in the custom `bashlang` grammar alone

## [04]-[LANGUAGES]

New rules go to the first owner of their language able to express them, and each row names the file holding them, a name without a folder sitting under `.config/` or at root:

| [INDEX] | [LANGUAGE] | [COMPILER]                 | [LINTER]                        | [CUSTOM_RULES]                    | [FORMATTER]          |
| :-----: | :--------- | :------------------------- | :------------------------------ | :-------------------------------- | :------------------- |
|  [01]   | TypeScript | `tsconfig.base.json`       | `oxlint.config.ts`              | Oxlint plugin product             | `.oxfmtrc.json`      |
|  [02]   | CSS        | None                       | `stylelint.config.ts`           | Stylelint plugin product          | `dprint.json`        |
|  [03]   | C#         | `Directory.Build.props`    | `dotnet/.globalconfig`          | Roslyn analyzer product           | `.editorconfig`      |
|  [04]   | Rust       | `[workspace.lints.rust]`   | `[workspace.lints.clippy]`      | Dylint library product            | `.rustfmt.toml`      |
|  [05]   | Python     | `[tool.ty]`, `[tool.mypy]` | `[tool.ruff.lint]`              | Refurb plugin product, `ast-grep` | `[tool.ruff]`        |
|  [06]   | Swift      | `swiftSettings`            | `swiftlint.yml`                 | `ast-grep`                        | `.swift-format`      |
|  [07]   | C++        | `cmake/package.cmake`      | `.clang-tidy`                   | `CustomChecks`, `ast-grep`        | `.clang-format`      |
|  [08]   | Java       | `javac` step of `hk`       | `pmd.xml`                       | PMD `XPathRule`                   | `google-java-format` |
|  [09]   | Shell      | None                       | `shellcheck`                    | `ast-grep`                        | `shfmt`              |
|  [10]   | PowerShell | None                       | `PSScriptAnalyzerSettings.psd1` | None                              | `Invoke-Formatter`   |

Settings with an owner outside their linter:
- `.editorconfig` states charset, line ending, and indentation, and `editorconfig-checker` reports breaks in files no formatter owns
- Lint levels sit in the manifest table their tool reads, and settings a tool reads from its own file alone sit in `.config/` (`clippy.toml`)
- Members banned by name go to restriction rows: `no-restricted-imports`, Ruff `banned-api`, Clippy `disallowed-*`, `BannedSymbols` files

### [04.1]-[TYPESCRIPT]

Owners in order: `tsconfig.base.json` option, oxlint native row, `effecttsgo` row, restriction row, oxlint product rule, review.

Each checker reads one kind of input and owns defects visible in it:

| [INDEX] | [CHECKER]                   | [READS]                            | [OWNS]                                                    |
| :-----: | :-------------------------- | :--------------------------------- | :-------------------------------------------------------- |
|  [01]   | `tsc`                       | Program of one tsconfig            | Types, emit, unresolved names                             |
|  [02]   | `oxlint`                    | One file, its types through `tsrs` | Language, import, promise, test, and `effecttsgo` defects |
|  [03]   | Oxlint plugin product       | One file, its scopes               | Aliasing, indirection, module shape, Effect composition   |
|  [04]   | `oxfmt`                     | One file                           | Layout and import order                                   |
|  [05]   | `html-validate`, `axe-core` | Rendered markup                    | Conformance and accessibility                             |
|  [06]   | `knip`                      | Every workspace package            | Unused files, exports, and dependencies, import cycles    |
|  [07]   | `publint`                   | Packed archive                     | `exports`, `imports`, and entry files a consumer resolves |

- Effect defects belong to `effecttsgo` rows of oxlint, and `@effect/language-service` serves editor inlays alone
- Third-party plugin rows derive from each plugin's rule list, minus rules needing parser services oxlint lacks
- Plugin rules receive syntax and scopes without types, so a defect needing types goes to `effecttsgo` or a type-aware native rule

### [04.2]-[CSS]

Owners in order: Stylelint core row, plugin row, Stylelint plugin product rule, review. Defects needing browser-compat data or the cascade across selectors stay in review, as rules over them report correct code.

### [04.3]-[CSHARP]

Owners in order: compiler, SDK analyzer row, analyzer package row, `BannedSymbols` row, Roslyn analyzer product rule:
- Analyzer product rules cover host packages no vendor covers (LanguageExt, Thinktecture, Mapperly, RhinoCommon, Grasshopper 2, Eto)
- `BannedSymbols.txt` bans members everywhere, `BannedSymbols.Library.txt` in libraries alone, and `BannedSymbols.Rhino.txt` in Rhino hosts
- Banned rows hold members whose every call is a defect, `CS0618` owns `[Obsolete]` members, and `CA2000` owns undisposed results
- `TRZ3040` reads `DefinedOutputs*.txt`, one documentation id per method with an `out` value that holds whatever its `bool` says
- Layout owners are `TRZ3050` (an expression body's `=>`), `TRZ3117` (trailing commas), and `dotnet format whitespace` (spacing, indentation)
- Name owners are `IDE0001` and `IDE0002` (qualifiers, `global::`, inferred type arguments), `IDE0005` (`using` lines), and `TRZ3014` (aliases)
- `TRZ3001` and `TRZ3015` report a one-reader member only where its fold stays within the fix budget and the limit of `TRZ3047`
- File-based apps sit outside every project, so `hk` step `dotnet-file-apps` builds and styles each one

### [04.4]-[RUST]

Owners in order: rustc lint, Clippy lint or `clippy.toml` key, Dylint lint, review. Levels sit at `warn` and `build.warnings = "deny"` fails each command on any finding, as a crate with findings still writes the `rmeta` its dependents check against.

### [04.5]-[PYTHON]

Owners in order: `ty`, `mypy`, Ruff, refurb plugin, `ast-grep`, review. Checkers divide by what each one resolves:
- `ty` owns types per uv root, and `mypy` owns what `ty` lacks (explicit `Any`, `Any` returned through a typed boundary, `exhaustive-match`)
- Ruff owns syntax, style, and members banned by name, and `flake8-tidy-imports` owns lazy and eager import lists
- `refurb` checks a `mypy` build for aliases, re-exports, existence tests, and `bpy` traps, skipping untyped receivers
- Ruff `D` and `DOC` stay on, as `help()` and `__doc__` read docstrings at run time
- `vulture` reports dead private names, as public names are API
- `hk` steps run `mypy`, `refurb`, and `vulture` on files outside every uv member, each PEP 723 script against its own lock

### [04.6]-[SWIFT]

Owners in order: compiler, swift-format, SwiftLint, `ast-grep`, review:
- `swift-format` owns trailing commas through `multilineTrailingCommaBehavior`
- `hk` runs `swiftlint lint` on changed files, and Nx `check` runs analyzer rules through `swiftlint analyze` over the build's compiler log
- `plutil` checks property lists and entitlements, and `xcprojformatter` formats Xcode project files

### [04.7]-[CPP]

Owners in order: compiler warnings of `.config/cmake/package.cmake`, clang-tidy check, `CustomChecks` matcher, `ast-grep`, review:
- `CustomChecks` matchers run as `custom-*` checks, naming included, and hold each shape whose test reads a type
- `ast-grep` keeps what a matcher cannot see (macros, Metal) and shapes one syntax tree shows (alias, loop, generic arm beside named ones)
- Lists end without a trailing comma, which pins one element per line: `EnumTrailingComma` clears enums, `ast-grep` `no-trailing-comma` braced lists
- Metal shaders take the compiler, its analyzer, and a search of AIR for recursion through Nx `check--metal`

### [04.8]-[CROSS_LANGUAGE]

Checkers reading every language own facts no one file shows:
- `jscpd` matches token runs across source, tests, and CSS, and outside tests compares structure with local names and literals normalized
- `nx conformance:check` owns dependency direction, targets, test layout, and tsconfig and export maps over the project graph
- `prose` owns comments in every language, refusing all but dividers and tool directives in code, and literal Default_Ignorable code points
- Ruff, rustc, and Clippy keep the invisible code points they report in their own language (zero width space, bidirectional controls)

### [04.9]-[DATA_AND_TEXT]

Remaining file kinds hold one checker each:

| [INDEX] | [KIND]          | [CHECKER]                               | [SETTINGS]                                   |
| :-----: | :-------------- | :-------------------------------------- | :------------------------------------------- |
|  [01]   | YAML            | `ryl`, `oxfmt`                          | `.config/ryl.toml` `[files]` names its files |
|  [02]   | TOML            | `tombi` with `--error-on-warnings`      | `[tool.tombi]`                               |
|  [03]   | JSON            | `oxfmt`, `ast-grep` duplicate keys      | `.oxfmtrc.json`                              |
|  [04]   | HTML            | `dprint` markup plugin                  | `.config/dprint.json` `markup`               |
|  [05]   | Markdown        | `prose` script, `ryl` over front matter | `.config/ryl.toml` `[files].markdown`        |
|  [06]   | Pkl             | `pkl-format`, `hk validate`             | None                                         |
|  [07]   | Workflows       | `jactionlint`                           | `.github/jactionlint.yaml`                   |
|  [08]   | Nix             | `nixfmt`                                | None                                         |
|  [09]   | Paths and modes | `hk` builtins, path name steps          | `.config/hk.pkl`                             |
|  [10]   | Other text      | `editorconfig-checker`                  | `.editorconfig`                              |

## [05]-[RUNNERS]

`hk` checks the files Git reports changed, and Nx runs project targets over declared inputs and the project graph:
- Formatters and checkers reading one file are `hk` steps alone
- Checkers reading a type program, a built dependency, a package archive, or the project graph are Nx `check` targets inside projects
- Files outside every project (PEP 723 scripts, file-based apps) take those checkers through `hk` steps, as no Nx target reads them
- `hk` step `nx` runs TypeScript, oxlint, Stylelint, and Metal checks once through `nx affected`, which reaches consumers in other programs
- `hk fix` applies oxlint and Stylelint fixes to changed files before `oxfmt` and `dprint` format them
- CI runs no check, as both runners give the same result locally

`hk` steps share one form:
- `recheck_on` lists configuration deciding results of unchanged files
- Hook `check` keeps a `depends` edge only to a check writing files the step reads (`checkWrites`, `checkReads`), and hook `fix` keeps every edge
- Formatters depend on each step whose fix writes their files (`ruff-format` on `ruff` and `ast-grep`), so `hk fix` formats last
- `cache = true` sits on steps whose result reads their files and `recheck_on` inputs alone, as `hk` keys a passed check on those contents
- Tools skip paths their own configuration ignores, and a step derives an `exclude` only where a tool fails a run whose files it all ignores
- `diagnostic_format` prefers SARIF, then the builtin's format, then `gcc` where the tool writes a trailing rule id
- Builtin tests run in an empty folder, so a step naming a repository config writes that config into each case
- Shell steps holding a pipe set `shell = "bash -o errexit -o pipefail -c"`, as a missing program before a pipe otherwise passes

## [06]-[CHECKER_PRODUCTS]

Checker products extend one host each (oxlint, Stylelint, Roslyn, Dylint, refurb) and meet the bar of any published plugin:
- Products sit under `products/developer/<host>/<product>`, the host folder a category holding any number of products
- Registry IDs, rule namespaces, and diagnostic prefixes derive from one family name
- Rules with documentation URLs point to `rules/<rule>.md` at their release tag. Refurb serves rule docstrings through `refurb --explain`
- Products ship no README or CHANGELOG. Release notes go to GitHub releases
- Releases publish to the registry their host resolves, and repository configs consume each by a root catalog version, as any third-party plugin
- Rule changes reach repository code through a published release alone, and the change raising a pin deletes each row the release supersedes
- Products the owner has yet to publish load from source, and README Delivery lists the catalog rows their first release sets

### [06.1]-[RULE_SET]

Products publish one rule set, every rule on at the level failing its host's run:
- One config derives a row for every rule from the plugin's own registry, with no preset, tier, or recommended flag
- Oxlint enables a plugin rule only through a row naming it, so the product exports that config, its plugin path absolute
- Roslyn descriptors are `Error` and enabled by default, and the package includes no `.globalconfig`, preset, or option
- Dylint lints declare `Warn`, which the consuming workspace's Cargo `build.warnings = "deny"` fails
- Product configs hold host rows their rules supersede or depend on, and repository policy stays in the repository config
- Capability only grows: a rule merges where it shares another's algorithm and deletes with its replacing check named

### [06.2]-[DEFINITION]

Rules share one definition shape per product:
- Rule names derive from their module or descriptor, stated once
- Checks are pure: node and context in, findings out, and one place in the product reports them
- Message ids type-check against the messages record, and finding arguments are typed per message
- Options decode through a schema holding their defaults, patterns decoding into predicates once
- Decisions read nodes, symbols, and types, and source text reaches messages and fix text alone
- Names resolve to symbols once per compilation or file, Roslyn members by documentation id, and a per-node name comparison is a defect
- Roslyn ID ranges follow categories, a rule moving category takes a new ID, and compilation-end reports take their own descriptor
- Roslyn release tracking files (`AnalyzerReleases.Shipped.md`, `AnalyzerReleases.Unshipped.md`) and rule pages cover every ID a product reports
- Roslyn template rows take a descriptor, a tracking row, and a rule page as any other rule

### [06.3]-[SHARED_LAYER]

Each product holds one shared layer its rules read:
- Node guards, call heads, static values, token equality, and precedence-aware wrapping sit in the layer once
- Package type catalogs resolve once per compilation through one generic cache
- Caches revalidate against the current node text, so a fix leaves no later rule on a stale parse
- Stylelint reference caches key on the `referenceRoots` array the host keeps stable
- Helpers with one caller fold into it, and a rule checking more than one form is one record of handlers per node type

### [06.4]-[DEPENDENCIES]

Products build on host APIs and specification parsers:
- Host APIs come first: oxlint `SourceCode` tokens and scopes, Stylelint's patched lexer, Roslyn `IOperation` and `DocumentationCommentId`
- CSS values parse through `@csstools` component values, and lists the specification states (math functions) come from their package
- Packages whose types fail to match the host tree (every call needing a cast) stay out, and the layer states the capability over host APIs
- Before a rule, the host's built-in rules and enabled plugins at the installed release are listed, and a rule stays only where none reports

### [06.5]-[FIXES]

Fixes keep meaning in every case they apply to:
- Rewrites keeping meaning in every reported case are fixes, and every other rewrite is a suggestion
- Fix budgets keep lines, names, imports, casts, parentheses, and type arguments at or below replaced code, and a finding past one reports with no fix
- Fixes keep authored formatting and compose: a fix re-reads current text, and later fixes and rules see the result
- Suggestions stay within the consumer's stated language version, as Dylint reads each crate's `rust-version` before naming a nightly feature
- Findings with no fix hold none, in place of a fix returning nothing
- Roslyn analyzers write fix text within its budget and store it in the diagnostic, and fix assemblies apply stored text with batch FixAll

### [06.6]-[COST]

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

### [06.7]-[EVIDENCE]

New rules enter from evidence and leave nothing correct reported:
- Candidates come from defects the repository's history fixed by hand, which no enabled check reports
- Host traps come from what the installed reference documentation of each SDK marks wrong
- Rules state the false belief behind a defect (ambient document, thread affinity, unset value) and report every member holding it
- Members a belief covers derive from SDK metadata or one data row each, never from a consumer's own types, call sites, or one member
- Candidates reporting a correct look-alike, or whose replacement changes semantics (LINQ `Max` throwing on empty input), stay out
- Rule cases are each rule's specification: defect forms written red before the rule, and the nearest correct look-alikes as accept cases
- Cases run through the host's tester (`RuleTester` of `oxlint/plugins-dev`, Roslyn verifiers, Stylelint's harness), fix cases asserting output
