internal import AsyncAlgorithms
internal import Concurrency
internal import Darwin
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
internal import NIOCore
internal import NIOFoundationEssentialsCompat
internal import NIOPosix
public import Subprocess
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct Transport: Sendable {
    enum Route: Sendable {
        case standardStreams
        case socket(URL)
        case process(Configuration, exitGrace: Duration, errorLimit: Int, report: @Sendable (String) -> Void)
        case messages(@Sendable (Wire) -> Peer, write: @Sendable (Data) async throws(any Error) -> Void)
    }

    public static let standardStreams = Self(route: .standardStreams)

    let route: Route

    public static func socket(_ url: URL) -> Self { Self(route: .socket(url)) }

    public static func process(
        _ configuration: Configuration, exitGrace: Duration = .seconds(5), errorLimit: Int = 4 << 10, standardError report: @escaping @Sendable (_ line: String) -> Void = { _ in }
    ) -> Self { Self(route: .process(configuration, exitGrace: exitGrace, errorLimit: max(1, errorLimit), report: report)) }

    public static func messages(_ messages: some AsyncSequence<Data, some Error> & Sendable, write: @escaping @Sendable (_ message: Data) async throws(any Error) -> Void) -> Self {
        Self(route: .messages({ wire in Peer(messages: messages.map { message throws(any Error) in try wire.admitted(message) }) }, write: write))
    }

    func withPeer<Value: Sendable>(_ wire: Wire, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        switch route {
        case .messages(let peer, let write): return try await wire.exchange(peer(wire), write: write, body)
        case .standardStreams:
            let (channel, writeFile) = try await JSONRPCError.catching { try await openStandardStreams() }
            return try await channel.withPeer(wire, write: writeFile, body)
        case .socket(let url):
            let channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>
            do {
                let path = try url.localPath
                channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup).channelOption(.allowRemoteHalfClosure, value: true).connect(
                    unixDomainSocketPath: path.string, channelInitializer: NIOAsyncChannel.wrapping)
            } catch { throw JSONRPCError(connecting: url, error) }
            return try await channel.withPeer(wire, body)
        case .process(let configuration, let grace, let limit, let report):
            let ending = [TeardownStep.send(signal: Signal(rawValue: 0), allowedDurationToNextStep: grace)] + configuration.platformOptions.teardownSequence
            let (input, channel) = try await JSONRPCError.catching {
                let (reading, writing) = try FileDescriptor.pipe(options: .closeOnExec)
                let input = OwnedFileDescriptor(reading)
                let output = OwnedFileDescriptor(writing)
                let channel = try await NIOPipeBootstrap(group: .singletonMultiThreadedEventLoopGroup).takingOwnershipOfDescriptor(output: output.descriptor.rawValue) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel, configuration: .init(isOutboundHalfClosureEnabled: true))
                    }
                }
                _ = output.relinquish()
                return (input.relinquish(), channel)
            }
            let run = try await JSONRPCError.catching {
                try await channel.executeThenClose { _, output in
                    try await Subprocess.run(configuration, input: .fileDescriptor(input, closeAfterSpawningProcess: true), output: .sequence, error: .sequence) { execution in
                        async let diagnostics = execution.standardError.map(ByteBuffer.init).decode(using: FrameDecoder(.lines, limit: limit, splitsAtLimit: true)).reduce("") { said, line in
                            let line = String(buffer: line)
                            report(line)
                            return String("\(said)\(line)\n".suffix(limit))
                        }
                        let peer = Peer(messages: wire.messages(in: execution.standardOutput.map(ByteBuffer.init)), processIdentifier: execution.processIdentifier)
                        let outcome = await Result { () async throws(JSONRPCError) in
                            try await wire.exchange(peer, write: { message in try await channel.write(wire.dialect.framing.framed(message)) }, body)
                        }
                        output.finish()
                        await execution.teardown(using: ending)
                        switch (configuration.platformOptions.createSession, configuration.platformOptions.processGroupID) {
                        case (true, _), (_, 0?): do throws(SubprocessError) { try execution.send(signal: .kill, toProcessGroup: true) } catch where error.underlyingError == .noSuchProcess {}
                        default: ()
                        }
                        return (outcome, try await diagnostics)
                    }
                }
            }
            let ((outcome, diagnostics), status) = (run.closureResult, run.terminationStatus)
            switch outcome {
            case .failure(let failure) where !failure.isDisconnection: throw failure
            case .failure where !status.isSuccess, .success where !status.isSuccess: throw .exited(status, standardError: diagnostics)
            case .success(let value): return value
            case .failure(let failure): throw failure
            }
        }
    }
}

struct Peer: Sendable {
    fileprivate let messages: any AsyncSequence<Data, any Error> & Sendable
    fileprivate let outgoing = AsyncChannel<@Sendable () -> Data?>()
    fileprivate let departure = Deferred<Void, JSONRPCError>()
    fileprivate let outputEnd = Deferred<Void, JSONRPCError>()
    var processIdentifier: ProcessIdentifier?

    func offer(_ message: Data) async -> Bool {
        let pending = Mutex<Data?>(message)
        await outgoing.send { pending.withLock { $0.take() } }
        return switch (Task.isCancelled, outputEnd.isResolved) {
        case (false, false): true
        default: pending.withLock { $0.take() == nil }
        }
    }

    func send(_ message: Data?, whenTaken: @escaping @Sendable () -> Void = {}) async {
        switch message {
        case let message? where !Task.isCancelled:
            await outgoing.send {
                whenTaken()
                return message
            }
        default: return
        }
    }

    func finish(throwing error: JSONRPCError? = nil) {
        outputEnd.resolve(with: error.map(Result.failure) ?? .success(()))
        outgoing.finish()
    }

    func receive(
        on clock: any Clock<Duration>, grace: Duration, onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in }, onEnd: @escaping @Sendable () -> Void = {},
        _ receive: @escaping @Sendable (Data) async throws(any Error) -> (@Sendable () async -> Void)?
    ) async throws(JSONRPCError) {
        let inputEnd = Deferred<Void, Never>()
        try await Task.race(
            { () async throws(JSONRPCError) in
                try await JSONRPCError.catching {
                    try await withThrowingDiscardingTaskGroup { calls in
                        try await messages.forEach { message in
                            try Task.checkCancellation()
                            _ = try await receive(message).map { operation in calls.addTask(operation: operation) }
                        }
                        try Task.checkCancellation()
                        onEnd()
                        switch calls.isEmpty {
                        case true: ()
                        case false: inputEnd.resolve()
                        }
                    }
                }
            },
            against: {
                switch await inputEnd.outcome() {
                case nil: return nil
                case .success?:
                    do throws(JSONRPCError) {
                        try await clock.expiring(after: grace, departure.value)
                        onDrop(.closed)
                    } catch .cancelled { return nil } catch { onDrop(error) }
                    return .success(())
                }
            })
    }
}

struct Wire: Sendable {
    let dialect: Dialect
    let maxMessageBytes: Int
    let timeout: Duration
    let clock: any Clock<Duration>
    let encoder = JSONEncoder.wire

    func admitted(_ message: Data) throws(JSONRPCError) -> Data {
        switch message.count {
        case ...maxMessageBytes: message
        default: throw .overflow(limit: maxMessageBytes)
        }
    }

    func messages(in bytes: some AsyncSequence<ByteBuffer, any Error> & Sendable) -> some AsyncSequence<Data, any Error> & Sendable {
        bytes.decode(using: FrameDecoder(dialect.framing, limit: maxMessageBytes)).compactMap { message throws(any Error) -> Data? in
            try Task.checkCancellation()
            return switch (dialect.framing, message.readableBytes) {
            case (.lines, 0): nil
            default: Data(buffer: message)
            }
        }
    }

    func exchange<Value: Sendable>(
        _ peer: Peer, write: @escaping @Sendable (Data) async throws(any Error) -> Void, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value
    ) async throws(JSONRPCError) -> Value {
        let written = Deferred<Void, Never>()
        return try await Task.race(
            { () async throws(JSONRPCError) in
                let outcome = await Result { () async throws(JSONRPCError) in try await body(peer) }
                peer.finish()
                let value = try outcome.get()
                _ = await written.outcome()
                return value
            },
            against: {
                do throws(JSONRPCError) {
                    try await peer.outgoing.compactMap { take in take() }.forEach { message async throws(JSONRPCError) in
                        try await clock.expiring(after: timeout) { () async throws(JSONRPCError) in try await JSONRPCError.catching { try await write(message) } }
                    }
                    try await peer.outputEnd.value()
                } catch {
                    peer.finish(throwing: error)
                    return .failure(error)
                }
                written.resolve()
                return nil
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Clock where Duration == Swift.Duration {
    func expiring<Value: Sendable>(after limit: Duration?, _ work: @escaping @Sendable () async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        switch limit {
        case nil: return try await work()
        case let limit?:
            switch try await Task.withDeadline(in: limit, clock: self, work) {
            case let value?: return value
            case nil: throw .timedOut(limit)
            }
        }
    }
}

extension JSONRPCError {
    var isDisconnection: Bool {
        switch self {
        case .closed, .system(.brokenPipe), .system(.connectionReset): true
        default: false
        }
    }

    init?(channel error: any Error) {
        switch error {
        case let failure as IOError: self = .system(Errno(rawValue: failure.errnoCode))
        case ChannelError.ioOnClosedChannel, ChannelError.alreadyClosed, ChannelError.outputClosed, ChannelError.eof, is NIOAsyncWriterError: self = .closed
        default: return nil
        }
    }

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

private func openStandardStreams() async throws(any Error) -> (channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>, writeFile: (@Sendable (ByteBuffer) throws(any Error) -> Void)?) {
    let input = OwnedFileDescriptor(.init(rawValue: try fileCall(retryingInterrupts: true) { Darwin.fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 0) }))
    let output = OwnedFileDescriptor(.init(rawValue: try fileCall(retryingInterrupts: true) { Darwin.fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 0) }))
    let bootstrap = NIOPipeBootstrap(group: .singletonMultiThreadedEventLoopGroup).channelOption(.allowRemoteHalfClosure, value: true)
    let type = try output.descriptor.stat().type
    switch type {
    case .fifo, .socket:
        let channel = try await bootstrap.takingOwnershipOfDescriptors(
            input: input.descriptor.rawValue, output: output.descriptor.rawValue, channelInitializer: NIOAsyncChannel<ByteBuffer, ByteBuffer>.wrapping)
        _ = (input.relinquish(), output.relinquish())
        return (channel, nil)
    default:
        let file = consume output
        let writeFile = { @Sendable (frame: ByteBuffer) throws(any Error) in _ = try file.descriptor.writeAll(frame.readableBytesView) }
        let channel = try await bootstrap.takingOwnershipOfDescriptor(input: input.descriptor.rawValue, channelInitializer: NIOAsyncChannel<ByteBuffer, ByteBuffer>.wrapping)
        _ = input.relinquish()
        return (channel, writeFile)
    }
}

extension ByteBuffer {
    fileprivate init(_ chunk: SubprocessOutputSequence.Buffer) {
        self.init()
        writeBytes(chunk.bytes)
    }
}

extension NIOAsyncChannel<ByteBuffer, ByteBuffer> {
    static func wrapping(_ channel: any Channel) -> EventLoopFuture<Self> { channel.eventLoop.makeCompletedFuture { try Self(wrappingChannelSynchronously: channel) } }

    func withPeer<Value: Sendable>(
        _ wire: Wire, write writeFile: (@Sendable (ByteBuffer) throws(any Error) -> Void)? = nil, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value
    ) async throws(JSONRPCError) -> Value {
        try await JSONRPCError.catching {
            try await executeThenClose { bytes, _ in
                let peer = Peer(messages: wire.messages(in: bytes))
                switch writeFile {
                case let writeFile?: return try await wire.exchange(peer, write: { message in try writeFile(wire.dialect.framing.framed(message)) }, body)
                case nil:
                    channel.closeFuture.whenComplete { _ in peer.departure.resolve() }
                    return try await wire.exchange(peer, write: { message in try await write(wire.dialect.framing.framed(message)) }, body)
                }
            }
        }
    }

    fileprivate func write(_ frame: ByteBuffer) async throws(JSONRPCError) {
        let written = Deferred<Void, JSONRPCError>()
        channel.writeAndFlush(frame).whenComplete { outcome in written.resolve(with: outcome.mapError(JSONRPCError.init)) }
        try await written.value()
    }
}
