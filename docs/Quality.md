# [QUALITY]

Checker choice per defect, files each language's checkers read, and division of work between `hk` and Nx.

- Use `docs/typescript/Quality.md` for TypeScript, stylesheet, markup, and bundle checks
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
|  [10]   | Wrong result at run time                   | Test                      | Case stating input and expected result                 |

One defect has one owner, and rows of every other checker reporting it are off.

## [02]-[LANGUAGES]

Owners per language:

| [INDEX] | [LANGUAGE] | [COMPILER]               | [LINTER]                                | [CUSTOM_RULES]         | [FORMATTER]                 |
| :-----: | :--------- | :----------------------- | :-------------------------------------- | :--------------------- | :-------------------------- |
|  [01]   | TypeScript | `tsconfig.base.json`     | `.config/oxlint.config.ts`              | Oxlint JS plugin       | `.oxfmtrc.json`             |
|  [02]   | CSS        | None                     | `.config/stylelint.config.ts`           | Stylelint plugin       | `.oxfmtrc.json`             |
|  [03]   | Python     | `[tool.ty]`              | `[tool.ruff.lint]`                      | `refurb`, `ast-grep`   | `[tool.ruff]`               |
|  [04]   | Rust       | `[workspace.lints.rust]` | `[workspace.lints.clippy]`              | Dylint library         | `.config/rustfmt.toml`      |
|  [05]   | C#         | `Directory.Build.props`  | `.config/dotnet/.globalconfig`          | Analyzers, `ast-grep`  | `.editorconfig`             |
|  [06]   | Swift      | `swiftSettings`          | `.config/swiftlint.yml`                 | `ast-grep`             | `.config/swift-format.json` |
|  [07]   | C++        | `CMakePresets.json`      | `.clang-tidy`                           | `CustomChecks` queries | `.clang-format`             |
|  [08]   | Java       | `javac` arguments        | `.config/pmd.xml`                       | `ast-grep`             | `google-java-format`        |
|  [09]   | Shell      | None                     | `shellcheck`                            | `ast-grep`             | `.editorconfig`             |
|  [10]   | PowerShell | None                     | `.config/PSScriptAnalyzerSettings.psd1` | None                   | `Invoke-Formatter`          |
|  [11]   | YAML, TOML | None                     | `.config/ryl.toml`, `tombi`             | `ast-grep` for YAML    | `oxfmt`, `tombi`            |

Settings with an owner outside their linter:
- `.editorconfig` states charset, line ending, and indentation once, and `oxfmt`, `shfmt`, `dotnet format`, and editors read them
- Package manifests hold lint tables where their tool reads one (`Cargo.toml`, `pyproject.toml`), and a separate file holds lists a table cannot
- Restrictions by name: `no-restricted-imports`, Ruff `banned-api`, and Clippy `disallowed-methods`, `disallowed-types`, `disallowed-macros`
- Rule groups are on as errors, and each row turning one rule off sits beside the group it leaves
- C# path-scoped severity and `build_check.*` rows sit in `.editorconfig`, beside naming and code style rules
- C# builds report compiler, analyzer package, and BuildCheck diagnostics, and `check` reports `IDE*` rules through `dotnet format style`

## [03]-[RUNNERS]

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
- Steps whose configuration decides results of unchanged files list it in `recheck_on`, or a `<tool>-config` step reruns them over every file
- `hk` step `metal` and Swift `check` targets share `products/developer/nx/swift/metal.ts`, which checks changed shaders and users of changed headers
- Shaders join the check group of their SwiftPM target using `MetalShaderPlugin`, which reads `.config/metal.cfg` and tracks the headers its include directories hold
- Shell steps holding a pipe set `shell = "bash -o errexit -o pipefail -c"`, as a missing program before a pipe otherwise passes

## [04]-[RULES]

Conditions a rule meets before it is on, whether custom or native:
1. Reports hold a defect in every case, and one report on correct code narrows the rule or deletes it
2. Shortest edit that silences a report improves code
3. No second checker reports the same lines, and no rule asks for the opposite form
4. Messages state the replacement, not the violation alone
5. Rules name no project, path, or package of one repository, those arrive through configuration
6. Rules hold one case that reports and the nearest correct code that does not, and each false report adds its case

Rules failing a condition, each found by asking what an author does to silence it:

| [INDEX] | [RULE]                                                | [SILENCED_BY]                     | [REBUILD]                             |
| :-----: | :---------------------------------------------------- | :-------------------------------- | :------------------------------------ |
|  [01]   | Limit on lines, statements, or branches               | Helpers with one caller           | Rule against single-use declarations  |
|  [02]   | Ban on a construct with a wrapper form (`if`, `null`) | Same decision inside a combinator | Rule naming wrapped form as defect    |
|  [03]   | Pattern over names another scope can define           | Renamed binding                   | Rule reading scopes and import source |
|  [04]   | Rule for one past mistake at one site                 | Nothing, its site is gone         | Deletion                              |
|  [05]   | Copy of a native rule                                 | Native rule's fix                 | Native row                            |
|  [06]   | Rule requiring a declaration, annotation, or comment  | Text no reader needs              | Type failing without the fact         |
|  [07]   | Rule below error severity, or with suppressions       | Nothing, its report stays         | Error, or row off with its reason     |
