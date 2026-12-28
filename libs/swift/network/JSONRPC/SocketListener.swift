internal import AsyncAlgorithms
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
    let path: FilePath
    private let url: URL
    private let lock: OwnedFileDescriptor

    init(_ url: URL) throws(JSONRPCError) {
        let path = try JSONRPCError.catching(url.localPath) { error in .init(connecting: url, error) }
        let lockPath = FilePath(path.string + ".lock")
        let lock = try JSONRPCError.catching(
            OwnedFileDescriptor(try FileDescriptor.open(lockPath, relativeTo: .workingDirectory, .readWrite, options: [.create, .closeOnExec], permissions: .ownerReadWrite))
        ) { code in .socket(url, code) }
        switch try JSONRPCError.catching(lock.descriptor.tryLock(.exclusive), as: { code in .socket(url, code) }) {
        case true: ()
        case false: throw .socket(url, .addressInUse)
        }
        self.url = url
        self.path = path
        self.lock = lock
    }

    func restrictToOwner() throws(JSONRPCError) {
        _ = try JSONRPCError.catching(fileCall { unsafe path.withPlatformString { path in unsafe Darwin.fchmodat(AT_FDCWD, path, FilePermissions.ownerReadWrite.rawValue, AT_SYMLINK_NOFOLLOW) } }) {
            code in .socket(url, code)
        }
    }

    func removeSocket() throws(JSONRPCError) {
        do throws(Errno) {
            switch try Stat(path, flags: .symlinkNoFollow).type {
            case .socket: _ = try fileCall { unsafe path.withPlatformString { path in unsafe Darwin.unlink(path) } }
            default: throw .notSocket
            }
        } catch where error == .noSuchFileOrDirectory {} catch { throw .socket(url, error) }
    }
}

final class SocketListener: Sendable {
    private let url: URL
    private let wire: Wire
    private let configuration: Server.Configuration
    private let onDrop: @Sendable (JSONRPCError) -> Void
    private let clients = Mutex<[ObjectIdentifier: NIOAsyncChannel<ByteBuffer, ByteBuffer>]?>([:])

    init(at url: URL, _ wire: Wire, configuration: Server.Configuration, onDrop: @escaping @Sendable (JSONRPCError) -> Void) {
        (self.url, self.wire, self.configuration, self.onDrop) = (url, wire, configuration, onDrop)
    }

    func serve(onReady: @Sendable () -> Void, _ serve: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Void) async throws(JSONRPCError) {
        let claim = try SocketClaim(url)
        try claim.removeSocket()
        let server = try await bind(claim.path)
        try await JSONRPCError.catching {
            try await server.executeThenClose { arrivals in
                try await JSONRPCError.withCleanup { () async throws(JSONRPCError) in
                    defer { await closeUnserved() }
                    try claim.restrictToOwner()
                    onReady()
                    try await withDiscardingTaskGroup { group in
                        defer { group.cancelAll() }
                        return await Result { () async throws(JSONRPCError) in
                            try await JSONRPCError.catching { try await arrivals.forEach { client in group.addTask { await self.serve(client, serve) } } }
                        }
                    }.get()
                } cleanup: { () async throws(JSONRPCError) in
                    try claim.removeSocket()
                }
            }
        }
    }

    // --- [CLIENTS]

    private func bind(_ path: FilePath) async throws(JSONRPCError) -> NIOAsyncChannel<NIOAsyncChannel<ByteBuffer, ByteBuffer>, Never> {
        do {
            return try await ServerBootstrap(group: .singletonMultiThreadedEventLoopGroup).serverChannelOption(.backlog, value: configuration.backlog).childChannelOption(
                .allowRemoteHalfClosure, value: true
            ).bind(unixDomainSocketPath: path.string) { channel in channel.eventLoop.makeCompletedFuture { try self.admit(channel) } }
        } catch { throw JSONRPCError(connecting: url, error) }
    }

    private func admit(_ channel: any Channel) throws(JSONRPCError) -> NIOAsyncChannel<ByteBuffer, ByteBuffer> {
        do throws(JSONRPCError) {
            return try clients.withLock { held throws(JSONRPCError) in
                switch held?.count {
                case nil: throw .closed
                case let count? where count >= configuration.maxConnections: throw .atCapacity
                case .some:
                    let client = try JSONRPCError.catching { try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel) }
                    held?[ObjectIdentifier(channel)] = client
                    return client
                }
            }
        } catch {
            onDrop(error)
            channel.close(promise: nil)
            throw error
        }
    }

    private func serve(_ client: NIOAsyncChannel<ByteBuffer, ByteBuffer>, _ serve: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Void) async {
        defer { clients.withLock { held in held?[ObjectIdentifier(client.channel)] = nil } }
        do throws(JSONRPCError) { try await client.withPeer(wire, serve) } catch where !error.is(\.cancelled) { onDrop(error) } catch {}
    }

    private func closeUnserved() async {
        let unserved = clients.withLock { held in held.take() } ?? [:]
        await withDiscardingTaskGroup { group in
            unserved.values.forEach { client in group.addTask { _ = await Result { () async throws(any Error) in try await client.executeThenClose { _, _ in } } } }
        }
    }
}
