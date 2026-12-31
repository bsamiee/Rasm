internal import Algorithms
internal import Darwin
internal import Encoding
internal import MachO.dyld
package import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class NativeLibrary: Sendable {
    private struct Image: Sendable {
        let place: UInt
        var base: UInt?

        @unsafe var handle: UnsafeMutableRawPointer? { unsafe UnsafeMutableRawPointer(bitPattern: place) }
    }

    private let image: Mutex<Image>

    private init?(_ path: String?, mode: Int32) {
        let opened =
            switch path {
            case let path?: unsafe dlopen(path, mode)
            case nil: unsafe dlopen(nil, mode)
            }
        switch unsafe opened {
        case let pointer?: image = Mutex(Image(place: UInt(bitPattern: pointer)))
        case nil: return nil
        }
    }

    deinit {
        let held = image.withLock(\.self)
        unsafe held.handle.map { handle in _ = unsafe dlclose(handle) }
    }

    @unsafe package static func interface<Verifier: Sendable, Reader: Sendable, Table: Sendable>(
        _ prefix: String, for resource: RenderingError.Resource, in paths: [String?], verifier: Verifier.Type, reader: Reader.Type, verify: (Verifier) -> scheduling_status, read: (Reader) -> Table
    ) throws(RenderingError) -> (library: NativeLibrary, table: Table) {
        let symbol = "\(prefix)_interface_read"
        var firstFailure: RenderingError?
        let loaded = paths.firstNonNil { path -> (NativeLibrary, Table)? in
            do throws(RenderingError) {
                let resolved = try unsafe resolve("\(prefix)_interface_verify", as: verifier, in: path, for: resource, keepLoaded: true)
                return try resolved.map { library, function throws(RenderingError) in
                    defer { extendLifetime(library) }
                    let status = verify(function)
                    try RenderingError.require(status == .done, .operationFailed(status, nil))
                    let load = try unsafe RenderingError.require(library.function(symbol, as: reader), or: .functionNotFound([symbol]))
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
        func lookup(_ candidate: NativeLibrary?, matching expected: UInt? = nil) throws(RenderingError) -> (NativeLibrary, Function) {
            let library = try RenderingError.require(candidate, or: .unavailable(resource))
            let held = library.image.withLock(\.self)
            let address = try unsafe RenderingError.require(dlsym(held.handle, name), or: .functionNotFound([name]))
            try RenderingError.require(expected == nil || UInt(bitPattern: address) == expected, .functionNotFound([name]))
            let base = try unsafe RenderingError.require(Self.base(of: address), or: .unavailable(resource))
            library.image.withLock { $0.base = base }
            return (library, unsafe unsafeBitCast(address, to: type))
        }

        switch path {
        case let path?: return try lookup(NativeLibrary(path, mode: RTLD_NOW | RTLD_LOCAL | RTLD_FIRST | (keepLoaded ? RTLD_NODELETE : 0)))
        case nil:
            let process = try unsafe RenderingError.require(dlopen(nil, RTLD_LAZY), or: .unavailable(resource))
            defer { _ = unsafe dlclose(process) }
            return try unsafe dlsym(process, name).map { address throws(RenderingError) in try unsafe lookup(provider(of: address, keepLoaded: keepLoaded), matching: UInt(bitPattern: address)) }
        }
    }

    @unsafe package func function<Function: Sendable>(_ name: String, as type: Function.Type) -> Function? {
        defer { extendLifetime(self) }
        let held = image.withLock(\.self)
        return switch unsafe (held.base, dlsym(held.handle, name)) {
        case (let base?, let address?) where unsafe Self.base(of: address) == base: unsafe unsafeBitCast(address, to: type)
        default: nil
        }
    }

    @unsafe private static func provider(of address: UnsafeMutableRawPointer, keepLoaded: Bool) -> NativeLibrary? {
        switch unsafe base(of: address) {
        case nil: return nil
        case let base? where unsafe base == UInt(bitPattern: _dyld_get_image_header(0)): return NativeLibrary(nil, mode: RTLD_LAZY | RTLD_FIRST)
        case let base?:
            var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            let length = unsafe proc_regionfilename(getpid(), UInt64(base), &path, UInt32(MAXPATHLEN))
            let file = path.firstIndex(of: 0).flatMap { end in length > 0 && end > 0 ? String(validating: path[..<end], as: UTF8.self) : nil }
            return file.flatMap { path in
                NativeLibrary(path, mode: RTLD_NOLOAD | RTLD_LOCAL | RTLD_FIRST).flatMap { provider in
                    withExtendedLifetime(provider) { keepLoaded ? NativeLibrary(path, mode: RTLD_NOW | RTLD_LOCAL | RTLD_FIRST | RTLD_NODELETE) : provider }
                }
            }
        }
    }

    @unsafe private static func base(of address: UnsafeMutableRawPointer) -> UInt? {
        var info = unsafe Dl_info()
        return unsafe dladdr(address, &info) == 0 ? nil : info.dli_fbase.map { UInt(bitPattern: $0) }
    }
}
