# [SWIFT]

Covers the types Swift's Clang importer gives a C module, set by API notes with its headers unchanged, and Swift functions C calls.

## [01]-[MODULE]

Folder `include/` holds headers, `module.modulemap`, and `<Module>.apinotes`:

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
- Name: ImageStatus
  EnumKind: CFClosedEnum
- Name: Image
  SwiftImportAs: reference
  SwiftRetainOp: image_retain
  SwiftReleaseOp: image_release
  SwiftConformsTo: Swift.Sendable
Functions:
- Name: image_create
  Parameters:
  - Position: 1
    NoEscape: true
    BoundsSafety:
      Kind: counted_by
      BoundedBy: count
- Name: image_invert
  SwiftName: 'Image.invert(self:)'
- Name: image_observe
  SwiftName: 'Image.observe(self:_:_:_:_:)'
  Parameters:
  - Position: 1
    Type: 'void (* _Nonnull __attribute__((swift_attr("@Sendable"))))(void * _Nullable, uint64_t)'
  - Position: 2
    Type: 'void (* _Nonnull __attribute__((swift_attr("@Sendable"))))(void * _Nullable)'
- Name: image_unobserve
  SwiftName: 'Image.unobserve(self:_:)'
```

- SwiftPM targets keep a `module.modulemap` of their own beside the notes, as a generated module map drops the notes with no message
- Notes naming no declaration change nothing and print nothing, so the synthesized interface is the check
- Notes files added after a module's first build change nothing until its `<Module>-*.pcm` files under `-module-cache-path` are deleted

## [02]-[DECLARATIONS]

| [INDEX] | [C_DECLARATION]                    | [WITHOUT_NOTES]                               | [NOTES]                                        |
| :-----: | :--------------------------------- | :-------------------------------------------- | :--------------------------------------------- |
|  [01]   | Enum of one version                | Struct, its constants global                  | `EnumKind: CFClosedEnum`, a `@frozen enum`     |
|  [02]   | Enum a later version adds cases to | Struct, its constants global                  | `EnumKind: CFEnum`, an open enum               |
|  [03]   | Bit set                            | Struct, its constants global                  | `EnumKind: CFOptions`, an `OptionSet`          |
|  [04]   | Incomplete struct with `_retain`   | `OpaquePointer`, as every other one           | `SwiftImportAs: reference`, a counted class    |
|  [05]   | That object, locking its own state | Class, not `Sendable`                         | `SwiftConformsTo: Swift.Sendable`              |
|  [06]   | Function returning that object     | Warning, retained for Create Rule names alone | `SwiftReturnOwnership: retained`, `unretained` |
|  [07]   | Pointer and count read in its call | `UnsafePointer` and `Int`                     | `NoEscape`, `BoundsSafety`, a `Span` overload  |
|  [08]   | Callback run on another thread     | Trap in a closure of `@MainActor` code        | `Type` with `swift_attr("@Sendable")`          |
|  [09]   | Function over an object            | Global function                               | `SwiftName: 'Type.method(self:_:)'`            |

- `CFClosedEnum` fits an enum whose clients compare digests with their library, as an unnamed value ends the Swift process
- Out parameters hand Swift one reference that ARC ends, and a borrowed object written to one is freed early
- `@Sendable` holds on a parameter or a struct field, and a function pointer `typedef` drops it
- `BoundsSafety` without `NoEscape` gives an `UnsafeBufferPointer` overload
- Aggregates with a `_Nonnull` pointer field import with no zero initializer, so a field the caller sets after `size` stays `_Nullable`

## [03]-[CALLER]

Swift callers set an aggregate's `size`, pass a `Span` where notes bound a pointer, and throw a status inside an error type of their own:

```swift
import Image

struct ImageFailure: Error {
    let status: ImageStatus
}

extension Image {
    static func make(_ bytes: Span<UInt8>) throws(ImageFailure) -> Image {
        var options = ImageOptions()
        options.size = UInt32(MemoryLayout<ImageOptions>.size)
        options.width = UInt32(bytes.count)
        options.height = 1
        var image: Image?
        let status = image_create(&options, bytes, &image)
        guard status == .success, let image else { throw ImageFailure(status: status) }
        return image
    }
}
```

`extension ImageStatus: @retroactive Error {}` warns in each file importing Foundation, which bridges the conformance to `NSError`.

## [04]-[EXPORTS]

Swift implements a C header's function under the compiler's check of its signature, and C++ calls it as any C function:

```swift
import Levels

@c @implementation
public func level_twice(_ value: Int32) -> Int32 { value * 2 }
```

`@c` functions without a header of their own are declared in the file `-emit-clang-header-path` names, which C, C++, and Objective-C++ include.
