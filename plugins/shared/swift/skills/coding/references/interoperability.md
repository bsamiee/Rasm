# [INTEROPERABILITY]

Swift-side interoperability with C++26, Objective-C++, C23 exports, CoreFoundation memory management, dynamic SPI loading, Darwin process identity, and Rust FFI. Use `cpp:interoperability` for C++, `.mm`, and `<swift/bridging>` header authoring.

## [01]-[SWIFT_SIDE_CPP26_BRIDGING]

Enabling `.interoperabilityMode(.Cxx)` in `Package.swift` propagates virally across every downstream Swift importer, even behind `internal import`. Keep shared Swift libraries C-ABI-isolated unless directly wrapping a C++26 engine:

```swift
func sumCxxBytes<S: CxxSpan>(_ cxxSpan: borrowing S, label: std.string) -> (sum: Int, label: String) where S.Element == UInt8 {
    let view = unsafe Span<UInt8>(_unsafeCxxSpan: cxxSpan)
    let total = (0..<view.count).reduce(0) { $0 + Int(view[$1]) }
    return (total, String(label))
}
```

When a dedicated Swift target enables `.interoperabilityMode(.Cxx)` and imports `CxxStdlib`:
- Bridge C++ `std::span<const T>` (`CxxSpan`) directly via `unsafe Span<T>(_unsafeCxxSpan: cxxSpan)` without copying elements
- Pass C++ containers (`borrowing CxxVector` / `std.string`) with `borrowing` to avoid C++ copy-constructor calls at Swift call sites
- Convert `std.string` via explicit `String(cxxString)` and `std.string(swiftString)` initializers
- Mark every C++ function exposed to Swift `noexcept` (`cpp:interoperability`); escaping C++ exceptions terminate Swift immediately
- Bridge `std::variant`, `std::expected`, or C++26 modules behind narrow `extern "C"` C23 or Objective-C++ `noexcept` facades

## [02]-[OBJC_IMPLEMENTATION_AND_C_EXPORTS]

`@objc @implementation` implements Objective-C `@interface` declarations directly in Swift extensions without `-Swift.h` circularity while allowing Objective-C subclassing. Standardized `@c(symbol)` and `@c @implementation` export compiler-checked C ABI entry points in place of `@_cdecl`:

```swift
@c(packet_crc32_step)
public func packetCRC32Step(_ current: UInt32, _ byte: UInt8) -> UInt32 {
    (0..<8).reduce(current ^ UInt32(byte)) { crc, _ in
        (crc >> 1) ^ (0xEDB8_8320 & UInt32(bitPattern: -Int32(crc & 1)))
    }
}
```

- `@c @implementation` verifies Swift parameter and return types against an imported C23 header prototype at compile time
- Emit C prototypes from Swift via `-emit-clang-header-path <header>.h` for pure C++ and C consumers
- `@c` rejects CoreFoundation/CoreGraphics handles (`CFStringRef`); pass `UnsafeMutableRawPointer?` via `Unmanaged.passRetained(...).toOpaque()`
- Stored properties inside `@objc @implementation` extensions must match declared `@property` ownership and types in the Objective-C header

## [03]-[NS_REFINED_FOR_SWIFT_AND_OVERLAYS]

Headers annotated `NS_REFINED_FOR_SWIFT` or `.apinotes` `SwiftPrivate: true` import raw C/ObjC declarations under a `__` prefix beside the framework's typed Swift overlay:

| [INDEX] | [REFINED_SYMBOL]                              | [PREFERRED_SWIFT_OVERLAY]                                 |
| :-----: | :-------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | `NSPasteboard.__detectMetadata(forTypes:)`    | `detectedMetadata(for: [\.contentType]).contentType`      |
|  [02]   | `NSPasteboard.__detectPatterns(forPatterns:)` | `detectedPatterns(for:)` over `DetectedValues` key paths  |
|  [03]   | `CGEvent.__data(allocator:)`                  | `CGEvent.data`                                            |
|  [04]   | `NSColorSampler.__sample(selectionHandler:)`  | `await NSColorSampler().sample()` (`NS_SWIFT_ASYNC_NAME`) |

- Call the typed Swift overlay everywhere unless reading an untyped raw wire constant (`__NSPasteboardDetectionPattern.rawValue`)
- Search the SDK `.swiftinterface` under `MacOSX.platform` when a `__`-prefixed member appears in completion to locate its overlay wrapper
- Import narrow submodules (`CoreServices.FSEvents`, `ApplicationServices.HIServices`, `Carbon.HIToolbox`) over bare umbrella legacy frameworks
- Use `internal import` for private C23/ObjC helper modules and wrap their types in Swift values, so C declarations stay out of public interfaces

## [04]-[CORE_FOUNDATION_TYPEID_AND_UNMANAGED]

CoreFoundation `CFTypeRef` values returned from heterogeneous arrays or attribute queries decode through `CFGetTypeID(_:)` before `unsafeDowncast`. Type ids tell a boolean from a number, where `as? NSNumber` and `as? Double` read `CFBoolean` as `1`:

```swift
enum DecodedAttribute: Equatable, Sendable {
    case flag(Bool), integer(Int), real(Double), text(String), point(CGPoint), size(CGSize), rect(CGRect), list([Self])

    init?(_ value: CFTypeRef) {
        switch CFGetTypeID(value) {
            case CFBooleanGetTypeID(): self = .flag(CFBooleanGetValue(unsafe unsafeDowncast(value, to: CFBoolean.self)))
            case CFNumberGetTypeID():
                let num = unsafe unsafeDowncast(value, to: CFNumber.self)
                self = CFNumberIsFloatType(num) ? .real((num as NSNumber).doubleValue) : .integer((num as NSNumber).intValue)
            case CFStringGetTypeID(): self = .text(unsafe unsafeDowncast(value, to: CFString.self) as String)
            case CFArrayGetTypeID(): self = .list((value as? [AnyObject] ?? []).compactMap { DecodedAttribute($0) })
            case AXValueGetTypeID():
                guard let parsed = Self.decodeAXValue(unsafe unsafeDowncast(value, to: AXValue.self)) else { return nil }
                self = parsed
            default: return nil
        }
    }
}
```

- Conditional `as? CFString` or `as? CFNumber` always succeeds at runtime against `CFTypeRef` and triggers compiler errors; check `CFGetTypeID` first
- `AXUIElementCopyMultipleAttributeValues` reads attributes in one round trip, an unreadable one as an `AXValue` of type `.axError` in its slot
- Unannotated `Create`/`Copy` C APIs import as `Unmanaged<T>?` (`.takeRetainedValue()`); `Get` APIs borrow via `.takeUnretainedValue()`
- Annotate custom C headers with `CF_RETURNS_RETAINED` / `CF_RETURNS_NOT_RETAINED` and `#pragma clang assume_nonnull` to avoid manual `Unmanaged`

## [05]-[WEAK_IMPORT_AND_DLOPEN_CAPABILITIES]

Volatile private symbols use weak-linked C shims (`__attribute__((weak_import))` checked against `NULL`) or runtime `dlopen`/`dlsym` capability records so OS updates degrade cleanly without `dyld` launch aborts:

```swift
struct DynamicSymbolLookup: Sendable {
    typealias VersionFn = @convention(c) () -> Int32
    let versionFn: VersionFn?

    init(libraryPath: String, symbolName: String) {
        self.versionFn = unsafe (dlopen(libraryPath, RTLD_LAZY | RTLD_NOLOAD) ?? dlopen(libraryPath, RTLD_LAZY))
            .flatMap { unsafe dlsym($0, symbolName) }
            .map { unsafe unsafeBitCast($0, to: VersionFn.self) }
    }
}
```

- Keep `dlopen` handles open for the process lifetime when caching function pointers; pass `RTLD_LAZY | RTLD_LOCAL`
- Prefer Objective-C++26 `.mm` wrappers (`objc_runtime_visible` or `weak_import`) behind C23 headers over Swift `unsafeBitCast`
- Inspect compiled symbol bindings and exports with `swift:debugging` (`references/gpu-and-interoperability.md`)

## [06]-[AUDIT_TOKENS_AND_LIBQUARANTINE]

Process identity checks across XPC, Mach IPC, and TCC boundaries use `audit_token_t` (`bsm/libbsm.h`, `-lbsm`) instead of `pid_t` to eliminate PID-reuse TOCTOU races. Isolate `libquarantine` (`_qtn_xattr_name`, `responsibility_*`) behind a pure C23 module free of `PrivateFrameworks`:

```swift
struct ProcessAuditIdentity: Equatable, Sendable {
    let pid: pid_t, effectiveUID: uid_t, pidVersion: Int32

    static func currentTask() -> Self? {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &token) { ptr in
            unsafe ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                unsafe task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Self(pid: audit_token_to_pid(token), effectiveUID: audit_token_to_euid(token), pidVersion: audit_token_to_pidversion(token))
    }
}
```

- Pass `audit_token_t` directly to `audit_token_to_pid`, `audit_token_to_euid`, `audit_token_to_pidversion`, and `TCCAccessPreflightWithAuditToken`
- Apply `responsibility_spawnattrs_setdisclaim` before `posix_spawn` when child helpers must request independent TCC grants
- Never `#include` libc headers inside private `internal import` modulemaps; mismatched header ownership breaks `MemberImportVisibility`

## [07]-[RUST_FFI_SWIFT_BOUNDARY]

Rust integrates into Swift exclusively across a `#[repr(C)]` `extern "C"` ABI boundary (Cargo `staticlib` consolidated per app to prevent duplicate Rust `std` and allocator symbols):

```swift
nonisolated final class RustStreamContext: Sendable {
    let continuation: AsyncStream<[UInt8]>.Continuation
    init(_ c: AsyncStream<[UInt8]>.Continuation) { self.continuation = c }
}

nonisolated func makeRustCallbackPair(_ c: AsyncStream<[UInt8]>.Continuation) -> (
    UnsafeMutableRawPointer,
    @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void,
    @convention(c) (UnsafeMutableRawPointer?) -> Void,
) {
    let raw = unsafe Unmanaged.passRetained(RustStreamContext(c)).toOpaque()
    let onData: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Void = { ctx, base, len in
        guard let ctx = unsafe ctx, let base = unsafe base, len > 0 else { return }
        unsafe Unmanaged<RustStreamContext>.fromOpaque(ctx).takeUnretainedValue().continuation.yield(unsafe Array(UnsafeBufferPointer(start: base, count: len)))
    }
    let onFinish: @convention(c) (UnsafeMutableRawPointer?) -> Void = { ctx in _ = unsafe ctx.map { unsafe Unmanaged<RustStreamContext>.fromOpaque($0).takeRetainedValue().continuation.finish() } }
    return unsafe (raw, onData, onFinish)
}
```

- Mark Rust callback holders, trampolines, and C-ABI structs `nonisolated` explicitly in apps using `.defaultIsolation(MainActor.self)`
- Respect `MemoryLayout<T>.size` vs `.stride` tail-padding differences by keeping cross-language records `#[repr(C)]` with explicit padding
- Copy borrowed Rust slice bytes inside synchronous callbacks before returning, then release the retained context once in `onFinish`
- Propagate Swift `Task` cancellation to async Rust tasks via `withTaskCancellationHandler` flipping a lock-free `AtomicBool` cancel handle
