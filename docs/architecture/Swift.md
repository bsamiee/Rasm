# [SWIFT]

Target taxonomy, SwiftPM C and Objective-C++ layout, macro and plugin placement, visibility, errors, and checks for `libs/swift/`.

## [01]-[TAXONOMY]

Swift target owners sit at `libs/swift/<category>/<Target>/`. Category names follow the domains shared across `libs/` and dependency direction follows each target's responsibility.

| [INDEX] | [CATEGORY]      | [TARGETS]                                                | [BOUNDARY]                                    |
| :-----: | :-------------- | :------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `developer`     | `CodingMacros`, `MetalShaderPlugin`                      | Compiler macros and shader build tools        |
|  [02]   | `graphics`      | `Color`, `Rendering`, `ShaderLayout`                     | Color science, rendering, shader data layouts |
|  [03]   | `hid`           | `Keyboard`, `Pointer`                                    | Keyboard and pointer models                   |
|  [04]   | `macos`         | `Applications`, `Automation`, `DarwinExports`, `Desktop` | App services and automation                   |
|  [05]   | `macos`         | `Hosting`, `PrivateSPI`, `WindowControl`, `WindowServer` | Hosting and windowing                         |
|  [06]   | `network`       | `RPC`                                                    | Transport protocols and codecs                |
|  [07]   | `serialization` | `Encoding`                                               | Serialization and shared error encoding       |
|  [08]   | `storage`       | `Caching`                                                | Cache policies and storage                    |
|  [09]   | `system`        | `Concurrency`, `DarwinC`, `Files`, `Host`, `Processes`   | Headless OS primitives                        |
|  [10]   | `text`          | `Search`                                                 | Text search and ranking                       |
|  [11]   | `ui`            | `Canvas`, `Effects`, `Interface`                         | AppKit and SwiftUI components                 |

- Apple events and trust belong to `Applications`, the automation server to `Automation`, and launchd, diagnostics, and telemetry to `Hosting`
- `Desktop` owns window layout, `WindowServer` owns server operations and permissions, and `WindowControl` owns window workflows and their overlays
- `ui/` owns reusable views and interactions. `macos/` composes them with the host's window and input services and owns private framework linkage

## [02]-[PROMOTION]

Target splits, merges, and promotions follow dependency, linkage, and consumer boundaries.

| [INDEX] | [ACTION]         | [CONDITION]                                       | [EXAMPLE]                                               |
| :-----: | :--------------- | :------------------------------------------------ | :------------------------------------------------------ |
|  [01]   | Create category  | Targets enter an unrepresented shared domain      | Compiler and build plugins belong in `developer/`       |
|  [02]   | Promote nested   | Reusable domain has independent dependencies      | Headless color math belongs in `graphics/Color/`        |
|  [03]   | Split by linkage | Part of a domain requires distinct native linkage | `macos/PrivateSPI` isolates weak framework linkage      |
|  [04]   | Merge targets    | Child has one consumer and shares its linkage     | Launchd operations live in `Hosting/Launchd/`           |
|  [05]   | Merge macros     | Macro executables share `SwiftSyntax` helpers     | `CodingMacros` registers error and tagged coding macros |

## [03]-[TARGET_LAYOUT]

- Pure Swift targets place root types flat in `libs/swift/<category>/<Target>/` and group sibling files into domain folders (`Tokens/`, `Documents/`)
- Clang targets under `libs/swift/` place public headers, module maps, and API notes in default `include/` and sources at the target root
- `ShaderLayout/layout.c` asserts shader buffer size limits
- Header-only imports use `.systemLibrary` at the module map directory
- `DarwinC` and `DarwinExportsABI` point at their owners' `include/` directories
- `ShadingLayout` and `VectorLayout` import header sets in `libs/cpp/graphics/`
- `ImagingLayout` compiles `libs/cpp/graphics/imaging/pixel_format.m`, with module map and API notes beside public headers and `publicHeadersPath` `.`
- One `.macro` target uses one `CompilerPlugin` to register its attached macros, with `internal` syntax helpers
- `MetalShaderPlugin` compiles target shaders, the excluded `Metal/` directory, and direct layout dependency kernels into one `default.metallib`
- Dependencies holding their own library contribute headers alone
- `MetalCompiler` reuses AIR files by tracking the compiler's transitive inputs
- Per-target `Localizable.xcstrings` catalogs belong in UI targets displaying user-facing strings alone

```text
libs/swift/macos/PrivateSPI/
├── include/
│   ├── module.modulemap
│   ├── accessibility.h
│   └── window_server.h
└── window_server.mm
```

## [04]-[VISIBILITY_AND_LINKAGE]

`Package.swift` declares products consumed across packages. Swift library products expose the complete `public` API, including thrown errors. Clients import native layout modules and `DarwinC` through products of the same name. For C calls, link `DarwinExports` alongside the declarations in `DarwinExportsABI`. The benchmark package uses `ShaderLayout` and `TestSupport`.

- `WindowServer` imports `PrivateSPI` internally. `PrivateSPI` owns the private framework search path and weak links
- Use `public import` for dependencies whose types appear in public signatures, SDK and layout types included
- Use `internal import` for implementation dependencies

## [05]-[API_REDUCTION]

Library modules compress boilerplate through macros, generics, and value witnesses in place of OOP wrappers:

| [INDEX] | [BLOAT_PATTERN]                                     | [REBUILD]                                                 |
| :-----: | :-------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Single-implementation `*Backend` mock protocol      | Pass closures or a value witness struct                   |
|  [02]   | Copy-pasted `struct <X>Error` or `typealias` shells | Apply `@ErrorStorage` to the module’s error type          |
|  [03]   | Split `.macro` executables with `MacroSupport`      | One `.macro` target with `internal` syntax helpers        |
|  [04]   | God file mixing unrelated algebraic concepts        | Split along model, solver, and store seams                |
|  [05]   | Imperative `if`/`else` chains or `do/catch` sprawl  | `switch`/`if` expressions, typed `throws(E)`, combinators |

## [06]-[ERRORS]

Narrow inputs prevent invalid states. Use `Optional` for non-actionable absence, direct host errors such as `System.Errno`, `DecodingError`, and `CancellationError` where callers can act on them, and a concrete module error in typed `throws` for domain failures.

- `serialization/Encoding/Error/` owns `DomainError`, `ErrorReason`, `AggregateError`, `EncodedError`, and `StatusCode`
- Domain failures sit with their operations (`SearchError` in `Search`, `MachStatus` in `Processes`)
- Declare `DomainError` on the concrete error type (`ThemeStore` throws `ThemeError`)
- `@ErrorStorage` supplies `subject`, `reason`, their initializer, and Foundation witnesses, so clients importing one module see full error details
- `@ErrorReason` on a nested `Reason` enum derives the enclosing type's wire tag, case name, payload, and causes
- `StatusCode` types supply their native name
- Native enums use `@ErrorStorage(CGError.self, value: \.rawValue)`, and integers use `@ErrorStorage(OSStatus.self, domain: NSOSStatusErrorDomain)`
- `ClassifyingError` types implement `init(subject:classifying:)`, and `catching(subject:_:)` keeps failures already of that type
- Use `catching(subject:as:_:)` for an operation-specific mapping

## [07]-[ENFORCEMENT]

Checks cover Swift targets and their native boundaries.

| [INDEX] | [CHECKER]                    | [ENFORCED_INVARIANTS]                                                                            |
| :-----: | :--------------------------- | :----------------------------------------------------------------------------------------------- |
|  [01]   | `swiftc`                     | Language features, strict memory safety, and warnings as errors from `Package.swift`             |
|  [02]   | `swiftlint lint`             | `only_rules` in `.config/swiftlint.yml`                                                          |
|  [03]   | `swift format lint --strict` | Formatting and rules in `.config/swift-format.json`                                              |
|  [04]   | `ast-grep`                   | Concurrency, Metal, SwiftUI, and syntax rules in `tools/ast-grep/rules/swift/`                   |
|  [05]   | `clang-tidy` via Nx          | Importer C dialect on `.systemLibrary` headers, manifest C23 and Objective-C++26 flags elsewhere |
|  [06]   | `nx conformance:check`       | Workspace project boundaries, target and task configuration, and test layout                     |
