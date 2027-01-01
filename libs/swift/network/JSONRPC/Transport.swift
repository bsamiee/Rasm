internal import Concurrency
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import NIOCore
internal import NIOFoundationEssentialsCompat
internal import NIOPosix
internal import Subprocess
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct Transport: Sendable {
    public static let standardStreams = Self { peer async throws(JSONRPCError) in
        try JSONRPCError.checkCancellation()
        try await JSONRPCError.catching {
            let minimum = FileDescriptor.standardError.rawValue + 1
            let input = try ChunkReader(input: FileDescriptor.standardInput.duplicate(minimum: minimum))
            defer { await input.close() }
            let output = try StreamOutput(FileDescriptor.standardOutput.duplicate(minimum: minimum))
            let exchange = await output.run(peer, reading: input.chunks)
            await output.close()
            try exchange.joined(with: output.failure)
        }
    }

    let socket: UnixSocket?
    let open: @Sendable (Peer) async throws(JSONRPCError) -> Void

    init(_ open: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Void) { (socket, self.open) = (nil, open) }

    private init(_ socket: UnixSocket) { (self.socket, open) = (socket, socket.open) }

    public static func socket(_ url: URL) -> Self { Self(UnixSocket(url: url, path: FilePath(url))) }
    public static func socket(_ path: FilePath) -> Self { Self(UnixSocket(url: path.url, path: path)) }

    public static func bytes(_ chunks: some AsyncSequence<Data, some Error> & Sendable, write: @escaping @Sendable (_ frame: Data) async throws(any Error) -> Void) -> Self {
        Self { peer async throws(JSONRPCError) in
            try await peer.run(from: chunks.map(ByteBuffer.init(data:))) { frame in
                try Task.checkCancellation()
                try await write(Data(buffer: frame, byteTransferStrategy: .noCopy))
            }
        }
    }

    public static func messages(_ messages: some AsyncSequence<Data, some Error> & Sendable, write: @escaping @Sendable (_ message: Data) async throws(any Error) -> Void) -> Self {
        Self { peer async throws(JSONRPCError) in try await peer.run(messages.map { [wire = peer.wire] message throws(any Error) in try wire.admitted(message) }, write: write) }
    }
}

final class StreamOutput: Sendable {
    private let channel: DispatchIO
    private let closed = Deferred<JSONRPCError?, Never>()

    init(_ output: consuming OwnedFileDescriptor) throws(Errno) {
        switch try output.descriptor.stat().type {
        case .fifo, .socket: try output.descriptor.suppressBrokenPipeSignal()
        default: ()
        }
        let descriptor = output.relinquish()
        channel = DispatchIO(type: .stream, fileDescriptor: descriptor.rawValue, queue: .global()) { [closed] code in
            let creation = code == 0 ? nil : JSONRPCError.system(Errno(rawValue: code))
            let release = Result(catching: descriptor.close).failure.map { JSONRPCError($0) }
            closed.resolve(JSONRPCError([creation, release]))
        }
        channel.setLimit(lowWater: .max)
    }

    var failure: JSONRPCError? { closed.result?.get() }

    func run(_ peer: Peer, reading input: ThrowingStream<Data, Errno>, processIdentifier: ProcessIdentifier? = nil) async -> Result<Void, JSONRPCError> {
        await Result { () async throws(JSONRPCError) in try await peer.run(from: input.map(ByteBuffer.init(data:)), processIdentifier: processIdentifier, write: write) }
    }

    private func write(_ frame: ByteBuffer) async throws(JSONRPCError) {
        try await withTaskCancellationHandler { () async throws(JSONRPCError) in
            try JSONRPCError.checkCancellation()
            let data = unsafe frame.withUnsafeReadableBytesWithStorageManagement { bytes, storage in
                nonisolated(unsafe) let owner = unsafe storage.retain()
                return unsafe DispatchData(bytesNoCopy: bytes, deallocator: .custom(nil) { unsafe owner.release() })
            }
            let code = await withContinuation(of: Int32.self) { continuation in
                let pending = Mutex(Optional.some(continuation))
                channel.write(offset: 0, data: data, queue: .global()) { done, _, error in pending.withLock { reply in done ? reply.take() : nil }?.resume(returning: error) }
            }
            let error = Errno(rawValue: code)
            try JSONRPCError.require(code == 0, error == .canceled && Task.isCancelled ? .cancelled : .system(error))
        } onCancel: {
            channel.close(flags: .stop)
        }
    }

    func close() async {
        channel.close()
        _ = await closed.wait()
    }
}

struct UnixSocket: Sendable {
    let url: URL
    let path: FilePath?

    var resolved: (path: FilePath, name: String, address: SocketAddress) {
        get throws(JSONRPCError) {
            let path = try JSONRPCError.require(self.path, or: .socket(url, .invalidArgument))
            let name = try JSONRPCError.require(String(validating: path), or: .socket(url, .invalidArgument))
            return (path, name, try JSONRPCError.catching(SocketAddress(unixDomainSocketPath: name)) { JSONRPCError(connecting: url, $0) })
        }
    }

    fileprivate func open(_ peer: Peer) async throws(JSONRPCError) {
        try JSONRPCError.checkCancellation()
        let address = try resolved.address
        let opening = Deferred<(any Channel)?, Never>()
        let connection = await Result { () async throws(any Error) in
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup).channelOption(.allowRemoteHalfClosure, value: true).connect(to: address) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try CancellationError.require(opening.resolve(channel), .cancelled)
                        return try NIOAsyncChannel<ByteBuffer, Never>(wrappingChannelSynchronously: channel)
                    }
                }
            } onCancel: {
                opening.resolve(nil)
                opening.result?.get()?.close(promise: nil)
            }
        }
        switch connection {
        case .success(let channel): try await channel.open(peer)
        case .failure(let error):
            let failure = Task.isCancelled ? JSONRPCError.cancelled : JSONRPCError(connecting: url, error)
            do { try await opening.result?.get()?.closeFuture.get() } catch { throw failure.adding([JSONRPCError(error)]) }
            throw failure
        }
    }
}

struct Wire: Sendable {
    let dialect: Dialect
    let maxMessageBytes: Int
    let maxConcurrentCalls: Int
    let timeout: Duration
    let clock: any Clock<Duration>
    let encoder: JSONEncoder
    let decoder: JSONDecoder

    init(dialect: Dialect, maxMessageBytes: Int, maxConcurrentCalls: Int, timeout: Duration, clock: any Clock<Duration>, userInfo: [CodingUserInfoKey: any Sendable] = [:]) {
        (self.dialect, self.maxMessageBytes, self.maxConcurrentCalls, self.timeout, self.clock) = (dialect, maxMessageBytes, maxConcurrentCalls, timeout, clock)
        encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601, userInfo: userInfo)
        decoder = JSONDecoder(dateDecodingStrategy: .iso8601, userInfo: userInfo)
    }

    func admitted(_ message: Data) throws(JSONRPCError) -> Data {
        try JSONRPCError.require(message.isEmpty || message.count <= maxMessageBytes, .overflow(limit: maxMessageBytes))
        return message
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Peer {
    func run(
        from bytes: some AsyncSequence<ByteBuffer, some Error> & Sendable, processIdentifier: ProcessIdentifier? = nil, write: @escaping @Sendable (ByteBuffer) async throws(any Error) -> Void
    ) async throws(JSONRPCError) {
        let framing = wire.dialect.framing
        let messages = bytes.decode(using: FrameDecoder(framing, limit: wire.maxMessageBytes)).compactMap { @Sendable message throws(any Error) -> Data? in
            try Task.checkCancellation()
            return framing == .lines && message.readableBytes == 0 ? nil : Data(buffer: message, byteTransferStrategy: .noCopy)
        }
        try await run(messages, processIdentifier: processIdentifier) { message in try await write(framing.framed(message)) }
    }
}

extension NIOAsyncChannel<ByteBuffer, Never> {
    func open(_ peer: Peer) async throws(JSONRPCError) {
        try await JSONRPCError.catching {
            try await executeThenClose { bytes in
                channel.closeFuture.whenComplete { [departure = peer.departure] result in departure.resolve(with: result.mapError { JSONRPCError($0) }) }
                return await Result { () async throws(JSONRPCError) in
                    try await peer.run(from: bytes) { [channel, departure = peer.departure] frame in
                        try await withTaskCancellationHandler {
                            try Task.checkCancellation()
                            let written: EventLoopFuture<Void> = channel.writeAndFlush(frame)
                            written.whenFailure { error in departure.resolve(with: .failure(JSONRPCError(error))) }
                            try await written.get()
                        } onCancel: {
                            channel.close(promise: nil)
                        }
                    }
                }
            }.get()
        }
    }
}

extension Clock where Duration == Swift.Duration {
    func expiring<Value: Sendable>(after limit: Duration?, _ work: @escaping @Sendable () async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        switch limit {
        case nil: return try await work()
        case let limit?: return try await Task.withDeadline(in: limit, clock: self, or: .timedOut(limit), work)
        }
    }
}

extension JSONRPCError {
    init(connecting url: URL, _ error: any Error) {
        self =
            switch (Self(error), error) {
            case (.system(let code), _): .socket(url, code)
            case (_, SocketAddressError.unixDomainSocketPathTooLong): .socket(url, .fileNameTooLong)
            case (let failure, _): failure
            }
    }
}
