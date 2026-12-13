# [OWNERSHIP]

Unique noncopyable containers, `Span`/`RawSpan`/`OutputSpan`/`UTF8Span` and spans of one value, custom `~Escapable` lifetimes, `borrow`/`mutate` accessors, `Iterable` borrowing iteration, `discard self`, `System.Mach.Port`, and `.strictMemorySafety()`.

## [01]-[UNIQUE_CONTAINERS_AND_SPANS]

Standard library `UniqueBox<T>` and `UniqueArray<T>` own unique heap allocations without copy-on-write checks, while `Span<T>`, `RawSpan`, `MutableRawSpan`, `OutputSpan<T>`, and `UTF8Span` replace `UnsafeBufferPointer` with bounds-checked borrowed views:

```swift
func serialized(_ counts: [UInt16]) -> Data {
    withTemporaryAllocation(byteCount: counts.count * 2, alignment: 1) { (out: inout OutputRawSpan) in
        counts.forEach { out.append($0, as: UInt16.self, .bigEndian) }
        return out.bytes.withUnsafeBytes { bytes in unsafe Data(bytes) }
    }
}

func isASCII(_ bytes: Span<UInt8>) -> Bool { (try? UTF8Span(validating: bytes))?.isKnownASCII ?? false }
```

- `UniqueBox` payloads make a `~Copyable` enum recursive (`case node(UniqueBox<Tree>, UniqueBox<Tree>)`), as it refuses `indirect`
- `BasicContainers` adds fixed-capacity `RigidArray<T>` and its own `UniqueArray`, which shadows the standard library type in a file importing it
- `OutputSpan.finalize(for:)` ends a span over a raw buffer and returns its initialized count, which the buffer's owner deinitializes
- `RawSpan.load(fromByteOffset:as:_:)` reads `ConvertibleFromBytes` values at any alignment, with `.littleEndian` or `.bigEndian` fixing byte order
- `RawSpan.unsafeLoadUnaligned(fromByteOffset:as:)` reads other `BitwiseCopyable` structs under `unsafe` markers
- `MutableRawSpan.storeBytes(of:toByteOffset:as:_:)` and `OutputRawSpan.append(_:as:_:)` write `ConvertibleToBytes` values in a stated byte order
- `withTemporaryAllocation` takes stack memory up to 1024 bytes at 16-byte alignment, and heap memory past either limit
- `Span(ofOne: value)`, `MutableSpan(ofOne: &value)`, `RawSpan(bytesOf: value)`, and `MutableRawSpan(bytesOf: &value)` view one value with no `unsafe`
- Single-value spans replace `withUnsafeBytes(of:)`, `withUnsafeMutableBytes(of:)`, `withUnsafePointer(to:)`, `withUnsafeMutablePointer(to:)`
- `MutableSpan.updateAll(copying:)`, `updateSubrange(_:copying:)`, and `updateElements(startingAt:copyingAll:)` copy a run where an element loop stood
- `updateAll(moving:)` and `updateSubrange(_:moving:)` drain an `OutputSpan`, which moves `~Copyable` elements in place of copying them
- `Hasher.combine(bytes:)` takes a `RawSpan`, so hashing bytes needs no `withUnsafeBytes`

## [02]-[CUSTOM_NONESCAPABLE_LIFETIMES]

`~Escapable` binds a view type to an enclosing owner's scope so references never outlive backing storage in stored fields or escaping closures. Functions, methods, and properties returning a `~Escapable` value compile only under `-enable-experimental-feature Lifetimes`, and `@_lifetime(...)` states a dependency:

| [INDEX] | [ANNOTATION]                 | [CONTRACT]                                                          |
| :-----: | :--------------------------- | :------------------------------------------------------------------ |
|  [01]   | `@_lifetime(borrow source)`  | Result borrows `source`; `source` stays immutable across view scope |
|  [02]   | `@_lifetime(copy source)`    | Result inherits `source`'s existing lifetime dependency             |
|  [03]   | `@_lifetime(&target)`        | Result depends on an `inout` parameter's exclusive access           |
|  [04]   | `@_lifetime(target: copy s)` | Mutating call binds `target`'s lifetime to `s`                      |
|  [05]   | `@_lifetime(immortal)`       | Value backed by static storage valid for process duration           |

```swift
struct FrameSlice: ~Escapable {
    let bytes: RawSpan

    @_lifetime(copy self) func header(length: Int) -> RawSpan { bytes.extracting(first: length) }

    @_lifetime(copy self) func payload(after offset: Int) -> RawSpan { bytes.extracting(droppingFirst: offset) }
}
```

- Properties and methods without arguments on an `Escapable` owner infer `borrow self`, and a method with arguments or a `~Escapable` owner states it
- Memberwise `init` copies each stored view's dependency, and `extracting(first:)` and `extracting(droppingFirst:)` clamp to their span's length
- Generic helpers over `~Escapable` views constrain `where View: ~Escapable` because `Escapable` is implicit on unconstrained type parameters
- Named views hold their owner borrowed to scope end, past their last read, so read `rows.span[0]` inline or name a view in a `do` block
- `Ref<Value>` (`Copyable`, `~Escapable`) and `MutableRef<Value>` (`~Copyable`, `~Escapable`) bind single-value storage references

## [03]-[BORROWING_ITERATION_AND_INPLACE_ACCESSORS]

`borrow` and `mutate` accessors lend stored properties in place, and `Iterable` containers iterate noncopyable or large elements without retain, release, or copy traffic:

```swift
struct SegmentTable: ~Copyable {
    private var entries: [Int64]
    private var head: Int64

    init(entries: [Int64], head: Int64) { (self.entries, self.head) = (entries, head) }

    var allEntries: [Int64] { borrow { entries } }
    var headSlot: Int64 {
        borrow { head }
        mutate { &head }
    }
}
```

- `borrow` accessors return read-only projections of stored properties directly without coroutine frame allocation
- `borrow` and `mutate` serve properties and subscripts, returning a stored property or another accessor's projection (`&rows[i]` over `UniqueArray`)
- `Array` and `InlineArray` elements fail as `invalid return value from a borrow accessor` at compile time, which `-typecheck` misses
- Key paths to a `borrow`-accessor property (`\Root.value`, `map(\.value)`, `@dynamicMemberLookup`) crash the compiler; read it in a closure
- `BorrowingIteratorProtocol.nextSpan(maxCount:)` hands a batch kernel contiguous chunks, and an empty chunk ends iteration
- Iterators over `rows.span` fail as `lifetime-dependent variable escapes its scope`, so `let span = rows.span` comes first
- `extension Container: Copyable where Element: Copyable {}` restores copyability conditionally on generic `~Copyable` containers
- Unbound method references on a `~Copyable` type (`Handle.read`) fail to compile; pass a closure (`{ $0.read() }`)
- Subscript parameters take `borrowing`, `consuming`, and `inout` as function parameters do, and a `~Copyable` key states one of them
- `Optional`, `Result`, `InlineArray`, `UniqueBox`, and `UniqueArray` hold `~Copyable` values, which `Array`, `Dictionary`, and tuples refuse
- `AsyncStream` elements refuse them too, so a handle crosses one in a `final class` over `Mutex<Handle?>` that its reader empties by `take()`

## [04]-[TRIVIAL_DISCARD_AND_RESOURCE_TEARDOWN]

Noncopyable owners holding trivial scalar descriptors (`Int32`, `FileDescriptor`, `mach_port_name_t`) suppress `deinit` in consuming transfer methods via `discard self`. Owners holding class references or CoreFoundation handles store an `Optional` field cleared via `take()` before transfer:

```swift
struct OwnedFileDescriptor: ~Copyable, Sendable {
    private let descriptor: FileDescriptor

    init(path: FilePath) throws(Errno) {
        self.descriptor = try Result { try FileDescriptor.open(path, .readOnly) }.mapError { $0 as? Errno ?? .ioError }.get()
    }

    consuming func intoRaw() -> FileDescriptor {
        let raw = descriptor
        discard self
        return raw
    }

    deinit { try? descriptor.close() }
}
```

- `discard self` requires all stored properties to be trivially destroyed (`BitwiseCopyable` scalars or non-managed handles)
- `MutateAndConsumeInDeinit` lets `deinit` mutate and `consume` stored fields, where an `Optional` field stood only for `deinit` to `take()`
- `deinit` still never consumes `self` whole, so a transfer out of an owner stays a `consuming` method
- `take()` and `exchange(_:with:)` move a `~Copyable` value out of a stored property, which a plain read refuses, and neither is atomic
- Keep an owner alive through suspension with `defer { extendLifetime(owner) }` in the async scope
- SIL ownership verification (`swiftc -O -emit-sil`) catches move-after-consume and partial-move violations missed by `-typecheck`

## [05]-[DARWIN_MACH_PORTS_AND_LINEAR_RIGHTS]

`Mach.Port<RightType>` of `System` owns one Darwin port right as a `~Copyable` value that frees it in `deinit`, and a receive right holds a kernel guard, so a stray free kills the process at its call:

```swift
func withSendRight<Output>(to port: borrowing Mach.Port<Mach.ReceiveRight>, _ body: (mach_port_name_t) -> Output) -> Output {
    port.makeSendRight().withBorrowedName(body: body)
}
```

- `withBorrowedName` lends a name for its closure alone, as a name returned from it can belong to another port once its right is freed
- `makeSendRight()` and `makeSendOnceRight()` derive rights from a receive right, and `copySendRight()` throws `deadName` once its receiver is gone
- `unguardAndRelinquish()` hands a C call a plain receive name with no `deinit` after it
- `relinquish()` on a receive right returns its name still guarded beside its context, and freeing that name without the context kills the process

## [06]-[STRICT_MEMORY_SAFETY_AND_DIAGNOSE]

`.strictMemorySafety()` reports each expression using an unsafe type or member without `unsafe`, and `@safe` on a declaration states that its callers cannot misuse the memory inside:

| [INDEX] | [SHAPE]                                    | [ANNOTATION]                                            |
| :-----: | :----------------------------------------- | :------------------------------------------------------ |
|  [01]   | C call over a pointer, `unsafeDowncast`    | `unsafe` ahead of its expression                        |
|  [02]   | Closure passed to `withUnsafeMutableBytes` | `unsafe` inside its body, none ahead of the call        |
|  [03]   | Binary operator or `??`                    | Leading `unsafe` over both sides, refused on right side |
|  [04]   | Type storing a pointer                     | `@safe` where callers cannot misuse it, else `@unsafe`  |

```swift
@safe struct MappedFile: ~Copyable {
    private let region: UnsafeRawBufferPointer

    init(_ descriptor: FileDescriptor, count: Int) throws(Errno) {
        unsafe region =
            switch unsafe mmap(nil, count, PROT_READ, MAP_PRIVATE, descriptor.rawValue, 0) {
            case let base? where unsafe base != MAP_FAILED: unsafe UnsafeRawBufferPointer(start: base, count: count)
            case .some, nil: throw Errno(rawValue: errno)
            }
    }

    func withBytes<Output, Failure: Error>(_ body: (RawSpan) throws(Failure) -> Output) throws(Failure) -> Output { try body(unsafe region.bytes) }

    deinit { unsafe munmap(UnsafeMutableRawPointer(mutating: region.baseAddress), region.count) }
}
```

- Needless `unsafe` fails as `UnnecessaryUnsafe`, over `count` of a pointer buffer included
- Bodies under `@safe` mark their unsafe expressions as any other does, and a signature without an unsafe type needs no `@safe`
- `UnsafeRawBufferPointer` and `OpaquePointer` values take `unsafe` to pass, return, or store, with no dereference involved
- `@diagnose(<GroupID>, as: <error|warning|ignored>, reason: "<text>")` tunes warning groups per declaration (`reason:` forbids interpolation)
- Diagnostics print their group after the message (`[#StrictMemorySafety]`), the identifier `@diagnose` and `.treatWarning` take
