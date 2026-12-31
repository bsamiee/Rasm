internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import Subprocess
internal import Synchronization
internal import System
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

extension RemoteMethod<[Int], Int> { static var sum: Self { "sum" } }

extension RemoteMethod<[String: Int], Never> {
    fileprivate static var progress: Self { "progress" }
    fileprivate static var total: Self { "total" }
}

extension Connection<JSONRPCError> {
    func outcome(of numbers: [Int]?, within limit: Duration? = nil) async -> Result<Int, JSONRPCError> {
        await Result { () async throws(JSONRPCError) in try await request(.sum, numbers, within: limit) }
    }

    fileprivate func messages(readBy peer: LineTransport) async throws -> [[String: JSONValue]] {
        try await notify(.progress, ["done": 1])
        return try await Array(peer.decoded([String: JSONValue].self).prefix { message in message["method"] != .string("progress") })
    }
}

extension Configuration {
    static func shell(_ script: String, _ arguments: String..., options: PlatformOptions = PlatformOptions()) -> Self {
        Self(
            executable: .name("bash"), arguments: Arguments(["-c", script, "bash"] + arguments), environment: .custom([:]).updating(["PATH": ProcessInfo.processInfo.environment["PATH"]]),
            platformOptions: options)
    }
}

extension ThrowingStream.AsyncIterator { fileprivate mutating func outcome() async -> Result<Element?, Failure> { await Result { () async throws(Failure) in try await next() } } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConnectionTests {

    // --- [REPLIES]

    @Test func matchesRepliesToRequestsByIDWhateverTheirOrder() async throws {
        try await LineTransport.connect { connection, peer in
            async let first = connection.request(.sum, [2, 3])
            async let second = connection.request(.sum, [10, 20])
            let requests = [try await peer.sent(), try await peer.sent()]
            let totals: [JSONValue: Int128] = [.array([.integer(2), .integer(3)]): 5, .array([.integer(10), .integer(20)]): 30]
            try requests.reversed().forEach { request in try peer.send(["id": try #require(request["id"]), "result": .integer(try #require(request["params"].flatMap { totals[$0] }))]) }
            let answers = try await [first, second]
            expectNoDifference(answers, [5, 30])
        }
    }

    @Test func readsTheErrorObjectOfARefusal() async throws {
        try await LineTransport.connect { connection, peer in
            async let refused = connection.outcome(of: nil)
            try peer.send(["id": try await peer.sentID(), "error": .object(["code": .number(-32_602), "message": .string("Invalid params")])])
            let refusal = await refused.failure?[case: \.refused]
            expectNoDifference(refusal, .init(code: .invalidParams, message: "Invalid params"))
        }
    }

    @Test func aReplyThatDoesNotDecodeFailsItsOwnRequestAlone() async throws {
        try await LineTransport.connect { connection, peer in
            async let broken = connection.outcome(of: [1])
            try peer.send(["id": try await peer.sentID(), "result": .string("one")])
            #expect(await broken.failure?.is(\.decoding) == true)
            async let answered = connection.request(.sum, [2])
            try peer.send(["id": try await peer.sentID(), "result": .integer(2)])
            let (total, messages) = (try await answered, try await connection.messages(readBy: peer))
            #expect((total, messages) == (2, []))
        }
    }

    @Test func aChunkForACallThatIsNoStreamInterruptsIt() async throws {
        try await LineTransport.connect { connection, peer in
            async let unary = connection.outcome(of: [1])
            let id = try await peer.sentID()
            try peer.chunk(1, to: id)
            let (ended, messages) = (await unary, try await connection.messages(readBy: peer))
            #expect((ended.failure?[case: \.unexpected], messages) == (.chunk, [control("Interrupt", id)]))
        }
    }

    // --- [CANCELLATION]

    @Test(
        arguments: [(Dialect.effect, "@effect/rpc/Interrupt", "requestId"), (.languageServer, "$/cancelRequest", "id"), (.modelContext, "notifications/cancelled", "requestId"), (.standard, nil, nil)]
            as [(Dialect, String?, String?)]) func tellsThePeerOfACancelledRequestInItsOwnProtocol(dialect: Dialect, method: String?, key: String?) async throws
    {
        let sum = RemoteMethod<[String: Int], Int>("sum")
        try await LineTransport.connect(dialect: dialect, options: .init(maxConcurrentCalls: 1, clock: HeldClock.stopped)) { connection, peer in
            let request = Task { await Result { () async throws(JSONRPCError) in try await connection.request(sum, ["value": 1]) } }
            defer {
                request.cancel()
                _ = await request.value
            }
            let id = try await peer.sentID()
            let refused = try await #require(throws: JSONRPCError.self) { try await connection.request(sum, ["value": 0]) }
            #expect(refused.is(\.atCapacity))
            request.cancel()
            #expect(await request.value.failure?.is(\.cancelled) == true)
            let interrupt = try await method == nil ? nil : peer.sent()
            let expected: [String: JSONValue]? = method.flatMap { method in key.map { key in ["jsonrpc": .string("2.0"), "method": .string(method), "params": .object([key: id])] } }
            async let answer = connection.request(sum, ["value": 2])
            try peer.send(["id": try await peer.sentID(), "result": .integer(2)])
            let total = try await answer
            #expect((interrupt, total) == (expected, 2))
        }
    }

    @Test func aTimedOutRequestInterruptsItsPeerAndDiscardsTheLateReply() async throws {
        let (limit, sent) = (Duration.seconds(1), Deferred<Void, Never>())
        try await LineTransport.connect(options: .init(clock: HeldClock.passing([limit], after: sent))) { connection, peer in
            async let expired = connection.outcome(of: [1], within: limit)
            let id = try await peer.sentID()
            sent.resolve()
            let (ended, interrupt) = (await expired, try await peer.sent())
            async let answer = connection.request(.sum, [2])
            let next = try await peer.sentID()
            try peer.send(["id": id, "result": .integer(1)])
            try peer.send(["id": next, "result": .integer(2)])
            let total = try await answer
            #expect((ended.failure?[case: \.timedOut], interrupt, total) == (limit, control("Interrupt", id), 2))
        }
    }

    @Test func aTimedOutCallKeepsItsSlotUntilTheWriterTakesItsInterrupt() async throws {
        let (limit, stall) = (Duration.seconds(1), Stall())
        try await LineTransport.connect(options: .init(maxConcurrentCalls: 1, clock: HeldClock.passing([limit], after: stall.taken)), stalling: stall) { connection, peer in
            let expired = await connection.outcome(of: [1], within: limit)
            let id = try await peer.sentID()
            #expect(await connection.outcome(of: [2]).failure?.is(\.atCapacity) == true)
            stall.release()
            let interrupt = try await peer.sent()
            async let next = connection.request(.sum, [3])
            try peer.send(["id": try await peer.sentID(), "result": .integer(3)])
            let total = try await next
            #expect((expired.failure?[case: \.timedOut], interrupt, total) == (limit, control("Interrupt", id), 3))
        }
    }

    @Test func aCallCancelledBehindAStalledWriterIsNeverSent() async throws {
        let stall = Stall()
        try await LineTransport.connect(options: .init(maxConcurrentCalls: 2, clock: HeldClock.stopped), stalling: stall) { connection, peer in
            async let first = connection.request(.sum, [1])
            let id = try await peer.sentID()
            let queued = Task.immediate { await connection.outcome(of: [2]) }
            queued.cancel()
            #expect(await queued.value.failure?.is(\.cancelled) == true)
            stall.release()
            try peer.send(["id": id, "result": .integer(1)])
            _ = try await first
            let messages = try await connection.messages(readBy: peer)
            expectNoDifference(messages, [])
        }
    }

    @Test func withdrawnNotificationsReturnTheirBytesToTheAllowance() async throws {
        let (stall, note) = (Stall(), RemoteMethod<[String: String], Never>("note"))
        try await LineTransport.connect(dialect: .standard, options: .init(maxMessageBytes: 64, clock: HeldClock.stopped), stalling: stall) { connection, _ in
            let notify = { @Sendable (text: String) in await Result { () async throws(JSONRPCError) in try await connection.notify(note, ["v": text]) } }
            async let first = notify("a")
            try await stall.taken.value()
            await (0..<4).async.forEach { _ in
                let blocked = Task.immediate { await notify(String(repeating: "z", count: 8)) }
                blocked.cancel()
                #expect(await blocked.value.failure?.is(\.cancelled) == true)
            }
            let last = Task.immediate { await notify(String(repeating: "q", count: 8)) }
            stall.release()
            try await first.get()
            try await last.value.get()
        }
    }

    // --- [STREAMS]

    @Test func acknowledgesAChunkWhenTheNextIsAskedForAndEndsAtTheNullResult() async throws {
        try await LineTransport.connect { connection, peer in
            async let chunks = connection.stream(.sum, [3]) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var (first, second) = (replies.makeAsyncIterator(), replies.makeAsyncIterator())
                let opening = try await first.next()
                try await connection.notify(.progress, ["done": 2])
                return [opening, try await second.next(), try await first.next(), try await first.next()]
            }
            let id = try await peer.sentID()
            try peer.chunk(1, 2, to: id)
            let (notified, first) = (try await peer.sent(), try await peer.sent())
            try peer.chunk(3, to: id)
            let second = try await peer.sent()
            try peer.send(["id": id, "result": .null])
            let pulled = try await chunks
            #expect((notified["method"], [first, second], pulled) == (.string("progress"), [control("Ack", id), control("Ack", id)], [[1, 2], [3], nil, nil]))
        }
    }

    @Test(arguments: [nil, "ended"]) func anEndingOvertakesTheAckNoLongerNeeded(refusal: String?) async throws {
        let stall = Stall()
        let ending: [String: JSONValue] = refusal.map { message in ["error": .object(["code": .number(-32_603), "message": .string(message)])] } ?? ["result": .null]
        try await LineTransport.connect(stalling: stall) { connection, peer in
            async let pulled = connection.stream(.sum, [1]) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var iterator = replies.makeAsyncIterator()
                return (try await iterator.next(), await iterator.outcome())
            }
            let id = try await peer.sentID()
            try peer.chunk(1, to: id)
            try peer.send(ending.merging(["id": id]) { _, id in id })
            stall.release()
            let (first, last) = try await pulled
            let messages = try await connection.messages(readBy: peer)
            #expect((first, last.failure?[case: \.refused]?.message, messages) == ([1], refusal, []))
        }
    }

    @Test func leavingAStreamEarlyInterruptsItOnce() async throws {
        try await LineTransport.connect { connection, peer in
            async let early = connection.stream(.sum, [2]) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var iterator = replies.makeAsyncIterator()
                return try await iterator.next()
            }
            let id = try await peer.sentID()
            try peer.chunk(1, to: id)
            let (first, messages) = (try await early, try await connection.messages(readBy: peer))
            #expect((first, messages) == ([1], [control("Interrupt", id)]))
        }
    }

    @Test func aStreamKeptPastItsScopeYieldsNothingLeftUnread() async throws {
        try await LineTransport.connect(stalling: Stall()) { connection, peer in
            let marks = connection.subscribe(to: .progress)
            async let kept = connection.stream(.sum, [1]) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var mark = marks.makeAsyncIterator()
                _ = try await mark.next()
                return replies
            }
            try peer.chunk(1, to: try await peer.sentID())
            peer.push(#"{"jsonrpc":"2.0","method":"progress","params":{"done":1}}"#)
            var late = try await kept.makeAsyncIterator()
            let unread = try await late.next()
            expectNoDifference(unread, nil)
        }
    }

    @Test(arguments: [(JSONValue.array([]), JSONRPCError.unexpected(.chunk)), (.null, .unexpected(.chunk)), (.string("bad"), .decoding(.dataCorrupted(.init(codingPath: [], debugDescription: ""))))])
    func aChunkWithoutValuesEndsItsStream(result: JSONValue, expected: JSONRPCError) async throws {
        try await LineTransport.connect { connection, peer in
            async let ended = connection.stream(.sum) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var iterator = replies.makeAsyncIterator()
                return await iterator.outcome()
            }
            try peer.send(["id": try await peer.sentID(), "chunk": .bool(true), "result": result])
            let ending = try await ended
            expectNoDifference(ending.failure?.reason, expected.reason)
        }
    }

    @Test(arguments: [(true, JSONRPCError.Frame.chunk), (false, .result)]) func whatFollowsAChunkUnaskedEndsItsStream(isChunk: Bool, expected: JSONRPCError.Frame) async throws {
        try await LineTransport.connect { connection, peer in
            async let pulled = connection.stream(.sum) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var iterator = replies.makeAsyncIterator()
                return (try await iterator.next(), await iterator.outcome())
            }
            let id = try await peer.sentID()
            try peer.chunk(1, to: id)
            _ = try await isChunk ? nil : peer.sent()
            try isChunk ? peer.chunk(2, to: id) : peer.send(["id": id, "result": .array([.integer(2)])])
            let (first, ending) = try await pulled
            #expect((first, ending.failure?[case: \.unexpected]) == ([1], expected))
        }
    }

    @Test func anIdlePullTimesOutForEveryReaderAndInterruptsTheStream() async throws {
        let (limit, expire) = (Duration.seconds(1), Deferred<Void, Never>())
        try await LineTransport.connect(options: .init(clock: HeldClock.passing([limit], after: expire))) { connection, peer in
            async let outcomes = connection.stream(.sum, idleLimit: limit) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var iterator = replies.makeAsyncIterator()
                let expired = await iterator.outcome()
                var late = replies.makeAsyncIterator()
                return [expired, await late.outcome(), await iterator.outcome()]
            }
            let id = try await peer.sentID()
            expire.resolve()
            let (interrupt, ended) = (try await peer.sent(), try await outcomes)
            #expect((interrupt, ended.map { outcome in outcome.failure?[case: \.timedOut] }) == (control("Interrupt", id), [limit, limit, nil]))
        }
    }

    @Test func aStreamWithoutAnIdleLimitOutlastsTheTimeoutOfItsConnection() async throws {
        let clock = HeldClock.stopped
        try await LineTransport.connect(options: .init(timeout: .seconds(1), clock: clock)) { connection, peer in
            let consuming = Deferred<Void, Never>()
            async let value = connection.stream(.sum, idleLimit: nil) { (replies: ThrowingStream<[Int], JSONRPCError>) async throws(JSONRPCError) in
                var iterator = replies.makeAsyncIterator()
                consuming.resolve()
                return try await iterator.next()
            }
            let id = try await peer.sentID()
            try await consuming.value()
            clock.advance(by: .seconds(3_600))
            try peer.chunk(4, to: id)
            let pulled = try await value
            expectNoDifference(pulled, [4])
        }
    }

    @Test func aPeerThatAnswersAStreamWithOneListEndsIt() async throws {
        try await LineTransport.connect(dialect: .modelContext) { connection, peer in
            async let chunks = connection.stream(.sum) { replies async throws(JSONRPCError) in try await JSONRPCError.catching { try await Array(replies) } }
            try peer.send(["id": try await peer.sentID(), "result": .array([.integer(1), .integer(2)])])
            let lists = try await chunks
            expectNoDifference(lists, [[1, 2]])
        }
    }

    // --- [LIFECYCLE]

    @Test func aConnectionClosedBeforeItRunsReadsNothingAndEndsItsCallers() async throws {
        let wire = LineTransport()
        let reads = Atomic(0)
        defer { wire.finishWriting() }
        let messages = wire.lines.map { @Sendable data in
            reads.add(1, ordering: .relaxed)
            return data
        }
        let connection = Connection(to: .messages(messages, write: wire.write), options: .init(maxConcurrentCalls: 1, clock: HeldClock.stopped))
        let first = Task.immediate { await connection.outcome(of: [1]) }
        #expect(await connection.outcome(of: [2]).failure?.is(\.atCapacity) == true)
        connection.close()
        let failures = [await first.value.failure, await #expect(throws: JSONRPCError.self) { _ = try await connection.processIdentifier }, await Result(catching: connection.run).failure]
        expectNoDifference(failures.map { failure in failure?.is(\.closed) }, [true, true, true])
        expectNoDifference(reads.load(ordering: .relaxed), 0)
    }

    @Test func aRequestMadeBeforeTheConnectionRunsWaitsForItAndOnePendingAtTheEndIsClosed() async throws {
        let wire = LineTransport()
        defer { wire.finishWriting() }
        let connection = Connection(to: wire.transport(), options: .init(clock: HeldClock.stopped))
        let early = Task.immediate { await connection.outcome(of: [1]) }
        async let running: Void = connection.run()
        try wire.send(["id": try await wire.sentID(), "result": .integer(1)])
        let total = try await early.value.get()
        expectNoDifference(total, 1)
        async let pending = connection.outcome(of: [2])
        _ = try await wire.sent()
        wire.input.finish()
        try await running
        #expect(connection.isClosed)
        #expect(await pending.failure?.is(\.closed) == true)
        #expect(await Result(catching: connection.run).failure?.is(\.closed) == true)
    }

    // --- [NOTIFICATIONS]

    @Test func aMalformedNotificationLeavesTheOnesAroundItDeliverable() async throws {
        let wire = LineTransport()
        defer { wire.finishWriting() }
        let connection = Connection(to: wire.transport(), options: .init(clock: HeldClock.stopped))
        let ticks = connection.subscribe(to: RemoteMethod<Int?, Never>("tick"))
        ["", #","params":"bad""#, #","params":7"#].forEach { params in wire.push(#"{"jsonrpc":"2.0","method":"tick"\#(params)}"#) }
        wire.input.finish()
        try await connection.run()
        let received = await Array(ticks.results())
        try #require(received.count == 4)
        expectNoDifference(try received[0].get().get(), nil)
        #expect(received[1].success?.failure?.is(\.decoding) == true)
        expectNoDifference(try received[2].get().get(), 7)
        #expect(received[3].failure?.is(\.closed) == true)
    }

    @Test(arguments: [nil, POSIXError(.ECONNRESET)]) func deliversOrderedNotificationsThenEndsCurrentAndFutureListeners(reset: POSIXError?) async throws {
        let ended = await Result {
            try await LineTransport.connect { connection, peer in
                let (progress, total) = (connection.subscribe(to: .progress), connection.subscribe(to: .total))
                [
                    #"{"jsonrpc":"2.0","method":"progress","params":{"done":4}}"#, #"{"jsonrpc":"2.0","method":"total","params":{"total":17}}"#,
                    #"{"jsonrpc":"2.0","method":"progress","params":{"done":9}}"#
                ].forEach(peer.push)
                peer.input.finish(throwing: reset)
                let progressed = await Array(progress.results())
                let drained = await [progressed, Array(total.results()), Array(connection.subscribe(to: .progress).results())]
                expectNoDifference(try drained.map { events in try events.compactMap(\.[case: \.success]).map { try $0.get() } }, [[["done": 4], ["done": 9]], [["total": 17]], []])
                let endings = drained.map { events in events.last?.failure }
                expectNoDifference(endings.map { ending in ending?.is(\.closed) }, Array(repeating: reset == nil, count: 3))
                expectNoDifference(endings.map { ending in (ending?[case: \.transport] as? POSIXError)?.code }, Array(repeating: reset?.code, count: 3))
            }
        }
        expectNoDifference((ended.failure.flatMap { error in (error as? JSONRPCError)?[case: \.transport] } as? POSIXError)?.code, reset?.code)
        #expect((ended.success != nil) == (reset == nil))
    }

    @Test func aListenerThatFallsBehindEndsAloneAtItsLimit() async throws {
        let wire = LineTransport()
        let connection = Connection(to: wire.transport(), options: .init(clock: HeldClock.stopped))
        let progress = RemoteMethod<Int, Never>("p")
        let behind = connection.subscribe(to: progress, bufferingPolicy: .bufferingOldest(2))
        let latest = connection.subscribe(to: progress, bufferingPolicy: .bufferingNewest(1))
        (0...2).forEach { value in wire.push(#"{"jsonrpc":"2.0","method":"p","params":\#(value)}"#) }
        wire.input.finish()
        try await connection.run()
        let received = await Array(behind.results())
        expectNoDifference(try received.dropLast().map { try $0.get().get() }, [0, 1])
        #expect(received.last?.failure?.is(\.atCapacity) == true)
        let newest = try await latest.first { _ in true }?.get()
        expectNoDifference(newest, 2)
    }

    // --- [PEER_CALLS]

    @Test(arguments: [("double", #"{"id":7,"jsonrpc":"2.0","result":42}"#), ("halve", #"{"error":{"code":-32601,"message":"Method not found: halve"},"id":7,"jsonrpc":"2.0"}"#)])
    func answersACallOfItsPeer(method: String, expected: String) async throws {
        let refuse = Connection<JSONRPCError>.Options().handler
        let options = Connection<JSONRPCError>.Options(
            clock: HeldClock.stopped,
            handler: { method, params throws(any Error) in
                switch (method, params) {
                case ("double", .integer(let number)): .integer(number * 2)
                default: try await refuse(method, params)
                }
            })
        try await LineTransport.connect(options: options) { _, peer in
            peer.push(#"{"jsonrpc":"2.0","id":7,"method":"\#(method)","params":21}"#)
            let reply = try await peer.sent()
            expectNoDifference(try canonical(.object(reply)), expected)
        }
    }

    @Test func receivesAnAnswerWhileItsWriterHoldsARefusalAndAPong() async throws {
        let stall = Stall()
        try await LineTransport.connect(options: .init(maxConcurrentCalls: 1, clock: HeldClock.stopped), stalling: stall) { connection, peer in
            async let answer = connection.request(.sum, [2, 3])
            let id = try await peer.sentID()
            peer.push(#"{"jsonrpc":"2.0","id":10,"method":"unknown"}"#)
            peer.push(#"{"jsonrpc":"2.0","method":"@effect/rpc/Ping"}"#)
            try peer.send(["id": id, "result": .integer(5)])
            let total = try await answer
            expectNoDifference(total, 5)
            stall.release()
            let queued = [try await peer.sent(), try await peer.sent()]
            #expect(queued.contains { message in message["method"] == .string("@effect/rpc/Pong") })
            #expect(queued.contains { message in message["id"] == .integer(10) })
        }
    }

    @Test func stopsAnsweringACallItsPeerCancels() async throws {
        let started = Deferred<Void, Never>()
        let options = Connection<JSONRPCError>.Options(
            clock: HeldClock.stopped,
            handler: { _, _ throws(any Error) in
                started.resolve()
                try await Task.waitForCancellation()
            })
        try await LineTransport.connect(dialect: .languageServer, options: options) { _, peer in
            peer.push(#"{"jsonrpc":"2.0","id":7,"method":"ask"}"#)
            _ = await started.outcome()
            peer.push(#"{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":7}}"#)
            let reply = try await peer.sent()
            expectNoDifference([reply["id"], reply["error"]?["code"]], [.integer(7), .integer(-32_800)])
        }
    }

    @Test func aPeerThatFloodsItOrRepeatsARunningIDStartsNoCallPastTheLimit() async throws {
        let (starts, start) = AsyncStream<Void>.makeStream()
        let options = Connection<JSONRPCError>.Options(
            maxConcurrentCalls: 2, clock: HeldClock.stopped,
            handler: { _, _ throws(any Error) in
                start.yield()
                try await Task.waitForCancellation()
            })
        try await LineTransport.connect(dialect: .standard, options: options) { _, peer in
            [1, 1, 2, 3].forEach { id in peer.push(#"{"jsonrpc":"2.0","id":\#(id),"method":"hold"}"#) }
            let refused = try await peer.sent()
            expectNoDifference(refused["id"], .integer(3))
            _ = await Array(starts.prefix(2))
        }
        start.finish()
        #expect(await Array(starts).isEmpty)
    }

    // --- [CHILD_PROCESS]

    @Test func theChildItNamesAnswersAndReceivesEOFAfterTheLastWrite() async throws {
        let lines = Recorded<String>()
        let script = #"IFS= read -r line; printf '%s\n' "${line/\"method\":\"sum\"/\"result\":$$}"; cat >/dev/null && echo eof >&2"#
        let connection = Connection(to: .process(.shell(script), standardError: { line in lines.append(line) }), options: .init(timeout: .seconds(5)))
        async let running: Void = connection.run()
        let identifier = try #require(try await connection.processIdentifier)
        let answer = try await connection.request(.sum)
        expectNoDifference(answer, Int(identifier.value))
        connection.close()
        try await running
        expectNoDifference(lines.elements, ["eof"])
    }

    @Test func endsWithTheStatusOfItsChildAndEachLineOfItsErrors() async throws {
        let lines = Recorded<String>()
        let connection = Connection(to: .process(.shell(#"printf 'first\nlast\n' >&2; exit 3"#), standardError: { line in lines.append(line) }))
        let ended = await #expect(throws: JSONRPCError.self) { try await connection.run() }
        #expect(try #require(ended?[case: \.exited]) == (.exited(3), "first\nlast\n"))
        expectNoDifference(lines.elements, ["first", "last"])
    }
}
