# [SWIFT]

Covers Swift import of a freestanding C23 module, API notes customization, and Swift `@c` functions called by C, C++, and Objective-C++.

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

- SwiftPM targets keep a `module.modulemap` beside the notes, as a generated module map drops the notes with no diagnostic
- Notes naming no declaration change nothing and print nothing, so `swift-synthesize-interface` is the check
- When notes change, synthesize using a fresh module-cache path to rule out stale compiled modules

## [02]-[DECLARATIONS]

| [INDEX] | [C_DECLARATION]                        | [WITHOUT_NOTES]                               | [NOTES]                                        |
| :-----: | :------------------------------------- | :-------------------------------------------- | :--------------------------------------------- |
|  [01]   | Enum of one version                    | Struct, its constants global                  | `EnumKind: CFClosedEnum`, a `@frozen enum`     |
|  [02]   | Enum a later version adds cases to     | Struct, its constants global                  | `EnumKind: CFEnum`, an open enum               |
|  [03]   | Bit set (`__attribute__((flag_enum))`) | OptionSet                                     | `EnumKind: CFOptions`, an `OptionSet`          |
|  [04]   | Incomplete struct with `_retain`       | `OpaquePointer`, as every other one           | `SwiftImportAs: reference`, a counted class    |
|  [05]   | Sendable reference object              | Class, not `Sendable`                         | `SwiftConformsTo: Swift.Sendable`              |
|  [06]   | Function returning that object         | Warning, retained for Create Rule names alone | `SwiftReturnOwnership: retained`, `unretained` |
|  [07]   | Pointer and count read in its call     | `UnsafePointer` and `Int`                     | `NoEscape`, `BoundsSafety`, a `Span` overload  |
|  [08]   | Callback run on another thread         | Trap in a closure of `@MainActor` code        | `Type` with `swift_attr("@Sendable")`          |
|  [09]   | Function over an object                | Global function                               | `SwiftName: 'Type.method(self:_:)'`            |

- `CFClosedEnum` fits an enum closed to additional values; validate untrusted values before projecting them into Swift
- Out parameters hand Swift one reference that ARC ends, and a borrowed object written to one is freed early
- `@Sendable` holds on a parameter or a struct field, whereas a function pointer `typedef` drops it
- `BoundsSafety` without `NoEscape` gives an `UnsafeBufferPointer` overload in place of `Span`
- Aggregates with a `_Nonnull` pointer field import with no zero initializer, so a field set after `size` stays `_Nullable`

## [03]-[CALLER]

Swift callers import C23 modules via `internal import`, set an aggregate's `size`, pass `Span`, and throw a domain `*Error`:

```swift
internal import Image

struct ImageError: Error { let status: ImageStatus }

extension Image {
    static func make(_ bytes: Span<UInt8>) throws(ImageError) -> Image {
        guard let width = UInt32(exactly: bytes.count) else { throw ImageError(status: .invalid_argument) }
        var options = image_options(size: UInt32(MemoryLayout<image_options>.size), width: width, height: 1)
        var out: Image?
        let status = unsafe image_create(&options, bytes, &out)
        guard status == .success else { throw ImageError(status: status) }
        guard let out else { throw ImageError(status: .failed) }
        return out
    }
}
```

- `extension ImageStatus: @retroactive Error {}` warns in each file importing Foundation, which bridges the conformance to `NSError`

## [04]-[EXPORTS]

Swift implements C23 prototypes with `@c` and `@c @implementation` without enabling C++ interoperability:

```c
#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
[[gnu::nothrow]] int32_t level_twice(int32_t value);
[[gnu::nothrow]] void level_reset();
#ifdef __cplusplus
}
#endif
```

```swift
internal import LevelsABI

@c @implementation
public func level_twice(_ value: Int32) -> Int32 { value &* 2 }

@c @implementation
public func level_reset() {}

@c(level_clamp)
public func clampLevel(_ value: Int32, _ limit: Int32) -> Int32 { min(max(value, 0), max(limit, 0)) }
```

- `level_twice` uses wrapping arithmetic to define a result for every input
- `@c(symbol_name)` overrides the C symbol name and emits declarations to `-emit-clang-header-path` when no header exists
- `@c` rejects Core Foundation/Core Graphics class types (`CFStringRef`, `CGImageRef`); pass opaque `UnsafeRawPointer` via `Unmanaged`
