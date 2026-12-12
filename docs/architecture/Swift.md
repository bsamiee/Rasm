# [SWIFT]

Target taxonomy, SwiftPM C and Objective-C++ layout, macro and plugin placement, visibility, errors, and checks for `libs/swift/`.

## [01]-[TAXONOMY]

Swift targets sit at 2-level paths, `libs/swift/<category>/<Target>/`, sharing category names with `libs/typescript/` and `libs/cpp/`. Every category enforces one dependency direction and linkage boundary.

| [INDEX] | [CATEGORY]      | [TARGETS]                                                                   | [BOUNDARY]                               |
| :-----: | :-------------- | :-------------------------------------------------------------------------- | :--------------------------------------- |
|  [01]   | `developer`     | `SyntaxMacros`, `MetalShaderPlugin`                                         | Host SwiftSyntax plugins and build tools |
|  [02]   | `data`          | `Errors`, `Encoding`, `Search`                                              | Error primitives, codecs, search         |
|  [03]   | `system`        | `DarwinC`, `Concurrency`, `Files`, `Processes`, `Host`                      | Headless OS primitives, zero SPI         |
|  [04]   | `network`       | `RPC`                                                                       | Transport protocols and codecs           |
|  [05]   | `observability` | `Diagnostics`, `Telemetry`                                                  | Crash diagnostics, logs, traces          |
|  [06]   | `graphics`      | `ShaderLayout`, `Color`, `MetalPipeline`, `Imaging`                         | Color science, Metal 4, Core Image       |
|  [07]   | `macos`         | `PrivateSPI`, `Trust`, `Privacy`, `Desktop`, `WindowControl`, `Interaction` | Apple platform, windowing, automation    |
|  [08]   | `ui`            | `Motion`, `Appearance`, `Effects`, `Windowing`, `Pointer`, `Interface`      | AppKit and SwiftUI, zero SPI             |

Category `macos/` holds `Applications`, `AppleEvents`, `Automation`, and `DarwinExports` beside listed targets; `Launchd` folds into `Applications`, `AutomationServer` into `Automation`, and external FFI headers sit beside `DarwinExports` with zero `anchor.c` targets.

Category vocabulary stays shared across `libs/` (`data`, `developer`, `documents`, `drawing`, `geometry`, `graphics`, `macos`, `messaging`, `network`, `observability`, `rhino`, `system`, `typography`, `ui`, `web`). Category boundaries reject upward inversions, mechanism buckets (`runtime`, `services`, `terminal`, `shared`, `common`, `utils`, `helpers`, `misc`, `types`, `internal`, `bridge`), and domain leakage:
- `libs/swift/ui/` links zero `PrivateFrameworks` and never imports `PrivateSPI` or `WindowControl`; desktop overlays belong in `macos/`
- `libs/swift/observability/` never imports `macos/Trust`; crash readers accept an optional code-signature closure from callers
- `data/Errors/` holds every error type modules share, `SearchError` and `MachStatus` included, and imports zero `Search` modules
- Headless OKLCH, CAM16, CVD, APCA, and WCAG color math belongs in `graphics/Color/` in place of `ui/Appearance/`
- Desktop window algebra and server control (`WindowControl`) and input synthesis (`Interaction`) belong in `macos/` in place of POSIX `system/`

## [02]-[PROMOTION]

Target splits, merges, promotions, and renames follow dependency, linkage, and consumer boundaries:

| [INDEX] | [ACTION]         | [CONDITION]                                         | [EXAMPLE]                                                       |
| :-----: | :--------------- | :-------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Create category  | Targets enter an unrepresented shared domain        | Host plugins move to `developer/`, never `runtime/`             |
|  [02]   | Promote nested   | Domain module inside `ui/` omits AppKit and SwiftUI | `Appearance/Color/` -> `graphics/Color/`                        |
|  [03]   | Split by linkage | Target links `PrivateFrameworks` in App-Store apps  | `system/DarwinC` (`libSystem`) vs `macos/PrivateSPI`            |
|  [04]   | Merge targets    | Child has one consumer and no linkage boundary      | `Launchd` -> `Applications`, `AutomationServer` -> `Automation` |
|  [05]   | Merge macros     | Macro executables share `SwiftSyntax` helpers       | `CodingMacros` + `ErrorsMacros` -> `developer/SyntaxMacros`     |
|  [06]   | Dissolve orphan  | Folder holds one file, or C target uses `anchor.c`  | Delete `DarwinExportsABI`; move header to `DarwinExports`       |
|  [07]   | Rename target    | Name repeats category or uses a mechanism suffix    | `ShaderABI` -> `ShaderLayout`, `SystemSPI` -> `DarwinC`         |

## [03]-[TARGET_LAYOUT]

SwiftPM C, Objective-C++, macro, and Swift targets follow Apple Swift 6 package layouts without wrapper directories:
- Pure Swift targets place root types flat in `libs/swift/<category>/<Target>/` and group sibling files into domain folders (`Tokens/`, `Documents/`)
- C and Objective-C++ targets place public headers, `module.modulemap`, and `.apinotes` in `include/`, with `.c`, `.m`, `.mm`, and `.hpp` at root
- Omit `publicHeadersPath: "include"` in `Package.swift`; SwiftPM reads `include/` by default, and `src/` and `internal/` folders stay banned
- Zero `anchor.c` orphan C targets exist; `DarwinC` compiles `io_message.h` and `quarantine.mm`, and FFI codegen headers sit beside `DarwinExports`
- One `.macro` target `SyntaxMacros` registers all attached macros in one `CompilerPlugin` (`providingMacros`), keeping syntax helpers `internal`
- Per-target `Localizable.xcstrings` catalogs belong in UI targets displaying user-facing strings alone

```text
libs/swift/macos/PrivateSPI/
├── include/
│   ├── module.modulemap
│   ├── PrivateSPI.apinotes
│   ├── accessibility.h
│   └── sky_light_session.h
├── boundary.hpp
├── accessibility.mm
└── sky_light_session.mm
```

## [04]-[VISIBILITY_AND_LINKAGE]

Swift 6 access control (`SE-0386` and `SE-0409`) replaces barrel files and export maps:
- Every C and Objective-C++ target (`DarwinC`, `PrivateSPI`, `ShaderLayout`) stays out of `products:` and uses `internal import`
- Exporting a target in `Package.swift` `products:` requires a complete `public` API including thrown errors; `package`-only targets stay private
- `TestSupport` stays out of `products:` unless a local benchmark package consumes `TestSupport` directly
- `PrivateSPI` alone declares `-Xlinker -F/System/Library/PrivateFrameworks` and `-weak_framework` flags; consumers omit duplicate `linkerSettings`
- SwiftPM links all `.mm` units of one Clang target into one object and propagates `linkerSettings`, keeping `DarwinC` separate from `PrivateSPI`

## [05]-[API_REDUCTION]

Library modules compress boilerplate through macros, generics, and value witnesses in place of OOP wrappers:

| [INDEX] | [BLOAT_PATTERN]                                    | [REBUILD]                                                 |
| :-----: | :------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Single-implementation `*Backend` mock protocol     | Pass closures or a value witness struct                   |
|  [02]   | Copy-pasted `struct <X>Error` or `typealias` shells | Use `DomainError<<X>Reason>` directly at every signature  |
|  [03]   | Split `.macro` executables with `MacroSupport`     | One `.macro` target with `internal` syntax helpers        |
|  [04]   | God file mixing unrelated algebraic concepts       | Split along model, solver, and store seams                |
|  [05]   | `public import` of C or SPI module                 | `internal import` with nominal Swift value wrappers       |
|  [06]   | Imperative `if`/`else` chains or `do/catch` sprawl | `switch`/`if` expressions, typed `throws(E)`, combinators |

## [06]-[ERRORS]

Error subtraction follows four tiers: narrow input types (`RawRepresentable` or validated structs), `Optional` for non-actionable absence, direct host errors (`System.Errno`, `DecodingError`, `CancellationError`), and `DomainError<Reason>` for domain failures:
- `data/Errors/` declares `DomainError<Reason: ErrorReason>`, `ErrorReason`, `AggregateError`, `ErrorCauseWalker` (`maxDepth = 2`), and `StatusCode`
- `@ErrorReason` synthesizes `wireCase` and derives serialized `_tag` (`FileReason` -> `"FileError"`); modules expose `<X>Reason` and throw `DomainError<<X>Reason>` directly with zero `typealias` wrappers
- `@ErrorReason` generates `init(classifying:)` on reasons with a `filesystem(NSError)` or `foundation(NSError)` case, and `DomainError.catching(subject:_:)` lifts a throwing body through it
- `DomainError.catching(subject:as:_:)` takes the reason from its caller, for reasons without a fallback case or errors a site names itself
- `ui/` throws `DomainError<ThemeReason>` for theme file I/O; pure layout, motion, effect, overlay, and drawing APIs return `Optional` or narrow inputs

## [07]-[ENFORCEMENT]

Checks verify Swift targets, C23 headers, and Objective-C++ units without disable directives:

| [INDEX] | [CHECKER]              | [ENFORCED_INVARIANTS]                                                                                   |
| :-----: | :--------------------- | :------------------------------------------------------------------------------------------------------ |
|  [01]   | `swiftc` 6.4 strict    | `InternalImportsByDefault`, `MemberImportVisibility`, `ExistentialAny`, `.strictMemorySafety()`         |
|  [02]   | `swiftlint`            | `only_rules` and `analyzer_rules` (`unused_import`, `typesafe_array_init`) in `.config/swiftlint.yml`   |
|  [03]   | `swift-format lint`    | `AlwaysUseLowerCamelCase` and formatting under `.config/swift-format.json`                              |
|  [04]   | `ast-grep`             | Concurrency, Metal, SwiftUI, and syntax rules in `tools/ast-grep/rules/swift/`                          |
|  [05]   | `clang-tidy`           | C23 `-x c-header` and ObjC++26 checks on C targets (`AllowedPad: 0`, `custom-*`)                        |
|  [06]   | `nx conformance:check` | Target rules to add: ban `src/`/`internal/`/`anchor.c`, block `ui/` -> `PrivateSPI`, verify `products:` |
