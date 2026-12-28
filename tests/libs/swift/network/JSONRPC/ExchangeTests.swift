internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Request: Decodable, Sendable {
    case echo(Date)
    case fail(limit: Int)
    case hold

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self =
            switch fields.allKeys.first {
            case .echo: .echo(try fields.decode(Date.self, forKey: .echo))
            case .fail: .fail(limit: try fields.decode(Int.self, forKey: .fail))
            case .hold, nil: .hold
            }
    }

    private enum CodingKeys: CodingKey { case echo, fail, hold }
}

private func exchanging<Value: Sendable>(_ body: (Connection<JSONRPCError>, _ holding: AsyncStream<Void>) async throws -> Value) async throws -> Value {
    let (client, server) = (LineTransport(), LineTransport())
    let (holding, handler) = AsyncStream<Void>.makeStream()
    let connection = Connection(to: .messages(server.written, write: client.write), options: .init(timeout: .seconds(5)))
    let service = Server(on: .messages(client.written, write: server.write)) { (request: Request) async throws -> Server.Response in
        switch request {
        case .echo(let date): return .value(date)
        case .fail(let limit): throw JSONRPCError.overflow(limit: limit)
        case .hold:
            handler.yield()
            defer { handler.finish() }
            try await Task.waitForCancellation()
        }
    }
    async let requests: Void = connection.run()
    async let answers: Void = {
        defer { server.finishWriting() }
        try await service.run()
    }()
    let outcome = await Result { try await body(connection, holding) }
    client.finishWriting()
    try await answers
    try await requests
    return try outcome.get()
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ExchangeTests {
    @Test func aDateArrivesAsItWasSent() async throws {
        let date = Date(timeIntervalSince1970: 1_798_000_000.25)
        let echoed = try await exchanging { connection, _ in try await connection.request(RemoteMethod<Date, Date>("echo"), date) }
        expectNoDifference(echoed, date)
    }

    @Test func theErrorOfAServerReachesItsClientAsData() async throws {
        let failure = try await #require(throws: JSONRPCError.self) { try await exchanging { connection, _ in try await connection.request(RemoteMethod<Int, Int>("fail"), 7) } }
        let (message, error) = try #require(failure[case: \.failed])
        expectNoDifference(message, "overflow 7")
        expectNoDifference(error, .object(["_tag": .string("JSONRPCError"), "message": .string("overflow 7"), "reason": .string("overflow"), "values": .array([.string("7")])]))
    }

    @Test func aCancelledRequestCancelsItsHandler() async throws {
        try await exchanging { connection, holding in
            var handler = holding.makeAsyncIterator()
            let request = Task { await Result { () async throws(JSONRPCError) in try await connection.request(RemoteMethod<Never, Int>("hold")) } }
            try #require(await handler.next() != nil)
            try await connection.request(RemoteMethod<Date, Date>("echo"), .now)
            request.cancel()
            #expect(await handler.next() == nil)
            let failure = await request.value[case: \.failure]
            #expect(failure?.is(\.cancelled) == true)
        }
    }
}
