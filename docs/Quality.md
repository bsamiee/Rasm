# [QUALITY]

Which tool or reader owns each defect, where its rule is configured, and how the runners apply them. Use [Lint plugins](LintPlugins.md) for writing or releasing a rule in an Oxlint, Stylelint, Roslyn, Dylint or Refurb plugin.

## [01]-[OWNERSHIP]

Checkers own every defect a tool separates from correct code in every case, and review owns what needs intent:
- Checkers: wrong types, unsafe or unreachable code, layout, banned members, syntax shapes, unused or copied code, manifest and graph facts
- Review: module cohesion, a name's fit to its concept, whether an abstraction is real, placement across packages, which no syntax or type decides
- Review findings a tool separates from correct code in every case become a rule in their owning tool

Each defect has one owning tool, the first below able to express it, as each later owner reads more input or knows less of the language:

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

Suppression comments are findings outside the scoped forms each language accepts:

| [INDEX] | [LANGUAGE] | [REFUSED_BY]                                                                | [ACCEPTED]                                   |
| :-----: | :--------- | :-------------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | TypeScript | `no-warning-comments`, `respectEslintDisableDirectives`                     | None                                         |
|  [02]   | CSS        | `ignoreDisables`                                                            | None                                         |
|  [03]   | Rust       | Clippy `allow_attributes`, `allow_attributes_without_reason`                | `#[expect(<lint>, reason = "..")]`           |
|  [04]   | Python     | Ruff `PGH003`, `RUF100`, `RUF105`, `RUF106`, `respect-type-ignore-comments` | `ruff: ignore[<rule>]`, `ty: ignore[<rule>]` |
|  [05]   | Swift      | SwiftLint `blanket_disable_command`, `superfluous_disable_command`          | `swiftlint:disable:next <rule>`              |
|  [06]   | C++        | None                                                                        | `NOLINT` comments                            |
|  [07]   | `ast-grep` | `--error=no-suppress-all`, `--error=unused-suppression`                     | `ast-grep-ignore: <rule>`                    |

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

## [03]-[AST_GREP]

`ast-grep` matches syntax trees with no scope, symbol, or type resolution, and owns syntax shapes no rule API reaches:
- Statement control flow in Swift, Bash, and C++ (Objective-C++ and Metal included), and type aliases in Swift and C++
- Swift shapes SwiftLint has no rule for: copying initializers, a `switch` asking twice, effects run through a discarded `map`, a test copied over values, comparisons bound before `#expect`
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

## [04]-[LANGUAGES]

New rules go to the first owner of their language able to express them. Bracketed tables sit in the root manifest of their language, and plugins in `products/developer/<host>/taraz`:

| [INDEX] | [LANGUAGE] | [COMPILER]                     | [LINTER]                       | [CUSTOM_RULES]             | [FORMATTER]           |
| :-----: | :--------- | :----------------------------- | :----------------------------- | :------------------------- | :-------------------- |
|  [01]   | TypeScript | `.config/typescript/base.json` | `oxlint.config.ts`             | Oxlint plugin              | `.oxfmtrc.json`       |
|  [02]   | CSS        | None                           | `.config/stylelint.config.ts`  | Stylelint plugin           | `.config/dprint.json` |
|  [03]   | C#         | `Directory.Build.props`        | `.config/dotnet/.globalconfig` | Roslyn analyzer            | `.editorconfig`       |
|  [04]   | Rust       | `[workspace.lints.rust]`       | `[workspace.lints.clippy]`     | Dylint library             | `.rustfmt.toml`       |
|  [05]   | Python     | `[tool.ty]`, `[tool.mypy]`     | `[tool.ruff.lint]`             | Refurb plugin              | `[tool.ruff]`         |
|  [06]   | Swift      | `swiftSettings`                | `.config/swiftlint.yml`        | `ast-grep`                 | `.swift-format`       |
|  [07]   | C++        | `CMakeLists.txt`               | `.clang-tidy`                  | `CustomChecks`, `ast-grep` | `.clang-format`       |
|  [08]   | Java       | `java` step of `hk`            | `.config/pmd.xml`              | PMD `XPathRule`            | `google-java-format`  |
|  [09]   | Shell      | None                           | `shellcheck`                   | `ast-grep`                 | `shfmt`               |
|  [10]   | Metal      | `.config/metal.cfg`            | Metal static analyzer          | `ast-grep`                 | `.clang-format`       |

Settings with an owner outside their linter:
- `.editorconfig` states charset, line ending, and indentation for editors and the formatters that read it
- Lint levels sit in the manifest table their tool reads, and settings a tool reads from its own file alone sit in `.config/` (`clippy.toml`)
- Members banned by name go to restriction rows: `no-restricted-imports`, Ruff `banned-api`, Clippy `disallowed-*`, `BannedSymbols` files

### [04.1]-[TYPESCRIPT]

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

### [04.2]-[CSS]

Stylelint core takes each defect it can express, followed by an external plugin, then a Taraz rule. Review covers browser support and the cascade across selectors, including the focus indicator in forced colors.

- Core checks color and easing in declarations. Taraz checks custom properties. A package with `theme.config.ts` or a direct UI theme dependency takes its colors, easing curves, durations, mix weights, pixel spacing, sizes, radii, shadows and travel from the theme, even in `@layer tokens`
- The nearest package supplies sibling sheets and declared dependencies as references. Its theme file supplies generated CSS. Without one, the UI theme includes motion, and motion alone supplies its own defaults
- Logical properties replace individual physical sides and axes. One shorthand can still set both axes together
- Stylelint checks imports within each sheet. Review the bundler graph for repeated imports across CSS and TypeScript in one document. An inline sheet in a separate shadow root has its own consumers

### [04.3]-[CSHARP]

Owners in order: compiler, SDK analyzer row, analyzer package row, `BannedSymbols` row, custom analyzer rule:
- Custom analyzer rules cover host packages no vendor covers (LanguageExt, Thinktecture, Mapperly, RhinoCommon, Grasshopper 2, Eto)
- `BannedSymbols.txt` bans members everywhere, `BannedSymbols.Library.txt` in non-plug-in libraries alone, and `BannedSymbols.Rhino.txt` in Rhino hosts (`TNET0214` and `TRH0407`)
- Banned rows hold members whose every call is a defect, `CS0618` owns `[Obsolete]` members, and `CA2000` owns undisposed results
- Taraz rules read embedded `Tables/MemberRoles*.txt`, `<AssemblyMetadata Include="Taraz.MemberRole" ... />` on referenced assemblies, and any `MemberRoles*.txt` `AdditionalFiles`, whose `<documentation id>;<role>` rows state what a signature cannot (`FilledOutput`, an `out` always set)
- Roslyn uses `.editorconfig` for formatting in the editor, compiler diagnostics, and `dotnet format whitespace`
- Name owners are `IDE0001` and `IDE0002` (qualifiers, `global::`, inferred type arguments), `IDE0005` (`using` lines), and `TNET0107` (aliases)
- `TNET0101` and `TNET0102` report a one-reader member where it can be folded into its caller

### [04.4]-[RUST]

Owners in order: rustc lint, Clippy lint or `clippy.toml` key, Dylint lint, review. Levels sit at `warn` and `build.warnings = "deny"` fails each command on any finding, as a crate with findings still writes the `rmeta` its dependents check against. Dylint's `NESTED_LOGIC` counts nested closures, branches, match arms and loops, and `SINGLE_READER` targets a private expression its only caller can absorb. Keep a named algorithm, resource scope or recovery decision even with one caller.

### [04.5]-[PYTHON]

Owners in order: `ty`, `mypy`, Ruff, refurb plugin, review. Checkers divide by what each one resolves:
- `ty` owns types, including comparisons, generic bounds, callback inference and exhaustive matches, per uv root
- `mypy` owns explicit and unimported `Any`, `Any` crossing a typed return, untyped calls and unused `type: ignore` comments
- Review covers reachability through callbacks and host state. `mypy` loses the success branch of results and the contents of Blender collections
- Ruff owns syntax, style, and members banned by name, and `flake8-tidy-imports` owns lazy, eager, and relative imports
- `refurb` checks a `mypy` build for aliases, re-exports, existence tests, and `bpy` traps, skipping untyped receivers
- Ruff `D` and `DOC` stay on, as `help()` and `__doc__` read docstrings at run time
- `vulture` reports dead private names, as public names are API

### [04.6]-[SWIFT]

Owners in order: compiler, swift-format, SwiftLint, `ast-grep`, review:
- Compiler errors own blocking waits in async code (`noasync`), deprecated SDK members, and throwing tasks nothing reads
- The compiler checks conformance ownership. Our Clang records need `@retroactive` for standard protocols because Clang imports carry no Swift package identity. The formatter's `AvoidRetroactiveConformances` rejects every use of the attribute
- `swift-format` owns trailing commas through `multilineTrailingCommaBehavior`
- `swift-format` prints a file default without its space (`defaultnonisolated`), so isolation sits on each type
- `hk` runs `swiftlint lint` on changed files, and Nx `check` runs analyzer rules through `swiftlint analyze` over the build's compiler invocations

### [04.7]-[CPP]

Owners in order: compiler warnings of root `CMakeLists.txt`, clang-tidy check, `CustomChecks` matcher, `ast-grep`, review:
- `CustomChecks` matchers run as `custom-*` checks, naming included, and hold each shape whose test reads a type
- `ast-grep` keeps what a matcher cannot see (macros, Metal) and shapes one syntax tree shows (alias, loop, generic arm beside named ones)
- `AttributeMacros` in `.clang-format` lists each macro annotating the declaration after it (`MEANING`), as a blank line otherwise parts the two
- `clang-format` takes a statement opening with `name && other` for a declaration and writes `name&& other`. Put such a condition in parentheses
- After each successful shader compile, `nx check` runs static analysis and AIR inspection
- AIR inspection reports recursion and out-of-line calls that pass or return more than 128 bytes by value
- Measure execution time on the device. A loop bound says how many iterations are possible. The input determines how many run
- `nx run-many -t check--metal -- <path>` selects shaders below the path and shaders including a file there
- Naming a header runs it in each distinct context that reads it
- Ninja's compilation database supplies compiler arguments per build of each CMake shader. Swift shader groups use their package contexts
- Use [C++](Cpp.md) for member checks and the workspace clangd task

### [04.8]-[CROSS_LANGUAGE]

Checkers reading every language own facts no one file shows:
- `jscpd` compares syntax trees of functions outside test files, with local names and literals normalized
- `minTokens` in `.config/jscpd.json` stays above any function, as `jscpd` files a verbatim copy past it as `exact`, a kind `ast` leaves out
- `nx conformance:check` reports dependency, target, and package export defects from the project graph
- Ruff, rustc, and Clippy keep the invisible code points they report in their own language (zero width space, bidirectional controls)

### [04.9]-[DATA_AND_TEXT]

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

VS Code uses [SchemaStore’s clangd schema](https://json.schemastore.org/clangd.json) for `.clangd`. Clangd accepts a directory, `Ancestors` or `None` for `CompilationDatabase`. Arbitre reads GitHub workflows, actions and Dependabot settings.

## [05]-[RUNNERS]

`hk check` repairs and checks changed files or the paths you select. Use `--check` to run the check commands alone and `--why` to explain selection without running them. Nx runs project targets over declared inputs and the project graph.

- Standalone programs can require their own environment and type checks in hk
- Nx `check` targets own diagnostics that need a project's type information, built dependencies, package archives or graph
- Oxlint and Stylelint repair selected files. `nx check` covers project inputs, compiler diagnostics and the declarations that packages publish
- SwiftLint correction and Swift formatting skip lint-only rules. Both linters read the repaired files, and SwiftLint updates its cache

Steps of `.config/hk.pkl` share one form:
- Amend `hk:/Config.pkl` and import `hk:/Builtins.pkl`, which the installed `hk` serves
- Evaluate the file with `pkl --external-module-reader hk='hk read'`
- Leave `cache` off for a check that reads configuration, definitions, an environment or the Git index, as tools keep their own caches
- Omit `cache_inputs`, which replaces the selected files in the key and hashes every match in the repository for each selection
- After changing a checker configuration, run `hk check --check --all --glob '<affected files>'` for that checker once the edits settle
- Declare `effect = "write"` for a check that writes a cache or folder, as `--sandbox` blocks writes of a `read` check
- `java` compiles into a temporary folder it removes, and `pmd` reads types from those classes once the sources compile
- `java` fails on any compiler output in place of `-Werror`, which stops class files after one warning and leaves `pmd` rules without types
- `uv-lock-scripts` syncs each selected script once with `--locked` before `mypy` and `refurb`. `ty` reads the frozen lock
- Check-only steps wait for fixes to their files automatically. Use `depends` for other prerequisites, including shared setup and fixer order
- Group steps by the packages they use in `web` and `python`. Ogden sends only the groups missing their tools to a sandbox in one command
- Macs, sandbox workers, machines without Navgan and calls with `NAVGAN=1` run the selected steps locally. Use `dev-setup` before a Mac checkout's first run
- Before Oxlint, hk sends the selected paths to [Nx](Nx.md#05-code_generation) with `nx affected -t typegen --stdin`
- State a test under `condition`, which waits for a selected file, as `step_condition` starts its process in every run
- Name in `types` or a Git list what a stock step looks at (`symlink`, `git.staged_files`), as it otherwise starts for every file
- Formatters depend on each step whose fix writes their files (`ruff-format` on `ruff`), so `hk check` formats last
- Tools skip paths their own configuration ignores, and a step derives an `exclude` only where a tool fails a run whose files it all ignores
- Tools print one line per finding (`gcc`, `short`), as `hk` passes their output on to whoever reads it, a SARIF document included
- `ast-grep` takes no `--format` beside `--update-all`, which then writes no fix and exits 0
- Shell steps holding a pipe set `shell = "bash -o errexit -o pipefail -c"`, as a missing program before a pipe otherwise passes

VS Code uses the workspace TypeScript SDK and Oxlint, Roslyn with `.editorconfig`, and clangd with CMake compile databases. When you open or save a shader, metal-analyzer uses `.config/metal.cfg` and `-fsyntax-only` to report front-end diagnostics without generating AIR. Use Problems to inspect diagnostics from open files and the Nx project targets for workspace coverage.
