internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
internal import Foundation
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

enum RPCSocket {
    private struct Address {
        let path: FilePath
        let value: sockaddr_un

        init(_ url: URL) throws(Errno) {
            var address = sockaddr_un()
            let path: FilePath =
                switch FilePath(url) {
                case let path?: path
                case nil: throw .invalidArgument
                }
            let bytes = Array(path.string.utf8)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            switch (bytes.contains(0), bytes.count) {
            case (true, _): throw .invalidArgument
            case (false, capacity...): throw .fileNameTooLong
            default: break
            }
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size - capacity + bytes.count)
            withUnsafeMutableBytes(of: &address.sun_path) { target in unsafe target.copyBytes(from: bytes) }
            (self.path, value) = (path, address)
        }

        func call(_ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
            withUnsafeBytes(of: value) { bytes in
                unsafe bytes.withMemoryRebound(to: sockaddr.self) { rebound in unsafe rebound.baseAddress.map { pointer in unsafe body(pointer, socklen_t(value.sun_len)) } ?? -1 }
            }
        }
    }

    private struct Entry: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ status: stat) { (device, inode) = (status.st_dev, status.st_ino) }
    }

    // --- [CONNECTION]

    static func connect(to url: URL, allowedUID: uid_t) async throws(RPCError) -> RPCDescriptor {
        let failed = { (code: Errno) in RPCError.Reason.socket(url, code) }
        let address = try RPCError.catching(as: failed) { () throws(Errno) in try Address(url) }
        try RPCError.catching { try Task.checkCancellation() }
        let client = try RPCError.catching(as: failed) { () throws(Errno) in try open() }
        let connected = unsafe address.call { pointer, length in unsafe Darwin.connect(client.descriptor.rawValue, pointer, length) }
        switch (connected, errno) {
        case (0, _): break
        case (_, EINPROGRESS), (_, EALREADY), (_, EINTR): try await waitForConnect(client, failing: failed)
        case (_, let code): throw RPCError(failed(Errno(rawValue: code)))
        }
        try authorize(client.descriptor, allowedUID: allowedUID)
        try RPCError.catching { try Task.checkCancellation() }
        return client
    }

    private static func waitForConnect(_ socket: RPCDescriptor, failing failed: (Errno) -> RPCError.Reason) async throws(RPCError) {
        let fd = socket.descriptor.rawValue
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: .global())
        let ready = Deferred<Void>()
        let closed = Deferred<Void>()
        source.setEventHandler {
            source.cancel()
            ready.resolve(())
        }
        source.setCancelHandler { [socket] in withExtendedLifetime(socket) { _ = closed.resolve(()) } }
        source.activate()
        let outcome = await Result(catching: ready.wait)
        source.cancel()
        await withTaskCancellationShield { _ = await Result(catching: closed.wait) }
        switch outcome {
        case .failure: throw RPCError(.cancelled)
        case .success:
            var pending: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: pending))
            try RPCError.catching(as: failed) { () throws(Errno) in
                try unsafe require(getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length))
                switch pending {
                case 0: break
                default: throw Errno(rawValue: pending)
                }
            }
        }
    }

    static func serve(
        at url: URL, allowedUID: uid_t, maxLineBytes: Int, onReady: @Sendable () -> Void, onDrop: @escaping @Sendable (RPCError) -> Void,
        _ serve: @escaping @Sendable (RPCPeer) async throws(RPCError) -> Void
    ) async throws(RPCError) {
        let failed = { (code: Errno) in RPCError.Reason.socket(url, code) }
        let (address, directory, name, listener) = try RPCError.catching(as: failed) { () throws(Errno) in
            let address = try Address(url)
            let parent = address.path.removingLastComponent()
            let folder = parent.isEmpty ? FilePath(".") : parent
            let directory = RPCDescriptor(owning: try RPCDescriptor.owned(unsafe folder.withPlatformString { path in unsafe Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }))
            let name: String =
                switch address.path.lastComponent {
                case let component?: component.string
                case nil: throw .invalidArgument
                }
            return (address, directory, name, try open())
        }
        defer { withExtendedLifetime(directory) {} }
        let fd = listener.descriptor.rawValue
        let directoryFD = directory.descriptor.rawValue
        let claim = try RPCError.catching(as: failed) { () throws(Errno) in
            RPCDescriptor(owning: try RPCDescriptor.owned(unsafe Darwin.openat(directoryFD, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC, 0)))
        }
        let locked = await Result { () async throws(Errno) in try await claim.descriptor.lock(.exclusive) }
        switch (locked, Task.isCancelled) {
        case (_, true): throw RPCError(.cancelled)
        case (.failure(let code), false): throw RPCError(failed(code))
        case (.success, false): break
        }
        let bound = try withExtendedLifetime(claim) { () throws(RPCError) -> Entry in
            let entry = try RPCError.catching(as: failed) { () throws(Errno) -> Entry in
                try removeStale(name, in: directoryFD, address: address)
                try unsafe require(address.call { pointer, length in unsafe Darwin.bind(fd, pointer, length) })
                return switch try status(name, in: directoryFD) {
                case let socket? where (socket.st_mode & S_IFMT) == S_IFSOCK: Entry(socket)
                case .some: throw .notSocket
                case nil: throw .noSuchFileOrDirectory
                }
            }
            let prepared = Result { () throws(Errno) in
                try require(name.withCString { path in unsafe Darwin.fchmodat(directoryFD, path, 0o600, AT_SYMLINK_NOFOLLOW) })
                try require(Darwin.listen(fd, SOMAXCONN))
            }
            return switch prepared {
            case .success: entry
            case .failure(let primary):
                throw switch Result(catching: { () throws(Errno) in try unlink(name, in: directoryFD, matching: entry) }) {
                case .success: RPCError(failed(primary))
                case .failure(let cleanup): RPCError(.aggregate(AggregateError(first: RPCError(failed(primary)), remaining: [RPCError(failed(cleanup))])))
                }
            }
        }
        let (clients, source, closed) = accepting(on: listener, allowedUID: allowedUID, onDrop: onDrop)
        onReady()
        let ended = await Result { () async throws(RPCError) in
            try await RPCError.catching {
                try await withThrowingDiscardingTaskGroup { group in
                    defer { group.cancelAll() }
                    try await clients.forEach { client in
                        group.addTask {
                            switch await Result(catching: { () async throws(RPCError) in try await client.withPeer(reading: client.descriptor, maxLineBytes: maxLineBytes, serve) }) {
                            case .failure(let failure): onDrop(failure)
                            case .success: break
                            }
                        }
                    }
                }
            }
        }
        source.cancel()
        await withTaskCancellationShield { _ = await Result(catching: closed.wait) }
        let cleanup = Result { () throws(RPCError) in
            try withExtendedLifetime(listener) { () throws(RPCError) in try RPCError.catching(as: failed) { () throws(Errno) in try unlink(name, in: directoryFD, matching: bound) } }
        }
        let outcome: Result<Void, RPCError> =
            switch ended {
            case .success: .success(())
            case .failure(let failure) where failure.reason.is(\.cancelled): .success(())
            case .failure(let failure): .failure(failure)
            }
        try AggregateError.reconcile(outcome, cleanup: cleanup) { primary, cleanup in RPCError(.aggregate(AggregateError(first: primary, remaining: [cleanup]))) }
    }

    private static func open() throws(Errno) -> RPCDescriptor {
        let owned = try RPCDescriptor.owned(Darwin.socket(AF_UNIX, SOCK_STREAM, 0))
        try configure(owned.descriptor)
        return RPCDescriptor(owning: owned)
    }

    private static func configure(_ descriptor: FileDescriptor) throws(Errno) {
        let fd = descriptor.rawValue
        try require(Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC))
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        try require(flags)
        try require(Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK))
    }

    private static func require(_ result: Int32) throws(Errno) {
        switch result {
        case 0...: break
        default: throw Errno(rawValue: errno)
        }
    }

    private static func authorize(_ fd: FileDescriptor, allowedUID: uid_t) throws(RPCError) {
        var uid: uid_t = 0
        var gid: gid_t = 0
        try RPCError.catching(as: RPCError.Reason.system) { () throws(Errno) in try unsafe require(Darwin.getpeereid(fd.rawValue, &uid, &gid)) }
        switch uid {
        case allowedUID: break
        default: throw RPCError(.peer(uid))
        }
    }

    // --- [PATH]

    private static func status(_ name: String, in directory: Int32) throws(Errno) -> stat? {
        var existing = stat()
        let result = name.withCString { path in unsafe Darwin.fstatat(directory, path, &existing, AT_SYMLINK_NOFOLLOW) }
        return switch (result, errno) {
        case (0, _): existing
        case (_, ENOENT): nil
        case (_, let code): throw Errno(rawValue: code)
        }
    }

    private static func unlink(_ name: String, in directory: Int32, matching expected: Entry) throws(Errno) {
        switch try status(name, in: directory).map(Entry.init) {
        case expected: try require(name.withCString { path in unsafe Darwin.unlinkat(directory, path, 0) })
        default: break
        }
    }

    private static func removeStale(_ name: String, in directory: Int32, address: Address) throws(Errno) {
        switch try status(name, in: directory) {
        case nil: break
        case let file? where (file.st_mode & S_IFMT) != S_IFSOCK: throw .notSocket
        case let file?:
            let probe = try open()
            let connected = unsafe address.call { pointer, length in unsafe Darwin.connect(probe.descriptor.rawValue, pointer, length) }
            switch (connected, errno) {
            case (0, _), (_, EINPROGRESS), (_, EALREADY), (_, EAGAIN), (_, EINTR): throw .addressInUse
            case (_, ECONNREFUSED): try unlink(name, in: directory, matching: Entry(file))
            case (_, let code): throw Errno(rawValue: code)
            }
        }
    }

    // --- [ACCEPTANCE]

    private static func accepting(
        on listener: RPCDescriptor, allowedUID: uid_t, onDrop: @escaping @Sendable (RPCError) -> Void
    ) -> (AsyncThrowingStream<RPCDescriptor, any Error>, any DispatchSourceRead, Deferred<Void>) {
        let queue = DispatchQueue(label: String(reflecting: Self.self))
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.descriptor.rawValue, queue: queue)
        let (clients, continuation) = AsyncThrowingStream<RPCDescriptor, any Error>.makeStream(bufferingPolicy: .bufferingOldest(Int(SOMAXCONN)))
        let closed = Deferred<Void>()
        source.setCancelHandler { [listener] in _ = withExtendedLifetime(listener) { closed.resolve(()) } }
        source.setEventHandler {
            _ = sequence(state: source) { source -> Result<Int32, Errno>? in
                let available = source.isCancelled ? nil : listener.descriptor
                return available.map { socket in
                    switch Darwin.accept(socket.rawValue, nil, nil) {
                    case let descriptor where descriptor >= 0: .success(descriptor)
                    default: .failure(Errno(rawValue: errno))
                    }
                }
            }.first { result in
                switch result {
                case .failure(.wouldBlock): return true
                case .failure(.interrupted), .failure(.connectionAbort): return false
                case .failure(let failure):
                    source.cancel()
                    continuation.finish(throwing: failure)
                    return true
                case .success(let descriptor):
                    let owned = OwnedFileDescriptor(FileDescriptor(rawValue: descriptor))
                    let file = owned.descriptor
                    let admitted = Result { () throws(RPCError) in
                        try RPCError.catching(as: RPCError.Reason.system) { () throws(Errno) in try configure(file) }
                        try authorize(file, allowedUID: allowedUID)
                    }
                    switch admitted {
                    case .success:
                        switch continuation.yield(RPCDescriptor(owning: owned)) {
                        case .dropped: onDrop(RPCError(.atCapacity))
                        case .enqueued, .terminated: break
                        @unknown default: break
                        }
                    case .failure(let failure): onDrop(failure)
                    }
                    return false
                }
            }
        }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return (clients, source, closed)
    }
}
