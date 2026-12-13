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
- Suites are `<Target>Tests` targets under `tests/libs/swift/<category>/<Target>/`

## [03]-[TARGET_LAYOUT]

Target roots hold root types, and domain folders group the rest:
- Clang sources sit at the target root, and public headers, module maps, and API notes in its `include/`
- Header-only C modules are `.systemLibrary` targets at their module map folder
- `Localizable.xcstrings` sits in the target displaying its strings
- Shaders sit in the target's `Metal/` folder, which `Package.swift` excludes and `MetalShaderPlugin` compiles into the target's `default.metallib`
- `Metal/Inputs.xcfilelist` adds shared shader folders to a target, and `Metal/metal.rsp` sets its compiler options
- Each target declares its errors beside the operations throwing them, over `DomainError` and `ErrorReason` in `Encoding`'s `Error/` folder

## [04]-[VISIBILITY]

Access levels and imports draw each target's surface:
- `public` marks entry points and types clients name, `package` declarations other targets use, and `internal` the rest
- `public import` serves modules whose types public signatures name, and `internal import` implementation dependencies
- Clients naming a native type import its layout or `DarwinC` product directly

## [05]-[ENFORCEMENT]

| [INDEX] | [CHECK]                    | [REFUSES]                                            | [SOURCE]                        |
| :-----: | :------------------------- | :--------------------------------------------------- | :------------------------------ |
|  [01]   | `InternalImportsByDefault` | Public signatures naming an internally imported type | `Package.swift` `swiftSettings` |
|  [02]   | `MemberImportVisibility`   | Members of modules a file does not import            | `Package.swift` `swiftSettings` |
