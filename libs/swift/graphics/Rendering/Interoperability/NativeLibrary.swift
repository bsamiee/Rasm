internal import Algorithms
internal import Darwin
internal import Encoding
internal import MachO.dyld
package import SchedulingLayout

private import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

@safe package struct NativeLibrary: Sendable {
    @safe private final class Image {
        @unsafe private let handle: UnsafeMutableRawPointer

        @unsafe init?(_ path: UnsafePointer<CChar>?, mode: Int32 = RTLD_NOW | RTLD_LOCAL | RTLD_FIRST, keepLoaded: Bool = false) {
            switch unsafe dlopen(path, mode | (keepLoaded ? RTLD_NODELETE : 0)) {
            case let pointer?: unsafe handle = pointer
            case nil: return nil
            }
        }

        deinit { _ = unsafe dlclose(handle) }

        @unsafe func symbol(_ name: String) -> UnsafeMutableRawPointer? {
            defer { extendLifetime(self) }
            return unsafe dlsym(handle, name)
        }
    }

    @unsafe private let provider: OSAllocatedUnfairLock<(image: Image, base: UnsafeRawPointer)>

    @unsafe package static func interface<Verifier: Sendable, Reader: Sendable, Table: Sendable>(
        _ prefix: String, for resource: RenderingError.Resource, in paths: [String?], verifier: Verifier.Type, reader: Reader.Type, verify: (Verifier) -> scheduling_status, read: (Reader) -> Table
    ) throws(RenderingError) -> (library: NativeLibrary, table: Table) {
        let (verifyName, readName) = ("\(prefix)_interface_verify", "\(prefix)_interface_read")
        var firstFailure: RenderingError?
        let loaded = paths.firstNonNil { path -> (NativeLibrary, Table)? in
            do throws(RenderingError) {
                let resolved = try unsafe resolve(verifyName, as: verifier, in: path, for: resource, keepLoaded: true)
                return try resolved.map { library, function throws(RenderingError) in
                    defer { extendLifetime(library) }
                    let status = verify(function)
                    try RenderingError.require(status == .done, .operationFailed(status, nil))
                    let load = try unsafe RenderingError.require(library.function(readName, as: reader), or: .functionNotFound([readName]))
                    return (library, read(load))
                }
            } catch .unavailable { return nil } catch {
                firstFailure = firstFailure ?? error
                return nil
            }
        }
        return try RenderingError.require(loaded, or: firstFailure ?? .unavailable(resource))
    }

    @unsafe package static func resolve<Function: Sendable>(
        _ name: String, as type: Function.Type, in path: String?, for resource: RenderingError.Resource, keepLoaded: Bool = false
    ) throws(RenderingError) -> (library: NativeLibrary, function: Function)? {
        @unsafe func lookup(_ candidate: Image?, matching expected: UnsafeMutableRawPointer? = nil) throws(RenderingError) -> (NativeLibrary, Function) {
            let image = try RenderingError.require(candidate, or: .unavailable(resource))
            let address = try unsafe RenderingError.require(image.symbol(name), or: .functionNotFound([name]))
            try unsafe RenderingError.require(expected == nil || address == expected, .functionNotFound([name]))
            let base = try unsafe RenderingError.require(Self.base(of: address), or: .functionNotFound([name]))
            return unsafe (Self(provider: OSAllocatedUnfairLock(uncheckedState: (image, base))), unsafeBitCast(address, to: type))
        }

        switch path {
        case let path?: return try unsafe lookup(Image(path, keepLoaded: keepLoaded))
        case nil:
            let process = try unsafe RenderingError.require(Image(nil, mode: RTLD_LAZY), or: .unavailable(resource))
            defer { extendLifetime(process) }
            return try unsafe process.symbol(name).map { address throws(RenderingError) in try unsafe lookup(provider(of: address, keepLoaded: keepLoaded), matching: address) }
        }
    }

    @unsafe package func function<Function: Sendable>(_ name: String, as type: Function.Type) -> Function? {
        let (image, base) = unsafe provider.withLockUnchecked { unsafe $0 }
        defer { extendLifetime(image) }
        return switch unsafe image.symbol(name) {
        case let address? where unsafe Self.base(of: address) == base: unsafe unsafeBitCast(address, to: type)
        default: nil
        }
    }

    @unsafe private static func provider(of address: UnsafeMutableRawPointer, keepLoaded: Bool) -> Image? {
        switch unsafe base(of: address) {
        case nil: return nil
        case let base? where unsafe base == UnsafeRawPointer(_dyld_get_image_header(0)): return unsafe Image(nil, mode: RTLD_LAZY | RTLD_FIRST)
        case let base?:
            return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { path in
                unsafe path.baseAddress.flatMap { bytes in
                    let length = unsafe Int(proc_regionfilename(getpid(), UInt64(UInt(bitPattern: base)), bytes, UInt32(path.count)))
                    switch length {
                    case 1..<path.count:
                        unsafe bytes[length] = 0
                        return unsafe Image(bytes, mode: RTLD_NOLOAD | RTLD_LOCAL | RTLD_FIRST).flatMap { provider in
                            withExtendedLifetime(provider) { keepLoaded ? unsafe Image(bytes, keepLoaded: true) : provider }
                        }
                    default: return nil
                    }
                }
            }
        }
    }

    @unsafe private static func base(of address: UnsafeMutableRawPointer) -> UnsafeRawPointer? {
        var info = unsafe Dl_info()
        return unsafe dladdr(address, &info) == 0 ? nil : UnsafeRawPointer(info.dli_fbase)
    }
}
