package import Darwin
internal import Concurrency
internal import Dispatch
internal import Encoding
package import Errors
internal import Files
internal import Foundation
internal import Processes
internal import Synchronization
package import System

// --- [SERVICES] ------------------------------------------------------------------------

package enum UnixSocketServer {
    // --- [SERVING]

    package static func serve<Request: Decodable & Sendable>(
        at socketPath: FilePath,
        allowedUID: uid_t = Darwin.geteuid(),
        maxConcurrentCalls: Int? = nil,
        maxLineBytes: Int = .max,
        onDrop: @escaping @Sendable (DomainError<RPCReason>) -> Void = { _ in },
        _ perform: @escaping @Sendable (Request) async throws -> RPCServer.Response,
    ) async throws(DomainError<RPCReason>) {
        let listener = try bindListener(at: socketPath)
        let queue = DispatchQueue(label: String(reflecting: Self.self))
        let acceptance = acceptStream(on: listener, allowedUID: allowedUID, queue: queue, subject: socketPath.string, onDrop: onDrop)
        await withDiscardingTaskGroup { group in
            for await client in acceptance.clients {
                group.addTask {
                    await serveClient(
                        client,
                        maxConcurrentCalls: maxConcurrentCalls,
                        maxLineBytes: maxLineBytes,
                        queue: queue,
                        subject: socketPath.string,
                        onDrop: onDrop,
                        perform,
                    )
                }
            }
        }
        acceptance.stop()
        await withTaskCancellationShield {
            do {
                try await acceptance.closed.wait()
            } catch {
                onDrop(DomainError<RPCReason>(subject: socketPath.string, cause: error))
            }
        }
        _ = unsafe socketPath.withPlatformString { path in unsafe Darwin.unlink(path) }
    }

    // --- [LISTENER]

    private final class AcceptedClient: Sendable {
        let owner: Mutex<OwnedFileDescriptor?>

        init(_ descriptor: consuming OwnedFileDescriptor) {
            owner = Mutex(descriptor)
        }
    }

    private static func withSocketAddress(_ address: sockaddr_un, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        withUnsafeBytes(of: address) { bytes in
            unsafe bytes.withMemoryRebound(to: sockaddr.self) { sockAddr in
                unsafe sockAddr.baseAddress.map { pointer in unsafe body(pointer, socklen_t(MemoryLayout<sockaddr_un>.size)) } ?? -1
            }
        }
    }

    private static func bindListener(at socketPath: FilePath) throws(DomainError<RPCReason>) -> FileDescriptor {
        var address = sockaddr_un()
        let maxPathBytes = MemoryLayout.size(ofValue: address.sun_path)
        let pathBytes = Array(socketPath.string.utf8)
        guard pathBytes.count < maxPathBytes else {
            throw DomainError<RPCReason>(subject: socketPath.string, cause: Errno.fileNameTooLong)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { target in
            unsafe target.copyBytes(from: pathBytes)
        }
        let parent = socketPath.removingLastComponent()
        let directoryPath = parent.string.isEmpty ? FilePath(".") : parent
        guard let fileName = socketPath.lastComponent?.string, !fileName.isEmpty else {
            throw DomainError<RPCReason>(subject: socketPath.string, cause: Errno.invalidArgument)
        }
        let directoryFD = unsafe directoryPath.withPlatformString { path in
            unsafe Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard directoryFD >= 0 else {
            throw DomainError<RPCReason>(subject: socketPath.string, cause: Errno(rawValue: errno))
        }
        let directory = OwnedFileDescriptor(FileDescriptor(rawValue: directoryFD))
        try removeStaleSocketIfPresent(named: fileName, in: directory.descriptor.rawValue, address: address, subject: socketPath.string)
        let socketFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else {
            throw DomainError<RPCReason>(subject: socketPath.string, cause: Errno(rawValue: errno))
        }
        let socket = OwnedFileDescriptor(FileDescriptor(rawValue: socketFD))
        let currentFlags = Darwin.fcntl(socket.descriptor.rawValue, F_GETFL, 0)
        guard
            currentFlags >= 0,
            Darwin.fcntl(socket.descriptor.rawValue, F_SETFL, currentFlags | O_NONBLOCK) == 0,
            Darwin.fcntl(socket.descriptor.rawValue, F_SETFD, FD_CLOEXEC) == 0
        else {
            throw DomainError<RPCReason>(subject: socketPath.string, cause: Errno(rawValue: errno))
        }
        guard unsafe withSocketAddress(address, { sockAddr, length in unsafe Darwin.bind(socket.descriptor.rawValue, sockAddr, length) }) == 0 else {
            throw DomainError<RPCReason>(subject: socketPath.string, cause: Errno(rawValue: errno))
        }
        let chmodResult = fileName.withCString { name in
            unsafe Darwin.fchmodat(directory.descriptor.rawValue, name, 0o600, AT_SYMLINK_NOFOLLOW)
        }
        guard chmodResult == 0, Darwin.listen(socket.descriptor.rawValue, SOMAXCONN) == 0 else {
            let error = Errno(rawValue: errno)
            _ = fileName.withCString { name in unsafe Darwin.unlinkat(directory.descriptor.rawValue, name, 0) }
            throw DomainError<RPCReason>(subject: socketPath.string, cause: error)
        }
        return socket.intoRaw()
    }

    private static func removeStaleSocketIfPresent(
        named fileName: String,
        in dirFD: Int32,
        address: sockaddr_un,
        subject: String,
    ) throws(DomainError<RPCReason>) {
        var existing = stat()
        let statResult = fileName.withCString { name in
            unsafe Darwin.fstatat(dirFD, name, &existing, AT_SYMLINK_NOFOLLOW)
        }
        guard statResult == 0 else {
            guard errno == ENOENT else { throw DomainError<RPCReason>(subject: subject, cause: Errno(rawValue: errno)) }
            return
        }
        guard (existing.st_mode & S_IFMT) == S_IFSOCK else {
            throw DomainError<RPCReason>(subject: subject, cause: Errno.notSocket)
        }
        let probeFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard probeFD >= 0 else {
            throw DomainError<RPCReason>(subject: subject, cause: Errno(rawValue: errno))
        }
        let probe = OwnedFileDescriptor(FileDescriptor(rawValue: probeFD))
        _ = Darwin.fcntl(probe.descriptor.rawValue, F_SETFD, FD_CLOEXEC)
        let connectResult = unsafe withSocketAddress(address) { sockAddr, length in
            unsafe Darwin.connect(probe.descriptor.rawValue, sockAddr, length)
        }
        switch (connectResult, errno) {
            case (0, _):
                throw DomainError<RPCReason>(subject: subject, cause: Errno.addressInUse)
            case (_, ECONNREFUSED):
                let unlinked = fileName.withCString { name in unsafe Darwin.unlinkat(dirFD, name, 0) }
                guard unlinked == 0 || errno == ENOENT else {
                    throw DomainError<RPCReason>(subject: subject, cause: Errno(rawValue: errno))
                }
            case (_, let code):
                throw DomainError<RPCReason>(subject: subject, cause: Errno(rawValue: code))
        }
    }

    private static func acceptStream(
        on listener: FileDescriptor,
        allowedUID: uid_t,
        queue: DispatchQueue,
        subject: String,
        onDrop: @escaping @Sendable (DomainError<RPCReason>) -> Void,
    ) -> (clients: AsyncStream<AcceptedClient>, stop: @Sendable () -> Void, closed: Deferred<Void>) {
        let closed = Deferred<Void>()
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.rawValue, queue: queue)
        source.setCancelHandler {
            _ = Darwin.close(listener.rawValue)
            closed.resolve(())
        }
        let (clients, continuation) = AsyncStream<AcceptedClient>.makeStream()
        source.setEventHandler {
            while !source.isCancelled {
                let clientFD = Darwin.accept(listener.rawValue, nil, nil)
                guard clientFD >= 0 else {
                    switch Errno(rawValue: errno) {
                        case .interrupted: continue
                        case .wouldBlock: return
                        case let code:
                            onDrop(DomainError<RPCReason>(subject: subject, cause: code))
                            continuation.finish()
                            return
                    }
                }
                var noSigPipe: Int32 = 1
                _ = unsafe Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                _ = Darwin.fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                let client = OwnedFileDescriptor(FileDescriptor(rawValue: clientFD))
                do throws(Errno) {
                    guard try SocketPeer(of: client.descriptor).effectiveUID == allowedUID else { throw .permissionDenied }
                    continuation.yield(AcceptedClient(client))
                } catch {
                    onDrop(DomainError<RPCReason>(subject: subject, cause: error))
                }
            }
        }
        let stop: @Sendable () -> Void = {
            continuation.finish()
            source.cancel()
        }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return (clients, stop, closed)
    }

    // --- [CONNECTION]

    private static func serveClient<Request: Decodable & Sendable>(
        _ accepted: AcceptedClient,
        maxConcurrentCalls: Int?,
        maxLineBytes: Int,
        queue: DispatchQueue,
        subject: String,
        onDrop: @escaping @Sendable (DomainError<RPCReason>) -> Void,
        _ perform: @escaping @Sendable (Request) async throws -> RPCServer.Response,
    ) async {
        guard let owned = accepted.owner.withLock({ held in held.take() }) else { return }
        let client = owned.intoRaw()
        let channel = DispatchIO(type: .stream, fileDescriptor: client.rawValue, queue: queue) { error in
            _ = Darwin.close(client.rawValue)
            if error != 0, error != ECANCELED {
                onDrop(DomainError<RPCReason>(subject: subject, cause: Errno(rawValue: error)))
            }
        }
        channel.setLimit(lowWater: 1)
        let chunks = AsyncThrowingStream<Data, any Error> { continuation in
            continuation.onTermination = { _ in channel.close(flags: .stop) }
            channel.read(offset: 0, length: .max, queue: queue) { done, data, error in
                if let data, !data.isEmpty { continuation.yield(Data(data)) }
                switch (error, done) {
                    case (ECANCELED, _), (0, true): continuation.finish()
                    case (let code, _) where code != 0: continuation.finish(throwing: Errno(rawValue: code))
                    default: break
                }
            }
        }
        defer { channel.close(flags: .stop) }
        do throws(DomainError<RPCReason>) {
            try await RPCServer.serve(
                reading: JSONLines.chunks(chunks, maxBytes: maxLineBytes),
                writing: { line in try await writeLine(line, to: channel, queue: queue) },
                maxConcurrentCalls: maxConcurrentCalls,
                onDrop: onDrop,
                perform,
            )
        } catch {
            onDrop(error)
        }
    }

    private static func writeLine(_ line: Data, to channel: DispatchIO, queue: DispatchQueue) async throws(Errno) {
        let payload = unsafe line.withUnsafeBytes { bytes in
            unsafe DispatchData(bytes: bytes)
        }
        try await withContinuation(of: Void.self, throwing: Errno.self) { continuation in
            let slot = Mutex<Continuation<Void, Errno>?>(continuation)
            channel.write(offset: 0, data: payload, queue: queue) { done, _, error in
                guard done || error != 0 else { return }
                slot.withLock { held in held.take() }?.resume(with: error == 0 ? .success(()) : .failure(Errno(rawValue: error)))
            }
        }
    }
}
