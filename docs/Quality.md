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
|  [04]   | Moves code away from its one caller             | `unicorn/consistent-function-scoping`, Ruff `lambda-assignment`           |
|  [05]   | Demands a declaration or comment no reader uses | `CS1591`, Clippy `missing_errors_doc`, `explicit-function-return-type`    |
|  [06]   | Asks for a form another owner refuses           | Clippy `type_complexity` (Dylint `TYPE_ALIAS`), `redundant_pub_crate`     |
|  [07]   | Replaces native members with longer equals      | `effecttsgo/prefer-effect-array`, `effecttsgo/prefer-effect-string`       |
|  [08]   | Reports correct code                            | `typescript/unbound-method`, `selector-class-pattern`, `CA2213`, `CA1517` |

## [02]-[PRECISION]

Rules meet each condition before they turn on, whether custom or native:
1. Reports hold a defect in every case
2. Shortest edit silencing a report improves code
3. No second checker reports the same lines, and no rule asks for the opposite form
4. Messages state the replacement, beyond naming the violation
5. Rules name no project, path, or package of one repository, which arrive through configuration

False positives change the rule, and code stays as written:
- One report on correct code narrows the rule to the cases that are defects, or deletes it when nothing separates them
- Vendors reporting one defect keep the superset rule on and turn the other's row off naming it
- Roslyn rules owning a site another vendor reports include a `DiagnosticSuppressor` scoped to sites they read, in place of a `none` row

Suppression comments are findings outside the scoped forms each language accepts:

| [INDEX] | [LANGUAGE] | [REFUSED_BY]                                                       | [ACCEPTED]                           |
| :-----: | :--------- | :----------------------------------------------------------------- | :----------------------------------- |
|  [01]   | TypeScript | `no-warning-comments`, `respectEslintDisableDirectives`            | None                                 |
|  [02]   | CSS        | `ignoreDisables`                                                   | None                                 |
|  [03]   | C#         | `TRZ3120` over `#pragma warning` and `SuppressMessage`             | None                                 |
|  [04]   | Rust       | Clippy `allow_attributes`, `allow_attributes_without_reason`       | `#[expect(<lint>, reason = "..")]`   |
|  [05]   | Python     | Ruff `PGH003`, `PGH004`, `RUF100`, `respect-type-ignore-comments`  | `ty: ignore[<rule>]`, `noqa: <code>` |
|  [06]   | Swift      | SwiftLint `blanket_disable_command`, `superfluous_disable_command` | `swiftlint:disable:next <rule>`      |
|  [07]   | C++        | None                                                               | `NOLINT` comments                    |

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

## [03]-[AST_GREP]

`ast-grep` matches syntax trees with no scope, symbol, or type resolution, and owns what no rule API reaches:
- Statement control flow in Swift, Bash, and C++ (Objective-C++ and Metal included), and type aliases in Swift and C++
- SDK traps grouped by framework (Swift frameworks, Blender `bpy`)
- Metal shaders and headers they include, as clang-tidy parses no MSL (number tags, positional uniforms, fast function ranges)
- Python syntax rules, as PEP 723 scripts outside each uv member reach no typed program
- Bash quoting, and Bash embedded in YAML `run:` steps and JSON command strings, which `languageInjections` hand to Bash rules
- Duplicate JSON keys, and rule files of `ast-grep` itself
- Fourth nesting levels in C#, Java, and Python, a C# conditional with an empty arm (`[]`, `null`, `None`) opening none

C++ statements stay where no expression replaces them, and every other branch, loop, or wrapped form is a finding:
- `@available` tests, as Clang reads them in an `if` condition alone
- `switch` without `default` that returns a value from each case, as `-Wswitch-enum` reports an enumerator it lacks and a `?:` chain hides it
- Loop of one generic algorithm over a step its callers pass, worklists and retried system calls included
- Objective-C `.m` files, as C has no `std::optional`, ranges, or visitor

Allocator and lock callbacks select with `?:` and `||`, which allocate nothing. Conditions spelled as a range, a filter, or a discarded value are a refused `if`, and effects a condition decides are commands a function returns.

Checks reading types, symbols, or resolved names go to a rule API, as a syntax pattern misreads aliased imports, re-exports, and shadowed names:
- Languages with an extended rule API (TypeScript, CSS, C#, Rust, Python) take new rules there, and `ast-grep` keeps what that API misses
- Rules state one construct with a message naming the replacement, and shared matchers sit in `utilDirs` per language
- `hk` passes every changed file to `ast-grep` with SARIF output, so `sgconfig.yml` languages pick each rule's files and rule ids reach diagnostics
- `hk fix` writes rule fixes through `ast-grep scan --update-all`, so each `fix` holds in every file its rule reads, embedded Bash included
- `outlineRules` catalogs serve `ast-grep outline` reads apart from checks, over grammars `sgconfig.yml` registers as custom languages

## [04]-[LANGUAGES]

New rules go to the first owner of their language able to express them, and each row names the file holding them, a name without a folder sitting under `.config/` or at root:

| [INDEX] | [LANGUAGE] | [COMPILER]                 | [LINTER]                        | [CUSTOM_RULES]                    | [FORMATTER]          |
| :-----: | :--------- | :------------------------- | :------------------------------ | :-------------------------------- | :------------------- |
|  [01]   | TypeScript | `tsconfig.base.json`       | `oxlint.config.ts`              | Oxlint plugin product             | `.oxfmtrc.json`      |
|  [02]   | CSS        | None                       | `stylelint.config.ts`           | Stylelint plugin product          | `.oxfmtrc.json`      |
|  [03]   | C#         | `Directory.Build.props`    | `dotnet/.globalconfig`          | Roslyn analyzer product           | `.editorconfig`      |
|  [04]   | Rust       | `[workspace.lints.rust]`   | `[workspace.lints.clippy]`      | Dylint library product            | `rustfmt.toml`       |
|  [05]   | Python     | `[tool.ty]`, `[tool.mypy]` | `[tool.ruff.lint]`              | Refurb plugin product, `ast-grep` | `[tool.ruff]`        |
|  [06]   | Swift      | `swiftSettings`            | `swiftlint.yml`                 | `ast-grep`                        | `swift-format.json`  |
|  [07]   | C++        | `cmake/package.cmake`      | `.clang-tidy`                   | `CustomChecks`, `ast-grep`        | `.clang-format`      |
|  [08]   | Java       | `javac` step of `hk`       | `pmd.xml`                       | PMD `XPathRule`, `ast-grep`       | `google-java-format` |
|  [09]   | Shell      | None                       | `shellcheck`                    | `ast-grep`                        | `shfmt`              |
|  [10]   | PowerShell | None                       | `PSScriptAnalyzerSettings.psd1` | None                              | `Invoke-Formatter`   |

Settings with an owner outside their linter:
- `.editorconfig` states charset, line ending, and indentation for formatters and editors, and `editorconfig-checker` reports every file breaking it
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

Compiler:
- Conformance reports a tsconfig option equal to its compiler default
- `@effect/language-service` sets `"diagnostics": false` and serves editor inlays, as Effect defects belong to `effecttsgo` rows of oxlint
- `effecttsgo` rule options (`barrelImportPackages`, `keyPatterns`) sit in that plugin entry, which the editor and oxlint both read

Oxlint:
- Every category is on as an error, with `typeAware` and `denyWarnings` set
- `no-restricted-imports` names each package another dependency replaces, its message stating the replacement
- `no-restricted-properties` and `no-restricted-globals` own members banned by name, in place of a custom rule per member
- Third-party plugin rows derive from the plugin's rule list, minus rules needing parser services oxlint lacks
- Overrides match files by role (`**/*.test.ts`, `**/*.worker.ts`), and `*.es5.ts` overrides drop rules asking for current syntax
- Plugin rules receive syntax and scopes without types, so a defect needing types goes to `effecttsgo` or a type-aware native rule

Checks over more than one package:
- `.config/knip.config.ts` derives entry files from manifests, Nx targets, and Vite configurations, and `treatConfigHintsAsErrors` fails a stale row
- `publint` reads the archive from the Nx `pack` target and checks the rewritten `exports`, `imports` and entry files a consumer resolves
- Tests check rendered markup: `html-validate:recommended` over server output, `axe-core` over WCAG 2.2 AA tags in browser and end-to-end suites
- `@rasm/vite/checks` fails a build on bundler warnings, cycles entering one bundle, and `hidden` source maps

### [04.2]-[CSS]

Owners in order: Stylelint core row, plugin row, Stylelint plugin product rule, review.

`.config/stylelint.config.ts` composes `stylelint-config-standard`, Project Wallace correctness, and the plugin product's config over CSS files `git ls-files` lists:
- Each sheet reads its package’s other sheets and theme through `referenceFiles`. Excluding the current file preserves unsaved edits
- Packages use their own `theme.config.ts` when present and fall back to the web UI theme they depend on
- System colors, easing keywords, and color functions derive from the `css-tree` lexer that `@csstools/css-syntax-patches-for-csstree` extends
- `NODE_OPTIONS=--throw-deprecation` fails a run on a plugin calling a removed member

Stylesheet standards the rows enforce:
- Colors, easings, and lengths a theme names are tokens, and `oklch()` is the color function tokens take
- Logical properties replace physical ones in every writing direction
- Every rule sits in a cascade layer, ordered by blockless `@layer` statements in the sheet and its reference files
- Themes are one fact: one `color-scheme: light dark` at the web UI root tokens, every color token a `light-dark()` value
- Defects needing browser-compat data or the cascade across selectors stay in review, as rules over them report correct code

### [04.3]-[CSHARP]

Owners in order: compiler, SDK analyzer row, analyzer package row, `BannedSymbols` row, Roslyn analyzer product rule.

C# checkers:
- `.config/dotnet/.globalconfig` raises every analyzer diagnostic to error and turns on rules off by default, each `none` row naming its owner
- Analyzer product rules cover host packages no vendor covers (LanguageExt, Thinktecture, Mapperly, RhinoCommon, Grasshopper 2, Eto)
- Taraz ships `BannedSymbols.txt` and `BannedSymbols.Library.txt` with BannedApiAnalyzers as a package dependency
- Source builds reference BannedApiAnalyzers privately and import the same `BannedSymbols` files
- File-based apps sit outside every project, so `hk` steps `dotnet-file-apps` and `dotnet-file-app-style` build and style each one

### [04.4]-[RUST]

Owners in order: rustc lint, Clippy lint or `clippy.toml` key, Dylint lint, review.

`[workspace.lints]` of `Cargo.toml` sets every level to `warn`:
- `build.warnings = "deny"` in `.cargo/config.toml` fails the command on any finding once every unit finishes
- Crates with findings still write the rmeta dependents check against, where a `deny` level drops it and hides them under `--keep-going`
- Clippy groups `default`, `cargo`, `nursery`, and `pedantic` turn on whole, and restriction lints join by name
- `clippy.toml` restricted paths each carry a reason naming the replacement
- `rustfmt.toml` sets `error_on_line_overflow` and `error_on_unformatted`, so layout the formatter cannot fix fails
- `[workspace.metadata.dylint]` loads the Dylint library for every member, one module per lint under the concept it checks

### [04.5]-[PYTHON]

Owners in order: Ruff, ty, mypy, refurb plugin, `ast-grep`, review.

Python checkers divide by what each one resolves:
- Ruff selects every rule, preview included, and owns syntax, style, and members banned by name through `banned-api`
- `flake8-tidy-imports` names packages imported lazily alone (`require-lazy`) and modules imported eagerly alone (`ban-lazy`)
- `ty` owns types per uv root, every rule an error
- `mypy` owns what `ty` lacks (explicit `Any`, `Any` returned through a typed boundary, `exhaustive-match`), disabling every code `ty` owns
- `refurb` runs the refurb plugin product over a `mypy` build, so aliased imports and re-exports report and untyped receivers stay silent
- `[tool.refurb]` disables each check Ruff runs, and `[tool.ruff.lint]` ignores each form a refurb check reads through types
- `vulture` reports dead private names, as public names are API

### [04.6]-[SWIFT]

Owners in order: compiler, swift-format, SwiftLint, `ast-grep`, review.

Swift checkers:
- `swiftSettings` of `Package.swift` enable upcoming features and treat warnings and selected diagnostic groups as errors
- Rules of `.config/swift-format.json` replace the default set whole, so the file lists every enabled rule
- `hk` runs strict SwiftLint with SourceKit and strict swift-format. SwiftLint has no configured analyzer rules
- Nx builds Swift with the package or app settings. `Rasm-Package:analyze` checks Metal. C-family schemes also get `xcodebuild analyze`
- `no-untyped-throws` checks production source signatures before macro expansion
- `plutil` checks property lists and entitlements, and `xcprojformatter` formats Xcode project files

### [04.7]-[CPP]

Owners in order: compiler warnings of `.config/cmake/package.cmake`, clang-tidy check, `CustomChecks` matcher, `ast-grep`, review.

C, C++, Objective-C++, and Metal checkers:
- `.config/cmake/package.cmake` compiles members with `-Weverything`, each `-Wno-*` row a decision, and root `CMakeLists.txt` makes warnings errors
- `.clang-tidy` turns check groups on by glob and drops alias checks, which register the check they redirect to again and run its matchers twice
- `CustomChecks` matchers run under `--experimental-custom-checks` as `custom-*` checks, naming included, and hold each shape whose test reads a type
- `clang-analyzer-alpha.*` stays off but for checkers `.clang-tidy` names, which register under `--allow-enabling-analyzer-alpha-checkers` alone
- `hk` checks the clang-tidy configuration and standalone fixtures and templates
- `nx check` uses CMake lint presets, Swift package Clang flags, or the Darwin generator's compile database
- `ast-grep` keeps what a matcher cannot see (comments, macros, Metal) and shapes one syntax tree shows (alias, loop, generic arm beside named ones)
- Metal shaders take the compiler, its analyzer, and a search of AIR for recursion, which Nx `analyze` and `hk` step `metal` share
- `gersemi` formats CMake files, `cmake --list-presets` checks preset files, and `vcpkg format-manifest` formats `vcpkg.json`

### [04.8]-[CROSS_LANGUAGE]

Checkers reading every language own facts no one file shows:
- `jscpd` matches token runs across source, tests, and CSS, skipping comments and pinned benchmark inputs
- Outside tests, structural comparison preserves calls and operators while normalizing local names and literals
- `nx conformance:check` owns dependency direction, targets, test layout, and tsconfig and export maps over the project graph

### [04.9]-[DATA_AND_TEXT]

Remaining file kinds hold one checker each:

| [INDEX] | [KIND]          | [CHECKER]                               | [SETTINGS]                                   |
| :-----: | :-------------- | :-------------------------------------- | :------------------------------------------- |
|  [01]   | YAML            | `ryl`, `oxfmt`                          | `.config/ryl.toml` `[files]` names its files |
|  [02]   | TOML            | `tombi` with `--error-on-warnings`      | `[tool.tombi]`                               |
|  [03]   | JSON            | `oxfmt`, `ast-grep` duplicate keys      | `.oxfmtrc.json`                              |
|  [04]   | Markdown        | `prose` script, `ryl` over front matter | `.config/ryl.toml` `[files].markdown`        |
|  [05]   | Pkl             | `pkl-format`, `hk validate`             | None                                         |
|  [06]   | Workflows       | `jactionlint`                           | `.github/jactionlint.yaml`                   |
|  [07]   | Nix             | `nixfmt`                                | None                                         |
|  [08]   | Paths and modes | `hk` builtins, path name steps          | `.config/hk.pkl` `lint` profile              |

## [05]-[RUNNERS]

How `hk` and Nx select work

| [INDEX] | [FACT]    | [HK]                                             | [NX]                                                 |
| :-----: | :-------- | :----------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Unit      | Changed file                                     | Project target                                       |
|  [02]   | Selection | Step `glob` over files Git reports               | Declared inputs and project graph                    |
|  [03]   | Order     | Step `depends`                                   | Target `dependsOn`, builds of dependencies first     |
|  [04]   | Cache     | Local for steps with `cache = true`              | Local and remote, by input hash                      |
|  [05]   | Writes    | Fixes and formatting                             | Declared outputs                                     |
|  [06]   | Finds     | Defects visible in one file and its type program | Consumers a change breaks, unused code, bad packages |

Placement:
- Formatters and checkers reading one file are `hk` steps alone
- Checkers reading a built dependency, a package archive, or the project graph are Nx targets alone
- Linters reading types run in both: `hk` over changed files outside CI, Nx over every file of an affected project
- Step `tsc` asks `nx affected` for `build--tsc` and `check--tsc` on changed projects and their consumers. Nx includes their required dependencies

`hk` steps share one form:
- Each step sits under one CI profile, and steps under `local` (`oxlint`, `tsc`, `metal`) run outside profile `ci`, as Nx `check` owns them in CI
- `check` exits nonzero on any finding, and `fix` writes only files whose content changes
- Steps whose configuration decides results of unchanged files list it in `recheck_on`
- Hook `check` keeps a step's `depends` only on steps whose check writes files (`pmd` reads `javac` classes), and hook `fix` keeps every `depends`
- Tools skip paths their own configuration ignores when `hk` passes them
- Steps derive an `exclude` from a tool's configuration only where the tool fails a run whose every file it ignores (`oxfmt`)
- `cache = true` sits on steps whose result reads their files and `recheck_on` inputs alone, as `hk` keys a passed check on those contents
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

Products publish one rule set, every rule on as an error:
- One config derives a row for every rule from the plugin's own registry, with no preset, tier, or recommended flag
- Oxlint enables a plugin rule only through a row naming it, so the product exports that config, its plugin path absolute
- Roslyn descriptors are `Error` and enabled by default, and the package includes no `.globalconfig`, preset, or option
- Product configs hold host rows their rules supersede or depend on, and repository policy stays in the repository config
- Capability only grows: a rule merges where it shares another's algorithm and deletes with its replacing check named

### [06.2]-[DEFINITION]

Rules share one definition shape per product:
- Rule names derive from their module or descriptor, stated once
- Checks are pure: node and context in, findings out, and one place in the product reports them
- Message ids type-check against the messages record, and finding arguments are typed per message
- Options decode through a schema holding their defaults, patterns decoding into predicates once
- Decisions read nodes, symbols, and types, and source text reaches messages and fix text alone
- Names resolve to symbols once per compilation or file, and a per-node name comparison is a defect
- Roslyn ID ranges follow categories, a rule moving category takes a new ID, and compilation-end reports take their own descriptor
- Release tracking files list every shipped and unshipped ID

### [06.3]-[SHARED_LAYER]

Each product holds one shared layer its rules read:
- Node guards, call heads, static values, token equality, and precedence-aware wrapping sit in the layer once
- Package type catalogs resolve once per compilation through one generic cache
- Caches revalidate against the current node text, so a fix leaves no later rule on a stale parse
- Stylelint reference caches key on the `referenceRoots` array the host keeps stable
- Helpers with one caller fold into it, and a rule checking more than one form is one record of handlers per node type

### [06.4]-[DEPENDENCIES]

Products build on host APIs and specification parsers:
- Host APIs come first: oxlint `SourceCode` tokens and scopes, Stylelint's patched lexer, Roslyn `WellKnownTypeProvider` and `IOperation`
- CSS values parse through `@csstools` component values, and lists the specification states (math functions) come from their package
- Packages whose types fail to match the host tree (every call needing a cast) stay out, and the layer states the capability over host APIs
- Before a rule, the host's built-in rules and enabled plugins at the installed release are listed, and a rule stays only where none reports

### [06.5]-[FIXES]

Fixes keep meaning in every case they apply to:
- Rewrites keeping meaning in every reported case are fixes, and every other rewrite is a suggestion
- Fixes keep authored formatting and compose: a fix re-reads current text, and later fixes and rules see the result
- Suggestions stay within the consumer's stated language version, as Dylint reads each crate's `rust-version` before naming a nightly feature
- Findings with no fix hold none, in place of a fix returning nothing
- Roslyn fixes sit beside their analyzer in the code fix assembly, one row per descriptor, with batch FixAll

### [06.6]-[COST]

Rules run in editors file by file and in every check:
- Roslyn rules register on the narrowest kind, filter by syntax before any semantic model call, and allocate nothing per callback
- Roslyn caches are compilation-scoped, as a static cache outlives its compilation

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
- Candidates reporting a correct look-alike, or whose replacement changes semantics (LINQ `Max` throwing on empty input), stay out
- Rule cases are each rule's specification: defect forms written red before the rule, and the nearest correct look-alikes as accept cases
- Cases run through the host's tester (`RuleTester` of `oxlint/plugins-dev`, Roslyn verifiers, Stylelint's harness), fix cases asserting output
