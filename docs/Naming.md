# [NAMING]

Names of identifiers, files, and folders in every language: words from their field's documentation, casing from each language's own style guide, enforced by its checker.

## [01]-[RULES]

Names follow these rules in every language:
- Words are the field's documented terms, one per concept: nouns for values, verbs for functions, `is` or `has` for predicates
- Files and folders name their concept, never a catch-all (`utils`, `helpers`, `types`), `src`, or `internal`
- Name the capability callers use. A mechanism belongs in a name when callers work with it directly (`Runtime` for a task executor)
- Kind suffixes (`-server`, `Plugin`, `Support`) leave a name, which states the concept or the artifact it writes (`mcp`)
- Broad words naming one kind among many take that kind's qualifier
- Modules and their primary export share one name, and where they disagree one of the 2 is wrong
- Avoid naming a type after its containing namespace in C# and giving nested Rust modules the same name (`module_inception`)
- Packages binding a host or SDK take the host's own terms for its subsystems
- Repository and product words appear in package IDs alone, as a registry needs them unique, and in no name code declares
- Category folders under `libs/` take one domain name across languages
- Casing comes from the language's own guide, never a repository variant
- Checkers fail their run on a name off its casing, so no exception list grows
- Renames use each language's rename tool and change every reference, file, and folder in one commit
- Keep the spelling of SDK types, generated bindings, host filenames and overrides. In Swift, use the imported names for fields, initializer labels and key paths. Give Swift declarations Swift names

| [INDEX] | [LANGUAGE]  | [GUIDE]                        | [CHECKER]             | [RULES]                                                   |
| :-----: | :---------- | :----------------------------- | :-------------------- | :-------------------------------------------------------- |
|  [01]   | C#          | Microsoft C# identifier naming | `dotnet format style` | `IDE1006` from `.editorconfig`                            |
|  [02]   | C, C++      | C++ Core Guidelines NL.10      | `clang-tidy`          | `custom-type-name`, `readability-identifier-naming`       |
|  [03]   | MSL         | C++ Core Guidelines NL.10      | `ast-grep`            | `no-off-case-type-name`                                   |
|  [04]   | Objective-C | Google Objective-C Style Guide | `clang-tidy`          | `custom-type-name`, `readability-identifier-naming`       |
|  [05]   | Swift       | Swift API Design Guidelines    | `swift format lint`   | `AlwaysUseLowerCamelCase`, `TypeNamesShouldBeCapitalized` |
|  [06]   | Python      | PEP 8                          | `ruff check`          | `N`                                                       |
|  [07]   | Rust        | RFC 430                        | `cargo check`         | `nonstandard_style`                                       |
|  [08]   | TypeScript  | TypeScript coding guidelines   | `oxlint`              | `unicorn/filename-case`, `taraz/error-class-name`         |
|  [09]   | Java        | Google Java Style Guide        | `pmd check`           | `*NamingConventions`, `GenericsNaming`                    |
|  [10]   | Bash        | None                           | None                  | None, as ShellCheck reads no casing                       |

## [02]-[CSHARP]

C# code, RhinoCommon and Grasshopper plug-ins included, takes these forms:
- `PascalCase`: types, namespaces, methods, properties, events, constants, enum members, record parameters (`RenderQueue`)
- `camelCase`: parameters, locals, and primary constructor parameters of classes and structs (`sampleCount`)
- `_camelCase`: private and internal instance fields (`_sampleCount`)
- `s_camelCase`: private and internal static fields (`s_cache`)
- `I` prefix for interfaces and `T` prefix for type parameters (`IRenderer`, `TValue`)
- Acronyms of 2 letters stay capitals and longer ones take word casing (`IOStream`, `HtmlNode`)
- Files take the name of the type they hold (`RenderQueue.cs`)
- ClangSharp bindings and `LibraryImport` declarations keep the native name, enum members losing the enum's prefix (`rhino_status.done`)

## [03]-[CPP]

C, C++, and MSL take the NL.10 form that capitalizes a project's own types, as variables take their type's name (`const Reader& reader`):
- `Leading_upper_snake_case`: classes, structs, unions, enums, type aliases, and concepts (`Display_list`, `Same_layout`)
- `snake_case`: enumerators, functions, variables, data members, namespaces (`draw_list`)
- `_` suffix: private data members, as a member function and a data member cannot share a name (`count_` behind `count()`)
- `PascalCase`: template parameters (`Value`, `Allocator`)
- `UPPER_CASE`: macros alone (`BENCH_NOEXCEPT`)
- C interfaces open every exported type, enumerator, and function with their library's field, as C has no namespaces (`rhino_point`)
- C interface enumerators open with their enum's name (`rhino_status_done`), and functions end on a verb (`rhino_gumball_frame_read`)
- C flag enums end on `_flags` and declare `__attribute__((flag_enum))` to bind as `[Flags]` in C# and an option set in Swift
- Types take no `_t` suffix, as POSIX reserves it
- Files take `snake_case` (`pixel_format.h`)
- SDK names keep their spelling (`CRhinoDoc`, `ON_3dPoint`, `MTLDevice`), and overrides keep the base member's name

## [04]-[OBJECTIVE_C]

Objective-C declarations take these forms, and C and C++ code in an Objective-C file follows `[03]`:
- `PascalCase` with a prefix of 3 or more capitals: classes and protocols (`<PFX>Window`)
- `camelCase`: methods and properties (`setLicenseProgress:`)
- `_camelCase`: instance variables (`_licenseProgress`)
- Google's `google-objc-*` naming checks stay off, as they flag C++ and exported C functions inside Objective-C++ files

## [05]-[SWIFT]

Swift takes these forms:
- `PascalCase`: types and protocols (`RenderQueue`)
- `camelCase`: functions, properties, variables, enum cases, and argument labels (`sampleCount`, `.ready`)
- Acronyms take one case by position (`utf8Bytes`, `URLFinder`, `isASCII`)
- Files take the name of their owning type or operation (`RenderQueue.swift`)

## [06]-[PYTHON]

Python takes these forms:
- `snake_case`: functions, methods, variables, and modules (`render_queue`)
- `PascalCase`: classes, exceptions, and type variables (`RenderQueue`)
- `UPPER_CASE`: module constants (`MAX_SAMPLES`)
- `_` prefix: attributes private to a class, names private to a module, and modules and folders private to a distribution (`_sample_count`)
- Names only sibling modules import take no `_` and stay out of `__all__`

## [07]-[RUST]

Rust takes these forms:
- `PascalCase`: types, traits, and enum variants, acronyms as one word (`RenderQueue`, `Uuid`)
- `snake_case`: functions, methods, modules, fields, and locals (`render_queue`)
- `UPPER_CASE`: constants and statics (`MAX_SAMPLES`)
- Use `as_` for a free borrowed view, `to_` for a conversion that does work and leaves its input usable, and `into_` for a consuming conversion

## [08]-[TYPESCRIPT]

TypeScript takes these forms, enforced by `oxlint` (`unicorn/filename-case`, `taraz/error-class-name`):
- `kebab-case` file names, no `index.ts`, and `errors.ts` exporting `*Error` names
- `PascalCase`: types, interfaces, classes, merged type/value `Schema` structs and `Context.Service` declarations (`RenderQueue`)
- `camelCase`: functions, methods, properties, parameters, and locals (`sampleCount`)
- `UPPER_SNAKE_CASE`: module-scope literal constants (`MAX_SAMPLES`)
- `#camelCase`: ES private class fields and methods (`#formatValue`), omitting `I` prefixes on interfaces and `_` prefixes on private members

## [09]-[JAVA]

Java takes these forms, enforced by `pmd check` and `javac`:
- `PascalCase`: classes, interfaces, records, and enums (`CallSites`)
- `camelCase`: methods, fields, parameters, and locals (`entryPoint`)
- `UPPER_SNAKE_CASE`: `static final` constants (`MAX_DEPTH`)
- One capital letter: type parameters (`T`)
- Files take the name of their top-level class, as `javac` requires (`CallSites.java`)

## [10]-[BASH]

Bash has no language guide, and takes the forms of `docs/functional/Bash.md`, which no checker enforces:
- `<Record>.<verb>`: functions grouped by the record or module they serve (`Order.sync`), subcommands under `Cmd` (`Cmd.build`)
- `PascalCase`: `declare -A` and `declare -a` tables named for their record (`Fault`)
- `UPPER_CASE`: `readonly` scalars and exported variables (`REVISION`)
- `snake_case`: locals, and `_` prefixes combinator locals a caller's name can shadow (`_ref`)
- `kebab-case` file names (`sign-server.sh`)

## [11]-[CHECKER_RULES]

Rule identifiers name the defect shape their checker reports, in the form each host takes:
- `ast-grep` ids take `no-<shape>`, with a `-<language>` suffix only when more than one language checks the shape (`no-type-alias-swift`)
- Oxlint product rules take `taraz/<kebab-case>` from their row in a module's rule table (`taraz/error-class-name`)
- Stylelint product rules take `taraz/<kebab-case>` from their `defineRule` call (`taraz/no-nested-calc`)
- Roslyn descriptors take an ID in their category's range, `TNET<NNNN>` for C# and `TRH<NNNN>` for Rhino, which names their page (`TNET0501.md`)
- Dylint lints take the `UPPER_SNAKE_CASE` constant their module declares, reported in `snake_case` (`nested_logic`)
- Refurb checks take a `TRZ<NNN>` code and a `kebab-case` name from their module (`module-cells`)
