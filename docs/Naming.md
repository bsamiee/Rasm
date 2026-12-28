# [NAMING]

Names of identifiers, files and folders in every language.

## [01]-[RULES]

Names follow these rules in every language:
- Use the field's documented terms, one word per concept across files and languages
- Name values and types with nouns. Name an operation that acts with a verb (`write`)
- Name an operation that only returns a value for its result (`extent`, `rotated`)
- Write a predicate as an assertion about its subject (`contains`, `fits`)
- Name a file or folder for its concept, without catch-all words (`utils`, `helpers`, `types`), `src` or `internal`
- Name a file for its primary declaration, or for the concept its declarations share, in the file casing of its language
- Leave out words the enclosing package, folder, namespace or type states. A C# type and its namespace, or nested Rust modules, never share one name
- Keep such a word where the name is read alone, as an import (`render_jobs`) or a C function (`material_bake`)
- Name the capability callers use. Name the mechanism where callers work with it directly (`Runtime` for a task executor)
- Qualify a broad word by its kind where its package holds other kinds (`CaptureSession`)
- Leave out kind suffixes (`-server`, `Plugin`, `Support`), except those the architecture guide lists to separate modules of one concept
- Use the host's own terms for its subsystems in a package that binds a host or SDK
- Keep the spelling of SDK types, generated bindings, host filenames and overrides
- Rename with the language's rename tool, and change every reference, string, file and folder in one commit

## [02]-[TRADE_TERMS]

Trade terms already have a meaning outside this repository. Coined terms have one only here, even when the word is in a dictionary. Before giving a name, find it used with the same meaning in one of these, the first that covers the subject:
1. Documentation of the SDK or host the code calls
2. Standard or language reference of the field
3. Textbook, paper or established library of the field

- Take the word those sources use when yours appears in none of them, or appears there with another meaning
- Take the term of the API the code calls when sources disagree
- Use a vendor's feature name (`MetalFX`) for that feature alone
- Write plain words for the subject when the field has no term (`shortest_edge`). Metaphors and shortened words are coined
- Judge a word by its field, as `lane` is a trade term for a SIMD element and coined for a queue

| [INDEX] | [COINED]                               | [TRADE]             | [SOURCE]                          |
| :-----: | :------------------------------------- | :------------------ | :-------------------------------- |
|  [01]   | `strewing` for placing instances       | `scattering`        | Scene and rendering documentation |
|  [02]   | `lane` for waiting work                | `queue`             | Scheduler and Metal documentation |
|  [03]   | `ledger` for a table of live resources | `registry`, `cache` | Language and SDK references       |

## [03]-[REPOSITORY_WORDS]

Repository and product words appear in package IDs, and as the one leading segment of an import path or namespace. No other declared name, string, folder or file holds them, except files and folders a tool names from the package ID:

| [INDEX] | [LANGUAGE] | [PACKAGE_ID]                                | [IMPORT_PATH_OR_NAMESPACE] |
| :-----: | :--------- | :------------------------------------------ | :------------------------- |
|  [01]   | C#         | `Rasm.Imaging`, its project folder and file | `Rasm.Imaging.Files`       |
|  [02]   | Python     | `rasm-records`, `rasm-blender-<package>`    | `rasm.<package>` for both  |
|  [03]   | Rust       | `rasm-drawing`                              | `rasm_drawing`             |
|  [04]   | TypeScript | `@rasm/records`                             | `@rasm/records/<module>`   |
|  [05]   | CMake      | `rasm-scheduling`, its primary target       | None in C++, C or MSL      |
|  [06]   | Swift      | `Rasm`                                      | None, modules omit it      |

- Packages that only run in a host have the host's name in their ID (`rasm-rhino-<package>`, `rasm-blender-<package>`)
- C++ namespaces take `<category>::<package>`. C names and shader functions a host finds by name open with the package's word (`material_bake`)
- Products take their own name as package ID, folder, bundle, command and leading namespace segment. Types inside omit it
- Environment variables, macros, metadata keys and log fields name their concept. Variables of a command open with its name (`MAHAK_LIBRARY`)

## [04]-[CASING]

Each language's guide decides casing, and its checker fails the run on a departure:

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

### [04.1]-[CSHARP]

C# code, RhinoCommon and Grasshopper plug-ins included, takes these forms:
- `PascalCase`: types, namespaces, methods, properties, events, constants, enum members, record parameters (`RenderQueue`)
- `camelCase`: parameters, locals, and primary constructor parameters of classes and structs (`sampleCount`)
- `_camelCase`: private and internal instance fields (`_sampleCount`)
- `s_camelCase`: private and internal static fields (`s_cache`)
- `I` prefix for interfaces and `T` prefix for type parameters (`IRenderer`, `TValue`)
- Acronyms of 2 letters stay capitals and longer ones take word casing (`IOStream`, `HtmlNode`)
- Files take the name of their primary type (`RenderQueue.cs`), or the term their types share
- ClangSharp bindings and `LibraryImport` declarations keep the native name, enum members losing the enum's prefix (`rhino_status.done`)

### [04.2]-[CPP]

C++ and MSL take the NL.10 form that capitalizes a project's own types, as variables take their type's name (`const Reader& reader`):
- `Leading_upper_snake_case`: classes, structs, unions, enums, type aliases, and concepts (`Display_list`, `Same_layout`)
- `snake_case`: enumerators, functions, variables, data members, namespaces (`draw_list`)
- `_` suffix: private data members, as a member function and a data member cannot share a name (`count_` behind `count()`)
- `PascalCase`: template parameters (`Value`, `Allocator`)
- `UPPER_CASE`: macros alone (`BENCH_NOEXCEPT`)
- Types a C reader sees in a header are `snake_case` (`material_kiln`), those behind `__cplusplus` or `__METAL_VERSION__` keep the C++ form
- C interfaces open every exported type, enumerator, and function with their package's word, as C has no namespaces (`rhino_point`)
- C interface enumerators open with their enum's name (`rhino_status_done`), presets with their record's (`shading_conductor_gold`), and functions that act end on a verb (`rhino_gumball_frame_read`)
- C flag enums end on `_flags` and declare `__attribute__((flag_enum))` to bind as `[Flags]` in C# and an option set in Swift
- Types take no `_t` suffix, as POSIX reserves it
- Files take `snake_case` (`pixel_format.h`)
- SDK names keep their spelling (`CRhinoDoc`, `ON_3dPoint`, `MTLDevice`), and overrides keep the base member's name

### [04.3]-[OBJECTIVE_C]

Objective-C declarations take these forms, and C and C++ code in an Objective-C file takes the C++ forms:
- `PascalCase` with a prefix of 3 or more capitals: classes and protocols (`<PFX>Window`)
- `camelCase`: methods and properties (`setLicenseProgress:`)
- `_camelCase`: instance variables (`_licenseProgress`)
- Google's `google-objc-*` naming checks stay off, as they flag C++ and exported C functions inside Objective-C++ files

### [04.4]-[SWIFT]

Swift takes these forms:
- `PascalCase`: types and protocols (`RenderQueue`)
- `camelCase`: functions, properties, variables, enum cases, and argument labels (`sampleCount`, `.ready`)
- Boolean properties open with `is` or another verb (`isEmpty`, `acceptsInput`)
- Acronyms take one case by position (`utf8Bytes`, `URLFinder`, `isASCII`)
- Files take the name of their owning type or operation (`RenderQueue.swift`)
- Imported C fields, initializer labels and key paths keep their imported names

### [04.5]-[PYTHON]

Python takes these forms:
- `snake_case`: functions, methods, variables, and modules (`render_queue`)
- `PascalCase`: classes, exceptions, and type variables (`RenderQueue`)
- `UPPER_CASE`: module constants (`MAX_SAMPLES`)
- `_` prefix: attributes private to a class, names private to a module, and modules and folders private to a distribution (`_sample_count`)

### [04.6]-[RUST]

Rust takes these forms:
- `PascalCase`: types, traits, and enum variants, acronyms as one word (`RenderQueue`, `Uuid`)
- `snake_case`: functions, methods, modules, fields, and locals (`render_queue`)
- `UPPER_CASE`: constants and statics (`MAX_SAMPLES`)
- Use `as_` for a free borrowed view, `to_` for a conversion that does work and leaves its input usable, and `into_` for a consuming conversion

### [04.7]-[TYPESCRIPT]

TypeScript takes these forms:
- `kebab-case` file names, no `index.ts`, and `errors.ts` exporting `*Error` names
- `PascalCase`: types, interfaces, classes, merged type/value `Schema` structs and `Context.Service` declarations (`RenderQueue`)
- `camelCase`: functions, methods, properties, parameters, and locals (`sampleCount`)
- `UPPER_SNAKE_CASE`: module-scope literal constants (`MAX_SAMPLES`)
- `#camelCase`: ES private class fields and methods (`#formatValue`), omitting `I` prefixes on interfaces and `_` prefixes on private members

### [04.8]-[JAVA]

Java takes these forms:
- `PascalCase`: classes, interfaces, records, and enums (`CallSites`)
- `camelCase`: methods, fields, parameters, and locals (`entryPoint`)
- `UPPER_SNAKE_CASE`: `static final` constants (`MAX_DEPTH`)
- One capital letter: type parameters (`T`)
- Files take the name of their top-level class, as `javac` requires (`CallSites.java`)

### [04.9]-[BASH]

Bash has no language guide, and takes the forms of `docs/functional/Bash.md`, which no checker enforces:
- `<Record>.<verb>`: functions grouped by the record or module they serve (`Order.sync`), subcommands under `Cmd` (`Cmd.build`)
- `PascalCase`: `declare -A` and `declare -a` tables named for their record (`Fault`)
- `UPPER_CASE`: `readonly` scalars and exported variables (`REVISION`)
- `snake_case`: locals, and `_` prefixes combinator locals a caller's name can shadow (`_ref`)
- `kebab-case` file names (`sign-server.sh`)
