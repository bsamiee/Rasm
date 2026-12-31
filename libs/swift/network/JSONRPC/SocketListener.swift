internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import NIOCore
internal import NIOPosix
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct SocketClaim: ~Copyable, Sendable {
    private let path: FilePath
    private let lock: OwnedFileDescriptor

    init(_ path: String) throws(Errno) {
        self.path = FilePath(path)
        lock = try Errno.require(OwnedFileDescriptor.tryOpenLocked(at: FilePath(path + ".lock")), or: .addressInUse)
    }

    func restrictToOwner() throws(Errno) -> Stat.Identity {
        let status = try Stat(path, flags: .symlinkNoFollow)
        try Errno.require(status.type == .socket, .notSocket)
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe Darwin.fchmodat(AT_FDCWD, path, FilePermissions.ownerReadWrite.rawValue, AT_SYMLINK_NOFOLLOW) } }
        return status.identity
    }

    func removeSocket(_ bound: Stat.Identity? = nil) throws(Errno) {
        do throws(Errno) {
            let status = try Stat(path, flags: .symlinkNoFollow)
            switch (status.type, bound ?? status.identity) {
            case (.socket, status.identity): try path.unlink()
            case _ where bound == nil: throw .notSocket
            default: return
            }
        } catch .noSuchFileOrDirectory {}
    }
}

final class SocketListener: Sendable {
    private let url: URL
    private let configuration: Server.Configuration
    private let onDrop: @Sendable (JSONRPCError) -> Void
    private let connect: @Sendable () -> Peer
    private let clients = Mutex<[ObjectIdentifier: NIOAsyncChannel<ByteBuffer, ByteBuffer>]?>([:])

    init(at url: URL, configuration: Server.Configuration, onDrop: @escaping @Sendable (JSONRPCError) -> Void, _ connect: @escaping @Sendable () -> Peer) {
        (self.url, self.configuration, self.onDrop, self.connect) = (url, configuration, onDrop, connect)
    }

    func serve(onReady: @Sendable () -> Void) async throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        let refused = { @Sendable [url] (code: Errno) in JSONRPCError.socket(url, code) }
        let path = try url.socketPath
        let claim = try JSONRPCError.catching(SocketClaim(path), as: refused)
        try JSONRPCError.catching(claim.removeSocket(), as: refused)
        let server = try await bind(path)
        let bound = Result { () throws(Errno) in try claim.restrictToOwner() }
        try await JSONRPCError.withCleanup { () async throws(JSONRPCError) in
            try await JSONRPCError.catching {
                try await server.executeThenClose { arrivals in
                    await Result { () async throws(any Error) in
                        _ = try bound.mapError(refused).get()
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
            await closeUnserved()
            try bound[case: \.success].map { identity throws(JSONRPCError) in try JSONRPCError.catching(claim.removeSocket(identity), as: refused) }
        }
    }

    // --- [CLIENTS]

    private func bind(_ path: String) async throws(JSONRPCError) -> NIOAsyncChannel<NIOAsyncChannel<ByteBuffer, ByteBuffer>, Never> {
        do {
            return try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup).serverChannelOption(.backlog, value: configuration.backlog).childChannelOption(
                .allowRemoteHalfClosure, value: true
            ).bind(unixDomainSocketPath: path) { channel in channel.eventLoop.makeCompletedFuture { try self.admit(channel) } }
        } catch { throw JSONRPCError(connecting: url, error) }
    }

    private func admit(_ channel: any Channel) throws(JSONRPCError) -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        do throws(JSONRPCError) {
            return try clients.withLock { held throws(JSONRPCError) in
                let count = try JSONRPCError.require(held?.count, or: .closed)
                try JSONRPCError.require(count < configuration.maxConnections, .atCapacity)
                let client = try JSONRPCError.catching { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
                held?[ObjectIdentifier(channel)] = client
                return client
            }
        } catch {
            channel.close(promise: nil)
            onDrop(error)
            throw error
        }
    }

    private func serve(_ client: NIOAsyncChannel<ByteBuffer, ByteBuffer>) async {
        defer { clients.withLock { held in held?[ObjectIdentifier(client.channel)] = nil } }
        do throws(JSONRPCError) { try await client.open(connect()) } catch .cancelled where Task.isCancelled {} catch { onDrop(error) }
    }

    private func closeUnserved() async {
        let unserved = clients.withLock { held in held.take() } ?? [:]
        await withDiscardingTaskGroup { group in
            unserved.values.forEach { client in
                group.addTask { [onDrop] in do { try await client.executeThenClose { _, _ in } } catch { onDrop(JSONRPCError(error)) } }
            }
        }
    }
}
