# [SWIFT]

Target taxonomy, SwiftPM C and Objective-C++ layout, macro and plugin placement, visibility, errors, and checks for `libs/swift/`.

## [01]-[TAXONOMY]

Place Swift targets at `libs/swift/<category>/<Target>/` and group concepts inside each SDK by domain. `Package.swift` defines the target and product graph.

| [INDEX] | [CATEGORY]      | [TARGETS]                                                | [BOUNDARY]                                    |
| :-----: | :-------------- | :------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | `developer`     | `CodingMacros`, `MetalShaderPlugin`, `MetalCompiler`     | Compiler macros and shader builds             |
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
- `Desktop` owns displays, login sessions, and layout models. `WindowServer` owns native operations, accessibility, capture, and permissions
- `WindowControl` composes input, layout, and overlays with `WindowServer`, `Interface`, and `Effects`
- `WindowController.run()` owns input and window observation. Use `execute` for commands and `snapshots()` for the latest desktop state
- `Interface` and `Canvas` use `Desktop` models. In `Interface`, `WindowRoot` scopes commands, overlays, and input to each window
- `StatusItemSession` owns status item and panel or menu presentation

## [02]-[PROMOTION]

Target splits, merges, and promotions follow dependency, linkage, and consumer boundaries.

| [INDEX] | [ACTION]         | [CONDITION]                                       | [EXAMPLE]                                               |
| :-----: | :--------------- | :------------------------------------------------ | :------------------------------------------------------ |
|  [01]   | Create category  | Targets enter an unrepresented shared domain      | Compiler and build plugins belong in `developer/`       |
|  [02]   | Promote nested   | Reusable domain has independent dependencies      | Headless color math belongs in `graphics/Color/`        |
|  [03]   | Split by linkage | Part of a domain requires distinct native linkage | `macos/PrivateSPI` isolates weak framework linkage      |
|  [04]   | Merge targets    | Clients use them together and build needs align   | Theme, commands, and panels belong to `Interface`       |
|  [05]   | Merge macros     | Macro executables share `SwiftSyntax` helpers     | `CodingMacros` registers error and tagged coding macros |

Keep each type with its consuming domain. Split targets at independent dependency, linkage, or build requirements, including resource processing.

## [03]-[TARGET_LAYOUT]

- Place root types at the target root and group domain files in folders (`Tokens/`, `Documents/`)
- Place Clang sources at the target root and public headers, module maps, and API notes in the default `include/` directory
- Define shared GPU buffer layouts in C headers and give them Swift names through API Notes
- `ShaderLayout/layout.c` asserts inline buffer size limits
- Header-only imports use `.systemLibrary` at the module map directory
- `DarwinC` and `DarwinExportsABI` point at their owners' `include/` directories
- `ShadingLayout` and `VectorLayout` import header sets in `libs/cpp/graphics/`
- `ImagingLayout` compiles `pixel_format.m` and sets `publicHeadersPath` to `.` in `libs/cpp/graphics/imaging/`
- Keep headers compatible with Swift's Clang importer. `Package.swift` selects the C and C++ dialects for compiled sources
- One `.macro` target uses one `CompilerPlugin` to register its attached macros, with `internal` syntax helpers
- Put `Localizable.xcstrings` in the target that displays its strings

```text
libs/swift/macos/PrivateSPI/
├── include/
│   ├── module.modulemap
│   ├── accessibility.h
│   └── window_server.h
└── window_server.mm
```

`MetalShaderPlugin` compiles `.metal` files from SwiftPM sources outside resource processing, generated sources, `Metal/`, and the optional input list into a `default.metallib` for each target. `Rendering` and `Effects` exclude `Metal/` in `Package.swift` and load their libraries through `Bundle.module`.

- Add shared shader files or directories to `Metal/Inputs.xcfilelist`, one path per line relative to `Metal/`
- `Rendering` lists shared imaging and vector directories. `Effects` gets `Rendering`'s `Metal/` headers through dependency include paths
- `MetalShaderPlugin` reads `.config/xcode/metal.cfg` and `MACOSX_DEPLOYMENT_TARGET` in `.config/xcode/xcode.xcconfig` when present
- Set target-specific compiler options in `Metal/metal.rsp`
- `MetalCompiler` keys AIR reuse on reported dependencies, input fingerprints, invocation options, and driver, compiler, and SDK identity

## [04]-[VISIBILITY_AND_LINKAGE]

Declare `public` entry points and the types clients must name, including configuration and thrown errors. Expose initializers for values clients construct.

- Use `package` for declarations other targets in the package use and `internal` for module-local declarations
- Import modules directly for the types and members a file uses. Use `public import` when public signatures name their types
- Use `internal import` for implementation dependencies, including `WindowServer`'s import of `PrivateSPI`
- Add the corresponding layout or `DarwinC` product when a client imports a native type. Metal benchmarks use `ShaderLayout` and `TestSupport`
- Import `DarwinExportsABI` for C declarations and link the dynamic `DarwinExports` product for implementations
- `PrivateSPI` owns the private framework search path and weak linkage. Guard calls to weak symbols with `#_hasSymbol` or a native availability check

## [05]-[API_REDUCTION]

Use value types and narrow access to model each SDK. Use generics for shared behavior and attached macros for recurring declarations derived from syntax.

| [INDEX] | [BLOAT_PATTERN]                                   | [REBUILD]                                  |
| :-----: | :------------------------------------------------ | :----------------------------------------- |
|  [01]   | Single-implementation `*Backend` mock protocol    | Pass closures or a value witness struct    |
|  [02]   | Repeated error storage and Foundation witnesses   | `@ErrorStorage` on the concrete error type |
|  [03]   | Mirrors of SDK enums                              | SDK types                                  |
|  [04]   | Mixed model, transition, and persistence code     | Files grouped by domain responsibility     |
|  [05]   | Conditional assignments or repeated error mapping | `switch` expressions and typed `throws(E)` |

## [06]-[ERRORS]

Use validated inputs, `Optional` for absence, and typed `throws` for failures. Pass through a host error when it fully describes the failure and use a concrete domain error when callers need domain context.

- `serialization/Encoding/Error/` owns `DomainError`, `ErrorReason`, `AggregateError`, `EncodedError`, and `StatusCode`
- Domain failures sit with their operations (`SearchError` in `Search`, `MachStatus` in `Processes`)
- Declare `DomainError` on the concrete error type (`ThemeStore` throws `ThemeError`)
- Apply `@ErrorStorage` for `subject`, `reason`, their initializer, and Foundation witnesses on the declaring type
- `@ErrorReason` derives case names, encoded values, and underlying errors. For a nested `Reason`, its tag defaults to the enclosing type name
- `StatusCode` structs supply the native status name
- For enum-backed `StatusCode` storage, use `@ErrorStorage(CGError.self, value: \.rawValue)`
- For integer-backed `StatusCode` storage, use `@ErrorStorage(OSStatus.self, domain: NSOSStatusErrorDomain)`
- `ClassifyingError` types implement `init(subject:classifying:)`, and `catching(subject:_:)` keeps failures already of that type
- Use `catching(subject:as:_:)` for an operation-specific mapping

## [07]-[ENFORCEMENT]

Checks cover Swift targets and their native boundaries.

| [INDEX] | [CHECKER]                    | [ENFORCED_INVARIANTS]                                                                |
| :-----: | :--------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | `swiftc`                     | Language features, strict memory safety, and warnings as errors from `Package.swift` |
|  [02]   | `swiftlint lint`             | `only_rules` in `.config/swiftlint.yml`                                              |
|  [03]   | `swift format lint --strict` | Formatting and rules in `.config/swift-format.json`                                  |
|  [04]   | `ast-grep`                   | Concurrency, Metal, SwiftUI, and syntax rules in `tools/ast-grep/rules/swift/`       |
|  [05]   | `clang-tidy` via Nx          | `CustomChecks` in `.clang-tidy` with `Package.swift` flags for Clang targets         |
|  [06]   | `nx conformance:check`       | Rules `nx.json` `conformance.rules` lists from `tools/conformance/`                  |
