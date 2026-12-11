internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Errors
internal import Foundation
internal import RPC
internal import System
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

private enum Request: Decodable, Sendable {
    case add(left: Int, right: Int)
    case find(name: String)
    case wrapped(name: String)
    case deep(name: String)
    case unreadable
    case count(to: Int)
    case buffered(to: Int)
    case wait(id: Int)
}

private struct WideRequest: Decodable, Sendable {
    let wide: Int128
    let absent: UInt128?
}

private struct Session {
    let input: AsyncThrowingStream<Data, any Error>.Continuation
    var output: AsyncStream<JSONValue>.Iterator
    var events: AsyncStream<String>.Iterator
    let serving: Task<Void, any Error>

    init() {
        let (lines, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        let (written, writer) = AsyncStream<JSONValue>.makeStream()
        let (events, event) = AsyncStream<String>.makeStream()
        (self.input, output, self.events) = (input, written.makeAsyncIterator(), events.makeAsyncIterator())
        serving = Task {
            defer {
                writer.finish()
                event.finish()
            }
            try await RPCServer.serve(
                reading: lines,
                writing: { line in writer.yield(try JSONDecoder().decode(JSONValue.self, from: line)) },
                onDrop: { failure in Issue.record(failure) },
                { (request: Request) async throws -> RPCServer.Response in
                    switch request {
                        case .add(let left, let right): return .value(left - right)
                        case .find(let name): throw SearchError(subject: "application", query: name, candidates: ["Finder"])
                        case .wrapped(let name): throw Wrapped(cause: Wrapped(cause: SearchError(subject: "application", query: name, candidates: ["Finder"])))
                        case .deep(let name): throw Wrapped(cause: Wrapped(cause: Wrapped(cause: Wrapped(cause: DomainError<RPCReason>(subject: name, reason: .atCapacity)))))
                        case .unreadable: throw Wrapped(cause: Errno.noSuchFileOrDirectory)
                        case .count(let limit): return .stream([any Encodable & Sendable](Array(1...limit)).async)
                        case .buffered(let limit):
                            let (chunks, chunk) = AsyncStream<Int>.makeStream()
                            for value in 1...limit { chunk.yield(value) }
                            chunk.finish()
                            return .stream(
                                chunks.map { value -> any Encodable & Sendable in
                                    event.yield("pulled \(value)")
                                    return value
                                }
                            )
                        case .wait(let id):
                            event.yield("started \(id)")
                            let (pending, finish) = AsyncStream<Never>.makeStream()
                            await withTaskCancellationHandler {
                                for await _ in pending {}
                            } onCancel: {
                                finish.finish()
                            }
                            event.yield("cancelled \(id)")
                            throw CancellationError()
                    }
                },
            )
        }
    }

    func send(_ message: JSONValue) throws { input.yield(try JSONLines.encode(message, using: JSONEncoder())) }

    func call(_ id: Int, _ method: String, _ params: [String: JSONValue]) throws {
        try send(.object(["jsonrpc": .string("2.0"), "id": .integer(Int64(id)), "method": .string(method), "params": .object(params)]))
    }

    func control(_ method: String, _ id: Int) throws {
        try send(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(["requestId": .integer(Int64(id))])]))
    }

    mutating func reply() async throws -> JSONValue {
        guard let line = await output.next(isolation: nil) else { throw CancellationError() }
        return line
    }

    mutating func event() async -> String? { await events.next(isolation: nil) }

    mutating func failure(_ id: Int, _ method: String, _ params: [String: JSONValue]) async throws -> (id: JSONValue?, reasons: [[String: JSONValue]], rest: [JSONValue]) {
        try call(id, method, params)
        let failed = cause(of: try await reply())
        return (failed.id, failed.reasons, try await closed())
    }

    mutating func closed() async throws -> [JSONValue] {
        input.finish()
        try await serving.value
        var rest: [JSONValue] = []
        while let line = await output.next(isolation: nil) { rest.append(line) }
        return rest
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

private struct Wrapped: CustomNSError, LocalizedError {
    let cause: any Error

    var errorDescription: String? { "wrapped \(cause.localizedDescription)" }

    var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: cause] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func answer(_ id: Int, _ result: JSONValue) -> JSONValue {
    .object(["jsonrpc": .string("2.0"), "id": .integer(Int64(id)), "result": result])
}

private func chunk(_ id: Int, _ value: Int64) -> JSONValue {
    .object(["jsonrpc": .string("2.0"), "id": .integer(Int64(id)), "chunk": .bool(true), "result": .array([.integer(value)])])
}

private func cause(of reply: JSONValue) -> (id: JSONValue?, reasons: [[String: JSONValue]]) {
    guard case .object(let fields) = reply, case .object(let cause)? = fields["error"], cause["_tag"] == .string("Cause"), case .array(let reasons)? = cause["data"] else { return (nil, []) }
    return (fields["id"], reasons.map { reason in if case .object(let fields) = reason { fields } else { [:] } })
}

@Suite(.timeLimit(.minutes(1)))
struct ServerTests {
    @Test
    func answersARequestWithItsResultUnderItsId() async throws {
        var session = Session()
        try session.call(31, "add", ["left": .integer(9), "right": .integer(4)])
        let replies = [try await session.reply()] + (try await session.closed())
        expectNoDifference(replies, [answer(31, .integer(5))])
    }

    @Test
    func decodesScalarMethodParametersBeyond64BitsAndLeavesOtherKeysAbsent() async throws {
        let (lines, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        let (written, output) = AsyncStream<JSONValue>.makeStream()
        let server = Task {
            defer { output.finish() }
            try await RPCServer.serve(
                reading: lines,
                writing: { line in output.yield(try JSONDecoder().decode(JSONValue.self, from: line)) },
                onDrop: { Issue.record($0) },
            ) { (request: WideRequest) in
                .value([request.wide.description, request.absent?.description ?? "absent"])
            }
        }
        defer { server.cancel() }
        input.yield(Data(#"{"jsonrpc":"2.0","id":1,"method":"wide","params":18446744073709551617}"#.utf8))
        var replies = written.makeAsyncIterator()
        let reply = try #require(await replies.next(isolation: nil))
        input.finish()
        try await server.value
        expectNoDifference(reply, answer(1, .array([.string("18446744073709551617"), .string("absent")])))
    }

    @Test(arguments: [("find", ""), ("wrapped", "wrapped wrapped ")])
    func encodesAThrownSearchErrorUnderAnyWrapperAsAFailCauseHoldingItsFieldsAndTheThrownMessage(method: String, wrappers: String) async throws {
        var session = Session()
        let failed = try await session.failure(2, method, ["name": .string("Xcode")])
        let message = wrappers + SearchError(subject: "application", query: "Xcode", candidates: ["Finder"]).localizedDescription
        expectNoDifference(failed.id, .integer(2))
        expectNoDifference(
            failed.reasons,
            [
                [
                    "_tag": .string("Fail"),
                    "error": .object([
                        "_tag": .string("SearchError"), "reason": .object(["_tag": .string("Missing")]), "message": .string(message), "subject": .string("application"),
                        "query": .string("Xcode"), "candidates": .array([.string("Finder")]),
                    ]),
                ]
            ],
        )
        expectNoDifference(failed.rest, [])
    }

    @Test(arguments: [nil, JSONValue.null])
    func decodesZeroArgumentCallsWithAbsentOrNullParams(params: JSONValue?) async throws {
        var session = Session()
        var fields: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .integer(15), "method": .string("unreadable")]
        if let params { fields["params"] = params }
        try session.send(.object(fields))
        let failed = cause(of: try await session.reply())
        expectNoDifference(failed.id, .integer(15))
        expectNoDifference(failed.reasons.map { reason in reason["_tag"] }, [.string("Fail")])
        _ = try await session.closed()
    }

    @Test
    func encodesAForeignErrorAsItsDomainAndMessageWithEachUnderlyingErrorAsItsCause() async throws {
        var session = Session()
        let failed = try await session.failure(14, "unreadable", [:])
        let missing = Errno.noSuchFileOrDirectory.localizedDescription
        expectNoDifference(
            failed.reasons,
            [
                [
                    "_tag": .string("Fail"),
                    "error": .object([
                        "name": .string(String(reflecting: Wrapped.self)), "message": .string("wrapped \(missing)"),
                        "cause": .object(["name": .string(NSPOSIXErrorDomain), "message": .string(missing)]),
                    ]),
                ]
            ],
        )
        expectNoDifference(failed.rest, [])
    }

    @Test
    func truncatesCauseChainsAtDepthTwoInSerializedJSON() async throws {
        var session = Session()
        let failed = try await session.failure(16, "deep", ["name": .string("Finder")])
        let reason = try #require(failed.reasons.first)
        expectNoDifference(reason["_tag"], .string("Fail"))
        guard case .object(let depth0)? = reason["error"],
            case .object(let depth1)? = depth0["cause"],
            case .object(let depth2)? = depth1["cause"]
        else {
            Issue.record("Expected depth-2 cause chain in \(reason)")
            return
        }
        expectNoDifference(depth0["name"], .string(String(reflecting: Wrapped.self)))
        expectNoDifference(depth1["name"], .string(String(reflecting: Wrapped.self)))
        expectNoDifference(depth2["name"], .string(String(reflecting: Wrapped.self)))
        expectNoDifference(depth2["cause"], nil)
        expectNoDifference(failed.rest, [])
    }

    @Test
    func encodesAnUndecodableRequestAsAFailCauseNamingItsMethodMalformed() async throws {
        var session = Session()
        let failed = try await session.failure(3, "missing", [:])
        let error: [String: JSONValue] =
            failed.reasons.first.flatMap { (reason: [String: JSONValue]) -> [String: JSONValue]? in if case .object(let fields)? = reason["error"] { fields } else { nil } } ?? [:]
        expectNoDifference(failed.id, .integer(3))
        expectNoDifference(failed.reasons.map { reason in reason["_tag"] }, [.string("Fail")])
        expectNoDifference([error["_tag"], error["subject"], error["reason"]], [.string("RPCError"), .string("missing"), .string("malformed")])
        expectNoDifference(failed.rest, [])
    }

    @Test
    func interruptCancelsTheRunningCallAndAnswersItWithAnInterruptCause() async throws {
        var session = Session()
        try session.call(6, "wait", ["id": .integer(6)])
        let started = await session.event()
        try session.control("@effect/rpc/Interrupt", 6)
        let cancelled = await session.event()
        let replies = try await session.closed()
        expectNoDifference([started, cancelled], ["started 6", "cancelled 6"])
        expectNoDifference(replies.map { reply in cause(of: reply).id }, [.integer(6)])
        expectNoDifference(replies.map { reply in cause(of: reply).reasons }, [[["_tag": .string("Interrupt"), "fiberId": .null]]])
    }

    @Test
    func sendsEachStreamChunkOnlyAfterTheAckOfThePreviousOne() async throws {
        var session = Session()
        try session.call(4, "count", ["to": .integer(3)])
        var replies = [try await session.reply()]
        try session.control("@effect/rpc/Ack", 40)
        try session.call(5, "add", ["left": .integer(3), "right": .integer(1)])
        replies.append(try await session.reply())
        for _ in 1...3 {
            try session.control("@effect/rpc/Ack", 4)
            replies.append(try await session.reply())
        }
        replies += try await session.closed()
        expectNoDifference(replies, [chunk(4, 1), answer(5, .integer(2)), chunk(4, 2), chunk(4, 3), answer(4, .null)])
    }

    @Test
    func dropsACallReusingTheIdOfARunningOne() async throws {
        var session = Session()
        try session.call(7, "wait", ["id": .integer(7)])
        try session.call(7, "wait", ["id": .integer(70)])
        try session.call(8, "add", ["left": .integer(15), "right": .integer(5)])
        let first = try await session.reply()
        try session.control("@effect/rpc/Interrupt", 7)
        let rest = try await session.closed()
        var events: [String] = []
        while let event = await session.event() { events.append(event) }
        expectNoDifference(first, answer(8, .integer(10)))
        expectNoDifference(rest.map { reply in cause(of: reply).id }, [.integer(7)])
        expectNoDifference(events, ["started 7", "cancelled 7"])
    }

    @Test
    func closingTheInputEndsAStreamWithoutItsNextChunkOrCompletion() async throws {
        var session = Session()
        try session.call(9, "count", ["to": .integer(3)])
        let first = try await session.reply()
        let rest = try await session.closed()
        expectNoDifference([first] + rest, [chunk(9, 1)])
    }

    @Test
    func interruptStopsAStreamBeforeItsNextChunkWhateverTheSourceHolds() async throws {
        var session = Session()
        try session.call(10, "buffered", ["to": .integer(3)])
        let first = try await session.reply()
        try session.control("@effect/rpc/Interrupt", 10)
        let rest = try await session.closed()
        var events: [String] = []
        while let event = await session.event() { events.append(event) }
        expectNoDifference([first] + rest, [chunk(10, 1)])
        expectNoDifference(events, ["pulled 1"])
    }

    @Test
    func cancellingTheServerWhileItWaitsOnARunningCallAfterTheInputClosesInterruptsTheCall() async throws {
        var session = Session()
        try session.call(13, "wait", ["id": .integer(13)])
        let started = await session.event()
        session.input.finish()
        session.serving.cancel()
        try await session.serving.value
        var events: [String?] = []
        while let event = await session.event() { events.append(event) }
        expectNoDifference([started] + events, ["started 13", "cancelled 13"])
    }

    @Test(arguments: [true, false])
    func endsWithTheWriterFailureWhetherOrNotTheInputCloses(closing: Bool) async throws {
        let (lines, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        for id in [11, 12] {
            let call = JSONValue.object(["jsonrpc": .string("2.0"), "id": .integer(Int64(id)), "method": .string("add"), "params": .object(["left": .integer(2), "right": .integer(1)])])
            input.yield(try JSONLines.encode(call, using: JSONEncoder()))
        }
        if closing { input.finish() }
        let ended = try await #require(throws: DomainError<RPCReason>.self) {
            try await RPCServer.serve(reading: lines, writing: { _ in throw POSIXError(.EPIPE) }, onDrop: { failure in Issue.record(failure) }, { (_: Request) in RPCServer.Response.value(nil) })
        }
        expectNoDifference(((ended.reason[case: \.transport] as (any Error)?) as? POSIXError)?.code, .EPIPE)
    }
}
