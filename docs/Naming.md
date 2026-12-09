# [NAMING]

Identifier casing per language, taken from each language's own style guide and enforced by its checker.

## [01]-[RULES]

Names follow these rules in every language:
- Casing comes from the language's own guide, never a repository variant
- Checkers fail the build on a name off its casing, so no exception list grows
- Renames use each language's rename tool and change every reference, file, and folder in one commit
- Names another system declares keep that system's spelling: SDK types, generated bindings, and overrides of an SDK member

| [INDEX] | [LANGUAGE]  | [GUIDE]                              | [CHECKER]           | [RULES]                         |
| :-----: | :---------- | :----------------------------------- | :------------------ | :------------------------------ |
|  [01]   | C#          | Microsoft C# identifier naming       | `dotnet build`      | `IDE1006` from `.editorconfig`  |
|  [02]   | C, C++, MSL | C++ Core Guidelines NL.10, ISO style | `clang-tidy`        | `readability-identifier-naming` |
|  [03]   | Objective-C | Google Objective-C Style Guide       | `clang-tidy`        | `google-objc-*`                 |
|  [04]   | Swift       | Swift API Design Guidelines          | `swift-format lint` | `AlwaysUseLowerCamelCase`       |
|  [05]   | Python      | PEP 8                                | `ruff check`        | `N`                             |
|  [06]   | Rust        | RFC 430                              | `cargo check`       | `nonstandard_style`             |
|  [07]   | TypeScript  | TypeScript coding guidelines         | None                | None                            |

## [02]-[CSHARP]

C# code, RhinoCommon and Grasshopper plug-ins included, takes these forms:
- `PascalCase`: types, namespaces, methods, properties, events, constants, enum members, record parameters (`RenderQueue`)
- `camelCase`: parameters, locals, and primary constructor parameters of classes and structs (`sampleCount`)
- `_camelCase`: private and internal instance fields (`_sampleCount`)
- `s_camelCase`: private and internal static fields, `t_camelCase` for thread-static ones (`s_cache`)
- `I` prefix for interfaces and `T` prefix for type parameters (`IRenderer`, `TValue`)
- Acronyms of 2 letters stay capitals and longer ones take word casing (`IOStream`, `HtmlNode`)
- Files take the name of the type they hold (`RenderQueue.cs`)
- ClangSharp bindings and `LibraryImport` declarations keep the native name (`rasm_rhino_open`)

## [03]-[CPP]

C, C++, and MSL use the casing of the C++ and Metal standard libraries (`vector`, `size_t`, `float4`):
- `snake_case`: types, enums, enumerators, concepts, functions, variables, data members, namespaces (`display_list`)
- `_` suffix: private data members, as a member function and a data member cannot share a name (`count_` behind `count()`)
- `PascalCase`: template parameters (`Value`, `Allocator`)
- `UPPER_CASE`: macros alone (`RASM_RHINO_API`)
- C interfaces prefix every exported name with `rasm_<library>_`, as C has no namespaces (`rasm_rhino_point`, `rasm_rhino_open`)
- Types take no `_t` suffix, as POSIX reserves it
- Files take `snake_case` (`shader_types.h`)
- SDK names keep their spelling (`CRhinoDoc`, `ON_3dPoint`, `MTLDevice`), and overrides keep the base member's name

## [04]-[OBJECTIVE_C]

Objective-C takes these forms, and C++ inside an Objective-C++ file follows `[03]`:
- `PascalCase` with a prefix of 3 or more capitals: classes, protocols, and global constants (`<PFX>Window`)
- `PascalCase`: file-local C functions (`ApplyPreferences`)
- `camelCase`: methods, properties, and locals (`setLicenseProgress:`)
- `_camelCase`: instance variables, `g` prefix for file-scope variables (`gLicenseProgress`)
- `k` prefix: file-scope constants (`kAlertTimeout`)
- C functions exported to another language take the C interface form of `[03]`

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

TypeScript takes these forms:
- `PascalCase`: types, interfaces, classes, enums, and enum members (`RenderQueue`)
- `PascalCase`: a value sharing its name with a type, as TypeScript merges both under one name (`Schema` structs, services)
- `camelCase`: functions, properties, and variables (`sampleCount`)
- No `I` prefix on interfaces and no `_` prefix on private members
