internal import Algorithms
internal import Darwin
internal import Encoding
internal import MachO.dyld
package import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class NativeLibrary: Sendable {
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

    @unsafe private struct Loaded {
        let image: Image
        let base: UnsafeRawPointer
    }

    @unsafe private let owner: Mutex<Loaded>

    @unsafe private init(_ source: sending Loaded) { unsafe owner = Mutex(source) }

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
        switch try unsafe lookup(name, in: path, for: resource, keepLoaded: keepLoaded) {
        case nil: return nil
        case (let loaded, let address)?:
            let function = unsafe unsafeBitCast(address, to: type)
            return unsafe (NativeLibrary(loaded), function)
        }
    }

    @unsafe private static func lookup(
        _ name: String, in path: String?, for resource: RenderingError.Resource, keepLoaded: Bool
    ) throws(RenderingError) -> (loaded: Loaded, address: UnsafeMutableRawPointer)? {
        let source: (Image?, UnsafeMutableRawPointer?)?
        switch path {
        case let path?: unsafe source = (Image(path, keepLoaded: keepLoaded), nil)
        case nil:
            let process = try unsafe RenderingError.require(Image(nil, mode: RTLD_LAZY), or: .unavailable(resource))
            defer { extendLifetime(process) }
            unsafe source = process.symbol(name).map { address in unsafe (provider(of: address, keepLoaded: keepLoaded), address) }
        }
        switch unsafe source {
        case nil: return nil
        case (let candidate, let expected)?:
            let image = try RenderingError.require(candidate, or: .unavailable(resource))
            let address = try unsafe RenderingError.require(image.symbol(name), or: .functionNotFound([name]))
            try unsafe RenderingError.require(expected == nil || address == expected, .functionNotFound([name]))
            let base = try unsafe RenderingError.require(Self.base(of: address), or: .functionNotFound([name]))
            return unsafe (Loaded(image: image, base: base), address)
        }
    }

    @unsafe package func function<Function: Sendable>(_ name: String, as type: Function.Type) -> Function? {
        unsafe owner.withLock { held in
            switch unsafe held.image.symbol(name) {
            case let address? where unsafe Self.base(of: address) == held.base: unsafe unsafeBitCast(address, to: type)
            default: nil
            }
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
