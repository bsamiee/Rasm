internal import Darwin
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class NativeLibrary: Sendable {
    private let handle: Mutex<UnsafeMutableRawPointer>

    package init?(_ path: String?, keepLoaded: Bool = false) {
        let opened =
            switch path {
            case nil: unsafe dlopen(nil, RTLD_LAZY)
            case let path?: unsafe dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_FIRST | (keepLoaded ? RTLD_NODELETE : 0))
            }
        switch unsafe opened {
        case let pointer?: unsafe self.handle = Mutex(pointer)
        case nil: return nil
        }
    }

    deinit { unsafe handle.withLock { pointer in _ = unsafe dlclose(pointer) } }

    @unsafe package func symbol<Function: Sendable>(_ name: String, as type: Function.Type) -> Function? {
        unsafe handle.withLock { pointer in unsafe dlsym(pointer, name).map { address in unsafe unsafeBitCast(address, to: type) } }
    }
}
