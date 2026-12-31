internal import CasePathsCore
internal import Concurrency
internal import Darwin
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
internal import NIOCore
internal import NIOFoundationEssentialsCompat
internal import NIOPosix
public import Subprocess
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct Transport: Sendable {
    public static let standardStreams = Self { peer async throws(JSONRPCError) in
        try await JSONRPCError.catching {
            let input = try ChunkReader(input: FileDescriptor.standardInput.duplicate(minimum: STDERR_FILENO + 1))
            defer { await input.close() }
            let output = try StreamOutput(FileDescriptor.standardOutput.duplicate(minimum: STDERR_FILENO + 1))
            defer { await output.close() }
            try await peer.run(from: input.chunks, to: output)
        }
    }

    @Init(default: nil) let socket: URL?
    let open: @Sendable (Peer) async throws(JSONRPCError) -> Void

    public static func socket(_ url: URL) -> Self { Self(socket: url) { peer async throws(JSONRPCError) in try await NIOAsyncChannel<ByteBuffer, ByteBuffer>.connect(to: url).open(peer) } }

    public static func process(
        _ configuration: Configuration, exitGrace: Duration = .seconds(5), errorLimit: Int = 4 << 10, standardError report: @escaping @Sendable (_ line: String) -> Void = { _ in }
    ) -> Self { Self(open: ChildProcess(configuration: configuration, exitGrace: exitGrace, errorLimit: max(1, errorLimit), report: report).run) }

    public static func messages(_ messages: some AsyncSequence<Data, some Error> & Sendable, write: @escaping @Sendable (_ message: Data) async throws(any Error) -> Void) -> Self {
        Self { peer async throws(JSONRPCError) in try await peer.run(messages.map { message throws(any Error) in try peer.wire.admitted(message) }, write: write) }
    }
}

struct StreamOutput: Sendable {
    private let channel: DispatchIO
    private let closed = Deferred<Void, Never>()

    init(_ output: consuming OwnedFileDescriptor) throws(Errno) {
        switch try output.descriptor.stat().type {
        case .fifo, .socket: try output.descriptor.suppressBrokenPipeSignal()
        default: ()
        }
        let number = output.relinquish().rawValue
        channel = DispatchIO(type: .stream, fileDescriptor: number, queue: .global()) { [closed] _ in
            _ = Darwin.close(number)
            closed.resolve()
        }
    }

    func write(_ frame: ByteBuffer) async throws(JSONRPCError) {
        let written = Deferred<Void, Errno>()
        channel.write(offset: 0, data: DispatchData(buffer: frame), queue: .global()) { done, _, error in
            let completed = done ? written : nil
            completed?.resolve(with: error == 0 ? .success(()) : .failure(Errno(rawValue: error)))
        }
        let result = await withTaskCancellationHandler {
            await written.wait()
        } onCancel: {
            channel.close(flags: .stop)
        }
        try result.mapError { code in code == .canceled && Task.isCancelled ? JSONRPCError.cancelled : .system(code) }.get()
    }

    func close() async {
        channel.close()
        _ = await closed.wait()
    }
}

struct Wire: Sendable {
    let dialect: Dialect
    let maxMessageBytes: Int
    let maxConcurrentCalls: Int
    let timeout: Duration
    let clock: any Clock<Duration>
    let encoder = JSONEncoder(outputFormatting: .withoutEscapingSlashes, dateEncodingStrategy: .fractionalISO8601)
    let decoder = JSONDecoder(dateDecodingStrategy: .iso8601)

    func admitted(_ message: Data) throws(JSONRPCError) -> Data {
        try JSONRPCError.require(message.isEmpty || message.count <= maxMessageBytes, .overflow(limit: maxMessageBytes))
        return message
    }

    func messages(in bytes: some AsyncSequence<ByteBuffer, some Error> & Sendable) -> some AsyncSequence<Data, any Error> & Sendable {
        bytes.decode(using: FrameDecoder(dialect.framing, limit: maxMessageBytes)).compactMap { message throws(any Error) -> Data? in
            try Task.checkCancellation()
            return dialect.framing == .lines && message.readableBytes == 0 ? nil : Data(buffer: message)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Peer {
    func run(from input: ThrowingStream<Data, Errno>, to output: StreamOutput, processIdentifier: ProcessIdentifier? = nil) async throws(JSONRPCError) {
        try await run(wire.messages(in: input.map(ByteBuffer.init(data:))), processIdentifier: processIdentifier) { [wire] message in try await output.write(wire.dialect.framing.framed(message)) }
    }
}

extension URL {
    var socketPath: String {
        get throws(JSONRPCError) {
            try JSONRPCError.catching(FileError.require(String(validating: localPath), or: .invalidPath(self)), as: { (error: FileError) in JSONRPCError(connecting: self, error) })
        }
    }
}

extension NIOAsyncChannel<ByteBuffer, ByteBuffer> {
    func open(_ peer: Peer) async throws(JSONRPCError) {
        try await JSONRPCError.catching {
            try await executeThenClose { bytes, _ in
                channel.closeFuture.whenComplete { [departure = peer.departure] _ in departure.resolve() }
                return await Result { () async throws(JSONRPCError) in
                    try await peer.run(peer.wire.messages(in: bytes)) { [channel, framing = peer.wire.dialect.framing, departure = peer.departure] message in
                        let written: EventLoopFuture<Void> = channel.writeAndFlush(framing.framed(message))
                        written.whenFailure { error in departure.resolve(with: .failure(JSONRPCError(error))) }
                        try await withTaskCancellationHandler {
                            try await written.get()
                        } onCancel: {
                            channel.close(promise: nil)
                        }
                    }
                }
            }.get()
        }
    }

    fileprivate static func connect(to url: URL) async throws(JSONRPCError) -> Self {
        let path = try url.socketPath
        let opening = Deferred<any Channel, JSONRPCError>()
        do {
            return try await withTaskCancellationHandler {
                try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup).channelOption(.allowRemoteHalfClosure, value: true).connect(unixDomainSocketPath: path) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try CancellationError.require(opening.resolve(channel), .cancelled)
                        return try Self(wrappingChannelSynchronously: channel)
                    }
                }
            } onCancel: {
                opening.resolve(with: .failure(.cancelled))
                opening.result?[case: \.success]?.close(promise: nil)
            }
        } catch {
            _ = try? await opening.result?[case: \.success]?.closeFuture.get()
            try JSONRPCError.checkCancellation()
            throw JSONRPCError(connecting: url, error)
        }
    }
}

extension Clock where Duration == Swift.Duration {
    func expiring<Value: Sendable>(after limit: Duration?, _ work: @escaping @Sendable () async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        switch limit {
        case nil: return try await work()
        case let limit?: return try JSONRPCError.require(await Task.withDeadline(in: limit, clock: self, work), or: .timedOut(limit))
        }
    }
}

extension JSONRPCError {
    init(connecting url: URL, _ error: any Error) {
        self =
            switch (Self(error), error) {
            case (.system(let code), _): .socket(url, code)
            case (_, FileError.invalidPath): .socket(url, .invalidArgument)
            case (_, SocketAddressError.unixDomainSocketPathTooLong): .socket(url, .fileNameTooLong)
            case (let failure, _): failure
            }
    }
}
