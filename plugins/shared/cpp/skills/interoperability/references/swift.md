# [SWIFT]

Covers the types Swift's Clang importer gives a C module, set by API notes with its headers unchanged.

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

- SwiftPM targets keep a `module.modulemap` of their own beside the notes, as a generated map drops notes with no message
- `swift-synthesize-interface` prints the result, and a name no header declares changes nothing and prints nothing
- Cached modules track the notes file they were built with, and one added later changes nothing until a header changes
- `-module-cache-path` naming an empty folder rebuilds a module with notes added after its first build

## [02]-[DECLARATIONS]

| [INDEX] | [C_DECLARATION]                       | [WITHOUT_NOTES]                     | [NOTES]                                        |
| :-----: | :------------------------------------ | :---------------------------------- | :--------------------------------------------- |
|  [01]   | Enum of one version                   | Struct, its constants global        | `EnumKind: CFClosedEnum`, a `@frozen enum`     |
|  [02]   | Enum a later version adds cases to    | Struct, its constants global        | `EnumKind: CFEnum`, an open enum               |
|  [03]   | Bit set                               | Struct, its constants global        | `EnumKind: CFOptions`, an `OptionSet`          |
|  [04]   | Incomplete struct with `_retain`      | `OpaquePointer`, as every other one | `SwiftImportAs: reference`, a counted class    |
|  [05]   | Function returning that object        | Leak of a created object, warned    | `SwiftReturnOwnership: retained`, `unretained` |
|  [06]   | Pointer and count read in its call    | `UnsafePointer` and `Int`           | `NoEscape`, `BoundsSafety`, a `Span` overload  |
|  [07]   | Callback run on another thread        | Trap in a `@MainActor` closure      | `Type` with `swift_attr("@Sendable")`          |
|  [08]   | Function over an object               | Global function                     | `SwiftName: 'Type.method(self:_:)'`            |
|  [09]   | Incomplete struct with one `_destroy` | `OpaquePointer`                     | `SwiftCopyable: false`, `SwiftDestroyOp`       |

- `CFClosedEnum` serves an enum whose reader compares digests with its library, as an unnamed value ends the Swift process
- `@Sendable` stays in effect on a parameter or a struct field, and a function pointer `typedef` drops it
- `BoundsSafety` without `NoEscape` gives an `UnsafeBufferPointer` overload, and a returned pointer keeps its pointer type
- Objects created through an out parameter arrive with one reference ARC ends
- Reference types imported from C take no `===`, as they conform to no `AnyObject`
- Noncopyable types returned by value from a C function crash, and cross through an out parameter written once, as a second write leaks the first
- Headers no binding generator reads can spell `SWIFT_SHARED_REFERENCE` and `SWIFT_RETURNS_RETAINED` of `<swift/bridging>` in place of notes

## [03]-[CALLER]

Results of a C entry become one `Result` at the module's overlay, and imported enums print their type name alone in place of a case:

```swift
import Image

extension Image {
    static func make(_ bytes: Span<UInt8>) -> Result<Image, ImageStatus> {
        var options = ImageOptions()
        options.size = UInt32(MemoryLayout<ImageOptions>.size)
        options.width = UInt32(bytes.count)
        options.height = 1
        var image: Image?
        let status = image_create(&options, bytes, &image)
        return switch (status, image) {
            case (.success, let image?): .success(image)
            case (let status, _): .failure(status)
        }
    }
}

extension ImageStatus: @retroactive Error {}
```

## [04]-[EXPORTS]

Swift implements a C header's function under the compiler's check of its signature, and C++ calls it as any C function:

```swift
import Levels

@c @implementation
public func level_twice(_ value: Int32) -> Int32 { value * 2 }
```

`@c` functions without a header of their own are declared in the file `-emit-clang-header-path` names, which C, C++, and Objective-C++ include.
