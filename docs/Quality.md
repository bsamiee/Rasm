# [QUALITY]

Checker choice per defect, routing of a wanted standard to its tool, files each language's checkers read, and division of work between `hk` and Nx.

- Use `docs/architecture/<language>.md` for categories and package boundaries of each language
- Use `docs/Nx.md` for target hashing and selection

## [01]-[CHOICE]

Checks belong to the first owner below able to express them, as each later owner reads more input or knows less about the language:

| [INDEX] | [DEFECT]                                   | [OWNER]                   | [FORM]                                                 |
| :-----: | :----------------------------------------- | :------------------------ | :----------------------------------------------------- |
|  [01]   | Wrong type, unreachable or unsafe code     | Compiler                  | Option or lint level, or a type that refuses the value |
|  [02]   | Spacing, wrapping, import order            | Formatter                 | Formatter option, never a lint rule                    |
|  [03]   | Defect a linter or its plugin names        | Linter                    | Configuration row                                      |
|  [04]   | Import, global, call, or macro with a peer | Linter's restriction rule | Restricted name with a message stating its replacement |
|  [05]   | Defect needing scopes or types of one file | Linter's rule API         | Custom rule beside rules it extends                    |
|  [06]   | Syntax shape in a language without one     | `ast-grep`                | YAML rule over one construct                           |
|  [07]   | File or folder name                        | `hk`                      | Step with a glob matching refused paths alone          |
|  [08]   | Unused or duplicated code across files     | Usage and clone checkers  | Entry points and thresholds                            |
|  [09]   | Manifest, project graph, or task fact      | Conformance rule          | Rule over the Nx project graph                         |

One defect has one owner, and rows of every other checker reporting it are off.

## [02]-[ROUTING]

Wanted standards become checks in the tool owning their construct, each language trying its owners in order and stopping at the first that expresses the check:

| [INDEX] | [LANGUAGE] | [OWNERS]                                                                                                          |
| :-----: | :--------- | :---------------------------------------------------------------------------------------------------------------- |
|  [01]   | TypeScript | `tsconfig.base.json` option, Oxlint native row, `effecttsgo` rule, `@rasm/oxlint` rule                            |
|  [02]   | CSS        | Stylelint native or plugin row, `@rasm/stylelint` rule                                                            |
|  [03]   | C#         | SDK analyzer, package (Meziantou, Roslynator, VS Threading, ErrorProne.NET, BannedApiAnalyzers), `Rasm.Analyzers` |
|  [04]   | Rust       | rustc lint, Clippy lint or `clippy.toml` key, `rasm-lints` Dylint lint                                            |
|  [05]   | Python     | Ruff, ty, `rasm-refurb` for checks resolving names, `ast-grep` for syntax checks reaching PEP 723 scripts         |
|  [06]   | Swift      | swift-format rule, SwiftLint rule, `ast-grep`                                                                     |
|  [07]   | C++        | clang-tidy check, `CustomChecks` matcher in `.clang-tidy`                                                         |
|  [08]   | Java       | PMD rule, PMD `XPathRule` in `.config/pmd.xml`                                                                    |
|  [09]   | Other      | Native linter, `ast-grep` where no native owner exists                                                            |

Routing holds for every new check:
- `ast-grep` rules never stand in for a compiler option, linter setting, analyzer, Dylint lint, Oxlint rule, or refurb check
- Members banned by name go to restriction rows: `no-restricted-imports`, Ruff `banned-api`, Clippy `disallowed-*`, and `BannedSymbols` files
- Checks reading types, symbols, or resolved names go to the rule API of their language's checker, as `ast-grep` reads syntax alone

## [03]-[LANGUAGES]

Owners per language:

| [INDEX] | [LANGUAGE] | [COMPILER]               | [LINTER]                                | [CUSTOM_RULES]          | [FORMATTER]                 |
| :-----: | :--------- | :----------------------- | :-------------------------------------- | :---------------------- | :-------------------------- |
|  [01]   | TypeScript | `tsconfig.base.json`     | `.config/oxlint.config.ts`              | `@rasm/oxlint`          | `.oxfmtrc.json`             |
|  [02]   | CSS        | None                     | `.config/stylelint.config.ts`           | `@rasm/stylelint`       | `.oxfmtrc.json`             |
|  [03]   | Python     | `[tool.ty]`              | `[tool.ruff.lint]`                      | `rasm-refurb`, ast-grep | `[tool.ruff]`               |
|  [04]   | Rust       | `[workspace.lints.rust]` | `[workspace.lints.clippy]`              | `rasm-lints`            | `.config/rustfmt.toml`      |
|  [05]   | C#         | `Directory.Build.props`  | `.config/dotnet/.globalconfig`          | `Rasm.Analyzers`        | `.editorconfig`             |
|  [06]   | Swift      | `swiftSettings`          | `.config/swiftlint.yml`                 | ast-grep                | `.config/swift-format.json` |
|  [07]   | C++        | `CMakePresets.json`      | `.clang-tidy`                           | `CustomChecks` matchers | `.clang-format`             |
|  [08]   | Java       | `javac` arguments        | `.config/pmd.xml`                       | PMD `XPathRule`         | `google-java-format`        |
|  [09]   | Shell      | None                     | `shellcheck`                            | ast-grep                | `.editorconfig`             |
|  [10]   | PowerShell | None                     | `.config/PSScriptAnalyzerSettings.psd1` | None                    | `Invoke-Formatter`          |
|  [11]   | YAML, TOML | None                     | `.config/ryl.toml`, `tombi`             | ast-grep for YAML       | `oxfmt`, `tombi`            |

Settings with an owner outside their linter:
- `.editorconfig` states charset, line ending, and indentation once, and `oxfmt`, `shfmt`, `dotnet format`, and editors read them
- Package manifests hold lint tables where their tool reads one (`Cargo.toml`, `pyproject.toml`), and a separate file holds lists a table cannot
- Rule groups are on as errors, and each row turning one rule off sits beside the group it leaves with its reason
- Maps replacing a tool's defaults whole keep every row they need: swift-format `rules` and ryl `[files]` restate default entries on purpose

### [03.1]-[TYPESCRIPT]

Each checker reads one kind of input and owns defects visible in it:

| [INDEX] | [CHECKER]                    | [READS]                             | [OWNS]                                                    |
| :-----: | :--------------------------- | :---------------------------------- | :-------------------------------------------------------- |
|  [01]   | `tsc` (`@typescript/native`) | Program of one tsconfig             | Types, emit, unresolved names                             |
|  [02]   | `oxlint`                     | One file, its types through `tsrs`  | Language, import, promise, test, and `effecttsgo` defects |
|  [03]   | `@rasm/oxlint`               | One file, its scopes                | Aliasing, indirection, module shape, Effect composition   |
|  [04]   | `oxfmt`                      | One file                            | Layout and import order                                   |
|  [05]   | `stylelint`                  | One stylesheet, its reference files | Tokens, layers, logical properties, color schemes         |
|  [06]   | `html-validate`, `axe-core`  | Rendered markup                     | Conformance and accessibility                             |
|  [07]   | `knip`                       | Every workspace package             | Unused files, exports, and dependencies, import cycles    |
|  [08]   | `jscpd`                      | Every source file                   | Copied code                                               |
|  [09]   | `publint`                    | Packed archive                      | `exports`, `imports`, and entry files a consumer resolves |
|  [10]   | `nx conformance:check`       | Project graph, manifests, configs   | Dependency direction, targets, tsconfig and export maps   |

`.config/oxlint.config.ts` turns every category on as an error and extends `@rasm/oxlint/plugin.config`, which turns every `@rasm/oxlint` rule on, so new rules report at each upgrade and each `off` row states a decision:

| [INDEX] | [ROWS_OFF]                                                          | [REASON]                                                          |
| :-----: | :------------------------------------------------------------------ | :---------------------------------------------------------------- |
|  [01]   | Size and branch limits (`max-lines`, `max-depth`, `complexity`)     | One-caller functions satisfy them                                 |
|  [02]   | `no-undef`, `no-redeclare`, `typescript/consistent-return`          | Compiler reports them from types                                  |
|  [03]   | `prefer-promise-reject-errors`                                      | `typescript/prefer-promise-reject-errors` reads the rejected type |
|  [04]   | `max-params`, `max-nested-callbacks`                                | `@rasm/oxlint` forms name the caller rebuild or options record    |
|  [05]   | `unicorn/consistent-function-scoping`                               | Moves a function away from its one caller                         |
|  [06]   | `no-ternary`, `no-undefined`, `oxc/no-optional-chaining`            | Refuse expression forms code is written in                        |
|  [07]   | `unicorn/no-array-reduce`, `unicorn/no-array-callback-reference`    | Refuse functional forms                                           |
|  [08]   | `typescript/unbound-method`, `typescript/no-unsafe-enum-assignment` | Report correct code                                               |
|  [09]   | `effecttsgo/prefer-effect-array`, `effecttsgo/prefer-effect-string` | Replace native members with longer equals                         |

Rows needing a fact their file does not state:
- `tsconfig.base.json` sets `"diagnostics": false` on `@effect/language-service`, so Effect defects come from `oxlint` alone
- `effecttsgo` rules join through the category rows, and its other `off` rows flag correct code (`schema-sync` forces `runSync` wrappers)
- `respectEslintDisableDirectives: false` ignores `eslint-disable` comments, and `no-warning-comments` reports them, `oxlint-disable`, and `@ts-`
- `no-restricted-imports` names each package another dependency replaces, its message stating the replacement
- `no-restricted-properties` and `no-restricted-globals` own members banned by name, in place of a custom rule per member
- `@adobe/premierepro` rows derive from the plugin's rule list, minus rules needing parser services oxlint lacks
- `*.es5.ts` files run in hosts without current syntax, so overrides turn off rules asking for it
- Overrides match files by role (`**/*.test.ts`, `**/*.worker.ts`, `**/version-actions.ts`), never by project

### [03.2]-[OXLINT_RULES]

`products/developer/oxlint/` publishes rules and two presets, one rule per module under the concept it checks:

| [INDEX] | [CONCEPT]      | [DEFECTS]                                                                                           |
| :-----: | :------------- | :-------------------------------------------------------------------------------------------------- |
|  [01]   | `bindings`     | Second name for one value, array destructured to bind its elements, declaration with one reader     |
|  [02]   | `collections`  | Dedupe by search, sort for one end, joined keys, mapped then filtered options, ranges by last index |
|  [03]   | `control-flow` | Mutable bindings, loops, statement branches, called function literals, lifted plain values          |
|  [04]   | `effects`      | Nested or early runs, promises in effects, ignored exit codes, joined paths, untraced last steps    |
|  [05]   | `functions`    | Positional parameters and callback levels past three                                                |
|  [06]   | `modules`      | Second export, members forwarding a binding, re-exports                                             |
|  [07]   | `schemas`      | Schemas built per call, types spelled apart from schemas, catch-all members, error class names      |
|  [08]   | `types`        | Predicates and row types stating facts nothing checks                                               |
|  [09]   | `web`          | Listeners nothing removes, browser reads and runs in UI callbacks, workers from source text         |

Plugin facts:
- `configs/recommended.config.ts` and `configs/strict.config.ts` select rules by `meta.docs.recommended`, `strict` extending `recommended`
- `Members.uses` lists references to Effect members per file, following aliases and namespace imports, and every rule shares one pass
- `Pipes` reads `f(x, g)`, `x.pipe(g)`, and `pipe(x, g)` as one step with a subject and arguments
- `Scopes` resolves bindings, their references, and whether a function holds values of its enclosing scope
- Rewrites keeping meaning in every reported case are fixes, and every other rewrite is a suggestion under `meta.hasSuggestions`
- Native rules and restriction rows come first: `oxlint -c .config/oxlint.config.ts --rules` lists them
- Rule cases sit in `tests/products/developer/oxlint/` and run through `RuleTester` of `oxlint/plugins-dev`, nearest correct code included

Oxlint runs JavaScript rules under its own costs and limits:

| [INDEX] | [FACT]                                                           | [RULE_FORM]                                                  |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Entering JavaScript for a node costs more than a rule's own code | Visit `Program` and read an index, or one uncommon node type |
|  [02]   | Wildcard and field selectors visit every node                    | Selectors ending in a node type                              |
|  [03]   | Scope analysis runs once per file, at first read                 | Scopes read after a syntax test passes                       |
|  [04]   | `createOnce` refuses `options` and `sourceCode` while it runs    | `create`, with equal speed                                   |
|  [05]   | Rules receive syntax and scopes without types                    | `effecttsgo` or type-aware native rule, else no rule         |
|  [06]   | Plugin modules load in every run, and editors lint file by file  | No `effect` import, whose load outweighs most rules          |

### [03.3]-[STYLESHEETS]

`.config/stylelint.config.ts` composes `stylelint-config-standard`, Project Wallace correctness, and the `@rasm/stylelint` `modern` preset over CSS files `git ls-files` lists:
- Each package's sheets lint as one override whose `referenceFiles` hold the package's sheets and its theme
- Themes come from the package's `theme.config.ts`, else the web UI theme for packages naming the web UI package
- Colors, easings, and lengths a theme names are tokens, and `oklch()` is the color function tokens take
- System colors, easing keywords, and color functions derive from the `css-tree` lexer that `@csstools/css-syntax-patches-for-csstree` extends
- Logical properties replace physical ones in every writing direction
- Every rule sits in a cascade layer, and `rasm/require-layer` reads the order from blockless `@layer` statements in the sheet and its reference files
- Themes are one fact: one `color-scheme: light dark` at the web UI root tokens, every color token a `light-dark()` value
- `rasm/prefer-light-dark` reports each `prefers-color-scheme` read and each `--<name>-light` and `--<name>-dark` color pair
- Stylelint's default severity is error and no preset sets `warning`, so runs take no `--max-warnings`
- `NODE_OPTIONS=--throw-deprecation` fails a run on a plugin calling a removed Stylelint member

Config rows hold no comments, so reasons for rows leaving a preset's choice stand here:
- `no-unknown-custom-properties` and `no-unknown-custom-media` read one sheet, and `rasm/` versions resolve reference files and themes
- `selector-class-pattern` cannot tell an authored class from a third-party one (`pdf.js` `.textLayer`)
- `*-no-vendor-prefix` rows yield to the `VENDOR_PREFIX` disallowed-list rows, which own every prefix
- `projectwallace/no-duplicate-custom-properties` reports a variant, state, or query reassigning a custom property
- `value-keyword-case` reports system colors in their specification case (`CanvasText`), so its `ignoreKeywords` row lists them

### [03.4]-[MARKUP_AND_BUNDLES]

Tests check markup a page renders, as lint rules read templates alone:
- `assertValidHtml` of `@rasm/testing/web/html` validates `HtmlServer` output with `html-validate:recommended`
- `Accessibility.assert` of `@rasm/testing/web/accessibility` runs `axe-core` over WCAG 2.2 AA tags in browser suites
- End-to-end suites run `@axe-core/playwright` over the same tags once landmarks render

`@rasm/vite/checks` fails a build on what bundlers print as warnings:
- `checks.circularDependency` reports cycles entering one bundle
- Rolldown warnings and `hidden` source maps stop the build, dependency folders excluded
- Vite runs PostCSS and minifies with Lightning CSS, as `css.transformer: 'lightningcss'` fails on `pdfjs-dist` stylesheets

Checks over more than one package run as Nx targets:
- `.config/knip.config.ts` derives entry files from manifests, Nx targets, and Vite configurations, and `treatConfigHintsAsErrors` fails a stale row
- `publint` packs a publishable package and reads its archive, so `publishConfig` is checked as a consumer resolves it
- `.config/jscpd.json` compares syntax trees, so renamed copies count and repeated literals do not
- `tools/conformance/typescript/` reads parsed tsconfigs and export maps, and reports options equal to a compiler default

### [03.5]-[CSHARP]

Analyzer packages join every project through `GlobalPackageReference` rows, `Rasm.Analyzers` skipping Roslyn components:
- `.config/dotnet/.globalconfig` raises every analyzer diagnostic to error, and each `none` row states the rule's false report or its owner
- Builds report compiler, analyzer package, and BuildCheck diagnostics, and `check` reports `IDE*` rules through `dotnet format style`
- C# path-scoped severity and `build_check.*` rows sit in `.editorconfig`, beside naming and code style rules
- `Rasm.Analyzers` groups analyzers by field: `Code/` (LanguageExt, Thinktecture, Mapperly, C#) and `Rhino/` (RhinoCommon, Grasshopper 2, Eto)
- `Descriptors.cs` holds every descriptor and category, and code fixes sit beside their analyzer as `<Field>.Fixes.cs` in the `CodeFixes` assembly
- `buildTransitive/BannedSymbols.*.txt` feed BannedApiAnalyzers, referenced with `PrivateAssets="none"`, the library list in libraries alone
- `NestedUnionCaseSuppressor` suppresses `CA1034` and `CA1000` on Thinktecture unions, in place of repository-wide `none` rows
- `Rhino/` rules state RhinoCommon and Grasshopper 2 traps that the installed reference XML marks wrong, as no analyzer package covers those hosts
- `ast-grep` keeps `no-fourth-nesting-level-csharp` alone

### [03.6]-[RUST]

`[workspace.metadata.dylint]` loads `rasm-lints` from `tools/dylint` for every member, one module per lint under the concept it checks:
- `NESTED_LOGIC` owns nesting, as Clippy `excessive_nesting` counts `mod` and `impl` levels and its fix hoists methods into free functions
- `STATEMENT_CONTROL_FLOW` and `TYPE_ALIAS` report statement control flow and renaming aliases, and `SINGLE_READER` reports one-reader items
- Passes suggesting a nightly item read the crate's `rust-version`, so a crate stating one gets no suggestion needing an unstable feature

### [03.7]-[PYTHON]

Python checkers divide by what each one resolves:
- Ruff owns syntax and style rules, ty owns types per uv root
- `rasm-refurb` checks read names and types through mypy, so aliased imports and re-exports report and untyped receivers stay silent
- `ast-grep` Python rules read syntax and reach PEP 723 scripts outside every uv member
- `no-statement-control-flow-python` owns the statement ban, and `no-fourth-nesting-level-python` owns nesting

### [03.8]-[OTHER_LANGUAGES]

Remaining languages hold one native linter and `ast-grep` rules for shapes it lacks:
- Swift: swift-format `rules`, SwiftLint `only_rules` and `analyzer_rules`, `ast-grep` for statement control flow, `typealias`, and SDK traps
- C++: clang-tidy checks and `CustomChecks` matchers, `--experimental-custom-checks` enabling them, `ast-grep` for statement control flow and aliases
- Java: PMD categories and `XPathRule` rules over typed nodes (`pmd-java:typeIs`, `pmd-java:matchesSig`), `ast-grep` for nesting
- Shell: `shellcheck`, `ast-grep` for statement control flow and quoting
- JSON and YAML: `ryl` and `tombi`, `ast-grep` for duplicate JSON keys and ast-grep rule files

## [04]-[RUNNERS]

`hk` and Nx run the same tools over different input:

| [INDEX] | [FACT]    | [HK]                                                  | [NX]                                                 |
| :-----: | :-------- | :---------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Unit      | Changed file                                          | Project target                                       |
|  [02]   | Selection | Step `glob` over files Git reports                    | Declared inputs and project graph                    |
|  [03]   | Order     | Step `depends`                                        | Target `dependsOn`, builds of dependencies first     |
|  [04]   | Cache     | None                                                  | Local and remote, by input hash                      |
|  [05]   | Writes    | Fixes and formatting                                  | Declared outputs                                     |
|  [06]   | Finds     | Defects visible in one file and its type program      | Consumers a change breaks, unused code, bad packages |
|  [07]   | Run       | `hk fix <paths>` while editing, CI over changed files | CI rows over affected projects                       |

Placement rules:
- Formatters and checkers reading one file are `hk` steps alone
- Checkers reading a built dependency, a package archive, or the project graph are Nx targets alone
- Linters reading types run in both: `hk` over changed files, Nx over every file of an affected project
- Projects hold one `check` reporting and one `fix` writing, and root project `rasm` runs workspace-wide checkers under both
- Steps whose configuration decides results of unchanged files list it in `recheck_on`
- Conformance reports only what Nx refuses: a `dependsOn` entry naming projects that hold no such target, as Nx skips missing self and `^` targets
- `hk` step `metal` and Swift `analyze` targets share `products/developer/nx/swift/metal.ts`, which checks changed shaders and users of changed headers
- Shaders join the check group of their SwiftPM target using `MetalShaderPlugin`, which reads `.config/metal.cfg` and tracks the headers its include directories hold
- Shell steps holding a pipe set `shell = "bash -o errexit -o pipefail -c"`, as a missing program before a pipe otherwise passes

## [05]-[RULES]

Conditions a rule meets before it is on, whether custom or native:
1. Reports hold a defect in every case, and one report on correct code narrows the rule or deletes it
2. Shortest edit that silences a report improves code
3. No second checker reports the same lines, and no rule asks for the opposite form
4. Messages state the replacement, not the violation alone
5. Rules name no project, path, or package of one repository, those arrive through configuration

Rules failing a condition, each found by asking what an author does to silence it:

| [INDEX] | [RULE]                                                   | [SILENCED_BY]                     | [REBUILD]                              |
| :-----: | :------------------------------------------------------- | :-------------------------------- | :------------------------------------- |
|  [01]   | Limit on lines, depth, parameters, or a complexity score | Functions with one caller         | Rule reporting one-reader declarations |
|  [02]   | Ban on a construct with a wrapper form (`if`, `null`)    | Same decision inside a combinator | Rule naming wrapped form as defect     |
|  [03]   | Pattern over names another scope can define              | Renamed binding                   | Rule reading scopes and import source  |
|  [04]   | Rule for one past mistake at one site                    | Nothing, its site is gone         | Deletion                               |
|  [05]   | Copy of a native rule                                    | Native rule's fix                 | Native row                             |
|  [06]   | Rule requiring a declaration, annotation, or comment     | Text no reader needs              | Type failing without the fact          |
|  [07]   | Rule below error severity, or with suppressions          | Nothing, its report stays         | Error, or row off with its reason      |
