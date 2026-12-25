internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import JSONRPC
internal import NIOCore
internal import NIOPosix
internal import Subprocess
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

extension HeldClock {
    static func passing(_ durations: [Duration]) -> HeldClock {
        HeldClock { duration in
            switch durations.contains(duration) {
            case true: ()
            case false: try await Task.waitForCancellation()
            }
        }
    }
}

extension Result {
    fileprivate var failure: Failure? {
        switch self {
        case .success: nil
        case .failure(let failure): failure
        }
    }
}

private let (callLimit, timeout) = (Duration.seconds(5), Duration.seconds(60))

private struct StoppedPeer: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let transport: @Sendable () -> Transport
    var passing: [Duration] = []
    let ending: JSONRPCError
    var closesTheConnection = true

    static func child(_ script: String) -> Transport {
        var options = PlatformOptions()
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .milliseconds(20))]
        return .process(Configuration(executable: .path("/bin/sh"), arguments: ["-c", script], platformOptions: options), exitGrace: .milliseconds(20))
    }

    static func silent(write: @escaping @Sendable (Data) async throws -> Void) -> Transport { .messages(AsyncStream<Data>.makeStream().stream, write: write) }

    static let all = [
        Self(testDescription: "answers nothing", transport: { silent { _ in } }, passing: [callLimit], ending: .timedOut(callLimit), closesTheConnection: false),
        Self(testDescription: "reads nothing", transport: { silent { _ in try await Task.waitForCancellation() } }, passing: [callLimit], ending: .timedOut(callLimit), closesTheConnection: false),
        Self(testDescription: "reads nothing for the timeout of the connection", transport: { silent { _ in try await Task.waitForCancellation() } }, passing: [timeout], ending: .timedOut(timeout)),
        Self(testDescription: "never ends its message", transport: { child("while :; do printf xxxxxxxxxxxxxxxx; done") }, ending: .overflow(limit: 1 << 12)),
        Self(
            testDescription: "ends its output and stays", transport: { child("trap '' TERM; echo held >&2; exec >&-; while :; do sleep 1; done") },
            ending: .exited(.signaled(9), standardError: "held\n")),
        Self(testDescription: "never reads its input", transport: { child("trap '' TERM; while :; do sleep 1; done") }, passing: [callLimit], ending: .timedOut(callLimit), closesTheConnection: false)
    ]
}

private enum Request: Decodable, Sendable {
    case text(size: Int)
    case hold
}

private struct Client: Sendable {
    let channel: any Channel

    static func connected(to url: URL, _ body: (Self) async throws -> Void) async throws {
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).channelOption(.autoRead, value: false).channelOption(.allowRemoteHalfClosure, value: true)
        let client = Self(channel: try await bootstrap.connect(unixDomainSocketPath: url.path(percentEncoded: false)).get())
        let outcome = await Result { try await body(client) }
        _ = await Result { try await client.channel.close() }
        try outcome.get()
    }

    func call(_ id: Int, _ method: String, _ params: String) async throws {
        try await channel.writeAndFlush(ByteBuffer(string: #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"# + "\n"))
    }
}

private struct Host: Sendable {
    let performed: AsyncStream<Void>
    let cancelled: AsyncStream<Void>
    let dropped: AsyncStream<JSONRPCError>

    static func serving(clock: any Clock<Duration>, _ body: @escaping @Sendable (Self, URL) async throws -> Void) async throws {
        let url = try TemporaryFolder.current.url.appending(component: "host.sock")
        let ((performed, perform), (cancelled, cancel), (dropped, drop)) = (AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream(), AsyncStream<JSONRPCError>.makeStream())
        let server = { @Sendable (ready: @escaping @Sendable () -> Void) in
            Server(
                on: .socket(url), configuration: .init(timeout: timeout), clock: clock, onReady: ready, onDrop: { failure in drop.yield(failure) },
                { (request: Request) async throws in
                    switch request {
                    case .text(let size):
                        defer { perform.yield() }
                        return .value(String(repeating: "x", count: size))
                    case .hold:
                        defer { cancel.yield() }
                        perform.yield()
                        try await Task.waitForCancellation()
                    }
                })
        }
        try await withService { ready in
            try await server { ready(()) }.run()
        } _: { _ in
            try await body(Self(performed: performed, cancelled: cancelled, dropped: dropped), url)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.socketFolder, .timeLimit(.minutes(1))) struct StoppedPeerTests {
    @Test(arguments: StoppedPeer.all) fileprivate func aCallEndsWhateverItsPeerStopsDoing(peer: StoppedPeer) async throws {
        let options = Connection<JSONRPCError>.Options(timeout: timeout, maxMessageBytes: 1 << 12, clock: HeldClock.passing(peer.passing))
        let connection = Connection(to: peer.transport(), options: options)
        let running = Task { await Result { () async throws(JSONRPCError) in try await connection.run() } }
        let answer = await Result { () async throws(JSONRPCError) in try await connection.request("sum" as RemoteMethod<[Int], Int>, [1], within: callLimit) }
        running.cancel()
        let ended = await running.value
        expectNoDifference(answer.failure?.reason, peer.ending.reason)
        expectNoDifference(ended.failure?.reason, peer.closesTheConnection ? peer.ending.reason : nil)
    }

    @Test(arguments: [(1 << 18, 1 << 10), (1 << 10, 0)]) func aChildThatNeverEndsALineOfItsErrorsStillAnswers(size: Int, limit: Int) async throws {
        let reported = Mutex<[Int]>([])
        let script = #"IFS= read -r line; head -c \#(size) /dev/zero | tr '\0' x >&2; printf '%s\n' "$line" | sed 's/"method":"[^"]*"/"result":7/'"#
        let child = Transport.process(Configuration(executable: .path("/bin/sh"), arguments: ["-c", script]), errorLimit: limit) { line in reported.withLock { sizes in sizes.append(line.count) } }
        let connection = Connection(to: child, options: .init(timeout: .seconds(20)))
        async let running = Result { () async throws(JSONRPCError) in try await connection.run() }
        let sum = try await connection.request("sum" as RemoteMethod<[Int], Int>)
        expectNoDifference(sum, 7)
        connection.close()
        try await running.get()
        expectNoDifference(reported.withLock { sizes in [sizes.reduce(0) { sum, size in sum + size }, sizes.max()] }, [size, max(1, limit)])
    }

    @Test func endsWhatItsChildStartedThoughThatIgnoresTheRequest() async throws {
        let path = try TemporaryFolder.current.path.appending("held")
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe mkfifo(path, S_IRUSR | S_IWUSR) } }
        let reader = OwnedFileDescriptor(try FileDescriptor.open(path, .readOnly, options: [.nonBlocking, .closeOnExec]))
        let script = #"exec 3> "$0"; trap '' TERM; sleep 5 & trap - TERM; exec 3>&-; echo ready >&2; while :; do sleep 0.1; done"#
        var options = PlatformOptions()
        options.createSession = true
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: .seconds(5))]
        let started = Deferred<Void, Never>()
        let child = Transport.process(
            Configuration(executable: .path("/bin/sh"), arguments: ["-c", script, path.string], platformOptions: options), exitGrace: .milliseconds(20), standardError: { _ in started.resolve() })
        let connection = Connection(to: child)
        async let running = Result { () async throws(JSONRPCError) in try await connection.run() }
        _ = await started.outcome()
        connection.close()
        _ = await running
        let deadline = ContinuousClock.now + .seconds(2)
        let isReleased = await (0..<200).async.contains { _ in
            try? await Task.sleep(for: .milliseconds(10))
            var byte = UInt8.zero
            return unsafe read(reader.descriptor.rawValue, &byte, 1) == 0 && ContinuousClock.now < deadline
        }
        #expect(isReleased)
    }

    @Test func aListenerThatFallsBehindEndsAloneAtItsLimit() async throws {
        let transport = LineTransport()
        let connection = Connection(to: .messages(transport.lines, write: transport.write), options: .init(timeout: .seconds(5)))
        let behind = connection.subscribe(to: "progress" as RemoteMethod<Int, Never>)
        let latest = connection.subscribe(to: "progress" as RemoteMethod<Int, Never>, bufferingPolicy: .bufferingNewest(1))
        async let running = Result { () async throws(JSONRPCError) in try await connection.run() }
        (0..<1 << 14).forEach { value in transport.input.yield(Data(#"{"jsonrpc":"2.0","method":"progress","params":\#(value)}"#.utf8)) }
        transport.input.finish()
        try await running.get()
        let (read, kept) = await (Result { try await Array(behind) }, Result { try await latest.first { _ in true } })
        expectNoDifference((read.failure as? JSONRPCError)?.reason, JSONRPCError.atCapacity.reason)
        expectNoDifference(try kept.get()?.get(), 1 << 14 - 1)
    }

    @Test func aPeerThatFloodsAConnectionWithCallsIsRefusedPastItsLimit() async throws {
        let transport = LineTransport()
        let options = Connection<JSONRPCError>.Options(timeout: .seconds(5), maxConcurrentCalls: 2, handler: { _, _ throws(any Error) in try await Task.waitForCancellation() })
        let connection = Connection(to: .messages(transport.lines, write: transport.write), dialect: .standard, options: options)
        async let running = Result { () async throws(JSONRPCError) in try await connection.run() }
        (1...3).forEach { id in transport.input.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"ask"}"#.utf8)) }
        let refused = try #require(await transport.written.first { _ in true })
        expectNoDifference(try JSONDecoder().decode([String: JSONValue].self, from: refused)["id"], .integer(3))
        connection.close()
        try await running.get()
    }

    @Test func aPeerThatRepeatsTheIdOfARunningCallStartsItOnce() async throws {
        let transport = LineTransport()
        let started = Atomic(0)
        let options = Connection<JSONRPCError>.Options(
            timeout: .seconds(5),
            handler: { method, _ throws(any Error) in
                switch method {
                case "hold":
                    started.add(1, ordering: .relaxed)
                    try await Task.waitForCancellation()
                default: return .null
                }
            })
        let connection = Connection(to: .messages(transport.lines, write: transport.write), dialect: .standard, options: options)
        async let running = Result { () async throws(JSONRPCError) in try await connection.run() }
        [(1, "hold"), (1, "hold"), (1, "hold"), (2, "ask")].forEach { id, method in transport.input.yield(Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)"}"#.utf8)) }
        let answered = try #require(await transport.written.first { _ in true })
        expectNoDifference(try JSONDecoder().decode([String: JSONValue].self, from: answered)["id"], .integer(2))
        connection.close()
        try await running.get()
        expectNoDifference(started.load(ordering: .relaxed), 1)
    }

    @Test func requestsGivenUpWhileThePeerReadsNothingLeaveAtMostTheirLimitBehind() async throws {
        let released = Deferred<Void, Never>()
        let limit = 2
        let interrupts = Atomic(0)
        let peer = StoppedPeer.silent { message in
            switch String(decoding: message, as: UTF8.self).contains("Interrupt") {
            case true:
                interrupts.add(1, ordering: .relaxed)
                _ = await released.outcome()
            case false: ()
            }
        }
        let connection = Connection(to: peer, options: .init(timeout: timeout, maxConcurrentCalls: limit, clock: HeldClock.passing([callLimit])))
        async let running = Result { () async throws(JSONRPCError) in try await connection.run() }
        await (0..<16).async.forEach { _ in _ = await Result { () async throws(JSONRPCError) in try await connection.request("sum" as RemoteMethod<[Int], Int>, within: callLimit) } }
        released.resolve()
        try await (0..<64).async.forEach { _ in try await connection.notify("next" as RemoteMethod<[Int], Never>) }
        connection.close()
        try await running.get()
        #expect(interrupts.load(ordering: .relaxed) <= limit + 2)
    }

    @Test func aClientThatReadsNoAnswerLosesItsConnection() async throws {
        let blocked = Deferred<Void, Never>()
        try await Host.serving(clock: HeldClock { _ in _ = await blocked.outcome() }) { host, url in
            try await Client.connected(to: url) { client in
                try await (1...4).async.forEach { id in try await client.call(id, "text", #"{"size":\#(1 << 22)}"#) }
                _ = await Array(host.performed.prefix(4))
                blocked.resolve()
                let dropped = await host.dropped.first { _ in true }?.reason
                expectNoDifference(dropped, JSONRPCError.timedOut(timeout).reason)
            }
        }
    }

    @Test func aClientThatLeavesEndsTheCallsNobodyWillRead() async throws {
        try await Host.serving(clock: HeldClock.passing([Server.Configuration().inputEndGrace])) { host, url in
            try await Client.connected(to: url) { client in
                try await client.call(1, "hold", "{}")
                _ = await host.performed.first { _ in true }
            }
            #expect(await host.cancelled.contains { _ in true })
        }
    }

    @Test func notificationsPastTheLimitAreDroppedAndReported() async throws {
        let transport = LineTransport()
        let (drops, drop) = AsyncStream<JSONRPCError>.makeStream()
        let server = Server(
            on: .messages(transport.lines, write: transport.write), configuration: .init(maxConcurrentCalls: 2), onDrop: { failure in drop.yield(failure) },
            { (_: Request) async throws in try await Task.waitForCancellation() })
        let running = Task { try await server.run() }
        (0..<3).forEach { _ in transport.input.yield(Data(#"{"jsonrpc":"2.0","method":"hold"}"#.utf8)) }
        let dropped = await drops.first { _ in true }?.reason
        expectNoDifference(dropped, JSONRPCError.atCapacity.reason)
        running.cancel()
        try await running.value
    }

    @Test(arguments: [true, false]) func closingWaitsForWhatIsBeingWrittenAndNoLongerThanTheTimeout(isRead: Bool) async throws {
        let (taken, take) = AsyncStream<Void>.makeStream()
        let closed = Deferred<Void, Never>()
        let written = Atomic(0)
        let connection = Connection(
            to: StoppedPeer.silent { _ in
                take.yield()
                _ = await closed.outcome()
                switch isRead {
                case true: ()
                case false: try await Task.waitForCancellation()
                }
                try await (0..<1_000).async.forEach { _ in
                    await Task.yield()
                    try Task.checkCancellation()
                }
                written.add(1, ordering: .relaxed)
            },
            options: .init(
                timeout: timeout,
                clock: HeldClock { duration in
                    switch (duration, isRead) {
                    case (timeout, false): _ = await closed.outcome()
                    default: try await Task.waitForCancellation()
                    }
                }))
        let running = Task { await Result { () async throws(JSONRPCError) in try await connection.run() } }
        try await connection.notify("exit" as RemoteMethod<[Int], Never>)
        _ = await taken.first { _ in true }
        connection.close()
        closed.resolve()
        let ending = await running.value.failure?.reason
        expectNoDifference(ending, nil)
        expectNoDifference(written.load(ordering: .relaxed), isRead ? 1 : 0)
    }
}
