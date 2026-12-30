internal import Algorithms
internal import Darwin
internal import MachO.dyld
package import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class NativeLibrary: Sendable {
    private let handle: Mutex<UnsafeMutableRawPointer>

    private init?(_ path: String?, mode: Int32) {
        let opened =
            switch path {
            case let path?: unsafe dlopen(path, mode)
            case nil: unsafe dlopen(nil, mode)
            }
        switch unsafe opened {
        case let pointer?: unsafe handle = Mutex(pointer)
        case nil: return nil
        }
    }

    deinit { unsafe handle.withLock { pointer in _ = unsafe dlclose(pointer) } }

    @unsafe private static func provider(of address: UnsafeMutableRawPointer, keepLoaded: Bool) -> NativeLibrary? {
        var info = unsafe Dl_info()
        switch unsafe dladdr(address, &info) {
        case 0: return nil
        case _ where unsafe info.dli_fbase == UnsafeMutableRawPointer(mutating: _dyld_get_image_header(0)): return NativeLibrary(nil, mode: RTLD_LAZY | RTLD_FIRST)
        default:
            var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
            let length = unsafe proc_regionfilename(getpid(), UInt64(UInt(bitPattern: info.dli_fbase)), &path, UInt32(MAXPATHLEN))
            return length > 0
                ? String(validating: path.prefix { $0 != 0 }, as: UTF8.self).flatMap { NativeLibrary($0, mode: RTLD_NOLOAD | RTLD_LOCAL | RTLD_FIRST | (keepLoaded ? RTLD_NODELETE : 0)) } : nil
        }
    }

    @unsafe private func function<Function: Sendable>(_ name: String, as type: Function.Type, matching expected: UInt? = nil) -> Function? {
        unsafe handle.withLock { pointer in
            switch unsafe dlsym(pointer, name) {
            case let address? where expected == nil || UInt(bitPattern: address) == expected: unsafe unsafeBitCast(address, to: type)
            case nil, .some: nil
            }
        }
    }

    @unsafe package static func resolve<Function: Sendable>(_ name: String, as type: Function.Type, in path: String?, keepLoaded: Bool = false) -> (library: NativeLibrary, function: Function)? {
        @unsafe func lookup(_ library: NativeLibrary, matching expected: UInt? = nil) -> (library: NativeLibrary, function: Function)? {
            unsafe library.function(name, as: type, matching: expected).map { (library, $0) }
        }

        return switch path {
        case let path?: NativeLibrary(path, mode: RTLD_NOW | RTLD_LOCAL | RTLD_FIRST | (keepLoaded ? RTLD_NODELETE : 0)).flatMap { unsafe lookup($0) }
        case nil:
            unsafe dlopen(nil, RTLD_LAZY).flatMap { process in
                defer { _ = unsafe dlclose(process) }
                return unsafe dlsym(process, name).flatMap { address in
                    unsafe provider(of: address, keepLoaded: keepLoaded).flatMap { library in unsafe lookup(library, matching: UInt(bitPattern: address)) }
                }
            }
        }
    }

    @unsafe package static func interface<Verifier: Sendable, Reader: Sendable, Table: Sendable>(
        _ prefix: String, for resource: RenderingError.Resource, in paths: [String?], verifier: Verifier.Type, reader: Reader.Type, verify: (Verifier) -> scheduling_status, read: (Reader) -> Table
    ) throws(RenderingError) -> (library: NativeLibrary, table: Table) {
        let symbol = "\(prefix)_interface_read"
        var failure = RenderingError.unavailable(resource)
        let loaded = paths.firstNonNil { path in
            unsafe resolve("\(prefix)_interface_verify", as: verifier, in: path, keepLoaded: true).flatMap { resolved -> (NativeLibrary, Table)? in
                switch verify(resolved.function) {
                case .done:
                    failure = .functionNotFound([symbol])
                    return unsafe resolved.library.function(symbol, as: reader).map { (resolved.library, read($0)) }
                case let status:
                    failure = .operationFailed(status, nil)
                    return nil
                }
            }
        }
        return switch loaded {
        case let loaded?: loaded
        case nil: throw failure
        }
    }
}
