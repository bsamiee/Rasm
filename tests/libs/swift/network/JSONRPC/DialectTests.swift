internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import NIOCore
internal import NIOTestUtils
internal import TestSupport
internal import Testing

@testable internal import JSONRPC

// --- [FIXTURES] ------------------------------------------------------------------------

private let (composed, decomposed): ([UInt8], [UInt8]) = ([0xC3, 0xA9], [0x65, 0xCC, 0x81])
private let invalid = #"{"error":{"code":-32600,"message":"Invalid Request"},"id":null,"jsonrpc":"2.0"}"#

extension Dialect { fileprivate static let versionless = Self(version: nil, allowsBatches: false) }

private struct RawString: Encodable, Sendable {
    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode("raw")
    }
}

private struct UnkeyedRequest: Decodable, Sendable { init(from decoder: any Decoder) throws { _ = try decoder.unkeyedContainer() } }

private enum ExactMethodRequest: Decodable, Sendable {
    case read

    private enum CodingKeys: String, CodingKey { case read = "\u{00E9}" }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try DecodingError.require(fields.contains(.read), .keyNotFound(CodingKeys.read, .init(codingPath: fields.codingPath, debugDescription: "Missing exact key")))
        self = .read
    }
}

private enum WireRequest: Decodable, Sendable {
    case sum([Int])
    case accept(JSONValue)

    private enum CodingKeys: CodingKey { case sum, accept }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self = fields.contains(.sum) ? .sum(try fields.decode([Int].self, forKey: .sum)) : .accept(try fields.decode(JSONValue.self, forKey: .accept))
    }
}

private func decoded(_ bytes: String, _ framing: Dialect.Framing, limit: Int, finishing: Bool = false) throws -> [String] {
    var (buffer, decoder) = (ByteBuffer(string: bytes), FrameDecoder(framing, limit: limit))
    var messages: [String] = []
    while let message = try decoder.decode(buffer: &buffer) { messages.append(String(buffer: message)) }
    let tail = try finishing ? decoder.decodeLast(buffer: &buffer, seenEOF: true) : nil
    return messages + (tail.map { [String(buffer: $0)] } ?? [])
}

private func spelling(of reply: JSONValue) -> [UInt8]? { reply["id"]?[case: \.string].map { id in Array(id.utf8) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DialectTests {

    // --- [FRAMING]

    @Test(arguments: [
        (
            Dialect.Framing.lines,
            [("{\"id\":1}\n", ["{\"id\":1}"]), ("\n", [""]), ("\r\n", [""]), ("[1]\r\n", ["[1]"]), ("\"λ😀\"\n", ["\"λ😀\""]), ("{\"id\":1}\n{\"id\":2}\r\n", ["{\"id\":1}", "{\"id\":2}"])]
        ),
        (
            .contentLength,
            [
                ("Content-Type: application/json; name=\"a;b\"; charset=\"UTF-8\"\r\nContent-Length: 2\r\n\r\n{}", ["{}"]),
                ("Content-Type: text/json; name=\"x\\\";y\"; charset=\"ut\\f-8\"\r\nContent-Length: 2\r\n\r\n{}", ["{}"]),
                ("Content-Type: application/json; CHARSET=utf8\r\nContent-Length: 2\r\n\r\n{}", ["{}"]), ("Content-Length: 2\r\n\r\n{}", ["{}"]),
                ("Content-Type: application/vscode-jsonrpc; charset=utf-8\r\ncontent-length:4\r\n\r\n[1]\n", ["[1]\n"]), ("Content-Length: 4\r\n\r\n\"λ\"", ["\"λ\""]),
                ("Content-Length: 2\r\n\r\n{}Content-Length: 3\r\n\r\n[1]", ["{}", "[1]"])
            ]
        )
    ]) func readsTheSameMessagesHoweverTheirBytesArrive(framing: Dialect.Framing, messages: [(String, [String])]) throws {
        try ByteToMessageDecoderVerifier.verifyDecoder(
            inputOutputPairs: messages.map { bytes, frames in (ByteBuffer(string: bytes), frames.map(ByteBuffer.init(string:))) }, decoderFactory: { FrameDecoder(framing, limit: 1 << 10) })
        expectNoDifference(String(buffer: Dialect.Framing.contentLength.framed(Data("\"λ\"".utf8))), "Content-Length: 4\r\n\r\n\"λ\"")
        expectNoDifference(String(buffer: Dialect.Framing.lines.framed(Data("\"λ\"".utf8))), "\"λ\"\n")
    }

    @Test(arguments: [
        (Dialect.Framing.lines, "12345678\n", Optional(8)), (.lines, "12345678\r\n", 8), (.lines, "123456789", nil), (.lines, "12345678\r\r", nil),
        (.contentLength, "Content-Length: 8\r\n\r\n12345678", 8), (.contentLength, "Content-Length: 41\r\n\r\n", nil), (.contentLength, String(repeating: "x", count: 41), nil)
    ]) func refusesAMessageOnceItIsKnownToPassTheLimit(framing: Dialect.Framing, bytes: String, count: Int?) throws {
        let limit = framing == .lines ? 8 : 40
        switch count {
        case let count?: expectNoDifference(try decoded(bytes, framing, limit: limit).map(\.count), [count])
        case nil:
            let refusal = try #require(throws: JSONRPCError.self) { try decoded(bytes, framing, limit: limit) }
            expectNoDifference(refusal.reason, JSONRPCError.overflow(limit: limit).reason)
        }
    }

    @Test(arguments: [
        "", "json", "application/json; name", "application/json; name=", "application/", "/json", "application/json/xml", "application/json; charset=\"utf-8",
        "application/json; charset=utf-8; CHARSET=utf8", "application/json; charset=utf-8 trailing", "application/json; name=\"ok\" garbage", "application/json\r\nContent-Type: application/json"
    ]) func rejectsMalformedMediaTypesBeforeReadingTheBody(type: String) throws {
        let header = "Content-Type: \(type)\r\nContent-Length: 2\r\n\r\n"
        let failure = try #require(throws: JSONRPCError.self) { try decoded(header, .contentLength, limit: header.utf8.count) }
        #expect(failure.is(\.decoding))
    }

    @Test func aLineEndingArrivingLaterCountsForNoneOfTheLimit() throws {
        var (decoder, buffer) = (FrameDecoder(.lines, limit: 8), ByteBuffer(string: "12345678\r"))
        expectNoDifference(try decoder.decode(buffer: &buffer), nil)
        buffer.writeString("\n")
        expectNoDifference(try decoder.decode(buffer: &buffer).map { String(buffer: $0) }, "12345678")
    }

    @Test(
        arguments: [
            ("12345678", 8, ["12345678"]), ("1234567\r", 8, ["1234567\r"]), ("12345678\r", 8, nil), ("\n\r\n", 0, ["", ""]), ("\n\r\n", -1, ["", ""]), ("a", 0, nil), ("a", -1, nil),
            ("12345678\r\n", .max, ["12345678"])
        ] as [(String, Int, [String]?)]) func theLastLineNeedsNoEndingAndAnyNumberIsALimit(bytes: String, limit: Int, lines: [String]?) throws
    {
        let read = Result { try decoded(bytes, .lines, limit: limit, finishing: true) }
        switch lines {
        case let lines?: expectNoDifference(try read.get(), lines)
        case nil: expectNoDifference(try #require(throws: JSONRPCError.self) { try read.get() }[case: \.overflow], limit)
        }
    }

    @Test(arguments: [
        "Content-Length: 4\r\n\r\n{}", "Content-Length: 2\r\n", "Content-Type: text/plain\r\n\r\n{}", "Content-Length: +2\r\n\r\n{}", "Content-Length: -2\r\n\r\n{}", "Content-Length: \r\n\r\n{}",
        "Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}", "Content-Length: 2\r\nContent-Length: 3\r\n\r\n{}", "Content-Length: 99999999999999999999999999999\r\n\r\n{}",
        "Content-Type: text/plain; charset=latin1\r\nContent-Length: 2\r\n\r\n{}"
    ]) func refusesAHeaderThatStatesNoOneLengthOrMoreThanFollows(bytes: String) throws {
        let refusal = try #require(throws: JSONRPCError.self) { try decoded(bytes, .contentLength, limit: 1 << 10, finishing: true) }
        #expect(refusal.is(\.decoding))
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
            async let _ = Result(catching: connection.run)
            defer { connection.close() }
            let counted = try await connection.stream(RemoteMethod<[String: Int], Int>("count"), ["to": 3]) { replies async throws(JSONRPCError) in
                try await JSONRPCError.catching { try await Array(replies).flatMap(\.self) }
            }
            return (try await connection.request(RemoteMethod<[String: Int], Int>("subtract"), ["left": 9, "right": 4]), counted)
        }
        expectNoDifference(sum, 5)
        expectNoDifference(counted, [1, 2, 3])
    }

    // --- [WIRE_CONVENTIONS]

    @Test(arguments: [
        (Dialect.standard, #"{"jsonrpc":"2.0","id":7,"method":"subtract","params":{"left":9,"right":4}}"#, #"{"id":7,"jsonrpc":"2.0","result":5}"#),
        (.standard, #"{"id":1,"method":"subtract"}"#, invalid), (.standard, #"{"jsonrpc":null,"id":1,"method":"subtract"}"#, invalid),
        (.standard, #"{"jsonrpc":"1.0","id":1,"method":"subtract"}"#, invalid), (.versionless, #"{"id":7,"method":"subtract","params":{"left":9,"right":4}}"#, #"{"id":7,"result":5}"#),
        (.versionless, #"{"id":8,"method":"missing"}"#, #"{"error":{"code":-32601,"message":"Method not found: missing"},"id":8}"#),
        (.versionless, #"{"jsonrpc":"2.0","id":9,"method":"subtract"}"#, #"{"error":{"code":-32600,"message":"Invalid Request"},"id":null}"#)
    ]) func aServerAnswersInTheVersionOfItsDialectAlone(dialect: Dialect, call: String, reply: String) async throws {
        try await Session.run(dialect: dialect, dropping: nil) { session in
            session.transport.push(call)
            let answered = try await session.transport.reply()
            expectNoDifference(try canonical(answered), reply)
        }
    }

    @Test func aVersionlessClientSendsNoVersionAndReadsAnswersWithoutOne() async throws {
        try await LineTransport.connect(dialect: .versionless) { connection, peer in
            try await connection.notify(RemoteMethod<[Int], Never>("initialized"), [1])
            async let answered = connection.request(.sum, [2, 3])
            let (notified, call) = (try await peer.sent(), try await peer.sent())
            #expect((notified, call["jsonrpc"]) == (["method": .string("initialized"), "params": .array([.integer(1)])], nil))
            peer.push(#"{"id":\#(try canonical(try #require(call["id"]))),"result":5}"#)
            let total = try await answered
            async let refused = connection.outcome(of: [1])
            peer.push(#"{"id":\#(try await peer.nextID()),"error":{"code":-32601,"message":"missing"}}"#)
            let refusal = await refused.failure?[case: \.refused]
            #expect((total, refusal) == (5, .init(code: .methodNotFound, message: "missing")))
        }
    }

    @Test(arguments: [
        (Dialect.standard, #""result":5"#), (.standard, #""jsonrpc":null,"result":5"#), (.standard, #""jsonrpc":"1.0","result":5"#), (.standard, #""jsonrpc":"2.0""#),
        (.standard, #""jsonrpc":"2.0","result":5,"error":{"code":-32603,"message":"x"}"#), (.standard, #""jsonrpc":"2.0","error":null"#), (.versionless, #""jsonrpc":"2.0","result":5"#)
    ]) func refusesAReplyThatIsNoResponseOfItsDialect(dialect: Dialect, fields: String) async throws {
        let failure = try await #require(throws: JSONRPCError.self) {
            try await LineTransport.connect(dialect: dialect) { connection, peer in
                async let answer = connection.request(.sum, [1])
                peer.push(#"{"id":\#(try await peer.nextID()),\#(fields)}"#)
                return try await answer
            }
        }
        #expect(failure.is(\.decoding))
    }

    // --- [PARAMETERS]

    @Test func onlyEffectSendsParametersThatAreNoStructure() async throws {
        func sent<Params: Encodable & Sendable>(_ dialect: Dialect, _ params: Params) async throws -> JSONValue? {
            try await LineTransport.connect(dialect: dialect) { connection, peer in
                let failure = await Result { () async throws(JSONRPCError) in try await connection.notify(RemoteMethod<Params, Never>("accept"), params) }.failure
                #expect(failure.map { $0.is(\.encoding) } != false)
                return try await failure == nil ? peer.sent()["params"] : nil
            }
        }
        let parameters = [
            try await sent(.standard, JSONValue.null), try await sent(.standard, 5), try await sent(.standard, RawString()), try await sent(.modelContext, [1, 2]), try await sent(.standard, [1, 2]),
            try await sent(.effect, JSONValue.null), try await sent(.effect, 5), try await sent(.effect, RawString())
        ]
        expectNoDifference(parameters, [nil, nil, nil, nil, .array([.integer(1), .integer(2)]), .null, .integer(5), .string("raw")])
    }

    @Test(arguments: [
        (Dialect.standard, #""method":"accept","params":null"#, JSONValue?.none), (.standard, #""method":"accept","params":5"#, nil), (.standard, #""method":"accept","params":"raw""#, nil),
        (.modelContext, #""method":"sum","params":[1,2]"#, nil), (.standard, #""method":"sum","params":[4,6]"#, .integer(10))
    ]) func aServerRefusesParametersItsProtocolDoesNotAllow(dialect: Dialect, call: String, result: JSONValue?) async throws {
        let replies = try await LineTransport.serving(dialect: dialect) { (request: WireRequest) in
            switch request {
            case .sum(let values): .value(values.reduce(0, +))
            case .accept: .value(0)
            }
        } _: { wire in
            wire.push(#"{"jsonrpc":"2.0","id":1,\#(call)}"#)
        }.get()
        let answers: [JSONValue?] = replies.map { reply in reply["result"] ?? reply["error"]?["code"] }
        expectNoDifference(answers, [result ?? JSONValue.integer(-32_602)])
    }

    // --- [ABSENCE]

    @Test func aNullIDIsACallAndAnAbsentOneANotification() async throws {
        try await Session.run(dialect: .standard) { session in
            ["", #""id":null,"#].forEach { id in session.transport.push(#"{"jsonrpc":"2.0",\#(id)"method":"subtract","params":{"left":5,"right":2}}"#) }
            let replies = try await session.closed()
            expectNoDifference(replies, [.object(["jsonrpc": .string("2.0"), "id": .null, "result": .integer(3)])])
        }
    }

    @Test func aNullResultIsAValueAndNullErrorDataIsStated() async throws {
        try await LineTransport.connect(dialect: .standard) { connection, peer in
            func read(_ fields: String) async throws -> Result<JSONValue, JSONRPCError> {
                async let outcome = Result { () async throws(JSONRPCError) in try await connection.request(RemoteMethod<Never, JSONValue>("read")) }
                peer.push(#"{"jsonrpc":"2.0","id":\#(try await peer.nextID()),\#(fields)}"#)
                return await outcome
            }
            let value = try await read(#""result":null"#).get()
            let data = [try await read(#""error":{"code":-7,"message":"a"}"#), try await read(#""error":{"code":-7,"message":"a","data":null}"#)].map { $0.failure?[case: \.refused]?.data }
            expectNoDifference([value] + data, [.null, nil, .null])
        }
    }

    // --- [IDENTITY]

    @Test(arguments: [
        (Dialect.standard, "-170141183460469231731687303715884105728", true), (.standard, "340282366920938463463374607431768211455", true), (.standard, "1.5", true), (.standard, "1e60", false),
        (.standard, "true", false), (.standard, "[]", false), (.standard, "{}", false), (.languageServer, "2147483647", true), (.languageServer, "2147483648", false), (.languageServer, "1.5", false),
        (.languageServer, "null", false), (.modelContext, "340282366920938463463374607431768211455", true), (.modelContext, "1.5", false), (.modelContext, "null", false),
        (.modelContext, "1e60", false)
    ]) func admitsEnvelopeIDsAccordingToDialectRules(dialect: Dialect, rawID: String, allowed: Bool) async throws {
        try await Session.run(dialect: dialect, dropping: allowed ? [] : nil) { session in
            session.transport.push(#"{"jsonrpc":"2.0","id":\#(rawID),"method":"subtract","params":{"left":9,"right":4}}"#)
            let reply = try await session.transport.reply()
            let expected: (result: JSONValue?, id: JSONValue?, code: JSONValue?) =
                allowed ? (.integer(5), try JSONDecoder().decode(JSONValue.self, from: Data(rawID.utf8)), nil) : (nil, dialect == .modelContext ? nil : .null, .integer(-32_600))
            expectNoDifference([reply["result"], reply["id"], reply["error"]?["code"]], [expected.result, expected.id, expected.code])
            _ = try await session.closed()
        }
    }

    @Test func acknowledgesAndInterruptsTheExactSpellingOfAnID() async throws {
        try await Session.run { session in
            [#""\u00e9""#, #""e\u0301""#].forEach { id in session.transport.push(#"{"jsonrpc":"2.0","id":\#(id),"method":"count","params":{"to":2}}"#) }
            let opening = [try await session.transport.reply(), try await session.transport.reply()]
            expectNoDifference(Set(opening.map(spelling(of:))), [composed, decomposed])
            [#""method":"@effect/rpc/Interrupt","params":{"requestId":"e\u0301"}"#, #""method":"@effect/rpc/Ack","params":{"requestId":"\u00e9"}"#].forEach { fields in
                session.transport.push(#"{"jsonrpc":"2.0",\#(fields)}"#)
            }
            let next = try await session.transport.reply()
            session.transport.push(#"{"jsonrpc":"2.0","method":"@effect/rpc/Ack","params":{"requestId":"\u00e9"}}"#)
            let ended = try await session.ended(after: [next, session.transport.reply()])
            #expect((spelling(of: next), ended.replies.map { reply in reply["result"] }) == (composed, [.array([.integer(2)]), .null]))
        }
    }

    @Test func subscribesToAndServesTheExactSpellingOfAMethod() async throws {
        let handled = AsyncStream<[UInt8]>.makeStream()
        let options = Connection<JSONRPCError>.Options(
            timeout: .seconds(5),
            handler: { method, _ throws(any Error) in
                handled.continuation.yield(Array(method.utf8))
                return .null
            })
        try await LineTransport.connect(options: options) { connection, peer in
            var events = connection.subscribe(to: RemoteMethod<Int, Never>("e\u{0301}")).makeAsyncIterator()
            let delivered: Int?
            do {
                let ending = connection.subscribe(to: RemoteMethod<Int, Never>("\u{00E9}"))
                peer.push(#"{"jsonrpc":"2.0","method":"\u00e9","params":11}"#)
                delivered = try await ending.first { _ in true }?.get()
            }
            [#""method":"\u00e9","params":12"#, #""method":"e\u0301","params":22"#, #""id":1,"method":"\u00e9""#].forEach { fields in peer.push(#"{"jsonrpc":"2.0",\#(fields)}"#) }
            let (event, method) = (try await events.next()?.get(), await handled.stream.first { _ in true })
            #expect((delivered, event, method) == (11, 22, composed))
        }
        expectNoDifference(Set<RemoteMethod<Never, Int>>(["\u{00E9}", "e\u{0301}"]).count, 2)
    }

    @Test func aRequestMatchesItsMethodByExactSpelling() async throws {
        let replies = try await LineTransport.serving(dialect: .standard) { (_: ExactMethodRequest) in
            .value(9)
        } _: { wire in
            [#"{"jsonrpc":"2.0","id":1,"method":"\u00e9"}"#, #"{"jsonrpc":"2.0","id":2,"method":"e\u0301"}"#].forEach(wire.push)
        }.get()
        let answers: [JSONValue?] = replies.map { reply in reply["result"] ?? reply["error"]?["code"] }
        expectNoDifference(answers, [.integer(9), .integer(-32_601)])
    }

    @Test func aControlOfAnotherSpellingHasNoEffect() async throws {
        func dialect(cancel: String = "\u{00E9}", acknowledge: String = "\u{00E9}", idKey: String = "\u{00E9}") -> Dialect {
            Dialect(cancel: cancel, acknowledge: acknowledge, idKey: idKey, failures: .causes, rules: .effect)
        }
        let stated = dialect()
        expectNoDifference([dialect(), dialect(cancel: "e\u{0301}"), dialect(acknowledge: "e\u{0301}"), dialect(idKey: "e\u{0301}")].map { $0 == stated }, [true, false, false, false])
        try await Session.run(dialect: stated, dropping: nil) { session in
            try session.call(1, "wait", ["id": .integer(1)])
            let started = await session.event()
            [#""method":"e\u0301","params":{"\u00e9":1}"#, #""method":"\u00e9","params":{"e\u0301":1}"#].forEach { fields in session.transport.push(#"{"jsonrpc":"2.0",\#(fields)}"#) }
            try session.call(2, "subtract", ["left": .integer(5), "right": .integer(2)])
            let reply = try await session.transport.reply()
            session.transport.push(#"{"jsonrpc":"2.0","method":"\u00e9","params":{"\u00e9":1}}"#)
            let cancelled = await session.event()
            #expect((reply, [started, cancelled]) == (answer(2, .integer(3)), [.started(1), .cancelled(1)]))
        }
    }

    // --- [FAILURES]

    @Test(arguments: [
        (#"{"jsonrpc":"2.0","id":1,"method":"missing"}"#, JSONValue.integer(1), -32_601), (#"{"jsonrpc":"2.0","id":1,"method":"subtract","params":{"left":1}}"#, .integer(1), -32_602),
        (#"{"jsonrpc":"2.0","id":1,"method":"subtract","params":{"left":"bad","right":1}}"#, .integer(1), -32_602),
        (#"{"jsonrpc":"2.0","id":1,"method":"limited","params":{"_0":7}}"#, .integer(1), -32_602), (#"{"jsonrpc":"2.0","id":1,"method":"corrupted","params":{}}"#, .integer(1), -32_602),
        (#"{"jsonrpc":"2.0","id":1,"method":"unreadable","params":{}}"#, .integer(1), -32_603), (#"{"jsonrpc":"2.0","id":1,"method":"refuse","params":{"code":-7}}"#, .integer(1), -7),
        (#"{"jsonrpc":"2.0","method""#, .null, -32_700), (#"{"jsonrpc":"2.0","id":"\q","method":"x"}"#, .null, -32_700), (#"{"jsonrpc":"2.0","id":01,"method":"x"}"#, .null, -32_700),
        (#"{"jsonrpc":"2.0"}"#, .null, -32_600), (String(repeating: #"{"a":"#, count: 129) + "1" + String(repeating: "}", count: 129), .null, -32_600)
    ]) func answersAFailureWithTheCodeOfItsKind(call: String, id: JSONValue, code: Int) async throws {
        try await Session.run(dialect: .standard, dropping: id == .null ? nil : []) { session in
            session.transport.push(call)
            let reply = try await session.transport.reply()
            expectNoDifference([reply["id"], reply["error"]?["code"]], [id, .integer(Int128(code))])
        }
    }

    @Test func aRequestReadingOnlyAListIsRefusedAsInvalidParameters() async throws {
        let replies = try await LineTransport.serving(dialect: .standard) { (_: UnkeyedRequest) in
            .value(1)
        } _: { wire in
            wire.push(#"{"jsonrpc":"2.0","id":4,"method":"anything","params":{}}"#)
        }.get()
        let answers: [[JSONValue?]] = replies.map { reply in [reply["id"], reply["error"]?["code"]] }
        expectNoDifference(answers, [[.integer(4), .integer(-32_602)]])
    }

    @Test func aBatchWithAMalformedMemberStartsNoneOfItsCalls() async throws {
        try await Session.run(dialect: .standard, dropping: nil) { session in
            session.transport.push(#"[{"jsonrpc":"2.0","id":1,"method":"wait","params":{"id":1}},{"jsonrpc":"2.0","id":01,"method":"x"}]"#)
            let ended = try await session.ended()
            #expect((ended.replies.map { reply in [reply["id"], reply["error"]?["code"]] }, ended.events) == ([[.null, .integer(-32_700)]], []))
        }
    }

    @Test(arguments: [(.languageServer, "$/cancelRequest", "id", [.integer(-32_800)]), (.modelContext, "notifications/cancelled", "requestId", [])] as [(Dialect, String, String, [JSONValue?])])
    func aCancelledCallIsAnsweredAsItsProtocolAsks(dialect: Dialect, method: String, key: String, codes: [JSONValue?]) async throws {
        try await Session.run(dialect: dialect, dropping: nil) { session in
            try session.call(6, "wait", ["id": .integer(6)])
            let started = await session.event()
            try session.transport.send(["method": .string(method), "params": .object([key: .null])])
            try session.transport.send(["id": .integer(99), "method": .string(method), "params": .object([key: .integer(6)])])
            let methodNotFound = try await session.transport.reply()
            try session.transport.send(["id": .null, "method": .string(method), "params": .object([key: .integer(6)])])
            let cancelled = await session.event()
            let ended = try await session.ended(after: [methodNotFound])
            #expect((methodNotFound["id"], ended.replies.map { reply in reply["error"]?["code"] }, [started, cancelled]) == (.integer(99), [.integer(-32_601)] + codes, [.started(6), .cancelled(6)]))
        }
    }

    @Test func readsEachReasonOfACauseInOrder() async throws {
        try await LineTransport.connect { connection, peer in
            async let mixed = connection.outcome(of: [1])
            peer.push(
                #"{"jsonrpc":"2.0","id":\#(try await peer.nextID()),"error":{"_tag":"Cause","code":0,"message":"multi","data":[{"_tag":"Fail","error":"a"},{"_tag":"Die","defect":"b"},{"_tag":"Interrupt","fiberId":null}]}}"#
            )
            let reasons = await mixed.failure?.errors.map(\.reason)
            expectNoDifference(reasons, [JSONRPCError.failed(message: "multi", .string("a")), .died(message: "multi", .string("b")), .interrupted].map(\.reason))
        }
    }

    @Test func anErrorTaggedAsACauseIsARefusalWhereNoCausesAreSent() async throws {
        try await LineTransport.connect(dialect: .standard) { connection, peer in
            async let refused = connection.outcome(of: [1])
            peer.push(#"{"jsonrpc":"2.0","id":\#(try await peer.nextID()),"error":{"_tag":"Cause","code":0,"message":"own","data":[{"_tag":"Interrupt"}]}}"#)
            let refusal = await refused.failure?[case: \.refused]
            expectNoDifference(refusal, .init(code: .init(rawValue: 0), message: "own", data: .array([.object(["_tag": .string("Interrupt")])])))
        }
    }

    @Test func aDefectOfNoCallEndsTheConnectionAndEveryCall() async throws {
        let wire = LineTransport()
        defer { wire.output.finish() }
        let connection = Connection(to: wire.transport(), options: .init(timeout: .seconds(5)))
        async let running = Result(catching: connection.run)
        async let pending = connection.outcome(of: [2])
        _ = try await wire.reply()
        wire.push(#"{"jsonrpc":"2.0","id":null,"error":{"_tag":"Defect","code":-32603,"message":"fatal","data":{"why":1}}}"#)
        let fatal = JSONRPCError.died(message: "fatal", .object(["why": .integer(1)])).reason
        let failed = await pending
        let ended = await running
        expectNoDifference([failed.failure?.reason, ended.failure?.reason], [fatal, fatal])
    }

    @Test(arguments: [
        (CodingError.prettyPrinted, "transport"), (.nullInMergePatch, "transport"), (.source(CancellationError()), "cancelled"), (.source(JSONRPCError.closed), "closed"),
        (.source(JSONRPCError.died(message: "EOF", .null)), "died")
    ]) func localCodingFailuresPreserveTheirCause(failure: CodingError, expected: String) {
        let error = JSONRPCError(failure)
        expectNoDifference(error.reason.name, expected)
        expectNoDifference((error[case: \.transport] as? CodingError)?.reason, expected == "transport" ? failure.reason : nil)
    }

    @Test func aStreamTooLargeForOneAnswerFailsItsCall() async throws {
        try await Session.run(dialect: .standard, configuration: .init(maxMessageBytes: 1 << 10)) { session in
            try session.call(1, "count", ["to": .integer(.init(Int.max))])
            let reply = try await session.transport.reply()
            expectNoDifference(reply["error"]?["data"]?["reason"], .string("overflow"))
        }
    }
}
