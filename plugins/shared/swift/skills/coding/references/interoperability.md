# [INTEROPERABILITY]

Swift-side interoperability with C++26, Objective-C++, C23 exports, CoreFoundation memory management, dynamic SPI loading, Darwin process identity, and Rust FFI. Use `cpp:interoperability` for C++, `.mm`, and `<swift/bridging>` header authoring.

## [01]-[SWIFT_SIDE_CPP26_BRIDGING]

Clients of a target with `.interoperabilityMode(.Cxx)` need that mode too, even where it imports C++ through `internal import`, unless it builds for library evolution. Shared Swift libraries reach C++ through a C interface, and one target wraps each C++26 engine:

```swift
func sumCxxBytes<S: CxxSpan>(_ cxxSpan: borrowing S, label: std.string) -> (sum: Int, label: String) where S.Element == UInt8 {
    let view = unsafe Span<UInt8>(_unsafeCxxSpan: cxxSpan)
    let total = (0..<view.count).reduce(0) { sum, index in sum + Int(view[index]) }
    return (total, String(label))
}
```

When a dedicated Swift target enables `.interoperabilityMode(.Cxx)` and imports `CxxStdlib`:
- When borrowing from an imported `CxxSpan` directly, keep the backing owner's lifetime across the use of the resulting Swift view
- Pass C++ containers (`borrowing CxxVector` / `std.string`) with `borrowing` to avoid C++ copy-constructor calls at Swift call sites
- Convert `std.string` via explicit `String(cxxString)` and `std.string(swiftString)` initializers
- Mark every C++ function exposed to Swift `noexcept` (`cpp:interoperability`); an exception reaching Swift aborts the process
- Bridge `std::variant`, `std::expected`, or C++26 modules behind narrow `extern "C"` C23 or Objective-C++ `noexcept` facades
- Foreign reference types import their primary C++ base as a Swift superclass, so a derived reference passes where its base is taken
- Unsafe C++ methods import as `@unsafe(always)` under their own name, where a `__<name>Unsafe` rename stood

## [02]-[OBJC_IMPLEMENTATION_AND_C_EXPORTS]

`@objc @implementation` implements Objective-C `@interface` declarations directly in Swift extensions without `-Swift.h` circularity while allowing Objective-C subclassing. Standardized `@c(symbol)` and `@c @implementation` export compiler-checked C ABI entry points:

```swift
@c(packet_crc32_step) public func packetCRC32Step(_ current: UInt32, _ byte: UInt8) -> UInt32 {
    (0..<8).reduce(current ^ UInt32(byte)) { crc, _ in (crc >> 1) ^ (0xEDB8_8320 & UInt32(bitPattern: -Int32(crc & 1))) }
}
```

- `@c @implementation` verifies Swift parameter and return types against an imported C23 header prototype at compile time
- Emit C prototypes from Swift via `-emit-clang-header-path <header>.h` for pure C++ and C consumers
- Swift 6.5 accepts Core Foundation types under `@c`, pointers to them included (`UnsafeMutablePointer<CFString?>`)
- Swift 6.4 refuses those types under `@c`, so targets it compiles export them through `@_cdecl("<symbol>") @implementation`
- Swift objects cross as `OpaquePointer(Unmanaged.passRetained(object).toOpaque())`, which a paired close function releases
- Result slots take `initialize(to:)`, as assignment releases whatever reference the slot held before the call
- Stored properties inside `@objc @implementation` extensions must match declared `@property` ownership and types in the Objective-C header
- `@section("__DATA,<name>")` places a function or global in a named section for a runtime registry, and `@section(default)` stops inference

## [03]-[NS_REFINED_FOR_SWIFT_AND_OVERLAYS]

Headers annotated `NS_REFINED_FOR_SWIFT` or `.apinotes` `SwiftPrivate: true` import raw C/ObjC declarations under a `__` prefix beside the framework's typed Swift overlay:

| [INDEX] | [REFINED_SYMBOL]                              | [PREFERRED_SWIFT_OVERLAY]                                |
| :-----: | :-------------------------------------------- | :------------------------------------------------------- |
|  [01]   | `NSPasteboard.__detectMetadata(forTypes:)`    | `detectedMetadata(for: [\.contentType]).contentType`     |
|  [02]   | `NSPasteboard.__detectPatterns(forPatterns:)` | `detectedPatterns(for:)` over `DetectedValues` key paths |
|  [03]   | `CGEvent.__data(allocator:)`                  | `CGEvent.data`                                           |

- Call the typed Swift overlay everywhere unless reading an untyped raw wire constant (`__NSPasteboardDetectionPattern.rawValue`)
- `detectedMetadata(for:)` and `detectedPatterns(for:)` leave the main actor, so a pasteboard reaches them as `.general` or a `sending` parameter
- `NS_SWIFT_ASYNC_NAME` renames an `async` import alone (`await NSColorSampler().sample()` for `show(selectionHandler:)`)
- Search the SDK `.swiftinterface` under `MacOSX.platform` when a `__`-prefixed member appears in completion to locate its overlay wrapper
- Import narrow submodules (`CoreServices.FSEvents`, `ApplicationServices.HIServices`, `Carbon.HIToolbox`) over bare umbrella legacy frameworks
- C arrays in structs import as tuples, and `ModernImportedCArrays` imports them as `InlineArray` (`[4 of Float]`) with no pointer to index
- Use `internal import` for private C23/ObjC helper modules and wrap their types in Swift values, so C declarations stay out of public interfaces

## [04]-[CORE_FOUNDATION_TYPEID_AND_UNMANAGED]

CoreFoundation `CFTypeRef` values returned from heterogeneous arrays or attribute queries decode through `CFGetTypeID(_:)` before `unsafeDowncast`. Type ids tell a boolean from a number, where `as? NSNumber` and `as? Double` read `CFBoolean` as `1`:

```swift
enum DecodedAttribute: Equatable, Sendable {
    case flag(Bool), integer(Int), real(Double), text(String), point(CGPoint), size(CGSize), rect(CGRect), list([Self])

    static func decoded(_ value: CFTypeRef) -> Self? {
        switch CFGetTypeID(value) {
        case CFBooleanGetTypeID(): .flag(CFBooleanGetValue(unsafe unsafeDowncast(value, to: CFBoolean.self)))
        case CFNumberGetTypeID() where CFNumberIsFloatType(unsafe unsafeDowncast(value, to: CFNumber.self)): .real((unsafe unsafeDowncast(value, to: CFNumber.self) as NSNumber).doubleValue)
        case CFNumberGetTypeID(): .integer((unsafe unsafeDowncast(value, to: CFNumber.self) as NSNumber).intValue)
        case CFStringGetTypeID(): .text(unsafe unsafeDowncast(value, to: CFString.self) as String)
        case CFArrayGetTypeID(): .list((value as? [AnyObject] ?? []).compactMap(Self.decoded))
        case AXValueGetTypeID(): geometry(unsafe unsafeDowncast(value, to: AXValue.self))
        default: nil
        }
    }

    private static func geometry(_ value: AXValue) -> Self? {
        func read<Value: BitwiseCopyable>(_: Value.Type) -> Value? {
            withUnsafeTemporaryAllocation(of: Value.self, capacity: 1) { slot in
                unsafe AXValueGetValue(value, AXValueGetType(value), slot.baseAddress!) ? slot[0] : nil
            }
        }
        return switch AXValueGetType(value) {
        case .cgPoint: read(CGPoint.self).map(Self.point)
        case .cgSize: read(CGSize.self).map(Self.size)
        case .cgRect: read(CGRect.self).map(Self.rect)
        default: nil
        }
    }
}
```

- Conditional `as? CFString` or `as? CFNumber` always succeeds at runtime against `CFTypeRef` and triggers compiler errors; check `CFGetTypeID` first
- `AXUIElementCopyMultipleAttributeValues` reads attributes in one round trip, an unreadable one as an `AXValue` of type `.axError` in its slot
- Imported `Unmanaged<T>` results take `takeRetainedValue()` when the function transfers ownership and `takeUnretainedValue()` when it lends them
- Declare CF ownership and nullability in the header. Put `CF_SWIFT_SENDABLE` on the CF typedef when the imported reference can safely cross isolation

## [05]-[WEAK_IMPORT_AND_DLOPEN_CAPABILITIES]

Use a typed weak import for a known symbol that may be absent. Use runtime `dlopen`/`dlsym` when the library or symbol is selected at runtime.

```swift
func libraryVersion(at path: String, symbol: String) -> Int32? {
    unsafe dlopen(path, RTLD_LAZY | RTLD_LOCAL).flatMap { library in
        defer { _ = unsafe dlclose(library) }
        return unsafe dlsym(library, symbol).map { address in
            let version = unsafe unsafeBitCast(address, to: (@convention(c) () -> Int32).self)
            return version()
        }
    }
}
```

- Keep the owning `dlopen` reference alive through every call and callback using its symbols. Release it when all users have finished
- C shims expose a weak function as a nullable function pointer, called as `function?()`, and that call handles its result's ownership
- Use `swift:debugging` to read symbol bindings and exports of a built binary

## [06]-[AUDIT_TOKENS_AND_LIBQUARANTINE]

Process identity checks across XPC, Mach IPC, and TCC boundaries use `audit_token_t` (`bsm/libbsm.h`, `-lbsm`) instead of `pid_t` to eliminate PID-reuse TOCTOU races. Isolate `libquarantine` (`_qtn_xattr_name`, `responsibility_*`) behind a pure C23 module free of `PrivateFrameworks`:

```swift
struct ProcessAuditIdentity: Equatable, Sendable {
    let pid: pid_t, effectiveUID: uid_t, pidVersion: Int32

    static func currentTask() -> Self? {
        withUnsafeTemporaryAllocation(of: audit_token_t.self, capacity: 1) { token in
            withUnsafeTemporaryAllocation(of: mach_msg_type_number_t.self, capacity: 1) { count in
                unsafe count.initialize(repeating: mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size))
                return switch unsafe token.withMemoryRebound(to: integer_t.self, { unsafe task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0.baseAddress, count.baseAddress) }) {
                case KERN_SUCCESS: unsafe Self(pid: audit_token_to_pid(token[0]), effectiveUID: audit_token_to_euid(token[0]), pidVersion: audit_token_to_pidversion(token[0]))
                default: nil
                }
            }
        }
    }
}
```

- Pass `audit_token_t` directly to `audit_token_to_pid`, `audit_token_to_euid`, `audit_token_to_pidversion`, and `TCCAccessPreflightWithAuditToken`
- Apply `responsibility_spawnattrs_setdisclaim` before `posix_spawn` when child helpers must request independent TCC grants
- Never `#include` libc headers inside private `internal import` modulemaps; mismatched header ownership breaks `MemberImportVisibility`

## [07]-[RUST_FFI_SWIFT_BOUNDARY]

Rust integrates into Swift exclusively across a `#[repr(C)]` `extern "C"` ABI boundary (Cargo `staticlib` consolidated per app to prevent duplicate Rust `std` and allocator symbols):

```swift
nonisolated final class StreamContext: Sendable {
    let continuation: AsyncStream<[UInt8]>.Continuation
    init(_ continuation: AsyncStream<[UInt8]>.Continuation) { self.continuation = continuation }
}

@unsafe nonisolated struct StreamCallbacks {
    let context: UnsafeMutableRawPointer
    let data: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void
    let finish: @convention(c) (UnsafeMutableRawPointer?) -> Void

    init(_ continuation: AsyncStream<[UInt8]>.Continuation) {
        unsafe context = Unmanaged.passRetained(StreamContext(continuation)).toOpaque()
        unsafe data = { context, base, count in
            let stream = unsafe context.map { unsafe Unmanaged<StreamContext>.fromOpaque($0).takeUnretainedValue() }
            unsafe stream?.continuation.yield(Array(UnsafeBufferPointer(start: base, count: count)))
        }
        unsafe finish = { context in
            let stream = unsafe context.map { unsafe Unmanaged<StreamContext>.fromOpaque($0).takeRetainedValue() }
            stream?.continuation.finish()
        }
    }
}
```

- Under a target or file `MainActor` default, callback holders and trampolines state `nonisolated`, or they compile and trap on a Rust thread
- Respect `MemoryLayout<T>.size` vs `.stride` tail-padding differences by keeping cross-language records `#[repr(C)]` with explicit padding
- Copy slice bytes during the synchronous callback. Release the retained context once after the foreign producer has stopped every callback
- Propagate Swift `Task` cancellation to async Rust tasks via `withTaskCancellationHandler` flipping a lock-free `AtomicBool` cancel handle
