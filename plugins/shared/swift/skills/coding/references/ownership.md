# [OWNERSHIP]

Unique noncopyable containers, `Span`/`RawSpan`/`OutputSpan`/`UTF8Span`, custom `~Escapable` lifetimes, `borrow`/`mutate` accessors, `Iterable` borrowing iteration, `discard self`, `System.Mach.Port`, and `.strictMemorySafety()`. Use `../SKILL.md` for `InlineArray` and typestate `Cart<Stage>` basics.

## [01]-[UNIQUE_CONTAINERS_AND_SPANS]

`UniqueBox<T>`, `UniqueArray<T>`, and `RigidArray<T>` (`BasicContainers`) own unique heap allocations without copy-on-write checks, while `Span<T>`, `RawSpan`, `MutableRawSpan`, `OutputSpan<T>`, and `UTF8Span` replace `UnsafeBufferPointer` with bounds-checked borrowed views:

```swift
func serializeTileCounts(_ counts: [UInt16]) -> Data {
    withTemporaryAllocation(of: UInt8.self, capacity: counts.count * 2) { (out: inout OutputSpan<UInt8>) in
        counts.forEach { count in
            out.append(UInt8(truncatingIfNeeded: count >> 8))
            out.append(UInt8(truncatingIfNeeded: count))
        }
        return out.span.withUnsafeBytes { bytes in unsafe Data(bytes) }
    }
}

func isValidASCII(_ utf8Bytes: Span<UInt8>) -> Bool? {
    (try? UTF8Span(validating: utf8Bytes))?.isKnownASCII
}
```

- `OutputSpan.finalize(for:)` and `OutputRawSpan.finalize(for:)` freeze initialized capacity into a read-only span for safe byte extraction
- `RawSpan.load(fromByteOffset:as:_:)` reads `ConvertibleFromBytes` values at any alignment, with `.littleEndian` or `.bigEndian` fixing byte order
- `RawSpan.unsafeLoadUnaligned(fromByteOffset:as:)` reads other `BitwiseCopyable` structs under `unsafe` markers
- `MutableRawSpan.storeBytes(of:toByteOffset:as:_:)` writes `ConvertibleToBytes` values with compile-time byte-order selection
- `withTemporaryAllocation(of:capacity:_:)` stack-promotes bounded scratch buffers when capacity fits ABI stack limits
- Pass large `InlineArray<N, T>` (`[N of T]`) values `borrowing` or `inout` to prevent unintended bitwise copies

## [02]-[CUSTOM_NONESCAPABLE_LIFETIMES]

`~Escapable` binds a view type to an enclosing owner's scope so references never outlive backing storage in stored fields or escaping closures. Authoring custom `~Escapable` types with explicit dependencies uses `-enable-experimental-feature Lifetimes` and `@_lifetime(...)`:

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

    @_lifetime(copy bytes)
    init(_ bytes: RawSpan) { self.bytes = bytes }

    @_lifetime(copy self)
    func header(length: Int) -> RawSpan { bytes.extracting(first: min(length, bytes.byteCount)) }

    @_lifetime(copy self)
    func payload(after offset: Int) -> RawSpan { bytes.extracting(droppingFirst: min(offset, bytes.byteCount)) }
}
```

- Single-source projections infer `@_lifetime(borrow self)`; multi-parameter returns require explicit `@_lifetime` clauses on parameters
- Generic helpers over `~Escapable` views constrain `where View: ~Escapable` because `Escapable` is implicit on unconstrained type parameters
- Mutating a backing container while a `~Escapable` slice stays live fails SIL lifetime diagnostics; derive a fresh view after mutation
- `Ref<Value>` (`Copyable`, `~Escapable`) and `MutableRef<Value>` (`~Copyable`, `~Escapable`) bind single-value storage references across hot paths

## [03]-[BORROWING_ITERATION_AND_INPLACE_ACCESSORS]

Swift 6.4 `Iterable` and `BorrowingIteratorProtocol` expose batched span iteration (`nextSpan(maxCount:)`) so noncopyable or large elements iterate without ARC retain/release traffic or temporary copies:

```swift
struct SegmentTable: ~Copyable {
    private var entries: [Int64]
    private var head: Int64
    init(entries: [Int64], head: Int64) { self.entries = entries; self.head = head }

    var allEntries: [Int64] { borrow { entries } }
    var headSlot: Int64 {
        borrow { head }
        mutate { &head }
    }

    func sum(maxBatch: Int) -> Int64 {
        let span = entries.span
        var iterator = span.makeBorrowingIterator()
        var total: Int64 = 0
        while case let chunk = iterator.nextSpan(maxCount: maxBatch), !chunk.isEmpty {
            for index in chunk.indices { total &+= chunk[index] }
        }
        return total
    }
}
```

- `borrow` accessors return read-only projections of stored properties directly without coroutine frame allocation
- `mutate` accessors pair with `borrow` and return stored or `borrow`-accessor properties (`borrow { head } mutate { &head }`), not subscripts
- Bind `let span = entries.span` before `span.makeBorrowingIterator()` so the `~Escapable` iterator outlives no temporary span or `@escaping` closure
- `extension Container: Copyable where Element: Copyable {}` restores copyability conditionally on generic `~Copyable` containers
- `Optional`, `Result`, `InlineArray`, `UniqueBox`, and `UniqueArray` hold `~Copyable` values; `Array` and tuples reject them

## [04]-[TRIVIAL_DISCARD_AND_RESOURCE_TEARDOWN]

Noncopyable owners holding trivial scalar descriptors (`Int32`, `FileDescriptor`, `mach_port_name_t`) suppress `deinit` in consuming transfer methods via `discard self`. Owners holding class references or CoreFoundation handles store an `Optional` field cleared via `take()` before transfer:

```swift
struct OwnedFileDescriptor: ~Copyable, Sendable {
    private let descriptor: FileDescriptor

    init(path: FilePath) throws(Errno) {
        do { self.descriptor = try FileDescriptor.open(path, .readOnly) }
        catch let code as Errno { throw code }
        catch { throw .ioError }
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
- `optional.take()` atomically moves a stored `~Copyable` or managed resource out of an `Optional` slot while setting it to `nil`
- `exchange(&slot, with: replacement)` swaps a noncopyable or copyable field in one step without creating an uninitialized gap
- SIL ownership verification (`swiftc -O -emit-sil`) catches move-after-consume and partial-move violations missed by `-typecheck`

## [05]-[DARWIN_MACH_PORTS_AND_LINEAR_RIGHTS]

`System.Mach.Port<RightType>` wraps Darwin kernel IPC port names with linear `~Copyable` ownership and kernel port guards (`mach_port_guard`), trapping double-deallocation bugs immediately:

```swift
func inspectPortRights() -> mach_port_name_t {
    let receive = Mach.Port<Mach.ReceiveRight>()
    let send = receive.makeSendRight()
    return send.withBorrowedName { $0 }
}

func detachReceivePort(_ port: consuming Mach.Port<Mach.ReceiveRight>) -> mach_port_name_t {
    port.unguardAndRelinquish()
}
```

- `Mach.Port<Mach.ReceiveRight>` guards the port on `init` and unguards and deallocates in `deinit`
- `makeSendRight()` and `makeSendOnceRight()` derive linear `SendRight` and `SendOnceRight` handles backed by kernel reference counts
- `withBorrowedName(_:)` borrows `mach_port_name_t` synchronously without transferring ownership
- `relinquish()` or `unguardAndRelinquish()` hands raw ownership to a C SPI (bootstrap server or Mach message) without `deinit` teardown

## [06]-[STRICT_MEMORY_SAFETY_AND_DIAGNOSE]

Enabling `.strictMemorySafety()` paired with `.treatAllWarnings(as: .error)` requires explicit `unsafe` markers at every pointer, cast, and unannotated C call, while `@safe` declarations certify audited boundaries so callers stay in the safe subset:

| [INDEX] | [EXPRESSION_SHAPE]                       | [REQUIRED_ANNOTATION]                                          |
| :-----: | :--------------------------------------- | :------------------------------------------------------------- |
|  [01]   | C pointer call or `unsafeDowncast`       | `unsafe` immediately before expression                         |
|  [02]   | Closure inside `withUnsafeMutableBytes`  | `unsafe` inside closure body around unsafe call                |
|  [03]   | `guard` or `if` condition chain          | Separate `unsafe` marker on each clause touching unsafe APIs   |
|  [04]   | Binary operator, `??`, or ternary        | Leading `unsafe` on entire expression                          |
|  [05]   | Audited safe wrapper over raw pointers   | `@safe` on declaration; internal `unsafe` scoped inside body   |
|  [06]   | Scoped diagnostic suppression on warning | `@diagnose(<GroupID>, as: warning, reason: "<justification>")` |

```swift
@safe
func xorChecksum(_ bytes: RawSpan) -> UInt8 {
    bytes.withUnsafeBytes { buffer in
        unsafe buffer.reduce(0, ^)
    }
}

func compareBuffers(_ lhs: UnsafeBufferPointer<UInt8>, _ rhs: UnsafeBufferPointer<UInt8>) -> Bool {
    unsafe (lhs.count == rhs.count && lhs.elementsEqual(rhs))
}
```

- Unnecessary `unsafe` markers on safe expressions fail under `.treatAllWarnings(as: .error)` via `#UnnecessaryUnsafe`
- `UnsafeRawBufferPointer` and `OpaquePointer` require explicit `unsafe` at every reference site unless wrapped inside `@safe` functions
- `@diagnose(<GroupID>, as: <error|warning|ignored>, reason: "<text>")` tunes warning groups per declaration (`reason:` forbids interpolation)
- Run `swiftc -print-diagnostic-groups` to discover exact group identifiers (`StrictMemorySafety`, `UnnecessaryUnsafe`, `ExplicitSendable`)
