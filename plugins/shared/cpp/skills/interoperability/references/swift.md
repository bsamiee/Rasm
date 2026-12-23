# [SWIFT]

Covers C modules in Swift and Swift functions callable through a C ABI.

## [01]-[MODULE]

Place `module.modulemap` beside a target's public headers. Where every reader of a header parses it with Clang, state refinements on its declarations:

```text
module Image {
    header "image.h"
    export *
}
```

```c
typedef enum __attribute__((enum_extensibility(closed), swift_name("ImageStatus"))) image_status : uint32_t { image_status_success, image_status_failed } image_status;
typedef struct __attribute__((swift_name("Image"), swift_attr("import_reference"), swift_attr("retain:image_retain"), swift_attr("release:image_release"))) image image;
image* _Nullable image_make(void) __attribute__((swift_attr("returns_retained")));
void image_unobserve(image* handle, uint64_t token) __attribute__((swift_name("Image.unobserve(self:_:)")));
```

Refinements for external headers, or headers with readers refusing Clang attributes, go in `<Module>.apinotes` beside the module map:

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

Keep an explicit module map in SwiftPM so the importer discovers adjacent API notes; CMake packages list both files in a non-compiled `clang_module` file set so header verification skips them. `swift-synthesize-interface` with a fresh cache and the client's target, SDK, and importer flags prints the imported Swift interface, and API notes matching no declaration pass silently.

```bash
xcrun swift-synthesize-interface -module-name Image -I . -Xcc -std=c2y \
    -module-cache-path "${module_cache}" -sdk "${ xcrun --sdk macosx --show-sdk-path;}" -target "${swift_target}"
```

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

Use `@c @implementation` for a function declared by an imported C header and `@c` for a standalone export. Use `swift:coding` for types an exported signature accepts.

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
