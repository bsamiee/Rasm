internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import TestSupport
internal import Testing

// --- [TYPES] ---------------------------------------------------------------------------

private enum Method: String, Sendable {
    case sum
    case progress
}

// --- [MODELS] --------------------------------------------------------------------------

private struct Peer {
    let incoming: AsyncThrowingStream<Data, any Error>.Continuation
    var outgoing: AsyncStream<JSONValue>.Iterator

    static func connect<Value>(
        handler: @escaping @Sendable (_ method: String, _ params: JSONValue?) async throws(JSONRPCError) -> JSONValue = { method, _ in
            throw JSONRPCError(.refused(JSONRPCError.ErrorObject(code: -32_601, message: method)))
        }, _ body: (Connection<Method, JSONRPCError>, inout Self) async throws -> Value
    ) async throws -> Value {
        let transport = LineTransport(of: JSONValue.self)
        var peer = Self(incoming: transport.input, outgoing: transport.messages.makeAsyncIterator())
        return try await Connection<Method, JSONRPCError>.run(
            reading: transport.lines, writing: { line in try transport.write(line) }, timeout: .seconds(5), handler: handler, failure: { failure in failure },
            { connection in try await body(connection, &peer) })
    }

    mutating func sent() async throws -> [String: JSONValue] {
        switch await outgoing.next(isolation: nil) {
        case .object(let fields): fields
        default: throw CancellationError()
        }
    }

    func reply(_ fields: [String: JSONValue]) throws { incoming.yield(try JSONEncoder().encode(JSONValue.object(fields.merging(["jsonrpc": .string("2.0")]) { field, _ in field }))) }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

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

    @Test(
        arguments: [["jsonrpc": .string("1.0"), "result": .number(5)], [:], ["result": .number(5), "error": .object(["code": .number(-32_603), "message": .string("Internal error")])]]
            as [[String: JSONValue]]) func refusesAReplyThatIsNoJSONRPC2Response(fields: [String: JSONValue]) async throws
    {
        let failure = try await #require(throws: JSONRPCError.self) {
            try await Peer.connect { connection, peer in
                async let answer = connection.request(.sum)
                let request = try await peer.sent()
                try peer.reply(fields.merging(["id": try #require(request["id"])]) { field, _ in field })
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
            let id =
                switch try await peer.sent()["id"] {
                case .string(let id): id
                default: throw CancellationError()
                }
            peer.incoming.yield(Data(#"{"jsonrpc":"2.0","id":"\#(id)","result":9007199254740993}"#.utf8))
            return try await answer
        }
        expectNoDifference(answer, 9_007_199_254_740_993)
    }

    @Test func endsPendingRequestsWhenInputCloses() async throws {
        let (answer, endings) = try await Peer.connect { connection, peer in
            async let answer = Result { () async throws(JSONRPCError) in try await connection.request(.sum) }
            async let first = connection.waitUntilClosed()
            async let second = connection.waitUntilClosed()
            _ = try await peer.sent()
            peer.incoming.finish()
            let early = await [first, second]
            #expect(connection.isClosed)
            let late = await connection.waitUntilClosed()
            return (await answer, early + [late])
        }
        let pending = try #require(answer[case: \.failure])
        #expect(pending.reason.is(\.closed))
        expectNoDifference(endings.map { ending in ending.reason.is(\.closed) }, [true, true, true])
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

    @Test func deliversNotifications() async throws {
        let progress = try await Peer.connect { connection, peer in
            var values = connection.subscribe(.progress, to: [String: Int].self).makeAsyncIterator()
            try peer.reply(["method": .string("progress"), "params": .object(["done": .number(4)])])
            return await values.next(isolation: nil)
        }
        expectNoDifference(try progress?.get(), ["done": 4])
    }
}
