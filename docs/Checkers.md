# [CHECKERS]

Which tool owns each defect, where it is configured, how `hk` and Nx run it, and how to write and publish a rule. Use [Quality](Quality.md) for answering a finding.

## [01]-[OWNERSHIP]

Checkers own every defect a tool separates from correct code in every case. Each defect has one owning tool, the first below able to express it, as each later owner reads more input or knows less of the language:

| [INDEX] | [DEFECT]                                          | [OWNER]                   | [FORM]                                                 |
| :-----: | :------------------------------------------------ | :------------------------ | :----------------------------------------------------- |
|  [01]   | Wrong type, unreachable or unsafe code            | Compiler                  | Option or lint level, or a type that refuses the value |
|  [02]   | Spacing, wrapping, import order                   | Formatter                 | Formatter option                                       |
|  [03]   | Defect a linter or its plugin names               | Linter                    | Configuration row                                      |
|  [04]   | Import, global, call, or macro with a peer        | Linter's restriction rule | Restricted name with a message stating its replacement |
|  [05]   | Defect a rule API can express                     | Host's custom rule        | Plugin rule, `CustomChecks` or `XPathRule` row         |
|  [06]   | Syntax shape no rule API reaches                  | `ast-grep`                | YAML rule over one construct                           |
|  [07]   | File mode, case conflict, or broken symlink       | `hk`                      | Builtin                                                |
|  [08]   | Unused or copied code across files                | Usage and clone checkers  | Entry points and thresholds                            |
|  [09]   | Manifest, graph, or task fact Nx accepts silently | Conformance rule          | Rule over the Nx project graph                         |

Ownership holds in every checker:
- Rows of every other checker reporting an owned defect are off, each naming the owner
- Every finding fails its run, through error severity or a tool switch failing on warnings, and a rule kept from failing is off
- Rule groups turn on whole as errors, so new upstream rules report at their first upgrade and each off row records a decision
- Configs set only what departs from a tool's default, and a map replacing defaults whole lists every row it keeps
- Off rows name their owner or false report in a comment on their line, and off rows of code-file configs (`*.config.ts`) fall under one reason below

Rows turn off for one reason each, in every language:

| [INDEX] | [REASON]                                         | [ROWS]                                                                |
| :-----: | :----------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Holds code to a number, with no defect behind it | `max-*`, Ruff `too-many-*`, Clippy `too_many_arguments`, `CA1502`     |
|  [02]   | Another tool owns the defect                     | `no-undef` (tsc), Ruff `undefined-name` (ty), `*-no-vendor-prefix`    |
|  [03]   | Refuses expression forms code is written in      | `no-ternary`, `unicorn/no-array-reduce`, Clippy `option_if_let_else`  |
|  [04]   | Moves code away from its one caller              | `unicorn/consistent-function-scoping`, Ruff `f-string-in-exception`   |
|  [05]   | Demands a declaration or comment no reader uses  | Clippy `missing_errors_doc`, `explicit-function-return-type`          |
|  [06]   | Asks for a form another owner refuses            | Clippy `type_complexity` (Dylint `TYPE_ALIAS`), `redundant_pub_crate` |
|  [07]   | Replaces native members with longer equals       | `effecttsgo/prefer-effect-array`, `effecttsgo/prefer-effect-string`   |
|  [08]   | Reports correct code                             | `typescript/unbound-method`, `selector-class-pattern`, `CA2213`       |

## [02]-[PRECISION]

Rules meet each condition before they turn on, whether custom or native:
1. Reports hold a defect in every case
2. Shortest edit silencing a report improves code, and a name it adds buys a stronger language feature
3. No second checker reports the same lines, and no rule asks for the opposite form
4. Messages state the replacement, beyond naming the violation
5. Rules name no project, path, or package of one repository, which arrive through configuration

False positives change the rule, and code stays as written:
- One report on correct code narrows the rule to the cases that are defects, or deletes it when nothing separates them
- Vendors reporting one defect keep the superset rule on and turn the other's row off naming it
- Vendor rules a plugin rule owns whole take a `none` row naming that owner, and a `DiagnosticSuppressor` serves sites of a vendor rule that stays on

Rules failing a condition, each found by asking what an author does to silence it:

| [INDEX] | [RULE]                                                | [SILENCED_BY]                     | [REBUILD]                             |
| :-----: | :---------------------------------------------------- | :-------------------------------- | :------------------------------------ |
|  [01]   | Limit on depth, parameters, or a complexity score     | Moving a step behind a new name   | Report redundant forwarding           |
|  [02]   | Ban on a construct with a wrapper form (`if`, `null`) | Same decision inside a combinator | Rule naming wrapped form as defect    |
|  [03]   | Ban whose shortest escape is a sibling form           | `switch` replacing a refused `if` | Rule covering every sibling form      |
|  [04]   | Pattern over names another scope can define           | Renamed binding                   | Rule reading scopes and import source |
|  [05]   | Rule hardcoded to one site                            | Renaming the site                 | Rule over the defective construct     |
|  [06]   | Copy of a native rule                                 | Native rule's fix                 | Native row                            |
|  [07]   | Rule requiring a declaration, annotation, or comment  | Text no reader needs              | Type failing without the fact         |
|  [08]   | Rule below error severity, or with suppressions       | Nothing, its report stays         | Error, or row off with its reason     |
|  [09]   | Rule whose fix adds names                             | Names no reader needs             | Fix adding none, or no fix            |
|  [10]   | Rule claiming a cost no one measured                  | Longer form that takes more time  | Both forms timed, the claim dropped   |

## [03]-[LANGUAGES]

New rules go to the first owner of their language able to express them. Bracketed tables sit in the root manifest of their language, and plugins in `products/developer/<host>/taraz`:

| [INDEX] | [LANGUAGE] | [COMPILER]                     | [LINTER]                       | [CUSTOM_RULES]             | [FORMATTER]           |
| :-----: | :--------- | :----------------------------- | :----------------------------- | :------------------------- | :-------------------- |
|  [01]   | TypeScript | `.config/typescript/base.json` | `oxlint.config.ts`             | Oxlint plugin              | `.oxfmtrc.json`       |
|  [02]   | CSS        | None                           | `.config/stylelint.config.ts`  | Stylelint plugin           | `.config/dprint.json` |
|  [03]   | C#         | `Directory.Build.props`        | `.config/dotnet/.globalconfig` | Roslyn analyzer            | `.editorconfig`       |
|  [04]   | Rust       | `[workspace.lints.rust]`       | `[workspace.lints.clippy]`     | Dylint library             | `.rustfmt.toml`       |
|  [05]   | Python     | `[tool.ty]`, `[tool.mypy]`     | `[tool.ruff.lint]`             | Refurb plugin              | `[tool.ruff]`         |
|  [06]   | Swift      | `swiftSettings`                | `.config/swiftlint.yml`        | `ast-grep`                 | `.swift-format`       |
|  [07]   | C++        | `.config/cmake/package.cmake`  | `.clang-tidy`                  | `CustomChecks`, `ast-grep` | `.clang-format`       |
|  [08]   | Java       | `java` step of `hk`            | `.config/pmd.xml`              | PMD `XPathRule`            | `google-java-format`  |
|  [09]   | Shell      | None                           | `shellcheck`                   | `ast-grep`                 | `shfmt`               |
|  [10]   | Metal      | `.config/metal.cfg`            | Metal static analyzer          | `ast-grep`                 | `.clang-format`       |

Settings with an owner outside their linter:
- `.editorconfig` states charset, line ending, and indentation for editors and the formatters that read it
- Lint levels sit in the manifest table their tool reads, and settings a tool reads from its own file alone sit in `.config/` (`clippy.toml`)
- [Casing](Naming.md#04-casing) belongs to `IDE1006`, `custom-type-name`, `readability-identifier-naming`, swift-format, Ruff, rustc, Oxlint and PMD
- Members banned by name go to restriction rows: `no-restricted-imports`, Ruff `banned-api`, Clippy `disallowed-*`, `BannedSymbols` files

### [03.1]-[TYPESCRIPT]

Keep `oxlint.config.ts` at the root, as Oxlint resolves its globs from the folder of its configuration. Nx, hk and VS Code read the same file. The TypeScript and Oxc extensions run on the SSH host when editing remotely.

Owners in order: `.config/typescript/base.json` option, oxlint native row, `effecttsgo` row, restriction row, Oxlint plugin rule, review.

Each checker reads one kind of input and owns defects visible in it:

| [INDEX] | [CHECKER]                   | [READS]                            | [OWNS]                                                    |
| :-----: | :-------------------------- | :--------------------------------- | :-------------------------------------------------------- |
|  [01]   | `tsc`                       | One project under each runtime     | Types, emit, unresolved names                             |
|  [02]   | `oxlint`                    | One file, its types through `tsrs` | Language, import, promise, test, and `effecttsgo` defects |
|  [03]   | Oxlint plugin               | One file, its scopes               | Aliasing, indirection, module shape, Effect composition   |
|  [04]   | `oxfmt`                     | One file                           | Layout and import order                                   |
|  [05]   | `html-validate`, `axe-core` | Rendered markup                    | Conformance and accessibility                             |
|  [06]   | `knip`                      | Every workspace package            | Unused files, exports, and dependencies, import cycles    |
|  [07]   | `publint`                   | Packed archive                     | `exports`, `imports`, and entry files a consumer resolves |

- Effect defects belong to `effecttsgo` rows of oxlint, which read options from the `@effect/language-service` entry of `.config/typescript/base.json`
- Diagnostics of that entry stay off, and editors take inlays from it
- Third-party plugin rows derive from each plugin's rule list, minus rules needing parser services oxlint lacks
- Plugin rules receive syntax and scopes without types, so a defect needing types goes to `effecttsgo` or a type-aware native rule

### [03.2]-[CSS]

Owners in order: Stylelint core row, plugin row, custom plugin rule, review. Defects needing browser-compat data or the cascade across selectors stay in review, as rules over them report correct code.

### [03.3]-[CSHARP]

Owners in order: compiler, SDK analyzer row, analyzer package row, `BannedSymbols` row, custom analyzer rule:
- Custom analyzer rules cover host packages no vendor covers (LanguageExt, Thinktecture, Mapperly, RhinoCommon, Grasshopper 2, Eto)
- `BannedSymbols.txt` bans members everywhere, `BannedSymbols.Library.txt` in libraries alone, and `BannedSymbols.Rhino.txt` in Rhino hosts
- Banned rows hold members whose every call is a defect, `CS0618` owns `[Obsolete]` members, and `CA2000` owns undisposed results
- Taraz rules read `MemberRoles*.txt`, whose `<documentation id>;<role>` rows state what a signature cannot (`FilledOutput`, an `out` always set)
- Roslyn uses `.editorconfig` for formatting in the editor, compiler diagnostics, and `dotnet format whitespace`
- Name owners are `IDE0001` and `IDE0002` (qualifiers, `global::`, inferred type arguments), `IDE0005` (`using` lines), and `TNET0107` (aliases)
- `TNET0101` and `TNET0102` report a one-reader member where it can be folded into its caller

### [03.4]-[RUST]

Owners in order: rustc lint, Clippy lint or `clippy.toml` key, Dylint lint, review. Levels sit at `warn` and `build.warnings = "deny"` fails each command on any finding, as a crate with findings still writes the `rmeta` its dependents check against. Dylint's `NESTED_LOGIC` counts nested closures, branches, match arms and loops, and `SINGLE_READER` targets a private expression its only caller can absorb. Keep a named algorithm, resource scope or recovery decision even with one caller.

### [03.5]-[PYTHON]

Owners in order: `ty`, `mypy`, Ruff, refurb plugin, review. Checkers divide by what each one resolves:
- `ty` owns types and exhaustive matches per uv root, and `mypy` owns what `ty` lacks (explicit `Any`, `Any` returned through a typed boundary)
- Ruff owns syntax, style, and members banned by name, and `flake8-tidy-imports` owns lazy, eager, and relative imports
- `refurb` checks a `mypy` build for aliases, re-exports, existence tests, and `bpy` traps, skipping untyped receivers
- Ruff `D` and `DOC` stay on, as `help()` and `__doc__` read docstrings at run time
- `vulture` reports dead private names, as public names are API

### [03.6]-[SWIFT]

Owners in order: compiler, swift-format, SwiftLint, `ast-grep`, review:
- Compiler errors own blocking waits in async code (`noasync`), deprecated SDK members, and throwing tasks nothing reads
- `swift-format` owns trailing commas through `multilineTrailingCommaBehavior`
- `swift-format` prints a file default without its space (`defaultnonisolated`), so isolation sits on each type
- `hk` runs `swiftlint lint` on changed files, and Nx `check` runs analyzer rules through `swiftlint analyze` over the build's compiler invocations

### [03.7]-[CPP]

Owners in order: compiler warnings of `.config/cmake/package.cmake`, clang-tidy check, `CustomChecks` matcher, `ast-grep`, review:
- `CustomChecks` matchers run as `custom-*` checks, naming included, and hold each shape whose test reads a type
- `google-objc-*` naming checks stay off, as they flag C++ and exported C functions inside Objective-C++ files
- `ast-grep` keeps what a matcher cannot see (macros, Metal) and shapes one syntax tree shows (alias, loop, generic arm beside named ones)
- After each successful shader compile, `nx check` runs static analysis and AIR inspection
- AIR reports recursion, estimated instruction counts over budget, and out-of-line calls passing over 128 bytes by value, a limit this project sets
- Measure execution time on the device, as AIR only estimates it
- `nx run-many -t check--metal -- <path>` selects shaders below the path and shaders including a file there
- Naming a header runs it in each distinct context that reads it
- Ninja's compilation database supplies compiler arguments per build of each CMake shader. Swift shader groups use their package contexts
- Use [C++](Cpp.md) for member checks and the workspace clangd task

### [03.8]-[CROSS_LANGUAGE]

Checkers reading every language own facts no one file shows:
- `jscpd` compares syntax trees of functions outside test files, with local names and literals normalized
- `minTokens` in `.config/jscpd.json` stays above any function, as `jscpd` files a verbatim copy past it as `exact`, a kind `ast` leaves out
- `nx conformance:check` reports dependency, target, and package export defects from the project graph
- Ruff, rustc, and Clippy keep the invisible code points they report in their own language (zero width space, bidirectional controls)

### [03.9]-[DATA_AND_TEXT]

File tools share responsibility for structured data and text.

| [INDEX] | [KIND]    | [CHECKER]                          | [SETTINGS]                     |
| :-----: | :-------- | :--------------------------------- | :----------------------------- |
|  [01]   | TOML      | `tombi` with `--error-on-warnings` | `[tool.tombi]`                 |
|  [02]   | JSON      | `oxfmt`, `ast-grep` duplicate keys | `.oxfmtrc.json`                |
|  [03]   | HTML      | `dprint` markup plugin             | `.config/dprint.json` `markup` |
|  [04]   | Markdown  | `writing:prose` on edited files    | Prose skill                    |
|  [05]   | Pkl       | `pkl-format`                       | None                           |
|  [06]   | Workflows | `arbitre`                          | `.github/arbitre.yaml`         |
|  [07]   | Nix       | `nixfmt`                           | None                           |
|  [08]   | Plists    | `plutil`, entitlements included    | None                           |
|  [09]   | Xcode     | `xcprojformatter`                  | None                           |

Clangd reads its own configuration. The editor uses `.config/clangd.schema.json` to accept compilation database directories and the keywords `None` and `Ancestors`. Arbitre reads GitHub workflows, actions and Dependabot settings.

## [04]-[AST_GREP]

`ast-grep` matches syntax trees with no scope, symbol, or type resolution, and owns syntax shapes no rule API reaches:
- Statement control flow in Swift, Bash, and C++ (Objective-C++ and Metal included), and type aliases in Swift and C++
- Swift shapes SwiftLint has no rule for: copying initializers, a `switch` asking twice, a test copied over values, comparisons bound before `#expect`
- Loops that cancellation leaves running and test waits without an end, as far as one file shows them
- SDK traps of Swift frameworks, grouped by framework
- Metal shaders and the headers they include, type names among them, as `clang-tidy` parses no MSL
- Bash that ShellCheck never reads, in JSON command strings `languageInjections` hand to Bash rules
- Duplicate JSON keys, and rule files of `ast-grep` itself

Checks that need types, symbols, or resolved names use a rule API. Syntax patterns cannot resolve aliased imports, re-exports, or shadowed names.
- Languages with a rule API (TypeScript, CSS, C#, Rust, Python, Java) take new rules there, and `ast-grep` keeps what that API misses
- Shared matchers sit in `utilDirs` per language, and `nx test @rasm/test-ast-grep` runs the cases of each rule under `testConfigs`
- `hk` sends only `sgconfig.yml` and the ast-grep catalogs, rules and utilities to the YAML rules. Arbitre handles workflows and shell blocks
- Name a rule `no-<shape>`, with a `-<language>` suffix only when more than one language checks the shape (`no-type-alias-swift`)
- `hk check` writes rule fixes through `ast-grep scan --update-all`, so each `fix` holds in every file its rule reads, embedded Bash included
- `outlineRules` extend the bundled extractors for navigation. The compiler and language server resolve symbols and references

## [05]-[RUNNERS]

`hk` checks the files Git reports changed, and Nx runs project targets over declared inputs and the project graph:
- Checkers reading a type program, a built dependency, a package archive, or the project graph are Nx `check` targets inside projects
- Oxlint and Stylelint repair selected files. `nx check` covers project inputs, compiler diagnostics and the declarations that packages publish
- SwiftLint disables linting while correcting. Its read-only step runs after SwiftLint corrections and Swift formatting

Steps of `.config/hk.pkl` share one form:
- Amend `hk:/Config.pkl` and import `hk:/Builtins.pkl`, which the installed `hk` serves
- Evaluate the file with `pkl --external-module-reader hk='hk read'`
- Leave `cache` off for a check that reads configuration, definitions, an environment or the Git index, as tools keep their own caches
- Omit `cache_inputs`, which replaces the selected files in the key and hashes every match in the repository for each selection
- Run `hk check --all` after a checker's configuration changes
- Declare `effect = "write"` for a check that writes a cache or folder, as `--sandbox` blocks writes of a `read` check
- `java` compiles into a temporary folder it removes, and `pmd` reads types from those classes once the sources compile
- `java` fails on any compiler output in place of `-Werror`, which stops class files after one warning and leaves `pmd` rules without types
- `uv-lock-scripts` syncs each selected script once with `--locked` before `mypy` and `refurb`. `ty` reads the frozen lock
- `depends` orders fixers alone, as a check-only step waits for each fixer of its files without it
- Group steps by the packages they use in `web` and `python`. Ogden sends only the groups missing their tools to a sandbox in one command
- Macs, sandbox workers and calls with `NAVGAN=1` run the selected steps locally. Use `dev-setup` before a Mac checkout's first run
- Before Oxlint, hk sends the selected paths to [Nx](Nx.md#05-code_generation) with `nx affected -t typegen --stdin`
- State a test under `condition`, which waits for a selected file, as `step_condition` starts its process in every run
- Name in `types` or a Git list what a stock step looks at (`symlink`, `git.staged_files`), as it otherwise starts for every file
- Formatters depend on each step whose fix writes their files (`ruff-format` on `ruff`), so `hk check` formats last
- Tools skip paths their own configuration ignores, and a step derives an `exclude` only where a tool fails a run whose files it all ignores
- Tools print one line per finding (`gcc`, `short`), as `hk` passes their output on to whoever reads it, a SARIF document included
- `ast-grep` takes no `--format` beside `--update-all`, which then writes no fix and exits 0
- Shell steps holding a pipe set `shell = "bash -o errexit -o pipefail -c"`, as a missing program before a pipe otherwise passes

VS Code uses the workspace TypeScript SDK and Oxlint, Roslyn with `.editorconfig`, clangd with CMake compile databases, and metal-analyzer with `.config/metal.cfg`. Use Problems to inspect diagnostics from open files and the Nx project targets for workspace coverage.

## [06]-[PLUGINS]

Each plugin extends one host and meets the bar of any published plugin:
- Plugins sit under `products/developer/<host>/<plugin>`, with room for more than one in a host folder
- Registry IDs, rule namespaces, and diagnostic prefixes derive from one family name
- Rule pages sit at `rules/<Category>/<ID>.md` for Roslyn, `rules/<category>/<rule>.md` for Oxlint, and `rules/<rule>.md` for Dylint and Stylelint
- Documentation URLs open each rule page at its release tag. Refurb serves rule docstrings through `refurb --explain`
- Plugins hold no README or CHANGELOG. Release notes go to GitHub releases
- Releases publish to the registry their host resolves, and repository configs consume each by a root catalog version, as any third-party plugin
- Rule changes reach repository code through a published release alone, and the change raising a pin deletes each row the release supersedes
- Unpublished plugins load from source until their [first release](#069-first_release)

### [06.1]-[RULE_SET]

Each plugin publishes one rule set, every rule on at the level failing its host's run:
- One config derives a row for every rule from the plugin's own registry, with no preset, tier, or recommended flag
- Oxlint enables a plugin rule only through a row naming it, so the plugin exports that config, its plugin path absolute
- Roslyn descriptors are `Error` and enabled by default, and the package includes no `.globalconfig`, preset, or option
- Dylint lints declare `Warn`, which the consuming workspace's Cargo `build.warnings = "deny"` fails
- Plugin configs hold host rows their rules supersede or depend on, and repository policy stays in the repository config
- Capability only grows: a rule merges where it shares another's algorithm and deletes with its replacing check named

### [06.2]-[RULE_IDS]

Rule identifiers name the defect shape their checker reports, in the form each host takes:
- Oxlint rules take `taraz/<kebab-case>` from their row in a module's rule table (`taraz/error-class-name`)
- Stylelint rules take `taraz/<kebab-case>` from their `defineRule` call (`taraz/no-nested-calc`)
- Roslyn descriptors take an ID in their category's range, `TNET<NNNN>` for C# and `TRH<NNNN>` for Rhino, which names their page (`TNET0501.md`)
- Dylint lints take the `UPPER_SNAKE_CASE` constant their module declares, reported in `snake_case` (`nested_logic`)
- Refurb checks take a `TRZ<NNN>` code and a `kebab-case` name from their module (`module-cells`)

### [06.3]-[DEFINITION]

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

### [06.4]-[SHARED_LAYER]

Each plugin holds one shared layer its rules read:
- Node guards, call heads, static values, token equality, and precedence-aware wrapping sit in the layer once
- Package type catalogs resolve once per compilation through one generic cache
- Caches revalidate against the current node text, so a fix leaves no later rule on a stale parse
- Stylelint reference caches key on the `referenceRoots` array the host keeps stable
- Inline redundant forwarding. Group handlers by node type when a rule covers more than one form

### [06.5]-[DEPENDENCIES]

Plugins build on host APIs and specification parsers:
- Host APIs come first: oxlint `SourceCode` tokens and scopes, Stylelint's patched lexer, Roslyn `IOperation` and `DocumentationCommentId`
- CSS values parse through `@csstools` component values, and lists the specification states (math functions) come from their package
- Packages whose types fail to match the host tree (every call needing a cast) stay out, and the layer states the capability over host APIs
- Before a rule, the host's built-in rules and enabled plugins at the installed release are listed, and a rule stays only where none reports

### [06.6]-[FIXES]

Fixes keep meaning in every case they apply to:
- Rewrites keeping meaning in every reported case are fixes, and every other rewrite is a suggestion
- Fix budgets keep names, imports, casts, parentheses, and type arguments at or below replaced code, and a finding past one reports with no fix
- Fixes keep authored formatting and compose: a fix re-reads current text, and later fixes and rules see the result
- Suggestions stay within the consumer's stated language version, as Dylint reads each crate's `rust-version` before naming a nightly feature
- Findings with no fix hold none, in place of a fix returning nothing
- Roslyn analyzers write fix text within its budget and store it in the diagnostic, and code fixes apply stored text with batch FixAll

### [06.7]-[COST]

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

### [06.8]-[EVIDENCE]

New rules enter from evidence and leave nothing correct reported:
- Candidates come from defects the repository's history fixed by hand, which no enabled check reports
- Host traps come from what the installed reference documentation of each SDK marks wrong
- Rules state the false belief behind a defect (ambient document, thread affinity, unset value) and report every member holding it
- Members a belief covers derive from SDK metadata or one data row each, never from a consumer's own types, call sites, or one member
- Candidates reporting a correct look-alike, or whose replacement changes semantics (LINQ `Max` throwing on empty input), stay out
- Rule cases are each rule's specification: defect forms written red before the rule, and the nearest correct look-alikes as accept cases
- Cases run through the host's tester (`RuleTester` of `oxlint/plugins-dev`, Roslyn verifiers, Stylelint's harness), fix cases asserting output
- Oxlint cases also run through the installed `oxlint`, which resolves known globals before a plugin reads the scopes, as `RuleTester` does not

### [06.9]-[FIRST_RELEASE]

Publish the first release under `<project>@<version>` and replace every source reference with that version in one change. Tests and benchmarks keep building source.

Pin `oxlint-plugin-taraz` and `stylelint-taraz` in the `pnpm-workspace.yaml` catalog. Replace `workspace:*` with `catalog:` in the root `package.json`.

Pin NuGet versions in `Directory.Packages.props`. Keep the analyzer suite and Roslyn components outside the package references.
- `Taraz.CSharp` uses a `GlobalPackageReference` for general rules, code fixes and banned APIs. Remove their references and the targets import
- `Taraz.Rhino` uses a private `PackageReference` under its reference's conditions, in place of that project reference and the targets import
- `Rasm.Rhino.Rui` replaces the writer reference and targets import in `products/apps/rhino/Directory.Build.targets` with a private `PackageReference`

Set `libraries = [{ git = "https://github.com/bsamiee/Rasm", tag = "taraz@<version>", pattern = "products/developer/dylint/taraz" }]` in `Cargo.toml` under `[workspace.metadata.dylint]`.

Build and test `refurb-taraz` in a separate uv workspace before consumers pin the PyPI release in their `dev` groups.
