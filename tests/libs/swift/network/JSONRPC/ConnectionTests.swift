internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Method: String, Sendable {
    case sum
    case progress
}

private struct Peer: Sendable {
    let incoming: AsyncThrowingStream<Data, any Error>.Continuation
    private let outgoing: AsyncStream<Data>

    static func connect<Value>(
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue = { method, _ in
            throw JSONRPCError(.refused(JSONRPCError.ErrorObject(code: -32_601, message: method)))
        }, _ body: (Connection<Method, JSONRPCError>, Self) async throws -> Value
    ) async throws -> Value {
        let transport = LineTransport()
        defer { transport.finishWriting() }
        let peer = Self(incoming: transport.input, outgoing: transport.written)
        return try await Connection<Method, JSONRPCError>.run(
            reading: transport.lines, writing: transport.write, timeout: .seconds(5), handler: handler, failure: { failure in failure },
            { connection in
                defer { transport.input.finish() }
                return try await body(connection, peer)
            })
    }

    func sent() async throws -> [String: JSONValue] {
        let line = try #require(await outgoing.first { _ in true }, "Expected a request or response from the connection")
        return try JSONDecoder().decode([String: JSONValue].self, from: line)
    }

    func reply(_ fields: [String: JSONValue]) throws {
        let envelope = fields.merging(["jsonrpc": .string("2.0")]) { field, _ in field }
        incoming.yield(try JSONEncoder().encode(envelope) + [UInt8(ascii: "\n")])
    }

    static func drain<Event: Sendable>(_ events: some AsyncSequence<Event, JSONRPCError> & Sendable) async -> (delivered: [Event], ending: JSONRPCError?) {
        var delivered: [Event] = []
        do throws(any Error) {
            try await events.reduce(into: ()) { _, event in delivered.append(event) }
            return (delivered, nil)
        } catch { return (delivered, error as? JSONRPCError) }
    }

    static func total(of params: JSONValue?) -> Int128? {
        switch params {
        case .array(let terms):
            terms.reduce(0) { sum, term in
                switch term {
                case .integer(let value): sum + value
                default: sum
                }
            }
        default: nil
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConnectionTests {
    @Test func answersConcurrentRequestsByTheirIdsWhateverTheReplyOrder() async throws {
        let (totals, sent) = try await Peer.connect { connection, peer in
            async let first = connection.request(.sum, params: [2, 3], returning: Int.self)
            async let second = connection.request(.sum, params: [10, 20], returning: Int.self)
            let requests = [try await peer.sent(), try await peer.sent()]
            try requests.reversed().forEach { request in
                let total = Peer.total(of: request["params"]) ?? 0
                try peer.reply(["id": try #require(request["id"]), "result": .integer(total)])
            }
            return (try await [first, second], Set(requests.map { request in [request["method"], request["params"]] }))
        }
        expectNoDifference(totals, [5, 30])
        expectNoDifference(sent, [[.string("sum"), .array([.integer(2), .integer(3)])], [.string("sum"), .array([.integer(10), .integer(20)])]])
    }

    @Test func surfacesRefusals() async throws {
        let failure = try await #require(throws: JSONRPCError.self) {
            try await Peer.connect { connection, peer in
                async let answer = connection.request(.sum)
                let request = try await peer.sent()
                try peer.reply(["id": try #require(request["id"]), "error": .object(["code": .number(-32_602), "message": .string("Invalid params")])])
                return try await answer
            }
        }
        expectNoDifference(failure.reason[case: \.refused]?.code, -32_602)
    }

    @Test(arguments: [#""jsonrpc":"1.0","result":5"#, #""jsonrpc":"2.0""#, #""jsonrpc":"2.0","result":5,"error":{"code":-32603,"message":"Internal error"}"#])
    func refusesAReplyThatIsNoJSONRPC2Response(fields: String) async throws {
        let failure = try await #require(throws: JSONRPCError.self) {
            try await Peer.connect { connection, peer in
                async let answer = connection.request(.sum)
                let id = try #require(try await peer.sent()["id"])
                let encodedID = try JSONEncoder().encode(id)
                peer.incoming.yield(Data("{\"id\":".utf8) + encodedID + Data(",\(fields)}\n".utf8))
                return try await answer
            }
        }
        #expect(failure.reason.is(\.decoding))
    }

    @Test func returnsANullResultAsNull() async throws {
        let answer = try await Peer.connect { connection, peer in
            async let answer = connection.request(.sum)
            try peer.reply(["id": try #require(try await peer.sent()["id"]), "result": .null])
            return try await answer
        }
        expectNoDifference(answer, .null)
    }

    @Test func readsIntegersBeyondDoublePrecisionExactly() async throws {
        let answer = try await Peer.connect { connection, peer in
            async let answer = connection.request(.sum, returning: Int64.self)
            let id = try #require(try await peer.sent()["id"])
            let encodedID = try JSONEncoder().encode(id)
            peer.incoming.yield(Data("{\"jsonrpc\":\"2.0\",\"id\":".utf8) + encodedID + Data(",\"result\":9007199254740993}\n".utf8))
            return try await answer
        }
        expectNoDifference(answer, 9_007_199_254_740_993)
    }

    @Test func endsPendingRequestsWhenInputCloses() async throws {
        let (answers, endings) = try await Peer.connect { connection, peer in
            async let left = Result { () async throws(JSONRPCError) in try await connection.request(.sum, params: [2, 3]) }
            async let right = Result { () async throws(JSONRPCError) in try await connection.request(.sum, params: [10, 20]) }
            async let first = connection.waitUntilClosed()
            async let second = connection.waitUntilClosed()
            _ = try await peer.sent()
            _ = try await peer.sent()
            peer.incoming.finish()
            let early = await [first, second]
            #expect(connection.isClosed)
            let late = await connection.waitUntilClosed()
            return (await [left, right], early + [late])
        }
        try answers.forEach { answer in
            let failure = try #require(answer[case: \.failure])
            #expect(failure.reason.is(\.closed))
        }
        endings.forEach { ending in #expect(ending.reason.is(\.closed)) }
    }

    @Test func servesPeerRequests() async throws {
        let reply = try await Peer.connect(
            handler: { (method: String, params: JSONValue?) async throws(JSONRPCError) -> JSONValue in
                switch method == Method.sum.rawValue ? Peer.total(of: params) : nil {
                case let total?: .integer(total)
                default: throw JSONRPCError(.refused(JSONRPCError.ErrorObject(code: -32_601, message: method)))
                }
            },
            { _, peer in
                try peer.reply(["id": .integer(7), "method": .string("sum"), "params": .array([.integer(1), .integer(2)])])
                return try await peer.sent()
            })
        expectNoDifference(reply["id"], .integer(7))
        expectNoDifference(reply["result"], .integer(3))
    }

    @Test(arguments: [nil, POSIXError(.ECONNRESET)]) func deliversOrderedNotificationsThenEndsCurrentAndFutureListeners(reset: POSIXError?) async throws {
        try await Peer.connect { connection, peer in
            let progress = connection.subscribe(.progress, to: [String: Int].self)
            let sum = connection.subscribe(.sum, to: [String: Int].self)
            [#"{"jsonrpc":"2.0","method":"progress","params":{"done":4}}"#, #"{"jsonrpc":"2.0","method":"sum","params":{"total":17}}"#, #"{"jsonrpc":"2.0","method":"progress","params":{"done":9}}"#]
                .forEach { line in peer.incoming.yield(Data((line + "\n").utf8)) }
            peer.incoming.finish(throwing: reset)

            _ = await connection.waitUntilClosed()
            let late = connection.subscribe(.progress, to: [String: Int].self)
            let drained = await [Peer.drain(progress), Peer.drain(sum), Peer.drain(late)]
            let notifications = try drained.map { events in try events.delivered.map { try $0.get() } }
            expectNoDifference(notifications, [[["done": 4], ["done": 9]], [["total": 17]], []])
            try drained.forEach { events in
                let ending = try #require(events.ending, "Expected a terminal error after buffered notifications")
                switch reset {
                case let failure?: #expect((ending.reason[case: \.transport] as? POSIXError)?.code == failure.code)
                case nil: #expect(ending.reason.is(\.closed))
                }
            }
        }
    }
}
