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

private let (callLimit, timeout) = (Duration.seconds(5), Duration.seconds(60))

private struct StoppedPeer: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let transport: @Sendable () -> Transport
    var passing: [Duration] = []
    var requestLimit = callLimit
    let ending: JSONRPCError
    var closesTheConnection = true

    static func child(_ script: String) -> Transport {
        var options = PlatformOptions()
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .milliseconds(20))]
        return .process(.shell(script, options: options), exitGrace: .milliseconds(20))
    }

    static func silent(write: @escaping @Sendable (Data) async throws -> Void) -> Transport { .messages(AsyncStream<Data>.makeStream().stream, write: write) }

    static let all = [
        Self(testDescription: "answers nothing", transport: { silent { _ in } }, passing: [callLimit], ending: .timedOut(callLimit), closesTheConnection: false),
        Self(testDescription: "reads nothing", transport: { silent { _ in try await Task.waitForCancellation() } }, passing: [callLimit], ending: .timedOut(callLimit), closesTheConnection: false),
        Self(
            testDescription: "reads nothing for the timeout of the connection", transport: { silent { _ in try await Task.waitForCancellation() } }, passing: [timeout],
            requestLimit: timeout + callLimit, ending: .timedOut(timeout)),
        Self(testDescription: "never ends its message", transport: { child("while :; do printf xxxxxxxxxxxxxxxx; done") }, ending: .overflow(limit: 1 << 12)),
        Self(
            testDescription: "ends its output and stays", transport: { child("trap '' TERM; echo held >&2; exec >&-; while :; do sleep 1; done") },
            ending: .exited(.signaled(9), standardError: "held\n"))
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
        let client = Self(channel: try await bootstrap.connect(unixDomainSocketPath: url.localPath.string).get())
        defer { _ = await Result { try await client.channel.close() } }
        try await body(client)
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
        try await withService { ready in
            try await Server(
                on: .socket(url), configuration: .init(timeout: timeout), clock: clock, onReady: { ready(()) }, onDrop: { failure in drop.yield(failure) },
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
                }
            ).run()
        } _: { _ in
            try await body(Self(performed: performed, cancelled: cancelled, dropped: dropped), url)
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.socketFolder, .timeLimit(.minutes(1))) struct StoppedPeerTests {

    // --- [DEADLINES]

    @Test(arguments: StoppedPeer.all) fileprivate func aCallEndsWhateverItsPeerStopsDoing(peer: StoppedPeer) async throws {
        let connection = Connection(to: peer.transport(), options: .init(timeout: timeout, maxMessageBytes: 1 << 12, clock: HeldClock.passing(peer.passing)))
        let running = Task { await Result(catching: connection.run) }
        let refused = await connection.outcome(of: [1], within: peer.requestLimit)
        running.cancel()
        let ended = await running.value
        expectNoDifference([refused.failure?.reason, ended.failure?.reason], [peer.ending.reason, peer.closesTheConnection ? peer.ending.reason : nil])
    }

    @Test func aChildThatReadsOneByteCannotHoldTheWriterPastItsDeadline() async throws {
        let accepted = Deferred<Void, Never>()
        let child = Configuration.shell("dd bs=1 count=1 of=/dev/null 2>/dev/null && echo accepted >&2 && exec sleep 60")
        let connection = Connection(
            to: .process(child, exitGrace: .zero) { _ in accepted.resolve() }, options: .init(timeout: callLimit, clock: HeldClock.expiring(callLimit, once: accepted)))
        async let running = Result(catching: connection.run)
        let refused = await #expect(throws: JSONRPCError.self) { try await connection.request(RemoteMethod<String, Int>("ask"), String(repeating: "x", count: 1 << 22), within: timeout) }
        let ended = await running
        expectNoDifference([refused?[case: \.timedOut], ended.failure?[case: \.timedOut]], [callLimit, callLimit])
    }

    @Test(arguments: [("written", nil), ("timedOut", JSONRPCError.timedOut(timeout)), ("failed", .system(.ioError))] as [(String, JSONRPCError?)])
    func closingWaitsForWhatIsBeingWrittenAndNoLongerThanTheTimeout(ending: String, expected: JSONRPCError?) async throws {
        let (taken, writable, expire) = (Deferred<Void, Never>(), Deferred<Void, any Error>(), Deferred<Void, Never>())
        let connection = Connection(
            to: StoppedPeer.silent { _ in
                taken.resolve()
                try await writable.outcome()?.get()
            }, options: .init(timeout: timeout, clock: HeldClock.expiring(timeout, once: expire)))
        async let running = Result(catching: connection.run)
        async let waiting = connection.outcome(of: [1], within: callLimit)
        try await taken.value()
        connection.close()
        #expect(await waiting.failure?.is(\.closed) == true)
        switch ending {
        case "timedOut": expire.resolve()
        case "failed": writable.resolve(with: .failure(Errno.ioError))
        default: writable.resolve()
        }
        let ended = await running
        expectNoDifference(ended.failure?.reason, expected?.reason)
    }

    // --- [CHILD_ERRORS]

    @Test(arguments: [(1 << 18, 1 << 10), (1 << 10, 0)]) func aChildThatNeverEndsALineOfItsErrorsStillAnswers(size: Int, limit: Int) async throws {
        let reported = Recorded<Int>()
        let script = #"IFS= read -r line; head -c \#(size) /dev/zero | tr '\0' x >&2; printf '%s\n' "$line" | sed 's/"method":"[^"]*"/"result":7/'"#
        let connection = Connection(to: .process(.shell(script), errorLimit: limit) { line in reported.append(line.count) }, options: .init(timeout: .seconds(20)))
        async let running: Void = connection.run()
        let answer = try await connection.request(.sum)
        connection.close()
        try await running
        expectNoDifference([answer, reported.elements.reduce(0, +), reported.elements.max()], [7, size, max(1, limit)])
    }

    @Test func theTailOfItsErrorsOpensOnAWholeScalar() async throws {
        let child = Transport.process(.shell(#"printf 'a\360\237\230\200xy' >&2; exit 2"#), errorLimit: 5)
        let ended = try await #require(throws: JSONRPCError.self) { try await Connection(to: child).run() }
        #expect(try #require(ended[case: \.exited]) == (.exited(2), "xy"))
    }

    @Test(arguments: [
        (#"printf 'not-json\n'; exit 4"#, nil), (#"printf 'left\n' >&2; exit 4"#, JSONRPCError.exited(.exited(4), standardError: "left\n"))
    ] as [(String, JSONRPCError?)]) func aProtocolFailureOutranksTheExitThatOutranksADisconnection(script: String, exit: JSONRPCError?) async throws {
        let failure = try await #require(throws: JSONRPCError.self) { try await Connection(to: .process(.shell(script), exitGrace: .milliseconds(20))).run() }
        #expect(failure.is(\.decoding) == (exit == nil))
        expectNoDifference(exit.map { _ in failure.reason }, exit?.reason)
    }

    @Test(arguments: [0, 5]) func aCleanExchangeStillEndsWithTheStatusOfItsChild(status: Int32) async throws {
        let script = #"IFS= read -r line; printf '%s\n' "$line" | sed 's/"method":"[^"]*"/"result":9/'; cat >/dev/null; printf 'late\n' >&2; exit \#(status)"#
        let connection = Connection(to: .process(.shell(script)), options: .init(timeout: .seconds(5)))
        async let running = Result(catching: connection.run)
        let answer = try await connection.request(.sum)
        connection.close()
        let ended = await running
        let expected = status == 0 ? nil : JSONRPCError.exited(.exited(status), standardError: "late\n").reason
        #expect((answer, ended.failure?.reason) == (9, expected))
    }

    // --- [DESCENDANTS]

    @Test(arguments: [true, false]) func endsWhatItsChildStartedThoughThatIgnoresTheRequest(leaderExits: Bool) async throws {
        let held = try NamedPipe("held", .readOnly)
        let leader = try NamedPipe("leader")
        let descendant = try NamedPipe("descendant")
        defer {
            leader.send()
            descendant.send()
        }
        var options = PlatformOptions()
        options.createSession = true
        options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: .milliseconds(20))]
        let ready = Deferred<Void, Never>()
        let script = #"(trap '' TERM; exec 3> "$1"; echo ready >&2; read -r _ < "$2") & read -r _ < "$3""#
        let child = Configuration.shell(script, held.path.string, descendant.path.string, leader.path.string, options: options)
        let connection = Connection(to: .process(child, exitGrace: .milliseconds(20)) { _ in ready.resolve() })
        let running = Task { await Result(catching: connection.run) }
        defer { running.cancel() }
        _ = await ready.outcome()
        var byte = UInt8.zero
        #expect(throws: Errno.wouldBlock) { try fileCall { unsafe Darwin.read(held.descriptor.rawValue, &byte, 1) } }
        leaderExits ? leader.send() : connection.close()
        let ended = await running.value
        try (leaderExits ? ended : nil)?.get()
        let chunks = held.descriptor.chunks()
        let departure = try await Task.withDeadline(in: .seconds(2)) { try await chunks.first { _ in true } }
        #expect(departure == .some(nil))
    }

    @Test func aGroupItWasGivenOutlivesItsChild() async throws {
        let sentinel = try NamedPipe("sentinel")
        let held = try NamedPipe("held")
        defer {
            sentinel.send()
            held.send()
        }
        let path = held.path.string
        var leading = PlatformOptions()
        leading.processGroupID = 0
        let given = try await Subprocess.run(Configuration.shell(#"read -r _ < "$1""#, sentinel.path.string, options: leading), input: .none, output: .discarded, error: .discarded) { group in
            var options = PlatformOptions()
            options.processGroupID = group.processIdentifier.value
            options.teardownSequence = [.gracefulShutDown(toProcessGroup: true, allowedDurationToNextStep: .milliseconds(20))]
            let ready = Deferred<Void, Never>()
            let child = Configuration.shell(#"trap '' TERM; echo ready >&2; read -r _ < "$1""#, path, options: options)
            let connection = Connection(to: .process(child, exitGrace: .milliseconds(20)) { _ in ready.resolve() })
            async let running = Result(catching: connection.run)
            _ = await ready.outcome()
            connection.close()
            let ended = await running
            expectNoDifference(ended.failure?.reason, JSONRPCError.exited(.signaled(9), standardError: "ready\n").reason)
            sentinel.send()
        }
        expectNoDifference(given.terminationStatus, .exited(0))
    }

    @Test func readsWhatItsChildLeftInBothPipesThoughAnotherWriterStays() async throws {
        let stayed = try NamedPipe("stayed")
        defer { stayed.send() }
        let reported = Recorded<String>()
        let script = #"printf '{"jsonrpc":"2.0","method":"done","params":7}\n'; printf 'tail\n' >&2; (read -r _ < "$1") & exit 0"#
        let connection = Connection(to: .process(.shell(script, stayed.path.string), exitGrace: .milliseconds(20)) { line in reported.append(line) })
        let done = connection.subscribe(to: RemoteMethod<Int, Never>("done"))
        try await connection.run()
        let notified = await Array(done.results())
        #expect((notified.compactMap(\.[case: \.success]).compactMap(\.[case: \.success]), reported.elements) == ([7], ["tail"]))
    }

    // --- [LAUNCH]

    @Test(arguments: [(0, Errno.invalidArgument), (1, .tooManyOpenFiles)] as [(Int, Errno)]) func refusesANegativeGroupBeforeAnyPipeAndASecondPipeWithoutRoom(pipes: Int, code: Errno) async {
        await #expect(processExitsWith: .success) { [pipes, code = code.rawValue as CInt] in
            let configured = Atomic(false)
            var options = PlatformOptions()
            options.processGroupID = pipes == 0 ? -1 : nil
            unsafe options.preSpawnProcessConfigurator = { _, _ in configured.store(true, ordering: .relaxed) }
            let connection = Connection(to: .process(.shell(":", options: options)))
            let ended = try await ExitTest.current?.withFileDescriptorLimit(allowingPipes: pipes) { await Result(catching: connection.run) }
            expectNoDifference(ended?.failure?[case: \.system], Errno(rawValue: code))
            let ran = configured.load(ordering: .relaxed)
            #expect(!ran)
        }
    }

    @Test func aMissingExecutableFailsTheConnectionAndItsWaitingCall() async throws {
        let connection = Connection(to: .process(Configuration(executable: .path("/nonexistent/binary"))), options: .init(timeout: .seconds(5)))
        let waiting = Task.immediate { await connection.outcome(of: [1]) }
        #expect(await Result(catching: connection.run).failure?.is(\.process) == true)
        #expect(await waiting.value.failure?.is(\.process) == true)
    }

    @Test(arguments: [true, false]) func aLaunchCancelledOrRefusedInSetupStartsNoChild(cancelled: Bool) async throws {
        let started = try TemporaryFolder.current.path.appending("started")
        var options = PlatformOptions()
        unsafe options.preSpawnProcessConfigurator = { _, _ in throw Errno.permissionDenied }
        let connection = Connection(to: .process(.shell(#"echo started > "$1""#, started.string, options: options)))
        let running = Task { () async -> JSONRPCError? in
            (0..<(cancelled ? 1 : 0)).forEach { _ in Task<Never, Never>.cancelCurrent() }
            return await Result(catching: connection.run).failure
        }
        let failure = try #require(await running.value)
        #expect(cancelled ? failure.is(\.cancelled) : failure[case: \.system] == .permissionDenied || failure.is(\.process))
        #expect(try started.url.contents() == nil)
    }

    // --- [CLIENTS]

    @Test func aClientThatReadsNoAnswerLosesItsConnection() async throws {
        let blocked = Deferred<Void, Never>()
        try await Host.serving(clock: HeldClock { _ in _ = await blocked.outcome() }) { host, url in
            try await Client.connected(to: url) { client in
                try await (1...4).async.forEach { id in try await client.call(id, "text", #"{"size":\#(1 << 22)}"#) }
                _ = await Array(host.performed.prefix(4))
                blocked.resolve()
                let dropped = await host.dropped.first { _ in true }
                expectNoDifference(dropped?.reason, JSONRPCError.timedOut(timeout).reason)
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
        let (drops, drop) = AsyncStream<JSONRPCError>.makeStream()
        let wire = LineTransport()
        let server = Server(on: wire.transport(), configuration: .init(maxConcurrentCalls: 2), onDrop: { failure in drop.yield(failure) }) { (_: Request) async throws in
            try await Task.waitForCancellation()
        }
        let serving = Task { try await server.run() }
        (0..<3).forEach { _ in wire.push(#"{"jsonrpc":"2.0","method":"hold"}"#) }
        let dropped = await drops.first { _ in true }
        expectNoDifference(dropped?.reason, JSONRPCError.atCapacity.reason)
        serving.cancel()
        try await serving.value
    }
}
