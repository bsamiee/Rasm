# [NAMING]

Names of identifiers, files, and folders in every language: words from their field's documentation, casing from each language's own style guide, enforced by its checker.

## [01]-[RULES]

Names follow these rules in every language:
- Words are the terms the field's documentation uses for the concept a unit holds, a noun for a value and a verb for a function, one word per concept
- Files and folders name the concept they hold, never a catch-all (`utils`, `helpers`, `common`, `types`), `src`, `internal`, or their parent's word
- Category folders under `libs/` take one domain name across languages
- `lib-folders` hk step refuses `utils`, `helpers`, `common`, `misc`, `drivers`, `types`, and `testing` folders under `libs/`
- `typescript-paths` hk step refuses `.ts`, `.tsx`, and `.js` files under `src/` or `internal/`, and `{index,error,failure,failures}.ts` files
- Casing comes from the language's own guide, never a repository variant
- Checkers fail the build on a name off its casing, so no exception list grows
- Renames use each language's rename tool and change every reference, file, and folder in one commit
- Names another system declares keep that system's spelling: SDK types, generated bindings, and overrides of an SDK member
- Benchmarks take `<subject>/<operation>[/<axis>=<value>]` in every harness, and jq input generators take `<operation>.jq`

| [INDEX] | [LANGUAGE]  | [GUIDE]                        | [CHECKER]             | [RULES]                                             |
| :-----: | :---------- | :----------------------------- | :-------------------- | :-------------------------------------------------- |
|  [01]   | C#          | Microsoft C# identifier naming | `dotnet format style` | `IDE1006` from `.editorconfig`                      |
|  [02]   | C, C++, MSL | C++ Core Guidelines NL.10      | `clang-tidy`          | `custom-type-name`, `readability-identifier-naming` |
|  [03]   | Objective-C | Google Objective-C Style Guide | `clang-tidy`          | `custom-type-name`, `readability-identifier-naming` |
|  [04]   | Swift       | Swift API Design Guidelines    | `swift-format lint`   | `AlwaysUseLowerCamelCase`                           |
|  [05]   | Python      | PEP 8                          | `ruff check`          | `N`                                                 |
|  [06]   | Rust        | RFC 430                        | `cargo check`         | `nonstandard_style`                                 |
|  [07]   | TypeScript  | TypeScript coding guidelines   | `oxlint`              | `unicorn/filename-case`, `rasm/error-class-name`    |

## [02]-[CSHARP]

C# code, RhinoCommon and Grasshopper plug-ins included, takes these forms:
- `PascalCase`: types, namespaces, methods, properties, events, constants, enum members, record parameters (`RenderQueue`)
- `camelCase`: parameters, locals, and primary constructor parameters of classes and structs (`sampleCount`)
- `_camelCase`: private and internal instance fields (`_sampleCount`)
- `s_camelCase`: private and internal static fields, `t_camelCase` for thread-static ones (`s_cache`)
- `I` prefix for interfaces and `T` prefix for type parameters (`IRenderer`, `TValue`)
- Acronyms of 2 letters stay capitals and longer ones take word casing (`IOStream`, `HtmlNode`)
- Files take the name of the type they hold (`RenderQueue.cs`)
- `tests/` projects named `*.Tests` build as test applications and `*.Benchmarks` as executables, from `tests/Directory.Build.props`
- ClangSharp bindings and `LibraryImport` declarations keep the native name, enum members losing the enum's prefix (`rasm_rhino_status.done`)
- `.config/patches/dotnet/ClangSharp.patch` prefixes `@` to C# keyword enum members as to fields (`rasm_rhino_primitive_kind.@object`)

## [03]-[CPP]

C, C++, and MSL take the NL.10 form that capitalizes a project's own types, as variables take their type's name (`const Reader& reader`):
- `Leading_upper_snake_case`: classes, structs, unions, enums, type aliases, and concepts (`Display_list`, `Same_layout`)
- `snake_case`: enumerators, functions, variables, data members, namespaces (`draw_list`)
- `_` suffix: private data members, as a member function and a data member cannot share a name (`count_` behind `count()`)
- `PascalCase`: template parameters (`Value`, `Allocator`)
- `UPPER_CASE`: macros alone (`RASM_RHINO_BEGIN`)
- C interfaces name every exported type, enumerator, and function `rasm_<library>_<snake_case>`, as C has no namespaces (`rasm_rhino_point`)
- C interface enumerators open with their enum's name (`rasm_rhino_status_done`), and functions end on a verb (`rasm_rhino_gumball_frame_read`)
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
- Files take the name of the type they hold (`RenderQueue.swift`)

## [06]-[PYTHON]

Python takes these forms:
- `snake_case`: functions, methods, variables, and modules (`render_queue`)
- `PascalCase`: classes, exceptions, and type variables (`RenderQueue`)
- `UPPER_CASE`: module constants (`MAX_SAMPLES`)
- `_` prefix: names private to a module or class

## [07]-[RUST]

Rust takes these forms:
- `PascalCase`: types, traits, and enum variants, acronyms as one word (`RenderQueue`, `Uuid`)
- `snake_case`: functions, methods, modules, fields, and locals (`render_queue`)
- `UPPER_CASE`: constants and statics (`MAX_SAMPLES`)

## [08]-[TYPESCRIPT]

TypeScript takes these forms, enforced by `oxlint` (`unicorn/filename-case`, `rasm/error-class-name`, `rasm/single-export`) and `hk` step `typescript-paths`:
- `kebab-case` file names, one export per module, and `errors.ts` exporting `*Error` names
- `PascalCase`: types, interfaces, classes, merged type/value `Schema` structs and `Context.Service` declarations (`RenderQueue`)
- `camelCase`: functions, methods, properties, parameters, and locals (`sampleCount`)
- `UPPER_SNAKE_CASE`: module-scope literal constants (`MAX_SAMPLES`)
- `#camelCase`: ES private class fields and methods (`#formatValue`), omitting `I` prefixes on interfaces and `_` prefixes on private members
- Functions use imperative verbs (`read*`, `parse*`, `find*`, `encode*`, `check*`, `with*`); predicates and boolean getters use `is*`/`has*`
- O(1) derived reads use getters, O(n) queries use methods, and aliases (`as`, `x: x`) stay banned
- Modules and exports omit coined words (`wire`, `admit`, `stance`, `bridge`, `serde`, `paper`, `contract`, `raw`, `settle`)
