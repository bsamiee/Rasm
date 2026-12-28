# [QUALITY]

What a clean run proves, what review decides, and how to answer a finding. Use [Checkers](Checkers.md) for configuring a checker or writing a rule.

## [01]-[RUNS]

`hk check` and `nx check` read different things, so a file clean in one can fail in the other:
- `hk check` reads files. It repairs and formats them, then reports syntax and style, with types in Python and TypeScript alone
- `nx check` reads a project with its built dependencies. It reports compiler, analyzer, package and unused-code findings
- `nx conformance:check` reads the project graph. It reports dependencies between packages, targets and package exports

## [02]-[REVIEW]

Review owns what no syntax or type decides, and a clean run says nothing about it:
- Placement across packages and folders, by [file organization](FileOrganization.md)
- What an outside caller can do, and which names it takes, by [API design](API.md)
- Fit of a name to its concept, by [Naming](Naming.md)
- Cohesion of a module, and whether an abstraction serves more than its own indirection

Review findings a tool separates from correct code in every case become a rule in their owning tool.

## [03]-[FINDINGS]

Fix the cause a finding names. A finding on correct code is a defect of its rule, so narrow or delete the rule and leave the code as written.

Suppression comments are findings outside the scoped forms each language accepts:

| [INDEX] | [LANGUAGE] | [ACCEPTED]                                   | [REFUSED_BY]                                                                |
| :-----: | :--------- | :------------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | TypeScript | None                                         | `no-warning-comments`, `respectEslintDisableDirectives`                     |
|  [02]   | CSS        | None                                         | `ignoreDisables`                                                            |
|  [03]   | Rust       | `#[expect(<lint>, reason = "..")]`           | Clippy `allow_attributes`, `allow_attributes_without_reason`                |
|  [04]   | Python     | `ruff: ignore[<rule>]`, `ty: ignore[<rule>]` | Ruff `PGH003`, `RUF100`, `RUF105`, `RUF106`, `respect-type-ignore-comments` |
|  [05]   | Swift      | `swiftlint:disable:next <rule>`              | SwiftLint `blanket_disable_command`, `superfluous_disable_command`          |
|  [06]   | C++        | `NOLINT` comments                            | None                                                                        |
|  [07]   | C#         | `#pragma` for an `[Experimental]` API        | None                                                                        |
|  [08]   | `ast-grep` | `ast-grep-ignore: <rule>`                    | `--error=no-suppress-all`, `--error=unused-suppression`                     |
