# [SWIFT]

Categories, target boundaries, layout, and visibility of `libs/swift/`.

## [01]-[CATEGORIES]

Targets sit at `libs/swift/<category>/<Target>/` under these categories:

| [INDEX] | [CATEGORY]      | [FIELD]                                                           |
| :-----: | :-------------- | :---------------------------------------------------------------- |
|  [01]   | `developer`     | Compiler macros and build tool plugins                            |
|  [02]   | `graphics`      | Color science, rendering, and GPU buffer layouts                  |
|  [03]   | `hid`           | Keyboards and pointing devices                                    |
|  [04]   | `macos`         | Application services, automation, hosting, desktop, and windowing |
|  [05]   | `network`       | Transport protocols and codecs                                    |
|  [06]   | `serialization` | Encodings and the error forms every target encodes                |
|  [07]   | `storage`       | Cache policies and stores                                         |
|  [08]   | `system`        | Headless OS primitives: processes, files, concurrency, host state |
|  [09]   | `text`          | Text search and ranking                                           |
|  [10]   | `ui`            | AppKit and SwiftUI components, canvases, and effects              |

Targets of `macos` divide its field:
- `Applications` holds Apple events and trust, `Automation` the automation server, and `Hosting` launchd, diagnostics, and telemetry
- `Desktop` holds display, login session, and layout models, and `WindowServer` native window operations, accessibility, capture, and permissions
- `WindowControl` composes input, layout, and overlays over `WindowServer`, and `PrivateSPI` holds private framework calls and their weak linkage

## [02]-[TARGETS]

Root `Package.swift` declares each target and publishes it as a library product of its own name:
- Targets split where part of a domain needs its own linkage, resource processing, or dependencies
- `DarwinExports` publishes a dynamic library, and `DarwinExportsABI` its C declarations
- One `.macro` target registers every attached macro through one `CompilerPlugin`, and build tools take `.plugin` targets in `developer/`
- Swift GPU layouts sit as C headers in `ShaderLayout`, and `libs/cpp/graphics/` layouts import through `.systemLibrary` and `ImagingLayout`
- Suites are `<Target>Tests` targets that `Package.swift` derives from each subject, at `tests/` joined with the subject's path
- Library, executable, and macro targets take `moduleSettings`, suites and support targets `swiftSettings`, and linking targets `linkerSettings`

## [03]-[TARGET_LAYOUT]

Target roots hold root types, and domain folders group the rest:
- Clang sources sit at the target root, and public headers, module maps, and API notes in its `include/`
- Header-only C modules are `.systemLibrary` targets at their module map folder
- `Localizable.xcstrings` sits in the target displaying its strings
- Shaders sit in the target's `Metal/` folder, which `Package.swift` excludes and `MetalShaderPlugin` compiles into the target's `default.metallib`
- `MetalShaderPlugin` also compiles the `.metal` files of each native module the target depends on directly
- `[target=<Name>]` rows of `MTL_MATH_MODE`, `MTL_MATH_FP32_FUNCTIONS`, and `MTL_ENABLE_DEBUG_INFO` in `xcode.xcconfig` override `.config/metal.cfg`
- Each module declares one `@ErrorStorage` error over an `@ErrorReason` enum, conforming to `Encoding`'s `DomainError` or `ClassifyingError`

## [04]-[VISIBILITY]

Access levels and imports draw each target's surface:
- `public` marks entry points and types clients name, `package` declarations other targets use, and `internal` the rest
- `public import` serves modules whose types public signatures name, and `internal import` implementation dependencies
- Clients naming a native type import its layout or `DarwinC` product directly

## [05]-[ENFORCEMENT]

`Package.swift` settings and `app.xcconfig` rows refuse these forms:

| [INDEX] | [CHECK]                         | [REFUSES]                                                     | [SOURCE]                         |
| :-----: | :------------------------------ | :------------------------------------------------------------ | :------------------------------- |
|  [01]   | `InternalImportsByDefault`      | Public signatures naming an internally imported type          | `swiftSettings`                  |
|  [02]   | `MemberImportVisibility`        | Members of modules a file does not import                     | `swiftSettings`                  |
|  [03]   | `ExplicitSendable`              | Public types without a `Sendable` decision                    | `swiftSettings`                  |
|  [04]   | `StrictLanguageFeatures`        | Unrecognized or misspelled feature flags                      | `swiftSettings`                  |
|  [05]   | `NoUseUnstructuredThrowingTask` | Throwing `Task { }` bodies with an unread error               | `swiftSettings`                  |
|  [06]   | `.strictMemorySafety()`         | Unsafe constructs without an `unsafe` marker                  | `swiftSettings`                  |
|  [07]   | `UntypedThrows`                 | Untyped throws in library, executable, macro, and app targets | `moduleSettings`, `app.xcconfig` |
