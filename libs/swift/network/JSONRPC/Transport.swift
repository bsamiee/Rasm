internal import AsyncAlgorithms
internal import CasePathsCore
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
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) public struct Transport: Sendable {
    enum Route: Sendable {
        case standardStreams
        case socket(URL)
        case process(Configuration, exitGrace: Duration, errorLimit: Int, report: @Sendable (String) -> Void)
        case messages(any AsyncSequence<Data, any Error> & Sendable, write: @Sendable (Data) async throws(any Error) -> Void)
    }

    public static let standardStreams = Self(route: .standardStreams)

    let route: Route

    public static func socket(_ url: URL) -> Self { Self(route: .socket(url)) }

    public static func process(
        _ configuration: Configuration, exitGrace: Duration = .seconds(5), errorLimit: Int = 4 << 10, standardError report: @escaping @Sendable (_ line: String) -> Void = { _ in }
    ) -> Self { Self(route: .process(configuration, exitGrace: exitGrace, errorLimit: max(1, errorLimit), report: report)) }

    public static func messages(_ messages: some AsyncSequence<Data, some Error> & Sendable, write: @escaping @Sendable (_ message: Data) async throws(any Error) -> Void) -> Self {
        Self(route: .messages(messages.mapError { failure in failure as any Error }, write: write))
    }

    func withPeer<Value: Sendable>(_ wire: Wire, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        switch route {
        case .messages(let messages, let write): return try await wire.exchange(Peer(messages: messages), write: write, body)
        case .standardStreams:
            let (channel, writeFile) = try await JSONRPCError.catching { try await openStandardStreams() }
            return try await channel.withPeer(wire, write: writeFile, body)
        case .socket(let url):
            let channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>
            do {
                channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup).connect(
                    unixDomainSocketPath: url.path(percentEncoded: false), channelInitializer: NIOAsyncChannel.wrapping)
            } catch { throw JSONRPCError(connecting: url, error) }
            return try await channel.withPeer(wire, body)
        case .process(let configuration, let grace, let limit, let report):
            let ending = [TeardownStep.send(signal: Signal(rawValue: 0), allowedDurationToNextStep: grace)] + configuration.platformOptions.teardownSequence
            let (input, channel) = try await JSONRPCError.catching {
                let (reading, writing) = try FileDescriptor.pipe()
                let input = OwnedFileDescriptor(reading)
                let output = OwnedFileDescriptor(writing)
                try input.descriptor.preventInheritance()
                try output.descriptor.preventInheritance()
                let channel = try await NIOPipeBootstrap(group: .singletonMultiThreadedEventLoopGroup).takingOwnershipOfDescriptor(
                    output: output.relinquish().rawValue, channelInitializer: NIOAsyncChannel<ByteBuffer, ByteBuffer>.wrapping)
                return (input.relinquish(), channel)
            }
            var leader: ProcessIdentifier?
            do throws(JSONRPCError) {
                let run = try await JSONRPCError.catching {
                    try await channel.executeThenClose { _, output in
                        try await Subprocess.run(configuration, input: .fileDescriptor(input, closeAfterSpawningProcess: true), output: .sequence, error: .sequence) { execution in
                            leader = execution.processIdentifier
                            async let diagnostics = execution.standardError.map(ByteBuffer.init).decode(using: FrameDecoder(.lines, limit: limit, splitsAtLimit: true)).reduce("") { said, line in
                                let line = String(buffer: line)
                                report(line)
                                return String("\(said)\(line)\n".suffix(limit))
                            }
                            let peer = Peer(messages: wire.messages(in: execution.standardOutput.map(ByteBuffer.init)), processIdentifier: execution.processIdentifier)
                            let outcome = await Result { () async throws(JSONRPCError) in
                                try await wire.exchange(peer, write: { message in try await channel.write(wire.framing.framed(message)) }, body)
                            }
                            output.finish()
                            await execution.teardown(using: ending)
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
            } catch {
                _ = leader.map { leader in Darwin.killpg(leader.value, SIGKILL) }
                throw error
            }
        }
    }
}

struct Peer: Sendable {
    let messages: any AsyncSequence<Data, any Error> & Sendable
    let outgoing = AsyncChannel<(message: Data, whenTaken: @Sendable () -> Void)>()
    let departure = Deferred<Void, Never>()
    var processIdentifier: ProcessIdentifier?
}

struct Wire: Sendable {
    let framing: Dialect.Framing
    let maxMessageBytes: Int
    let timeout: Duration
    let clock: any Clock<Duration>

    func messages(in bytes: some AsyncSequence<ByteBuffer, any Error> & Sendable) -> some AsyncSequence<Data, any Error> & Sendable {
        bytes.decode(using: FrameDecoder(framing, limit: maxMessageBytes)).filter { message in message.readableBytes > 0 }.map { message in Data(buffer: message) }
    }

    func exchange<Value: Sendable>(
        _ peer: Peer, write: @escaping @Sendable (Data) async throws(any Error) -> Void, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value
    ) async throws(JSONRPCError) -> Value {
        let written = Deferred<Void, Never>()
        return try await Task.race(
            { () async throws(JSONRPCError) in
                let value = try await body(peer)
                peer.outgoing.finish()
                _ = await written.outcome()
                return value
            },
            against: {
                do throws(JSONRPCError) {
                    try await peer.outgoing.forEach { outgoing async throws(JSONRPCError) in
                        outgoing.whenTaken()
                        try await expiring(after: timeout) { () async throws(JSONRPCError) in try await JSONRPCError.catching { try await write(outgoing.message) } }
                    }
                } catch { return .failure(error) }
                written.resolve()
                return nil
            })
    }

    func expiring<Value: Sendable>(after limit: Duration, _ work: @escaping @Sendable () async throws(JSONRPCError) -> Value) async throws(JSONRPCError) -> Value {
        try await Task.race(
            work,
            against: {
                do { try await clock.sleep(for: limit) } catch { return nil }
                return .failure(.timedOut(limit))
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
            case (_, SocketAddressError.unixDomainSocketPathTooLong): .socket(url, .fileNameTooLong)
            case (let failure, _): failure
            }
    }
}

private func openStandardStreams() async throws(any Error) -> (channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>, writeFile: (@Sendable (ByteBuffer) throws(any Error) -> Void)?) {
    let input = OwnedFileDescriptor(.init(rawValue: try fileCall { Darwin.fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 0) }))
    let output = OwnedFileDescriptor(.init(rawValue: try fileCall { Darwin.fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 0) }))
    let bootstrap = NIOPipeBootstrap(group: .singletonMultiThreadedEventLoopGroup).channelOption(.allowRemoteHalfClosure, value: true)
    let type = try output.descriptor.stat().type
    switch type {
    case .fifo, .socket:
        let descriptors = (input: input.relinquish().rawValue, output: output.relinquish().rawValue)
        return (try await bootstrap.takingOwnershipOfDescriptors(input: descriptors.input, output: descriptors.output, channelInitializer: NIOAsyncChannel<ByteBuffer, ByteBuffer>.wrapping), nil)
    default:
        let writeFile = { @Sendable (frame: ByteBuffer) throws(any Error) in _ = try System::FileDescriptor.standardOutput.writeAll(frame.readableBytesView) }
        return (try await bootstrap.takingOwnershipOfDescriptor(input: input.relinquish().rawValue, channelInitializer: NIOAsyncChannel<ByteBuffer, ByteBuffer>.wrapping), writeFile)
    }
}

extension ByteBuffer { fileprivate init(_ chunk: SubprocessOutputSequence.Buffer) { self = unsafe chunk.withUnsafeBytes { bytes in unsafe ByteBuffer(bytes: bytes) } } }

extension NIOAsyncChannel<ByteBuffer, ByteBuffer> {
    static func wrapping(_ channel: any Channel) -> EventLoopFuture<Self> { channel.eventLoop.makeCompletedFuture { try Self(wrappingChannelSynchronously: channel) } }

    func withPeer<Value: Sendable>(
        _ wire: Wire, write writeFile: (@Sendable (ByteBuffer) throws(any Error) -> Void)? = nil, _ body: @escaping @Sendable (Peer) async throws(JSONRPCError) -> Value
    ) async throws(JSONRPCError) -> Value {
        try await JSONRPCError.catching {
            try await executeThenClose { bytes, _ in
                let peer = Peer(messages: wire.messages(in: bytes))
                switch writeFile {
                case let writeFile?: return try await wire.exchange(peer, write: { message in try writeFile(wire.framing.framed(message)) }, body)
                case nil:
                    channel.closeFuture.whenComplete { _ in peer.departure.resolve() }
                    return try await wire.exchange(peer, write: { message in try await write(wire.framing.framed(message)) }, body)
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
