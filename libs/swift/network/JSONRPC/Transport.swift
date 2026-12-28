internal import AsyncAlgorithms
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
internal import Processes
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
            return try await JSONRPCError.catching {
                func duplicate(_ descriptor: Int32) throws(Errno) -> OwnedFileDescriptor {
                    OwnedFileDescriptor(.init(rawValue: try fileCall(retryingInterrupts: true) { fcntl(descriptor, F_DUPFD_CLOEXEC, STDERR_FILENO + 1) }))
                }
                let input = try ChunkReader(pipe: duplicate(STDIN_FILENO))
                defer { await withTaskCancellationShield { await input.close() } }
                let output = try StreamOutput(duplicate(STDOUT_FILENO), framing: wire.dialect.framing)
                defer { await output.close() }
                let peer = Peer(messages: wire.messages(in: input.chunks.map(ByteBuffer.init(data:))))
                return try await wire.exchange(peer, write: output.write, body)
            }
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
            let run = try await JSONRPCError.catching {
                let (reading, writing) = try FileDescriptor.pipe(options: .closeOnExec)
                let input = OwnedFileDescriptor(reading)
                let output = try StreamOutput(OwnedFileDescriptor(writing), framing: wire.dialect.framing)
                return try await Subprocess.run(configuration, input: .fileDescriptor(input.relinquish(), closeAfterSpawningProcess: true), output: .sequence, error: .sequence) { execution in
                    async let diagnostics = execution.standardError.map(ByteBuffer.init).decode(using: FrameDecoder(.lines, limit: limit, diagnostics: true)).reduce("") { tail, frame in
                        let line = String(buffer: frame)
                        report(line.unicodeScalars.last == "\n" ? String(line.unicodeScalars.dropLast()) : line)
                        return String(decoding: (tail + line).utf8.suffix(limit).drop(while: UTF8.isContinuation), as: UTF8.self)
                    }
                    let peer = Peer(messages: wire.messages(in: execution.standardOutput.map(ByteBuffer.init)), processIdentifier: execution.processIdentifier)
                    let outcome = await Result { () async throws(JSONRPCError) in try await wire.exchange(peer, write: output.write, body) }
                    await output.close()
                    await execution.teardown(using: ending)
                    switch (configuration.platformOptions.createSession, configuration.platformOptions.processGroupID) {
                    case (true, _), (_, 0?): try execution.killRemainingProcessGroup()
                    default: ()
                    }
                    return (outcome, try await diagnostics)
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

private struct StreamOutput: Sendable {
    private let channel: DispatchIO
    private let framing: Dialect.Framing
    private let closed = Deferred<Void, Never>()

    init(_ output: consuming OwnedFileDescriptor, framing: Dialect.Framing) throws(Errno) {
        self.framing = framing
        let descriptor = output.descriptor
        switch try descriptor.stat().type {
        case .fifo, .socket: _ = try fileCall(retryingInterrupts: true) { fcntl(descriptor.rawValue, F_SETNOSIGPIPE, 1) }
        default: ()
        }
        channel = DispatchIO(type: .stream, fileDescriptor: output.relinquish().rawValue, queue: .global()) { [closed] _ in
            _ = Darwin.close(descriptor.rawValue)
            closed.resolve()
        }
    }

    func write(_ message: Data) async throws(JSONRPCError) {
        let written = Deferred<Void, JSONRPCError>()
        channel.write(offset: 0, data: DispatchData(buffer: framing.framed(message)), queue: .global()) { done, _, error in
            switch (done, error) {
            case (false, _): return
            case (true, 0): written.resolve()
            case (true, let code): written.resolve(with: .failure(.system(Errno(rawValue: code))))
            }
        }
        try await written.value()
    }

    func close() async {
        channel.close(flags: .stop)
        await withTaskCancellationShield { _ = await closed.outcome() }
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

    func answer(
        _ id: JSONValue, over wire: Wire, until ending: Deferred<Data?, any Error>, release: @escaping @Sendable () -> Void, _ perform: @escaping @Sendable () async throws(any Error) -> Data?
    ) async -> (error: any Error, code: JSONRPCError.ErrorObject.Code?)? {
        defer { release() }
        let respond = { @Sendable () async throws(any Error) -> Data? in
            try Task.checkCancellation()
            return try await ending.isResolved ? ending.outcome()?.get() : perform()
        }
        do throws(any Error) {
            let message =
                switch (wire.dialect.cancel, wire.dialect.acknowledge) {
                case (nil, nil): try await respond()
                default: try await Task.race(respond, against: ending.outcome)
                }
            await send(message, whenTaken: release)
            return nil
        } catch {
            let reply = refused(id, by: error, over: wire)
            await send(reply?.message, whenTaken: release)
            return (error, reply?.code)
        }
    }

    func refused(_ id: JSONValue, by error: any Error, over wire: Wire) -> (message: Data, code: JSONRPCError.ErrorObject.Code)? {
        do throws(JSONRPCError) { return try wire.refusal(id, by: error) } catch {
            finish(throwing: error)
            return nil
        }
    }

    func finish(throwing error: JSONRPCError? = nil) {
        outputEnd.resolve(with: error.map(Result.failure) ?? .success(()))
        outgoing.finish()
    }

    func receive(
        on clock: any Clock<Duration>, grace: Duration, onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in }, onEnd: @escaping @Sendable () -> Void = {},
        _ receive: @escaping @Sendable (Data) async throws(any Error) -> (@Sendable @isolated(any) () async -> Void)?
    ) async throws(JSONRPCError) {
        let inputEnd = Deferred<Void, JSONRPCError>()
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
                do throws(JSONRPCError) {
                    try await inputEnd.value()
                    try await clock.expiring(after: grace, departure.value)
                    onDrop(.closed)
                } catch .cancelled { return nil } catch { onDrop(error) }
                return .success(())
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

    func messages(in bytes: some AsyncSequence<ByteBuffer, some Error> & Sendable) -> some AsyncSequence<Data, any Error> & Sendable {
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

extension ByteBuffer {
    fileprivate init(_ chunk: SubprocessOutputSequence.Buffer) {
        self.init()
        writeBytes(chunk.bytes)
    }
}

extension NIOAsyncChannel<ByteBuffer, ByteBuffer> {
    static func wrapping(_ channel: any Channel) -> EventLoopFuture<Self> { channel.eventLoop.makeCompletedFuture { try Self(wrappingChannelSynchronously: channel) } }

    func withPeer<Value: Sendable>(_ wire: Wire, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        try await JSONRPCError.catching {
            try await executeThenClose { bytes, _ in
                let peer = Peer(messages: wire.messages(in: bytes))
                channel.closeFuture.whenComplete { [departure = peer.departure] _ in departure.resolve() }
                return try await wire.exchange(peer, write: { message in try await write(wire.dialect.framing.framed(message)) }, body)
            }
        }
    }

    private func write(_ frame: ByteBuffer) async throws(JSONRPCError) {
        let written = Deferred<Void, JSONRPCError>()
        channel.writeAndFlush(frame).whenComplete { outcome in written.resolve(with: outcome.mapError(JSONRPCError.init)) }
        try await written.value()
    }
}
