internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Darwin
internal import Encoding
internal import Files
internal import Foundation
internal import NIOCore
internal import NIOPosix
internal import Subprocess
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

@testable internal import JSONRPC

// --- [FIXTURES] ------------------------------------------------------------------------

private let (callLimit, timeout) = (Duration.seconds(5), Duration.seconds(60))

private struct StoppedPeer: CustomTestStringConvertible, CustomTestArgumentEncodable {
    static let messageLimit = 1 << 12
    static let all = [
        Self(testDescription: "answers nothing", transport: { silent { _ in } }, passing: [callLimit], ending: .timedOut(callLimit), closesTheConnection: false),
        Self(testDescription: "reads nothing", transport: { silent { _ in try await Task.waitForCancellation() } }, passing: [callLimit], ending: .timedOut(callLimit), closesTheConnection: false),
        Self(
            testDescription: "reads nothing for the timeout of the connection", transport: { silent { _ in try await Task.waitForCancellation() } }, passing: [timeout],
            requestLimit: timeout + callLimit, ending: .timedOut(timeout)),
        Self(testDescription: "never ends its message", transport: { .process(.shell("while :; do printf xxxxxxxxxxxxxxxx; done"), exitGrace: .zero) }, ending: .overflow(limit: messageLimit))
    ]

    let testDescription: String
    let transport: @Sendable () -> Transport
    var passing: Set<Duration> = []
    var requestLimit = callLimit
    let ending: JSONRPCError
    var closesTheConnection = true

    func encodeTestArgument(to encoder: some Encoder) throws { try testDescription.encode(to: encoder) }

    static func silent(write: @escaping @Sendable (Data) async throws -> Void) -> Transport { .messages(AsyncStream<Data>.makeStream().stream, write: write) }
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
    @Test(arguments: [Result<Void, JSONRPCError>.success(()), .failure(.closed), .failure(.system(.brokenPipe)), .failure(.system(.connectionReset))]) func aChildExitExplainsSuccessOrDisconnection(
        exchange: Result<Void, JSONRPCError>
    ) {
        let failure = JSONRPCError.childFailure(exchange, status: .exited(9), diagnostics: ("diagnostic", []), handoff: [], writer: nil, cleanup: [], outer: nil)
        expectNoDifference(failure?.reason, JSONRPCError.exited(.exited(9), standardError: "diagnostic").reason)
    }

    @Test func aFailedExchangeKeepsEveryIndependentFailureBeforeLateCancellation() async {
        let result = await Task {
            Task.cancelCurrent()
            return JSONRPCError.childFailure(
                .failure(.unexpected(.result)), status: .exited(2), diagnostics: (tail: "error", failures: [.overflow(limit: 4)]), handoff: [], writer: .system(.brokenPipe),
                cleanup: [.system(.notPermitted), .system(.noChildProcess)], outer: .transport(Errno.ioError))
        }.value
        expectNoDifference(result?.errors.map(\.reason.name), ["unexpected", "system", "system", "system", "overflow", "transport"])
        expectNoDifference(result?.errors.compactMap { $0[case: \.system] }, [.brokenPipe, .notPermitted, .noChildProcess])
    }

    @Test func aRefusedHandoffPreventsExchangeAndAWonCancellationSurvives() async {
        let failures = JSONRPCError.childFailure(
            nil, status: nil, diagnostics: ("", [.closed]), handoff: [.system(.brokenPipe), .system(.ioError)], writer: .alreadyRunning, cleanup: [], outer: .atCapacity)
        expectNoDifference(failures?.errors.map(\.reason.name), ["system", "system", "alreadyRunning", "closed", "atCapacity"])
        let cancelled = await Task {
            Task.cancelCurrent()
            return JSONRPCError.childFailure(.failure(.cancelled), status: .exited(1), diagnostics: ("", []), handoff: [], writer: nil, cleanup: [.closed], outer: nil)
        }.value
        expectNoDifference(cancelled?.errors.map(\.reason.name), ["cancelled", "closed"])
    }

    // --- [DEADLINES]

    @Test(arguments: StoppedPeer.all) fileprivate func aCallEndsWhateverItsPeerStopsDoing(peer: StoppedPeer) async throws {
        let connection = Connection(to: peer.transport(), options: .init(timeout: timeout, maxMessageBytes: StoppedPeer.messageLimit, clock: HeldClock.passing(peer.passing)))
        let running = Task { await Result(catching: connection.run) }
        let refused = await connection.outcome(of: [1], within: peer.requestLimit)
        running.cancel()
        let ended = await running.value
        expectNoDifference([refused.failure?.reason, ended.failure?.reason], [peer.ending.reason, peer.closesTheConnection ? peer.ending.reason : nil])
    }

    @Test(arguments: [true, false]) func aChildThatClosesItsOutputAndIgnoresTerminationIsKilled(streaming: Bool) async throws {
        let hold = try NamedPipe("hold")
        defer { hold.send() }
        var options = PlatformOptions()
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .zero)]
        let child = Configuration.shell(#"trap '' TERM; read -r _; echo held >&2; exec >&-; read -r _ < "$1""#, hold.path.string, options: options)
        let connection = Connection(to: .process(child, exitGrace: .zero), options: .init(clock: HeldClock.stopped))
        async let running = Result(catching: connection.run)
        let refused = await #expect(throws: JSONRPCError.self) { () async throws -> Int? in
            try await streaming
                ? connection.stream(.sum, [1]) { replies async throws(JSONRPCError) in
                    var iterator = replies.makeAsyncIterator()
                    return try await iterator.next()?.first
                } : connection.request(.sum, [1])
        }
        let ended = await running
        let expected = JSONRPCError.exited(.signaled(9), standardError: "held\n")
        expectNoDifference([refused?.reason, ended.failure?.reason], [expected.reason, expected.reason])
    }

    @Test func aChildThatReadsOneByteCannotHoldTheWriterPastItsDeadline() async throws {
        let hold = try NamedPipe("hold")
        defer { hold.send() }
        let accepted = Deferred<Void, Never>()
        let child = Configuration.shell(#"IFS= read -r -n 1 _ && echo accepted >&2 && read -r _ < "$1""#, hold.path.string)
        let connection = Connection(
            to: .process(child, exitGrace: .zero) { line in (line == "accepted" ? accepted : nil)?.resolve() },
            options: .init(timeout: callLimit, clock: HeldClock.passing([callLimit], after: accepted)))
        async let running = Result(catching: connection.run)
        let refused = await #expect(throws: JSONRPCError.self) { try await connection.request(RemoteMethod<String, Int>("ask"), String(repeating: "x", count: 1 << 22), within: timeout) }
        let ended = await running
        expectNoDifference([refused?[case: \.timedOut], ended.failure?[case: \.timedOut]], [callLimit, callLimit])
    }

    @Test(arguments: [(.success(()), nil), (nil, .timedOut(timeout)), (.failure(.ioError), .system(.ioError))] as [(Result<Void, Errno>?, JSONRPCError?)])
    func closingWaitsForWhatIsBeingWrittenAndNoLongerThanTheTimeout(ending: Result<Void, Errno>?, expected: JSONRPCError?) async throws {
        let (taken, writable, expire) = (Deferred<Void, Never>(), Deferred<Void, Errno>(), Deferred<Void, Never>())
        let connection = Connection(
            to: StoppedPeer.silent { _ in
                taken.resolve()
                try await writable.outcome()?.get()
            }, options: .init(timeout: timeout, clock: HeldClock.passing([timeout], after: expire)))
        async let running = Result(catching: connection.run)
        async let waiting = connection.outcome(of: [1], within: callLimit)
        try await taken.value()
        connection.close()
        #expect(await waiting.failure?.is(\.closed) == true)
        switch ending {
        case let result?: writable.resolve(with: result)
        case nil: expire.resolve()
        }
        let ended = await running
        expectNoDifference(ended.failure?.reason, expected?.reason)
    }

    // --- [CHILD_ERRORS]

    @Test(arguments: [(1 << 18, 1 << 10), (1 << 10, 0)]) func aChildThatNeverEndsALineOfItsErrorsStillAnswers(size: Int, limit: Int) async throws {
        let reported = Recorded<Int>()
        let script = #"IFS= read -r line; printf '%*s' "$1" '' >&2; printf '%s\n' "${line/\"method\":\"sum\"/\"result\":7}""#
        let connection = Connection(to: .process(.shell(script, String(size)), errorLimit: limit) { line in reported.append(line.count) }, options: .init(clock: HeldClock.stopped))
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

    @Test(arguments: [(#"printf 'not-json\n'; exit 4"#, nil), (#"printf 'left\n' >&2; exit 4"#, JSONRPCError.exited(.exited(4), standardError: "left\n"))] as [(String, JSONRPCError?)])
    func aProtocolFailureOutranksTheExitThatOutranksADisconnection(script: String, exit: JSONRPCError?) async throws {
        let failure = try await #require(throws: JSONRPCError.self) { try await Connection(to: .process(.shell(script), exitGrace: .milliseconds(20))).run() }
        #expect(failure.is(\.decoding) == (exit == nil))
        expectNoDifference(exit.map { _ in failure.reason }, exit?.reason)
    }

    @Test(arguments: [0, 5]) func aCleanExchangeStillEndsWithTheStatusOfItsChild(status: Int32) async throws {
        let script = #"IFS= read -r line; printf '%s\n' "${line/\"method\":\"sum\"/\"result\":9}"; cat >/dev/null; printf 'late\n' >&2; exit \#(status)"#
        let connection = Connection(to: .process(.shell(script)), options: .init(clock: HeldClock.stopped))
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
        let connection = Connection(to: .process(child, exitGrace: .milliseconds(20)) { line in (line == "ready" ? ready : nil)?.resolve() })
        let running = Task { await Result(catching: connection.run) }
        defer {
            running.cancel()
            _ = await running.value
        }
        try await ready.value()
        @Sendable func read() throws(Errno) -> Int {
            var byte = UInt8.zero
            return try fileCall(retryingInterrupts: true) { unsafe Darwin.read(held.descriptor.rawValue, &byte, 1) }
        }
        try #require(throws: Errno.wouldBlock) { try read() }
        leaderExits ? leader.send() : connection.close()
        let ended = await running.value
        try (leaderExits ? ended : nil)?.get()
        let departure = try await Task.withDeadline(in: .seconds(2)) {
            do { return try read() } catch Errno.wouldBlock { return try await held.descriptor.chunks(ofSize: 1).first { _ in true }?.count ?? 0 }
        }
        expectNoDifference(departure, 0)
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
            let connection = Connection(to: .process(child, exitGrace: .milliseconds(20)) { line in (line == "ready" ? ready : nil)?.resolve() })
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
        let ready = try NamedPipe("ready")
        let finished = try NamedPipe("finished")
        defer { stayed.send() }
        let reported = Recorded<String>()
        let script = #"""
            printf '{"jsonrpc":"2.0","method":"done","params":7}\n'
            printf 'tail\n' >&2
            (
                trap '' PIPE
                exec 3< "$1"
                echo ready > "$2"
                read -r _ <&3
                printf '{"jsonrpc":"2.0","method":"done","params":9}\n'
                printf 'late\n' >&2
                echo finished > "$3"
            ) &
            read -r _ < "$2"
            """#
        let child = Configuration.shell(script, stayed.path.string, ready.path.string, finished.path.string)
        let connection = Connection(to: .process(child, exitGrace: .zero) { line in reported.append(line) })
        let done = connection.subscribe(to: RemoteMethod<Int, Never>("done"))
        try await connection.run()
        stayed.send()
        let completion = try await finished.line(within: .seconds(2))
        expectNoDifference(completion, "finished")
        let notified = await Array(done.results())
        expectNoDifference(try notified.dropLast().map { try $0.get().get() }, [7])
        #expect(notified.last?.failure?.is(\.closed) == true)
        expectNoDifference(reported.elements, ["tail"])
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
        let connection = Connection(to: .process(Configuration(executable: .path(try TemporaryFolder.current.path.appending("missing")))), options: .init(clock: HeldClock.stopped))
        let waiting = Task.immediate { await connection.outcome(of: [1]) }
        #expect(await Result(catching: connection.run).failure?.is(\.process) == true)
        #expect(await waiting.value.failure?.is(\.process) == true)
    }

    @Test func refusesSetupBeforeStartingTheChild() async throws {
        let started = try TemporaryFolder.current.path.appending("started")
        var options = PlatformOptions()
        unsafe options.preSpawnProcessConfigurator = { _, _ in throw Errno.permissionDenied }
        let connection = Connection(to: .process(.shell(#"echo started > "$1""#, started.string, options: options)))
        let error = try await #require(throws: JSONRPCError.self) { try await connection.run() }
        expectNoDifference(error[case: \.system], .permissionDenied)
        #expect(try started.url.contents() == nil)
    }

    @Test(arguments: [true, false]) func cancellationBeforeOrDuringSetupPreventsLaunch(beforeSetup: Bool) async throws {
        let started = try TemporaryFolder.current.path.appending("started")
        let (entered, resume) = (Deferred<Bool, Never>(), Deferred<Void, Never>())
        var options = PlatformOptions()
        unsafe options.preSpawnProcessConfigurator = { _, _ in
            entered.resolve(true)
            _ = resume.wait()
        }
        let connection = Connection(to: .process(.shell(#"echo started > "$1""#, started.string, options: options)))
        let cancel: (@Sendable () -> Void)? = beforeSetup ? Task.cancelCurrent : nil
        let running = Task {
            defer { entered.resolve(false) }
            cancel?()
            try await connection.run()
        }
        let configured = await entered.outcome()
        running.cancel()
        resume.resolve()
        try await running.value
        expectNoDifference(configured?.get(), !beforeSetup)
        let error = try await #require(throws: JSONRPCError.self) { _ = try await connection.processIdentifier }
        #expect(error.is(\.cancelled))
        #expect(try started.url.contents() == nil)
    }

    // --- [CLIENTS]

    @Test func aClientThatReadsNoAnswerLosesItsConnection() async throws {
        let blocked = Deferred<Void, Never>()
        try await Host.serving(clock: HeldClock { _ in _ = await blocked.outcome() }) { host, url in
            try await Client.connected(to: url) { client in
                let calls = 1...4
                try await calls.async.forEach { id in try await client.call(id, "text", #"{"size":\#(1 << 22)}"#) }
                _ = await Array(host.performed.prefix(calls.count))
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
        let configuration = Server.Configuration(maxConcurrentCalls: 2)
        let server = Server(on: wire.transport(), configuration: configuration, onDrop: { failure in drop.yield(failure) }, { (_: Request) async throws in try await Task.waitForCancellation() })
        let serving = Task {
            defer { drop.finish() }
            try await server.run()
        }
        defer {
            serving.cancel()
            _ = await serving.result
        }
        (0...configuration.maxConcurrentCalls).forEach { _ in wire.push(#"{"jsonrpc":"2.0","method":"hold"}"#) }
        let dropped = await drops.first { _ in true }
        expectNoDifference(dropped?.reason, JSONRPCError.atCapacity.reason)
        serving.cancel()
        try await serving.value
    }
}
