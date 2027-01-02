internal import Concurrency
internal import Darwin
internal import Encoding
internal import Files
internal import NIOCore
internal import NIOPosix
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

final class SocketListener: Sendable {
    private let socket: UnixSocket
    private let configuration: Server.Configuration
    private let onDrop: @Sendable (JSONRPCError) -> Void
    private let connect: @Sendable () -> Peer
    private let clients = ServerChannels<ByteBuffer, Never>()

    init(at socket: UnixSocket, configuration: Server.Configuration, onDrop: @escaping @Sendable (JSONRPCError) -> Void, _ connect: @escaping @Sendable () -> Peer) {
        (self.socket, self.configuration, self.onDrop, self.connect) = (socket, configuration, onDrop, connect)
    }

    func serve(onReady: @Sendable () -> Void) async throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        let refused = { @Sendable [url = socket.url] (code: Errno) in JSONRPCError.socket(url, code) }
        let (path, name, address) = try socket.resolved
        let locked = try JSONRPCError.catching(OwnedFileDescriptor.tryOpenLocked(at: FilePath(name + ".lock")), as: refused)
        let claim = try JSONRPCError.require(locked, or: refused(.addressInUse))
        defer { extendLifetime(claim) }
        var bound: Stat.Identity?
        try await JSONRPCError.withCleanup { () async throws(JSONRPCError) in
            let server = try await Result { () async throws(any Error) in
                let handle = try fileCall { Darwin.socket(AF_UNIX, SOCK_STREAM, 0) }
                let owner = OwnedFileDescriptor(FileDescriptor(rawValue: handle))
                try owner.descriptor.preventInheritance()
                try path.removeSocket()
                _ = try fileCall { unsafe address.withSockAddr { name, size in unsafe Darwin.bind(handle, name, socklen_t(size)) } }
                let status = try Stat(path, flags: .symlinkNoFollow)
                try Errno.require(status.type == .socket, .notSocket)
                bound = status.identity
                try path.setPermissions(.ownerReadWrite)
                try Task.checkCancellation()
                return try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup).serverChannelInitializer { [backlog = configuration.backlog] channel in
                    channel.eventLoop.makeCompletedFuture { _ = try fileCall { Darwin.listen(handle, backlog) } }
                }.childChannelOption(.allowRemoteHalfClosure, value: true).bind(owner.relinquish().rawValue) { channel in
                    channel.eventLoop.makeCompletedFuture { try self.clients.admit(channel, limit: self.configuration.maxConnections, onDrop: self.onDrop) }
                }
            }.mapError { JSONRPCError(connecting: socket.url, $0) }.get()
            try await JSONRPCError.catching {
                try await server.executeThenClose { arrivals in
                    await Result { () async throws(any Error) in
                        try Task.checkCancellation()
                        onReady()
                        try await withThrowingDiscardingTaskGroup { group in
                            defer { group.cancelAll() }
                            try await arrivals.forEach { client in
                                try Task.checkCancellation()
                                group.addTask { await self.serve(client) }
                            }
                        }
                    }
                }.get()
            }
        } cleanup: { () async throws(JSONRPCError) in
            await clients.finish(onDrop: onDrop)
            switch bound {
            case let identity?: try JSONRPCError.catching(path.removeSocket(identity), as: refused)
            case nil: return
            }
        }
    }

    private func serve(_ client: NIOAsyncChannel<ByteBuffer, Never>) async {
        defer { clients.release(client) }
        do throws(JSONRPCError) { try await client.open(connect()) } catch .cancelled where Task.isCancelled {} catch { onDrop(error) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilePath {
    fileprivate func removeSocket(_ bound: Stat.Identity? = nil) throws(Errno) {
        do throws(Errno) {
            let status = try Stat(self, flags: .symlinkNoFollow)
            switch (status.type, bound ?? status.identity) {
            case (.socket, status.identity): try unlink()
            case _ where bound == nil: throw .notSocket
            default: return
            }
        } catch .noSuchFileOrDirectory {}
    }
}

final class ServerChannels<Input: Sendable, Output: Sendable>: Sendable {
    private let clients = Mutex<[ObjectIdentifier: NIOAsyncChannel<Input, Output>]?>([:])

    func admit(_ channel: any Channel, limit: Int? = nil, onDrop: @Sendable (JSONRPCError) -> Void) throws(JSONRPCError) -> NIOAsyncChannel<Input, Output> {
        do throws(JSONRPCError) {
            return try clients.withLock { held throws(JSONRPCError) in
                let count = try JSONRPCError.require(held?.count, or: .closed)
                try JSONRPCError.require(limit.map { count < $0 } ?? true, .atCapacity)
                let client = try JSONRPCError.catching { try NIOAsyncChannel<Input, Output>(wrappingChannelSynchronously: channel) }
                held?[ObjectIdentifier(channel)] = client
                return client
            }
        } catch {
            channel.close(promise: nil)
            onDrop(error)
            throw error
        }
    }

    func release(_ client: NIOAsyncChannel<Input, Output>) { clients.withLock { held in held?[ObjectIdentifier(client.channel)] = nil } }

    func finish(onDrop: @escaping @Sendable (JSONRPCError) -> Void) async {
        let pending = clients.withLock { $0.take() }
        await pending?.values.concurrentForEach { client in do { try await client.executeThenClose { _, _ in } } catch { onDrop(JSONRPCError(error)) } }
    }
}
