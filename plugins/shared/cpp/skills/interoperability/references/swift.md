# [SWIFT]

Covers C modules in Swift and Swift functions callable through a C ABI.

## [01]-[MODULE]

Place `module.modulemap` beside the public headers. The Image module uses the declarations in [C API](c-api.md):

```text
module Image {
    header "image.h"
}
```

Apply refinements to the original declarations when every reader accepts their Clang attributes. Place refinements for external headers or other readers in `<Module>.apinotes` beside the module map:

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
Enumerators:
- { Name: image_status_invalid_argument, SwiftName: invalidArgument }
- { Name: image_status_out_of_memory, SwiftName: outOfMemory }
Functions:
- Name: image_create
  Parameters: [{ Position: 1, NoEscape: true, BoundsSafety: { Kind: counted_by, BoundedBy: count } }]
- Name: image_unobserve
  SwiftName: 'Image.unobserve(self:_:)'
```

Keep an explicit module map in SwiftPM so the importer discovers adjacent API notes. Unmatched notes can pass silently. Use `swift-synthesize-interface` with the client's target, SDK, module search paths and importer flags to see the resulting declarations.

## [02]-[DECLARATIONS]

| [INDEX] | [DECLARATION]                  | [PLAIN_IMPORT]               | [HEADER]                         | [NOTES]                             |
| :-----: | :----------------------------- | :--------------------------- | :------------------------------- | :---------------------------------- |
|  [01]   | Closed set of cases            | Struct, its constants global | `enum_extensibility(closed)`     | `EnumKind: CFClosedEnum`            |
|  [02]   | Enum open to new cases         | Struct, its constants global | `enum_extensibility(open)`       | `EnumKind: CFEnum`                  |
|  [03]   | Bit set                        | Struct, its constants global | `flag_enum`                      | `EnumKind: CFOptions`               |
|  [04]   | Incomplete struct, counted     | `OpaquePointer`              | `swift_attr("import_reference")` | `SwiftImportAs: reference`          |
|  [05]   | Reference object safe to share | Class, not `Sendable`        | `swift_attr("@Sendable")`        | `SwiftConformsTo: Swift.Sendable`   |
|  [06]   | Function returning that object | Warning on its ownership     | `swift_attr("returns_retained")` | `SwiftReturnOwnership: retained`    |
|  [07]   | Pointer and count for one call | `UnsafePointer` and `Int`    | `__counted_by`, `__noescape`     | `BoundsSafety`, `NoEscape`          |
|  [08]   | Callback run on another thread | C calling convention         | `swift_attr("@Sendable")`        | `Type` holding that attribute       |
|  [09]   | Function over an object        | Global function              | `swift_name`                     | `SwiftName: 'Type.method(self:_:)'` |

- Enumerators lose a prefix matching the enum's name in the same case. State a Swift name where the prefix stays or the remainder reads wrong
- Enums imported as a struct take no `Type.member` name on a case, and the importer prints no diagnostic for one
- Functions with `swift_name` and no parameters declare `(void)`, as Clang drops the attribute from a `()` declaration before C23
- Bit sets import as an `OptionSet` with `[]` in place of a zero constant, which needs no name
- Unannotated functions returning reference-counted objects import as retained for Create Rule names alone
- Use `CFClosedEnum` when the producer guarantees that every value is a declared case
- `image_create` transfers one owned reference through its output slot. Return ownership attributes describe direct results
- `@Sendable` holds on a parameter or a struct field, whereas a function pointer `typedef` drops it
- With safe interop wrappers enabled, a counted pointer to const elements gets a `Span` overload for a nonescaping borrow and an `UnsafeBufferPointer` overload otherwise
- Use a nonisolated C callback and hop before accessing actor-isolated state. Calling an isolated closure on the wrong executor can trap
- Aggregates with a `_Nonnull` pointer field import without a zero initializer. Initialize all required fields together

## [03]-[CALLER]

This caller uses the overload generated with `-enable-experimental-feature SafeInteropWrappers`. The importer derives `count` from the span. The caller supplies the options layout size and reads the output only on success.

```swift
internal import Image

struct ImageError: Error { let status: ImageStatus }

extension Image {
    static func make(_ bytes: Span<UInt8>) throws(ImageError) -> Image {
        let width = switch UInt32(exactly: bytes.count) {
        case let width?: width
        case nil: throw ImageError(status: .invalidArgument)
        }
        var options = image_options(size: UInt32(MemoryLayout<image_options>.size), width: width, height: 1)
        var out: Image?
        let status = unsafe image_create(&options, bytes, &out)
        return switch status {
        case .success:
            switch out {
            case let image?: image
            case nil: throw ImageError(status: .failed)
            }
        default: throw ImageError(status: status)
        }
    }
}
```

## [04]-[EXPORTS]

Use `@c @implementation` for a function declared by an imported C header and `@c` for a standalone export. Use `swift:swift-coding` for types an exported signature accepts.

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

- Declare Core Foundation parameters and results with their own types and `CF_RETURNS_RETAINED` on each owned result or output slot
- Give each opaque handle to a Swift object a close function, and state in the header which call ends its ownership
