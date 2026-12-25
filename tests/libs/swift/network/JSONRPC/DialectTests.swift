internal import AsyncAlgorithms
internal import CustomDump
internal import Encoding
internal import Foundation
internal import NIOCore
internal import NIOTestUtils
internal import TestSupport
internal import Testing

@testable internal import JSONRPC

// --- [FIXTURES] ------------------------------------------------------------------------

private func decoded(_ bytes: String, _ framing: Dialect.Framing, limit: Int) throws -> [String] {
    var (buffer, decoder) = (ByteBuffer(string: bytes), FrameDecoder(framing, limit: limit))
    var messages: [String] = []
    while let message = try decoder.decode(buffer: &buffer) { messages.append(String(buffer: message)) }
    return messages
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DialectTests {

    // --- [FRAMING]

    @Test(arguments: [
        (Dialect.Framing.lines, [("{\"id\":1}\n", ["{\"id\":1}"]), ("\n", [""]), ("[1]\r\n", ["[1]\r"])]),
        (.contentLength, [("Content-Length: 2\r\n\r\n{}", ["{}"]), ("Content-Type: application/vscode-jsonrpc; charset=utf-8\r\ncontent-length:4\r\n\r\n[1]\n", ["[1]\n"])])
    ]) func readsTheSameMessagesHoweverTheirBytesArrive(framing: Dialect.Framing, messages: [(String, [String])]) throws {
        try ByteToMessageDecoderVerifier.verifyDecoder(
            inputOutputPairs: messages.map { bytes, messages in (ByteBuffer(string: bytes), messages.map(ByteBuffer.init(string:))) }, decoderFactory: { FrameDecoder(framing, limit: 1 << 10) })
    }

    @Test func statesTheLengthOfAMessageInBytes() {
        expectNoDifference(String(buffer: Dialect.Framing.contentLength.framed(Data("\"λ\"".utf8))), "Content-Length: 4\r\n\r\n\"λ\"")
        expectNoDifference(String(buffer: Dialect.Framing.lines.framed(Data("\"λ\"".utf8))), "\"λ\"\n")
    }

    @Test(
        arguments: [
            (Dialect.Framing.lines, "12345678\n", 8), (.lines, "123456789", nil), (.contentLength, "Content-Length: 8\r\n\r\n12345678", 8), (.contentLength, "Content-Length: 41\r\n\r\n", nil),
            (.contentLength, String(repeating: "x", count: 41), nil)
        ] as [(Dialect.Framing, String, Int?)]) func refusesAMessageOnceItIsKnownToPassTheLimit(framing: Dialect.Framing, bytes: String, count: Int?) throws
    {
        let limit = framing == .lines ? 8 : 40
        switch count {
        case let count?: expectNoDifference(try decoded(bytes, framing, limit: limit).map(\.count), [count])
        case nil:
            let refusal = try #require(throws: JSONRPCError.self) { try decoded(bytes, framing, limit: limit) }
            expectNoDifference(refusal.reason, JSONRPCError.overflow(limit: limit).reason)
        }
    }

    @Test func refusesAHeaderThatStatesNoLength() throws {
        let refusal = try #require(throws: JSONRPCError.self) { try decoded("Content-Type: text\r\n\r\n{}", .contentLength, limit: 1 << 10) }
        expectNoDifference(refusal.reason.name, "decoding")
    }

    @Test(.socketFolder, arguments: [Dialect.standard, .effect, .languageServer, .modelContext]) func aClientAndAServerOfOneDialectUnderstandEachOther(dialect: Dialect) async throws {
        let url = try TemporaryFolder.current.url.appending(component: "dialect.sock")
        let (sum, counted) = try await withService { ready in
            try await Server(on: .socket(url), dialect: dialect, onReady: { ready(()) }) { (request: Session.Request) async throws in
                switch request {
                case .subtract(let left, let right): .value(left - right)
                case .count(let limit): .stream((1...limit).async)
                default: throw JSONRPCError.closed
                }
            }.run()
        } _: { _ in
            let connection = Connection(to: .socket(url), dialect: dialect, options: .init(timeout: .seconds(5)))
            async let _ = Result { () async throws(JSONRPCError) in try await connection.run() }
            defer { connection.close() }
            let counted = try await connection.stream("count" as RemoteMethod<[String: Int], Int>, ["to": 3]) { (replies: ResponseStream<Int, JSONRPCError>) async throws(JSONRPCError) in
                var (chunks, read) = (replies.makeAsyncIterator(), [Int]())
                while let chunk = try await chunks.next() { read += chunk }
                return read
            }
            return (try await connection.request("subtract" as RemoteMethod<[String: Int], Int>, ["left": 9, "right": 4]), counted)
        }
        expectNoDifference(sum, 5)
        expectNoDifference(counted, [1, 2, 3])
    }

    // --- [FAILURES]

    @Test(arguments: [
        (#"{"jsonrpc":"2.0","id":1,"method":"missing"}"#, JSONValue.integer(1), -32_601), (#"{"jsonrpc":"2.0","id":1,"method":"subtract","params":{"left":1}}"#, .integer(1), -32_602),
        (#"{"jsonrpc":"2.0","id":1,"method":"limited","params":{"_0":7}}"#, .integer(1), -32_602), (#"{"jsonrpc":"2.0","id":1,"method":"unreadable","params":{}}"#, .integer(1), -32_603),
        (#"{"jsonrpc":"2.0","id":1,"method":"refuse","params":{"code":-7}}"#, .integer(1), -7), (#"{"jsonrpc":"2.0","method""#, .null, -32_700), (#"{"jsonrpc":"2.0"}"#, .null, -32_600)
    ]) func answersAFailureWithTheCodeOfItsKind(call: String, id: JSONValue, code: Int) async throws {
        try await Session.run(dialect: .standard, dropping: id == .null ? nil : []) { session in
            session.transport.input.yield(Data(call.utf8))
            let reply = try await session.reply().fields
            expectNoDifference([reply?["id"], reply?["error"]?.fields?["code"]], [id, .integer(Int128(code))])
        }
    }

    @Test(arguments: [(Dialect.languageServer, "$/cancelRequest", "id", [JSONValue.integer(-32_800)]), (.modelContext, "notifications/cancelled", "requestId", [])])
    func aCancelledCallIsAnsweredAsItsProtocolAsks(dialect: Dialect, method: String, key: String, codes: [JSONValue]) async throws {
        try await Session.run(dialect: dialect) { session in
            try session.call(6, "wait", ["id": .integer(6)])
            let started = await session.event()
            try session.send(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object([key: .integer(6)])]))
            let cancelled = await session.event()
            let replies = try await session.closed()
            expectNoDifference([started, cancelled], [.started(6), .cancelled(6)])
            expectNoDifference(replies.map { reply in reply.fields?["error"]?.fields?["code"] }, codes)
        }
    }

    // --- [STREAMS]

    @Test func aStreamTooLargeForOneAnswerFailsItsCall() async throws {
        try await Session.run(dialect: .standard, configuration: .init(maxMessageBytes: 1 << 10)) { session in
            try session.call(1, "count", ["to": .integer(.init(Int.max))])
            let reply = try await session.reply().fields
            expectNoDifference(reply?["error"]?.fields?["data"]?.fields?["reason"], .string("overflow"))
        }
    }
}
