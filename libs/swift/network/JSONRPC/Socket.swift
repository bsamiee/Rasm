internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
internal import Foundation
internal import Synchronization
internal import System

// --- [OPERATIONS] ----------------------------------------------------------------------

enum Socket {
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
            let validation: Result<Void, Errno> = bytes.contains(0) ? .failure(.invalidArgument) : bytes.count >= capacity ? .failure(.fileNameTooLong) : .success(())
            try validation.get()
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

    // --- [CONNECTION]

    static func connect(to url: URL, allowedUser: UserID) async throws(JSONRPCError) -> Descriptor {
        let failed = { (code: Errno) in JSONRPCError.Reason.socket(url, code) }
        let address = try JSONRPCError.catching(as: failed) { () throws(Errno) in try Address(url) }
        try JSONRPCError.catching { try Task.checkCancellation() }
        let client = try JSONRPCError.catching(as: failed) { () throws(Errno) in try open() }
        let connected = unsafe address.call { pointer, length in unsafe Darwin.connect(client.descriptor.rawValue, pointer, length) }
        switch (connected, errno) {
        case (0, _): ()
        case (_, EINPROGRESS), (_, EALREADY), (_, EINTR): try await waitForConnect(client, failing: failed)
        case (_, let code): throw JSONRPCError(failed(Errno(rawValue: code)))
        }
        try authorize(client.descriptor, allowedUser: allowedUser)
        try JSONRPCError.catching { try Task.checkCancellation() }
        return client
    }

    private static func waitForConnect(_ socket: Descriptor, failing failed: (Errno) -> JSONRPCError.Reason) async throws(JSONRPCError) {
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
        case .failure: throw JSONRPCError(.cancelled)
        case .success:
            var pending: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: pending))
            try JSONRPCError.catching(as: failed) { () throws(Errno) in
                _ = try fileCall { unsafe getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length) }
                let check: Result<Void, Errno> = pending == 0 ? .success(()) : .failure(Errno(rawValue: pending))
                try check.get()
            }
        }
    }

    // --- [ACCEPTANCE]

    static func serve(
        at url: URL, allowedUser: UserID, maxLineBytes: Int, backlog: Int32, maxConnections: Int?, onReady: @Sendable () -> Void, onDrop: @escaping @Sendable (JSONRPCError) -> Void,
        _ serve: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Void
    ) async throws(JSONRPCError) {
        let failed = { (code: Errno) in JSONRPCError.Reason.socket(url, code) }
        let (address, directory, name, listener) = try JSONRPCError.catching(as: failed) { () throws(Errno) in
            let address = try Address(url)
            let parent = address.path.removingLastComponent()
            let folder = parent.isEmpty ? FilePath(".") : parent
            let directory = Descriptor(owning: OwnedFileDescriptor(try FileDescriptor.open(folder, relativeTo: FileDescriptor(rawValue: AT_FDCWD), .readOnly, options: [.directory, .closeOnExec])))
            let name =
                switch address.path.lastComponent {
                case let component?: FilePath(root: nil, components: component)
                case nil: throw .invalidArgument
                }
            return (address, directory, name, try open())
        }
        defer { withExtendedLifetime(directory) {} }
        let fd = listener.descriptor.rawValue
        let directoryFD = directory.descriptor
        try await JSONRPCError.catching(as: { code in Task.isCancelled ? .cancelled : failed(code) }, { () async throws(Errno) in try await directory.descriptor.lock(.exclusive) })
        let bound = try AggregateError<JSONRPCError>.withCleanup(
            { () throws(JSONRPCError) -> Stat in
                try JSONRPCError.catching { try Task.checkCancellation() }
                let entry = try JSONRPCError.catching(as: failed) { () throws(Errno) -> Stat in
                    try removeStale(name, in: directoryFD, address: address)
                    _ = try fileCall { unsafe address.call { pointer, length in unsafe Darwin.bind(fd, pointer, length) } }
                    return switch try status(name, in: directoryFD) {
                    case let socket? where socket.type == .socket: socket
                    case .some: throw .notSocket
                    case nil: throw .noSuchFileOrDirectory
                    }
                }
                let prepared = Result { () throws(Errno) in
                    _ = try fileCall { unsafe name.withPlatformString { path in unsafe Darwin.fchmodat(directoryFD.rawValue, path, 0o600, AT_SYMLINK_NOFOLLOW) } }
                    _ = try fileCall { Darwin.listen(fd, backlog) }
                }
                return switch prepared {
                case .success: entry
                case .failure(let primary):
                    throw switch Result(catching: { () throws(Errno) in try unlink(name, in: directoryFD, matching: entry) }) {
                    case .success: JSONRPCError(failed(primary))
                    case .failure(let cleanup): JSONRPCError(.aggregate(AggregateError(first: JSONRPCError(failed(primary)), remaining: [JSONRPCError(failed(cleanup))])))
                    }
                }
            }, cleanup: { () throws(JSONRPCError) in try JSONRPCError.catching(as: failed, directory.descriptor.unlock) },
            combine: { primary, cleanup in JSONRPCError(.aggregate(AggregateError(first: primary, remaining: [cleanup]))) })
        let (clients, source, closed) = accepting(on: listener, allowedUser: allowedUser, backlog: backlog, onDrop: onDrop)
        let connections = Mutex(0)
        onReady()
        let ended = await Result { () async throws(JSONRPCError) in
            try await JSONRPCError.catching {
                try await withThrowingDiscardingTaskGroup { group in
                    defer { group.cancelAll() }
                    try await clients.forEach { client in
                        let admitted = connections.withLock { count in
                            switch maxConnections {
                            case let limit? where count >= limit: return false
                            default:
                                count += 1
                                return true
                            }
                        }
                        let scheduled = (admitted ? client : nil).map { client in
                            group.addTaskUnlessCancelled {
                                defer { connections.withLock { $0 -= 1 } }
                                switch await Result(catching: { () async throws(JSONRPCError) in try await client.withPeer(reading: client.descriptor, maxLineBytes: maxLineBytes, serve) }) {
                                case .failure(let failure) where !failure.reason.is(\.cancelled): onDrop(failure)
                                case .failure, .success: ()
                                }
                            }
                        }
                        return switch scheduled {
                        case .some(true): ()
                        case .some(false): connections.withLock { $0 -= 1 }
                        case nil: onDrop(JSONRPCError(.atCapacity))
                        }
                    }
                }
            }
        }
        source.cancel()
        await withTaskCancellationShield { _ = await Result(catching: closed.wait) }
        let cleanup = Result { () throws(JSONRPCError) in
            try withExtendedLifetime(listener) { () throws(JSONRPCError) in try JSONRPCError.catching(as: failed) { () throws(Errno) in try unlink(name, in: directoryFD, matching: bound) } }
        }
        let outcome: Result<Void, JSONRPCError> =
            switch ended {
            case .success: .success(())
            case .failure(let failure) where failure.reason.is(\.cancelled): .success(())
            case .failure(let failure): .failure(failure)
            }
        try AggregateError.reconcile(outcome, cleanup: cleanup) { primary, cleanup in JSONRPCError(.aggregate(AggregateError(first: primary, remaining: [cleanup]))) }
    }

    private static func accepting(
        on listener: Descriptor, allowedUser: UserID, backlog: Int32, onDrop: @escaping @Sendable (JSONRPCError) -> Void
    ) -> (AsyncThrowingStream<Descriptor, any Error>, any DispatchSourceRead, Deferred<Void>) {
        let queue = DispatchQueue(label: String(reflecting: Self.self))
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.descriptor.rawValue, queue: queue)
        let (clients, continuation) = AsyncThrowingStream<Descriptor, any Error>.makeStream(bufferingPolicy: .bufferingOldest(Int(backlog)))
        let closed = Deferred<Void>()
        source.setCancelHandler { [listener] in _ = withExtendedLifetime(listener) { closed.resolve(()) } }
        source.setEventHandler {
            _ = sequence(state: source) { source -> Result<Int32, Errno>? in
                let available = source.isCancelled ? nil : listener.descriptor
                return available.map { socket in Result(catching: { () throws(Errno) in try fileCall { Darwin.accept(socket.rawValue, nil, nil) } }) }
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
                    let admitted = Result { () throws(JSONRPCError) in
                        try JSONRPCError.catching(as: JSONRPCError.Reason.system) { () throws(Errno) in try configure(file) }
                        try authorize(file, allowedUser: allowedUser)
                    }
                    switch admitted {
                    case .success:
                        switch continuation.yield(Descriptor(owning: owned)) {
                        case .dropped: onDrop(JSONRPCError(.atCapacity))
                        case .enqueued, .terminated: ()
                        @unknown default: ()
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

    // --- [PATHS]

    private static func status(_ name: FilePath, in directory: FileDescriptor) throws(Errno) -> Stat? {
        do throws(Errno) { return try Stat(name, relativeTo: directory, flags: .symlinkNoFollow) } catch where error == .noSuchFileOrDirectory { return nil }
    }

    private static func unlink(_ name: FilePath, in directory: FileDescriptor, matching expected: Stat) throws(Errno) {
        switch try status(name, in: directory) {
        case let file? where file.deviceID == expected.deviceID && file.inode == expected.inode:
            _ = try fileCall { unsafe name.withPlatformString { path in unsafe Darwin.unlinkat(directory.rawValue, path, 0) } }
        case .some, nil: ()
        }
    }

    private static func removeStale(_ name: FilePath, in directory: FileDescriptor, address: Address) throws(Errno) {
        switch try status(name, in: directory) {
        case nil: ()
        case let file? where file.type != .socket: throw .notSocket
        case let file?:
            let probe = try open()
            let connected = unsafe address.call { pointer, length in unsafe Darwin.connect(probe.descriptor.rawValue, pointer, length) }
            switch (connected, errno) {
            case (0, _), (_, EINPROGRESS), (_, EALREADY), (_, EAGAIN), (_, EINTR): throw .addressInUse
            case (_, ECONNREFUSED): try unlink(name, in: directory, matching: file)
            case (_, let code): throw Errno(rawValue: code)
            }
        }
    }

    // --- [DESCRIPTORS]

    private static func open() throws(Errno) -> Descriptor {
        let owned = OwnedFileDescriptor(FileDescriptor(rawValue: try fileCall { Darwin.socket(AF_UNIX, SOCK_STREAM, 0) }))
        try configure(owned.descriptor)
        return Descriptor(owning: owned)
    }

    private static func configure(_ descriptor: FileDescriptor) throws(Errno) {
        try descriptor.preventInheritance()
        let flags = try fileCall { Darwin.fcntl(descriptor.rawValue, F_GETFL) }
        _ = try fileCall { Darwin.fcntl(descriptor.rawValue, F_SETFL, flags | O_NONBLOCK) }
    }

    private static func authorize(_ fd: FileDescriptor, allowedUser: UserID) throws(JSONRPCError) {
        var (uid, gid): (uid_t, gid_t) = (0, 0)
        _ = try JSONRPCError.catching(as: JSONRPCError.Reason.system) { () throws(Errno) in try fileCall { unsafe Darwin.getpeereid(fd.rawValue, &uid, &gid) } }
        switch UserID(rawValue: uid) {
        case allowedUser: ()
        case let peer: throw JSONRPCError(.peer(peer))
        }
    }
}
