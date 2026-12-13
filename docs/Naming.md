# [NAMING]

Names of identifiers, files, and folders in every language: words from their field's documentation, casing from each language's own style guide, enforced by its checker.

## [01]-[RULES]

Names follow these rules in every language:
- Words are the terms the field's documentation uses for the concept a unit holds, a noun for a value and a verb for a function, one word per concept
- Files and folders name the concept they hold, never a catch-all (`utils`, `helpers`, `common`, `types`), `src`, `internal`, or their parent's word
- Mechanism and coined words (`runtime`, `protocol`, `bridge`, `wire`, `paper`) name no package, folder, module, or export
- Kind suffixes (`-server`, `Plugin`, `Support`) leave a name, which states the concept or the artifact it writes (`mcp`)
- Broad words naming one kind among many take that kind's qualifier
- Modules and their primary export share one name, and where they disagree one of the 2 is wrong
- Packages binding a host or SDK take the host's own terms for its subsystems
- Repository and product words appear in identities a registry or global namespace requires alone (package ID prefix, C export prefix)
- Category folders under `libs/` take one domain name across languages
- `lib-folders` hk step refuses `utils`, `helpers`, `common`, `misc`, `drivers`, `types`, and `testing` folders under `libs/`
- `typescript-paths` hk step refuses `.ts`, `.tsx`, and `.js` files under `src/` or `internal/`, and `{index,error,failure,failures}.ts` files
- Casing comes from the language's own guide, never a repository variant
- Checkers fail the build on a name off its casing, so no exception list grows
- Renames use each language's rename tool and change every reference, file, and folder in one commit
- Names another system declares keep that system's spelling: SDK types, generated bindings, and overrides of an SDK member
- Benchmark metrics are snake_case with a unit suffix (`_ns`, `_bytes`, `_nj`), counts plural or `_count`, one name per quantity in every language
- Metric names hold no dot, `_per_iter`, or rate token (`_per_sec`, `throughput`, `ops`), as rates are run context and never a gated metric
- Tool-native metric names stay in code and decoders map them
- Custom metrics take the canonical name behind the language's member case (`gpuNs` -> `gpu_ns`)
- Benchmark case ids follow each harness's form below, and a renamed case starts a new series
- Shell benchmarks take `<subject>/<operation>[/<axis>=<value>]` with the command name as typed
- Shell benchmark inputs take the message or document they hold, and jq generators `<operation>.jq`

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
- Benchmark projects sit at `tests/benchmarks/dotnet/<category>/<Assembly>/<Assembly>.Benchmarks.csproj`
- Benchmark classes take `<Type>Benchmarks`, one per library type
- Benchmark methods take the library member's operation, and `[Params]` take their unit
- Benchmark cases take `<Type>Case` with a kebab `ToString()` id, and regimes `<Type>Regime`
- Benchmark setup is `[GlobalSetup] Prepare` and cleanup `[GlobalCleanup] Verify`, and diagnoser descriptor ids are canonical metric names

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
- Benchmark cases take `<package>/<operation>[/<variant>]` in snake_case with `ArgName(s)` parameters
- Template variants become case segments, and Metal cases take `<area>/<kernel family>/<variant>`
- Benchmark executables take `<library target>-bench`, suite folders mirror `libs/cpp/<category>/<package>/`, and `.mm` files call Objective-C
- Benchmark fixture builders take `<input>_of`, oracles `expected_<result>`, seeds `<package>_seed`, and user counters canonical metric names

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
- Benchmark targets take `<Library>Benchmarks` at `tests/benchmarks/swift/Benchmarks/<Library>Benchmarks/`
- Benchmark registration takes `func <subject>Benchmarks(_ mode: MeasurementMode)`
- Benchmark names take `"<Type>.<member>"`, and tag keys are lowerCamelCase with values free of spaces and `/`
- Benchmark corpora take `enum <Subject>Corpus`, and regimes `enum <Subject>Regime`

## [06]-[PYTHON]

Python takes these forms:
- `snake_case`: functions, methods, variables, and modules (`render_queue`)
- `PascalCase`: classes, exceptions, and type variables (`RenderQueue`)
- `UPPER_CASE`: module constants (`MAX_SAMPLES`)
- `_` prefix: class-private attributes and package-private modules and folders, once at the narrowest scope, as `__all__` hides module names
- Benchmark projects take `rasm-bench-<category>`, files `bench_<library>_<module>.py` without the module's leading underscore
- Benchmark functions take `test_<subject>_<operation>`, and memory cases `_memory` with ids `peak`, `leaks`, `objects`
- Benchmark parameter ids take `<axis>=<value>`, and `extra_info` keys canonical metric names

## [07]-[RUST]

Rust takes these forms:
- `PascalCase`: types, traits, and enum variants, acronyms as one word (`RenderQueue`, `Uuid`)
- `snake_case`: functions, methods, modules, fields, and locals (`render_queue`)
- `UPPER_CASE`: constants and statics (`MAX_SAMPLES`)
- Benchmark packages take `rasm-bench-<category>`, and workload modules the measured module's name
- Benchmark profile roots take the profile name (`timing.rs`, `alloc.rs`, `counters.rs`, `paired.rs`, `instructions.rs`)
- Benchmark case ids take `<operation>/<regime>/<size>` in lowercase kebab segments
- Case regimes name the input distribution or `default`, and sizes carry their unit (`49152-triangles`)
- Benchmark members take `cases`, `input`, `run`, `check`, `SIZES`, and regime enums strum kebab case
- Fixture binaries take the subject they stand in for (`echo-peer`)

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
- Benchmark projects take `@rasm/bench-<category>` and `@rasm/bench-<product>`
- Benchmark files take `<package>.bench.ts`, `<package>-<module>.bench.ts`, and `<package>.browser.bench.ts`
- Bench names take `<receiver>.<member> <size> <unit>` with the Rasm member
- Bench `describe` takes the package specifier, `it` the operation family, and members `SIZES`, `work`, `validate`, `fingerprint`, `rows`
