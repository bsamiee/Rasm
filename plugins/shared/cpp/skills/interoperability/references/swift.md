# [SWIFT]

Covers C modules in Swift and Swift functions callable through a C ABI.

## [01]-[MODULE]

Place `module.modulemap` and `<Module>.apinotes` beside a target's public headers:

```text
module Image {
    header "image.h"
    export *
}
```

```yaml
---
Name: Image
Tags:
- Name: image_status
  SwiftName: ImageStatus
  EnumKind: CFClosedEnum
- Name: image
  SwiftName: Image
  SwiftImportAs: reference
  SwiftRetainOp: image_retain
  SwiftReleaseOp: image_release
  SwiftConformsTo: Swift.Sendable
Functions:
- Name: image_create
  Parameters: [{ Position: 1, NoEscape: true, BoundsSafety: { Kind: counted_by, BoundedBy: count } }]
- Name: image_unobserve
  SwiftName: 'Image.unobserve(self:_:)'
```

Keep an explicit module map in SwiftPM so the importer discovers adjacent API notes; CMake packages list `module.modulemap` and `<Module>.apinotes` in a non-compiled `clang_module` file set so header verification skips them. `swift-synthesize-interface` with a fresh cache and the client's target, SDK, and importer flags prints the imported Swift interface, and API notes matching no declaration pass silently.

```bash
xcrun swift-synthesize-interface -module-name Image -I . -Xcc -std=c2y \
    -module-cache-path "${module_cache}" -sdk "${ xcrun --sdk macosx --show-sdk-path;}" -target "${swift_target}"
```

## [02]-[DECLARATIONS]

| [INDEX] | [C_DECLARATION]                        | [WITHOUT_NOTES]                               | [NOTES]                                        |
| :-----: | :------------------------------------- | :-------------------------------------------- | :--------------------------------------------- |
|  [01]   | Closed set of cases                    | Struct, its constants global                  | `EnumKind: CFClosedEnum`, a `@frozen enum`     |
|  [02]   | Enum open to new cases                 | Struct, its constants global                  | `EnumKind: CFEnum`, an open enum               |
|  [03]   | Bit set (`__attribute__((flag_enum))`) | OptionSet                                     | `EnumKind: CFOptions`, an `OptionSet`          |
|  [04]   | Incomplete struct with retain/release  | `OpaquePointer`                               | `SwiftImportAs: reference`, a counted class    |
|  [05]   | Sendable reference object              | Class, not `Sendable`                         | `SwiftConformsTo: Swift.Sendable`              |
|  [06]   | Function returning that object         | Warning, retained for Create Rule names alone | `SwiftReturnOwnership: retained`, `unretained` |
|  [07]   | Pointer and count read in its call     | `UnsafePointer` and `Int`                     | `NoEscape`, `BoundsSafety`, a `Span` overload  |
|  [08]   | Callback run on another thread         | C calling convention                          | `Type` with `swift_attr("@Sendable")`          |
|  [09]   | Function over an object                | Global function                               | `SwiftName: 'Type.method(self:_:)'`            |

- `CFClosedEnum` fits an enum closed to additional values; validate untrusted values before projecting them into Swift
- `UnsafeMutablePointer<Image?>` outputs receive owned references. Retain a borrowed result before writing it into the slot
- `@Sendable` holds on a parameter or a struct field, whereas a function pointer `typedef` drops it
- `BoundsSafety` without `NoEscape` gives an `UnsafeBufferPointer` overload in place of `Span`
- Use a nonisolated C callback and hop before accessing actor-isolated state. Calling an isolated closure on the wrong executor can trap
- Aggregates with a `_Nonnull` pointer field import without a zero initializer. Initialize all required fields together

## [03]-[CALLER]

Set the layout size from the imported type, pass the buffer as a `Span`, and translate the returned status at the call site.

```swift
internal import Image

struct ImageError: Error { let status: ImageStatus }

extension Image {
    static func make(_ bytes: Span<UInt8>) throws(ImageError) -> Image {
        let width = switch UInt32(exactly: bytes.count) {
        case let width?: width
        case nil: throw ImageError(status: .invalid_argument)
        }
        var options = image_options(size: UInt32(MemoryLayout<image_options>.size), width: width, height: 1)
        var out: Image?
        let status = unsafe image_create(&options, bytes, &out)
        return switch (status, out) {
        case (.success, let image?): image
        case (.success, nil): throw ImageError(status: .failed)
        case (let failure, _): throw ImageError(status: failure)
        }
    }
}
```

## [04]-[EXPORTS]

Use `@c @implementation` for a function declared by an imported C header and `@c` for a standalone export.

```c
#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
[[gnu::nothrow]] int32_t level_twice(int32_t value);
#ifdef __cplusplus
}
#endif
```

```swift
internal import LevelsABI

@c @implementation
public func level_twice(_ value: Int32) -> Int32 { value &* 2 }

@c(level_clamp)
public func clampLevel(_ value: Int32, _ limit: Int32) -> Int32 { min(max(value, 0), max(limit, 0)) }
```

- Use `-emit-clang-header-path` to generate prototypes for standalone exports
- Use C-representable types in `@c` signatures. Pass Swift or Core Foundation object handles as opaque pointers and state their ownership
