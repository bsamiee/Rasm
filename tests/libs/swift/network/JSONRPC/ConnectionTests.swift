internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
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

private struct Peer: Sendable {
    let incoming: AsyncThrowingStream<Data, any Error>.Continuation
    fileprivate let outgoing: AsyncStream<Data>

    static func connect<Value: Sendable>(
        dialect: Dialect = .effect, options: Connection<JSONRPCError>.Options = .init(timeout: .seconds(5)), _ body: (Connection<JSONRPCError>, Self) async throws -> Value
    ) async throws -> Value {
        let transport = LineTransport()
        defer { transport.finishWriting() }
        let connection = Connection(to: .messages(transport.lines, write: transport.write), dialect: dialect, options: options)
        async let running: Void = connection.run()
        let outcome = await Result { try await body(connection, Self(incoming: transport.input, outgoing: transport.written)) }
        connection.close()
        try await running
        return try outcome.get()
    }

    func sent() async throws -> [String: JSONValue] {
        let line = try #require(await outgoing.first { _ in true }, "Expected a request or response from the connection")
        return try JSONDecoder().decode([String: JSONValue].self, from: line)
    }

    func reply(_ fields: [String: JSONValue]) throws { incoming.yield(try JSONEncoder().encode(fields.merging(["jsonrpc": .string("2.0")]) { field, _ in field })) }

    func push(_ line: String) { incoming.yield(Data(line.utf8)) }
}

private func control(_ method: String, _ id: JSONValue?) -> [String: JSONValue] {
    ["jsonrpc": .string("2.0"), "method": .string("@effect/rpc/\(method)"), "params": .object(["requestId": id ?? .null])]
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConnectionTests {

    // --- [REQUESTS]

    @Test func answersConcurrentRequestsByTheirIdsWhateverTheReplyOrder() async throws {
        let (totals, sent) = try await Peer.connect { connection, peer in
            async let first = connection.request(.sum, [2, 3])
            async let second = connection.request(.sum, [10, 20])
            let requests = [try await peer.sent(), try await peer.sent()]
            let totals: [JSONValue: Int128] = [.array([.integer(2), .integer(3)]): 5, .array([.integer(10), .integer(20)]): 30]
            try requests.reversed().forEach { request in try peer.reply(["id": try #require(request["id"]), "result": .integer(try #require(request["params"].flatMap { params in totals[params] }))]) }
            return (try await [first, second], Set(requests.map { request in [request["method"], request["params"]] }))
        }
        expectNoDifference(totals, [5, 30])
        expectNoDifference(sent, [[.string("sum"), .array([.integer(2), .integer(3)])], [.string("sum"), .array([.integer(10), .integer(20)])]])
    }

    @Test func surfacesRefusals() async throws {
        let failure = try await #require(throws: JSONRPCError.self) {
            try await Peer.connect { connection, peer in
                async let answer = connection.request(.sum)
                try peer.reply(["id": try #require(try await peer.sent()["id"]), "error": .object(["code": .number(-32_602), "message": .string("Invalid params")])])
                return try await answer
            }
        }
        expectNoDifference(failure[case: \.refused], JSONRPCError.ErrorObject(code: .invalidParams, message: "Invalid params"))
    }

    @Test(arguments: [#""jsonrpc":"1.0","result":5"#, #""jsonrpc":"2.0""#, #""jsonrpc":"2.0","result":5,"error":{"code":-32603,"message":"Internal error"}"#])
    func refusesAReplyThatIsNoJSONRPC2Response(fields: String) async throws {
        let failure = try await #require(throws: JSONRPCError.self) {
            try await Peer.connect { connection, peer in
                async let answer = connection.request(.sum)
                let id = String(decoding: try JSONEncoder().encode(try #require(try await peer.sent()["id"])), as: UTF8.self)
                peer.push("{\"id\":\(id),\(fields)}")
                return try await answer
            }
        }
        #expect(failure.is(\.decoding))
    }

    @Test func returnsANullResultAsNull() async throws {
        let answer = try await Peer.connect { connection, peer in
            async let answer = connection.request(RemoteMethod<Never, JSONValue>("read"))
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .null])
            return try await answer
        }
        expectNoDifference(answer, .null)
    }

    @Test func aReplyThatDoesNotDecodeFailsItsOwnRequestAlone() async throws {
        let (failure, total) = try await Peer.connect { connection, peer in
            async let broken = Result { () async throws(JSONRPCError) in try await connection.request(.sum, [1]) }
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .string("one")])
            let failed = await broken
            async let answer = connection.request(.sum, [2])
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .integer(2)])
            return (failed[case: \.failure], try await answer)
        }
        #expect(failure?.is(\.decoding) == true)
        expectNoDifference(total, 2)
    }

    @Test(arguments: [
        (#"{"_tag":"Fail","error":{"tag":7}}"#, JSONRPCError.failed(message: "lost", .object(["tag": .integer(7)]))), (#"{"_tag":"Die","defect":"trap"}"#, .died(message: "lost", .string("trap"))),
        (#"{"_tag":"Interrupt","fiberId":null}"#, .interrupted)
    ]) func readsWhyACallFailedFromTheCauseOfItsPeer(reason: String, expected: JSONRPCError) async throws {
        let failure = try await #require(throws: JSONRPCError.self) {
            try await Peer.connect { connection, peer in
                async let answer = connection.request(.sum)
                let id = String(decoding: try JSONEncoder().encode(try #require(try await peer.sent()["id"])), as: UTF8.self)
                peer.push(#"{"jsonrpc":"2.0","id":\#(id),"error":{"_tag":"Cause","code":0,"message":"lost","data":[\#(reason)]}}"#)
                return try await answer
            }
        }
        expectNoDifference(failure.errorDescription, expected.errorDescription)
        expectNoDifference(failure.reason, expected.reason)
    }

    // --- [CANCELLATION]

    @Test(
        arguments: [(Dialect.effect, "@effect/rpc/Interrupt", "requestId"), (.languageServer, "$/cancelRequest", "id"), (.modelContext, "notifications/cancelled", "requestId"), (.standard, nil, nil)]
            as [(Dialect, String?, String?)]) func tellsThePeerOfACancelledRequestInItsOwnProtocol(dialect: Dialect, method: String?, key: String?) async throws
    {
        let (failure, interrupt, id, total) = try await Peer.connect(dialect: dialect, options: .init(timeout: .seconds(5), maxConcurrentCalls: 1)) { connection, peer in
            let request = Task { await Result { () async throws(JSONRPCError) in try await connection.request(.sum, [1]) } }
            defer { request.cancel() }
            let id = try #require(try await peer.sent()["id"])
            let refused = try await #require(throws: JSONRPCError.self) { try await connection.request(.sum, [0]) }
            #expect(refused.is(\.atCapacity))
            request.cancel()
            let failure = await request.value[case: \.failure]
            let interrupt = try await method == nil ? nil : peer.sent()
            async let answer = connection.request(.sum, [2])
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .integer(2)])
            return (failure, interrupt, id, try await answer)
        }
        #expect(failure?.is(\.cancelled) == true)
        expectNoDifference(interrupt, method.flatMap { method in key.map { key in ["jsonrpc": .string("2.0"), "method": .string(method), "params": .object([key: id])] } })
        expectNoDifference(total, 2)
    }

    @Test func aRequestPastItsLimitFailsAndStopsItsPeer() async throws {
        let (limit, clock) = (Duration.seconds(10), TestClock())
        let (failure, interrupt, id) = try await Peer.connect(options: .init(clock: clock)) { connection, peer in
            async let expired = Result { () async throws(JSONRPCError) in try await connection.request(.sum, [1], within: limit) }
            let id = try #require(try await peer.sent()["id"])
            await clock.advance(by: limit)
            let failed = await expired
            return (failed[case: \.failure], try await peer.sent(), id)
        }
        expectNoDifference(failure?[case: \.timedOut], limit)
        expectNoDifference(interrupt, control("Interrupt", id))
    }

    @Test func aTimedOutCallKeepsItsSlotUntilTheWriterTakesItsInterrupt() async throws {
        let transport = LineTransport()
        let peer = Peer(incoming: transport.input, outgoing: transport.written)
        let writing = Deferred<Void, Never>()
        let resume = Deferred<Void, Never>()
        let limit = Duration.seconds(1)
        let clock = HeldClock { duration in
            switch duration {
            case limit: try await writing.value()
            default: try await Task.waitForCancellation()
            }
        }
        let connection = Connection(
            to: .messages(transport.lines) { message in
                try transport.write(message)
                writing.resolve()
                try await resume.value()
            }, options: .init(maxConcurrentCalls: 1, clock: clock))
        async let running: Void = connection.run()
        defer { resume.resolve() }
        let expired = await #expect(throws: JSONRPCError.self) { try await connection.request(.sum, [1], within: limit) }
        let id = try #require(try await peer.sent()["id"])
        let refused = await #expect(throws: JSONRPCError.self) { try await connection.request(.sum, [2]) }
        resume.resolve()
        let interrupt = try await peer.sent()
        async let next = connection.request(.sum, [3])
        let sent = try await peer.sent()
        try peer.reply(["id": try #require(sent["id"]), "result": .integer(3)])
        let total = try await next
        connection.close()
        try await running
        expectNoDifference(expired?[case: \.timedOut], limit)
        #expect(refused?.is(\.atCapacity) == true)
        expectNoDifference(interrupt, control("Interrupt", id))
        expectNoDifference(sent["params"], .array([.integer(3)]))
        expectNoDifference(total, 3)
    }

    @Test func aReplyPastItsLimitLeavesTheNextRequestAlone() async throws {
        let (limit, clock) = (Duration.seconds(10), TestClock())
        let total = try await Peer.connect(options: .init(clock: clock)) { connection, peer in
            async let expired = Result { () async throws(JSONRPCError) in try await connection.request(.sum, [1], within: limit) }
            let id = try #require(try await peer.sent()["id"])
            await clock.advance(by: limit)
            _ = (await expired, try await peer.sent())
            try peer.reply(["id": id, "result": .integer(1)])
            async let answer = connection.request(.sum, [2])
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .integer(2)])
            return try await answer
        }
        expectNoDifference(total, 2)
    }

    @Test func sendsNoInterruptForAnAnsweredRequest() async throws {
        let sent = try await Peer.connect { connection, peer in
            async let answer = connection.request(.sum, [1])
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .integer(1)])
            _ = try await answer
            try await connection.notify(.progress, ["done": 1])
            return try await peer.sent()["method"]
        }
        expectNoDifference(sent, .string("progress"))
    }

    // --- [STREAMS]

    @Test func acknowledgesEachChunkWhenTheNextIsAskedForAndEndsAtTheNullResult() async throws {
        let (chunks, sent, id) = try await Peer.connect { connection, peer in
            async let chunks = connection.stream(.sum, [3]) { (replies: ResponseStream<Int, JSONRPCError>) async throws(JSONRPCError) in
                var chunks = replies.makeAsyncIterator()
                let first = try await chunks.next()
                try await connection.notify(.progress, ["done": 2])
                var second = replies.makeAsyncIterator()
                return [first, try await second.next(), try await chunks.next(), try await chunks.next()]
            }
            let id = try #require(try await peer.sent()["id"])
            try peer.reply(["id": id, "chunk": .bool(true), "result": .array([.integer(1), .integer(2)])])
            let progress = try await peer.sent()
            let first = try await peer.sent()
            try peer.reply(["id": id, "chunk": .bool(true), "result": .array([.integer(3)])])
            let second = try await peer.sent()
            try peer.reply(["id": id, "result": .null])
            return (try await chunks, [progress, first, second], id)
        }
        expectNoDifference(chunks, [[1, 2], [3], nil, nil])
        let progress: [String: JSONValue] = ["jsonrpc": .string("2.0"), "method": .string("progress"), "params": .object(["done": .integer(2)])]
        expectNoDifference(sent, [progress, control("Ack", id), control("Ack", id)])
    }

    @Test func aStreamEndsWithTheRefusalOfItsPeerAfterTheChunksBeforeIt() async throws {
        let (first, failure) = try await Peer.connect { connection, peer in
            async let ended = connection.stream(.sum) { (replies: ResponseStream<Int, JSONRPCError>) async throws(JSONRPCError) in
                var chunks = replies.makeAsyncIterator()
                let first = try await chunks.next()
                return (first, await Result { () async throws(JSONRPCError) in try await chunks.next() }[case: \.failure])
            }
            let id = try #require(try await peer.sent()["id"])
            try peer.reply(["id": id, "chunk": .bool(true), "result": .array([.integer(1)])])
            _ = try await peer.sent()
            try peer.reply(["id": id, "error": .object(["code": .number(-32_603), "message": .string("lost")])])
            return try await ended
        }
        expectNoDifference(first, [1])
        expectNoDifference(failure?[case: \.refused]?.message, "lost")
    }

    @Test func aStreamWithNoIdleLimitStaysOpenPastTheTimeoutOfTheConnection() async throws {
        let clock = TestClock()
        let chunk = try await Peer.connect(options: .init(timeout: .seconds(1), clock: clock)) { connection, peer in
            let consuming = Deferred<Void, Never>()
            async let chunk = connection.stream(.sum, idleLimit: nil) { (replies: ResponseStream<Int, JSONRPCError>) async throws(JSONRPCError) in
                var chunks = replies.makeAsyncIterator()
                consuming.resolve()
                return try await chunks.next()
            }
            let id = try #require(try await peer.sent()["id"])
            try await consuming.value()
            await clock.advance(by: .seconds(3_600))
            try peer.reply(["id": id, "chunk": .bool(true), "result": .array([.integer(4)])])
            return try await chunk
        }
        expectNoDifference(chunk, [4])
    }

    @Test func aPeerThatAnswersAStreamWithOneListEndsIt() async throws {
        let chunks = try await Peer.connect(dialect: .modelContext) { connection, peer in
            async let chunks = connection.stream(.sum) { replies async throws(JSONRPCError) in try await JSONRPCError.catching { try await Array(replies) } }
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .array([.integer(1), .integer(2)])])
            return try await chunks
        }
        expectNoDifference(chunks, [[1, 2]])
    }

    // --- [ENDINGS]

    @Test func endsPendingRequestsWhenInputCloses() async throws {
        let answers = try await Peer.connect { connection, peer in
            async let left = Result { () async throws(JSONRPCError) in try await connection.request(.sum, [2, 3]) }
            async let right = Result { () async throws(JSONRPCError) in try await connection.request(.sum, [10, 20]) }
            _ = try await (peer.sent(), peer.sent())
            peer.incoming.finish()
            let pending = await [left, right]
            #expect(connection.isClosed)
            return pending + [await Result { () async throws(JSONRPCError) in try await connection.request(.sum) }]
        }
        expectNoDifference(answers.count { answer in answer[case: \.failure]?.is(\.closed) != true }, 0)
    }

    @Test func aRequestMadeBeforeTheConnectionRunsWaitsForIt() async throws {
        let transport = LineTransport()
        defer { transport.finishWriting() }
        let connection = Connection(to: .messages(transport.lines, write: transport.write), options: .init(timeout: .seconds(5)))
        let answer = Task.immediate { await Result { () async throws(JSONRPCError) in try await connection.request(.sum, [1]) } }
        async let running: Void = connection.run()
        let peer = Peer(incoming: transport.input, outgoing: transport.written)
        try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .integer(1)])
        let answered = try await answer.value.get()
        expectNoDifference(answered, 1)
        connection.close()
        try await running
        let again = await #expect(throws: JSONRPCError.self) { try await connection.run() }
        #expect(again?.is(\.closed) == true)
    }

    @Test(arguments: [nil, POSIXError(.ECONNRESET)]) func deliversOrderedNotificationsThenEndsCurrentAndFutureListeners(reset: POSIXError?) async throws {
        let receive = { (connection: Connection<JSONRPCError>, peer: Peer) async throws in
            let progress = connection.subscribe(to: .progress)
            let total = connection.subscribe(to: .total)
            [#"{"jsonrpc":"2.0","method":"progress","params":{"done":4}}"#, #"{"jsonrpc":"2.0","method":"total","params":{"total":17}}"#, #"{"jsonrpc":"2.0","method":"progress","params":{"done":9}}"#]
                .forEach(peer.push)
            peer.incoming.finish(throwing: reset)

            let progressed = await Array(progress.results())
            let late = connection.subscribe(to: .progress)
            let drained = await [progressed, Array(total.results()), Array(late.results())]
            let notifications = try drained.map { events in try events.compactMap(\.[case: \.success]).map { try $0.get() } }
            expectNoDifference(notifications, [[["done": 4], ["done": 9]], [["total": 17]], []])
            try drained.forEach { events in
                let ending = try #require(events.last?[case: \.failure], "Expected a terminal error after buffered notifications")
                switch reset {
                case let failure?: #expect((ending[case: \.transport] as? POSIXError)?.code == failure.code)
                case nil: #expect(ending.is(\.closed))
                }
            }
        }
        switch reset {
        case nil: try await Peer.connect(receive)
        case let reset?:
            let failure = try await #require(throws: JSONRPCError.self) { try await Peer.connect(receive) }
            #expect((failure[case: \.transport] as? POSIXError)?.code == reset.code)
        }
    }

    // --- [PEER_CALLS]

    @Test(arguments: [("double", #"{"id":7,"jsonrpc":"2.0","result":42}"#), ("halve", #"{"error":{"code":-32601,"message":"Method not found: halve"},"id":7,"jsonrpc":"2.0"}"#)])
    func answersACallOfItsPeer(method: String, expected: String) async throws {
        let refuse = Connection<JSONRPCError>.Options().handler
        let options = Connection<JSONRPCError>.Options(
            timeout: .seconds(5),
            handler: { method, params throws(any Error) in
                switch (method, params) {
                case ("double", .integer(let number)): .integer(number * 2)
                default: try await refuse(method, params)
                }
            })
        let reply = try await Peer.connect(options: options) { _, peer in
            peer.push(#"{"jsonrpc":"2.0","id":7,"method":"\#(method)","params":21}"#)
            return try await peer.sent()
        }
        expectNoDifference(String(decoding: try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(reply), as: UTF8.self), expected)
    }

    @Test func stopsAnsweringACallItsPeerCancels() async throws {
        let (started, start) = AsyncStream<Void>.makeStream()
        let options = Connection<JSONRPCError>.Options(
            timeout: .seconds(5),
            handler: { _, _ throws(any Error) in
                start.yield()
                try await Task.waitForCancellation()
            })
        let reply = try await Peer.connect(dialect: .languageServer, options: options) { _, peer in
            peer.push(#"{"jsonrpc":"2.0","id":7,"method":"ask"}"#)
            _ = await started.first { _ in true }
            peer.push(#"{"jsonrpc":"2.0","method":"$/cancelRequest","params":{"id":7}}"#)
            return try await peer.sent()
        }
        expectNoDifference([reply["id"], reply["error"]?["code"]], [.integer(7), .integer(-32_800)])
    }

    // --- [CHILD_PROCESS]

    @Test func theChildItNamesAnswersAndReceivesEOFAfterTheLastWrite() async throws {
        let script = #"IFS= read -r line; printf '%s\n' "$line" | sed "s/\"method\":\"[^\"]*\"/\"result\":$$/"; cat >/dev/null && echo eof >&2"#
        let lines = Mutex<[String]>([])
        let child = Configuration(executable: .path("/bin/sh"), arguments: ["-c", script])
        let connection = Connection(to: .process(child, standardError: { line in lines.withLock { $0.append(line) } }), options: .init(timeout: .seconds(5)))
        async let running: Void = connection.run()
        let identifier = try #require(try await connection.processIdentifier)
        let answer = try await connection.request(.sum)
        connection.close()
        try await running
        expectNoDifference(answer, Int(identifier.value))
        expectNoDifference(lines.withLock(\.self), ["eof"])
    }

    @Test func endsWithTheStatusOfItsChildAndEachLineOfItsErrors() async throws {
        let lines = Mutex<[String]>([])
        let child = Configuration(executable: .path("/bin/sh"), arguments: ["-c", #"printf 'first\nlast\n' >&2; exit 3"#])
        let connection = Connection(to: .process(child, standardError: { line in lines.withLock { held in held.append(line) } }))
        let ended = await #expect(throws: JSONRPCError.self) { try await connection.run() }
        #expect(try #require(ended?[case: \.exited]) == (.exited(3), "first\nlast\n"))
        expectNoDifference(lines.withLock(\.self), ["first", "last"])
    }
}
