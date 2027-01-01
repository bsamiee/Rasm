internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private struct ManualKey: CodingKey {
    let stringValue: String

    init(exact name: String) { stringValue = name }
    init?(stringValue _: String) { nil }
    init?(intValue _: Int) { nil }

    var intValue: Int? { nil }
}

private enum Request: Decodable, Sendable {
    case echo(Date)
    case fail(limit: Int)
    case manual(Int)
    case hold

    private enum CodingKeys: CodingKey { case echo, fail, hold }

    init(from decoder: any Decoder) throws {
        let manual = try decoder.container(keyedBy: ManualKey.self)
        let manualKey = ManualKey(exact: "manual")
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self =
            switch (manual.contains(manualKey), fields.allKeys.first) {
            case (true, _): .manual(try manual.decode(Int.self, forKey: manualKey))
            case (false, .echo): .echo(try fields.decode(Date.self, forKey: .echo))
            case (false, .fail): .fail(limit: try fields.decode(Int.self, forKey: .fail))
            case (false, .hold), (false, nil): .hold
            }
    }
}

private func exchanging<Value: Sendable>(_ body: (Connection<JSONRPCError>, _ holding: AsyncStream<Void>) async throws -> Value) async throws -> Value {
    let (client, server) = (AsyncStream<Data>.makeStream(), AsyncStream<Data>.makeStream())
    let (holding, handler) = AsyncStream<Void>.makeStream()
    let connection = Connection(to: .messages(server.stream, write: client.continuation.write), options: .init(clock: HeldClock.stopped))
    let service = Server(on: .messages(client.stream, write: server.continuation.write)) { (request: Request) async throws -> Server.Response in
        switch request {
        case .echo(let date): return .value(date)
        case .fail(let limit): throw JSONRPCError.overflow(limit: limit)
        case .manual(let value): return .value(value * 3)
        case .hold:
            handler.yield()
            defer { handler.finish() }
            try await Task.waitForCancellation()
        }
    }
    async let requests: Void = connection.run()
    async let answers: Void = {
        defer { server.continuation.finish() }
        try await service.run()
    }()
    let outcome = await Result { try await body(connection, holding) }
    client.continuation.finish()
    try await answers
    try await requests
    return try outcome.get()
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ExchangeTests {
    private let date = Date(timeIntervalSince1970: 1_798_000_000.25)
    private let echo = RemoteMethod<Date, Date>("echo")

    @Test func aDateArrivesAsItWasSent() async throws {
        let echoed = try await exchanging { connection, _ in try await connection.request(echo, date) }
        expectNoDifference(echoed, date)
    }

    @Test func theErrorOfAServerReachesItsClientAsData() async throws {
        let failure = try await #require(throws: JSONRPCError.self) { try await exchanging { connection, _ in try await connection.request(RemoteMethod<Int, Int>("fail"), 7) } }
        let (message, error) = try #require(failure[case: \.failed])
        expectNoDifference(message, "overflow 7")
        expectNoDifference(error, .object(["_tag": .string("JSONRPCError"), "message": .string("overflow 7"), "reason": .string("overflow"), "values": .array([.string("7")])]))
    }

    @Test func aKeyBuiltByHandNamesItsMethod() async throws {
        let tripled = try await exchanging { connection, _ in try await connection.request(RemoteMethod<Int, Int>("manual"), 7) }
        expectNoDifference(tripled, 21)
    }

    @Test func aCancelledRequestCancelsItsHandlerWhateverMethodItsReaderFellBackFrom() async throws {
        try await exchanging { connection, holding in
            var handler = holding.makeAsyncIterator()
            let request = Task { await Result { () async throws(JSONRPCError) in try await connection.request(RemoteMethod<Never, Int>("fallback")) } }
            defer {
                request.cancel()
                _ = await request.value
            }
            try await handler.requireNext()
            try await connection.request(echo, date)
            request.cancel()
            let end: Void? = await handler.next(isolation: #isolation)
            #expect(end == nil)
            let failure = await request.value.failure
            #expect(failure?.is(\.cancelled) == true)
        }
    }
}
