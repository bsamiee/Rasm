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

        init(_ url: URL) throws(RPCError) {
            var address = sockaddr_un()
            let path: FilePath = try url.isFileURL ? url.filePath : Self.refuse(url.absoluteString, .invalidArgument)
            let bytes = Array(path.string.utf8)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            switch (bytes.contains(0), bytes.count) {
            case (true, _): throw RPCError(subject: path.string, cause: Errno.invalidArgument)
            case (false, capacity...): throw RPCError(subject: path.string, cause: Errno.fileNameTooLong)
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

        private static func refuse<Value>(_ path: String, _ cause: Errno) throws(RPCError) -> Value { throw RPCError(subject: path, cause: cause) }
    }

    private struct Entry: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ status: stat) { (device, inode) = (status.st_dev, status.st_ino) }
    }

    // --- [CONNECTION]

    static func connect(to url: URL, allowedUID: uid_t) async throws(RPCError) -> RPCDescriptor {
        let address = try Address(url)
        let subject = address.path.string
        do { try Task.checkCancellation() } catch { throw RPCError(subject: subject, cause: error) }
        let client = try open(subject: subject)
        let fd = client.descriptor.rawValue
        let connected = unsafe address.call { pointer, length in unsafe Darwin.connect(fd, pointer, length) }
        switch (connected, errno) {
        case (0, _): break
        case (_, EINPROGRESS), (_, EALREADY), (_, EINTR): try await waitForConnect(client, subject: subject)
        case (_, let code): throw RPCError(subject: subject, cause: Errno(rawValue: code))
        }
        try authorize(client.descriptor, allowedUID: allowedUID, subject: subject)
        do { try Task.checkCancellation() } catch { throw RPCError(subject: subject, cause: error) }
        return client
    }

    private static func waitForConnect(_ socket: RPCDescriptor, subject: String) async throws(RPCError) {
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
        await withTaskCancellationShield { _ = try? await closed.wait() }
        switch outcome {
        case .failure(let error): throw RPCError(subject: subject, cause: error)
        case .success:
            var pending: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: pending))
            try unsafe require(getsockopt(fd, SOL_SOCKET, SO_ERROR, &pending, &length), subject: subject)
            switch pending {
            case 0: break
            default: throw RPCError(subject: subject, cause: Errno(rawValue: pending))
            }
        }
    }

    static func serve(
        at url: URL, allowedUID: uid_t, maxLineBytes: Int, onReady: @Sendable () -> Void, onDrop: @escaping @Sendable (RPCError) -> Void,
        _ serve: @escaping @Sendable (RPCPeer) async throws(RPCError) -> Void
    ) async throws(RPCError) {
        let address = try Address(url)
        let subject = address.path.string
        let parent = address.path.removingLastComponent()
        let directoryPath = parent.string.isEmpty ? FilePath(".") : parent
        let directory = try RPCDescriptor.owned(unsafe directoryPath.withPlatformString { path in unsafe Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }, subject: subject)
        let name: String =
            switch address.path.lastComponent {
            case let component?: component.string
            case nil: throw RPCError(subject: subject, cause: Errno.invalidArgument)
            }
        let listener = try open(subject: subject)
        let fd = listener.descriptor.rawValue
        let directoryFD = directory.descriptor.rawValue
        let bound: Entry
        do throws(RPCError) {
            // A bound socket refuses connections until listen. Hold the directory lock while publishing it so another server cannot reclaim it as stale.
            do throws(Errno) { try await directory.descriptor.lock(.exclusive) } catch {
                throw RPCError(subject: subject, cause: Task.isCancelled ? CancellationError() : error)
            }
            defer { _ = try? directory.descriptor.unlock() }
            do { try Task.checkCancellation() } catch { throw RPCError(subject: subject, cause: error) }
            try removeStale(name, in: directoryFD, address: address)
            try unsafe require(address.call { pointer, length in unsafe Darwin.bind(fd, pointer, length) }, subject: subject)
            let entry = try status(name, in: directoryFD, subject: subject)
            switch entry {
            case let socket? where (socket.st_mode & S_IFMT) == S_IFSOCK: bound = Entry(socket)
            case .some: throw RPCError(subject: subject, cause: Errno.notSocket)
            case nil: throw RPCError(subject: subject, cause: Errno.noSuchFileOrDirectory)
            }
            do throws(RPCError) {
                try require(name.withCString { path in unsafe Darwin.fchmodat(directoryFD, path, 0o600, AT_SYMLINK_NOFOLLOW) }, subject: subject)
                try require(Darwin.listen(fd, SOMAXCONN), subject: subject)
            } catch {
                let primary = error
                do throws(RPCError) { try unlink(name, in: directoryFD, matching: bound, subject: subject) } catch {
                    throw RPCError(subject: subject, cause: AggregateError(first: primary, remaining: [error]))
                }
                throw primary
            }
        }
        let (clients, source, closed) = accepting(on: listener, allowedUID: allowedUID, subject: subject, onDrop: onDrop)
        onReady()
        let ended = await Result { () async throws in
            try await withThrowingDiscardingTaskGroup { group in
                defer { group.cancelAll() }
                try await clients.forEach { client in
                    group.addTask { do throws(RPCError) { try await client.withPeer(reading: client.descriptor, maxLineBytes: maxLineBytes, serve) } catch { onDrop(error) } }
                }
            }
        }
        source.cancel()
        await withTaskCancellationShield { _ = try? await closed.wait() }
        let cleanup = Result { () throws(RPCError) in
            try withExtendedLifetime(listener) { () throws(RPCError) in try unlink(name, in: directoryFD, matching: bound, subject: subject) }
        }
        let outcome: Result<Void, RPCError> =
            switch ended {
            case .success, .failure(is CancellationError): .success(())
            case .failure(let error): .failure(RPCError(subject: subject, cause: error))
            }
        try AggregateError.reconcile(outcome, cleanup: cleanup) { primary, cleanup in
            RPCError(subject: subject, cause: AggregateError(first: primary, remaining: [cleanup]))
        }
    }

    private static func open(subject: String) throws(RPCError) -> RPCDescriptor {
        let owned = try RPCDescriptor.owned(Darwin.socket(AF_UNIX, SOCK_STREAM, 0), subject: subject)
        try configure(owned.descriptor, subject: subject)
        return RPCDescriptor(owning: owned, subject: subject)
    }

    private static func configure(_ descriptor: FileDescriptor, subject: String) throws(RPCError) {
        let fd = descriptor.rawValue
        try require(Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC), subject: subject)
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        try require(flags, subject: subject)
        try require(Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK), subject: subject)
    }

    private static func require(_ result: Int32, subject: String) throws(RPCError) {
        switch result {
        case 0...: break
        default: throw RPCError(subject: subject, cause: Errno(rawValue: errno))
        }
    }

    private static func authorize(_ fd: FileDescriptor, allowedUID: uid_t, subject: String) throws(RPCError) {
        var uid: uid_t = 0
        var gid: gid_t = 0
        try unsafe require(Darwin.getpeereid(fd.rawValue, &uid, &gid), subject: subject)
        switch uid {
        case allowedUID: break
        default: throw RPCError(subject: subject, cause: Errno.permissionDenied)
        }
    }

    // --- [PATH]

    private static func status(_ name: String, in directory: Int32, subject: String) throws(RPCError) -> stat? {
        var existing = stat()
        let result = name.withCString { path in unsafe Darwin.fstatat(directory, path, &existing, AT_SYMLINK_NOFOLLOW) }
        return switch (result, errno) {
        case (0, _): existing
        case (_, ENOENT): nil
        case (_, let code): throw RPCError(subject: subject, cause: Errno(rawValue: code))
        }
    }

    private static func unlink(_ name: String, in directory: Int32, matching expected: Entry, subject: String) throws(RPCError) {
        switch try status(name, in: directory, subject: subject).map(Entry.init) {
        case expected?: try require(name.withCString { path in unsafe Darwin.unlinkat(directory, path, 0) }, subject: subject)
        default: break
        }
    }

    private static func removeStale(_ name: String, in directory: Int32, address: Address) throws(RPCError) {
        let subject = address.path.string
        switch try status(name, in: directory, subject: subject) {
        case nil: break
        case let file? where (file.st_mode & S_IFMT) != S_IFSOCK: throw RPCError(subject: subject, cause: Errno.notSocket)
        case let file?:
            let probe = try open(subject: subject)
            let connected = unsafe address.call { pointer, length in unsafe Darwin.connect(probe.descriptor.rawValue, pointer, length) }
            switch (connected, errno) {
            case (0, _), (_, EINPROGRESS), (_, EALREADY), (_, EAGAIN), (_, EINTR): throw RPCError(subject: subject, cause: Errno.addressInUse)
            case (_, ECONNREFUSED): try unlink(name, in: directory, matching: Entry(file), subject: subject)
            case (_, let code): throw RPCError(subject: subject, cause: Errno(rawValue: code))
            }
        }
    }

    // --- [ACCEPTANCE]

    private static func accepting(
        on listener: RPCDescriptor, allowedUID: uid_t, subject: String, onDrop: @escaping @Sendable (RPCError) -> Void
    ) -> (AsyncThrowingStream<RPCDescriptor, any Error>, any DispatchSourceRead, Deferred<Void>) {
        let queue = DispatchQueue(label: "RPC listener \(subject)")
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
                    do throws(RPCError) {
                        try configure(owned.descriptor, subject: subject)
                        try authorize(owned.descriptor, allowedUID: allowedUID, subject: subject)
                        switch continuation.yield(RPCDescriptor(owning: owned, subject: subject)) {
                        case .dropped: onDrop(RPCError(subject: subject, reason: .atCapacity))
                        case .enqueued, .terminated: break
                        @unknown default: break
                        }
                    } catch { onDrop(error) }
                    return false
                }
            }
        }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return (clients, source, closed)
    }
}
