internal import Darwin
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

struct OwnedDescriptor: ~Copyable {
    let descriptor: FileDescriptor

    init(_ descriptor: Int32) {
        self.descriptor = FileDescriptor(rawValue: descriptor)
    }

    deinit {
        _ = Darwin.close(descriptor.rawValue)
    }

    func setCloseOnExec() throws(Errno) {
        guard fcntl(descriptor.rawValue, F_SETFD, FD_CLOEXEC) == 0 else { throw Errno(rawValue: errno) }
    }

    consuming func take() -> FileDescriptor {
        let owned = descriptor
        discard self
        return owned
    }
}
