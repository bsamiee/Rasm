internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
import Search
internal import System
internal import TestSupport
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

private enum Request: Decodable, Sendable {
    case subtract(left: Int, right: Int)
    case find(name: String)
    case wrapped(name: String)
    case deep(name: String)
    case unreadable
    case count(to: Int)
    case waitInStream(id: Int)
    case wait(id: Int)
}

private struct WideRequest: Decodable, Sendable {
    let wide: Int128
    let absent: UInt128?
}

private struct Session: Sendable {
    enum Event: Equatable, Sendable {
        case started(Int)
        case cancelled(Int)
    }

    let input: AsyncThrowingStream<Data, any Error>.Continuation
    let output: AsyncStream<JSONValue>
    let events: AsyncStream<Event>
    let serving: Task<Void, any Error>

    private init() {
        let transport = LineTransport(of: JSONValue.self)
        let (events, event) = AsyncStream<Event>.makeStream()
        (input, output, self.events) = (transport.input, transport.messages, events)
        serving = Task {
            defer {
                transport.finishWriting()
                event.finish()
            }
            try await Server.serve(
                reading: transport.lines, writing: { line in try transport.write(line) }, onDrop: { failure in Issue.record(failure) },
                { (request: Request) async throws -> Server.Response in
                    switch request {
                    case .subtract(let left, let right): return .value(left - right)
                    case .find(let name): throw SearchError(subject: "application", query: name, candidates: ["Finder"])
                    case .wrapped(let name): throw Wrapped(cause: Wrapped(cause: SearchError(subject: "application", query: name, candidates: ["Finder"])))
                    case .deep: throw Wrapped(cause: Wrapped(cause: Wrapped(cause: Wrapped(cause: JSONRPCError(.atCapacity)))))
                    case .unreadable: throw Wrapped(cause: Errno.noSuchFileOrDirectory)
                    case .count(let limit): return .stream([any Encodable & Sendable](Array(1...limit)).async)
                    case .waitInStream(let id):
                        let held = AsyncStream<Int>(unfolding: {
                            event.yield(.started(id))
                            _ = await Result(catching: Task.waitForCancellation)
                            event.yield(.cancelled(id))
                            return nil
                        })
                        return .stream(chain([id].async, held))
                    case .wait(let id):
                        event.yield(.started(id))
                        defer { event.yield(.cancelled(id)) }
                        try await Task.waitForCancellation()
                        throw CancellationError()
                    }
                })
        }
    }

    static func run(_ exercise: (Self) async throws -> Void) async throws {
        let session = Self()
        let test = await Result { try await exercise(session) }
        session.input.finish()
        session.serving.cancel()
        let stopped = await session.serving.result
        try test.get()
        try stopped.get()
    }

    func send(_ message: JSONValue) throws { input.yield(try JSONLines.encode(message, using: JSONEncoder())) }

    func call(_ id: Int, _ method: String, _ params: [String: JSONValue]) throws {
        try send(.object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "method": .string(method), "params": .object(params)]))
    }

    func control(_ method: String, _ id: Int) throws { try send(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(["requestId": .integer(Int128(id))])])) }

    func reply() async throws -> JSONValue {
        var replies = output.makeAsyncIterator()
        switch await replies.next(isolation: nil) {
        case let reply?: return reply
        case nil: throw CancellationError()
        }
    }

    func event() async -> Event? {
        var iterator = events.makeAsyncIterator()
        return await iterator.next(isolation: nil)
    }

    func failure(_ id: Int, _ method: String, _ params: [String: JSONValue]) async throws -> (id: JSONValue?, reasons: [[String: JSONValue]], rest: [JSONValue]) {
        try call(id, method, params)
        let failed = cause(of: try await reply())
        return (failed.id, failed.reasons, try await closed())
    }

    func closed() async throws -> [JSONValue] {
        input.finish()
        try await serving.value
        return await Array(output)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

private struct Wrapped: CustomNSError, LocalizedError {
    let cause: any Error

    var errorDescription: String? { "wrapped \(cause.localizedDescription)" }

    var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: cause] }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func answer(_ id: Int, _ result: JSONValue) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "result": result]) }

private func chunk(_ id: Int, _ value: Int128) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "chunk": .bool(true), "result": .array([.integer(value)])]) }

extension JSONValue {
    fileprivate var fields: [String: JSONValue]? {
        switch self {
        case .object(let fields): fields
        default: nil
        }
    }
}

private func cause(of reply: JSONValue) -> (id: JSONValue?, reasons: [[String: JSONValue]]) {
    let fields = reply.fields
    let cause = fields?["error"]?.fields
    switch (cause?["_tag"], cause?["data"]) {
    case (.string("Cause"), .array(let reasons)): return (fields?["id"], reasons.map { reason in reason.fields ?? [:] })
    default: return (nil, [])
    }
}

@Suite(.timeLimit(.minutes(1))) struct ServerTests {
    @Test func answersARequestWithItsResultUnderItsId() async throws {
        try await Session.run { session in
            try session.call(31, "subtract", ["left": .integer(9), "right": .integer(4)])
            let replies = [try await session.reply()] + (try await session.closed())
            expectNoDifference(replies, [answer(31, .integer(5))])
        }
    }

    @Test func decodesScalarMethodParametersBeyond64BitsAndLeavesOtherKeysAbsent() async throws {
        let transport = LineTransport(of: JSONValue.self)
        async let server: Void = {
            defer { transport.finishWriting() }
            try await Server.serve(
                reading: transport.lines, writing: { line in try transport.write(line) }, onDrop: { Issue.record($0) },
                { (request: WideRequest) in .value([request.wide.description, request.absent?.description]) })
        }()
        defer { transport.input.finish() }
        transport.input.yield(Data(#"{"jsonrpc":"2.0","id":1,"method":"wide","params":18446744073709551617}"#.utf8))
        var replies = transport.messages.makeAsyncIterator()
        let reply = try #require(await replies.next(isolation: nil))
        transport.input.finish()
        try await server
        expectNoDifference(reply, answer(1, .array([.string("18446744073709551617"), .null])))
    }

    @Test(arguments: [("find", ""), ("wrapped", "wrapped wrapped ")]) func encodesAThrownSearchErrorUnderAnyWrapperAsAFailCauseHoldingItsFieldsAndTheThrownMessage(
        method: String, wrappers: String
    ) async throws {
        try await Session.run { session in
            let failed = try await session.failure(2, method, ["name": .string("Xcode")])
            let message = wrappers + SearchError(subject: "application", query: "Xcode", candidates: ["Finder"]).localizedDescription
            expectNoDifference(failed.id, .integer(2))
            expectNoDifference(
                failed.reasons,
                [
                    [
                        "_tag": .string("Fail"),
                        "error": .object([
                            "_tag": .string("SearchError"), "reason": .object(["_tag": .string("Missing")]), "message": .string(message), "subject": .string("application"), "query": .string("Xcode"),
                            "candidates": .array([.string("Finder")])
                        ])
                    ]
                ])
            expectNoDifference(failed.rest, [])
        }
    }

    @Test(arguments: [nil, JSONValue.null]) func decodesZeroArgumentCallsWithAbsentOrNullParams(params: JSONValue?) async throws {
        try await Session.run { session in
            var fields: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .integer(15), "method": .string("unreadable")]
            fields["params"] = params
            try session.send(.object(fields))
            let failed = cause(of: try await session.reply())
            expectNoDifference(failed.id, .integer(15))
            expectNoDifference(failed.reasons.map { reason in reason["_tag"] }, [.string("Fail")])
            _ = try await session.closed()
        }
    }

    @Test func encodesAForeignErrorAsItsDomainAndMessageWithEachUnderlyingErrorAsItsCause() async throws {
        try await Session.run { session in
            let failed = try await session.failure(14, "unreadable", [:])
            let missing = Errno.noSuchFileOrDirectory.localizedDescription
            expectNoDifference(
                failed.reasons,
                [
                    [
                        "_tag": .string("Fail"),
                        "error": .object([
                            "name": .string(String(reflecting: Wrapped.self)), "message": .string("wrapped \(missing)"),
                            "cause": .object(["name": .string(NSPOSIXErrorDomain), "message": .string(missing)])
                        ])
                    ]
                ])
            expectNoDifference(failed.rest, [])
        }
    }

    @Test func truncatesCauseChainsAtDepthTwoInSerializedJSON() async throws {
        try await Session.run { session in
            let failed = try await session.failure(16, "deep", ["name": .string("Finder")])
            let reason = try #require(failed.reasons.first)
            expectNoDifference(reason["_tag"], .string("Fail"))
            let depth0 = try #require(reason["error"]?.fields, "Expected depth-2 cause chain in \(reason)")
            let depth1 = try #require(depth0["cause"]?.fields, "Expected depth-2 cause chain in \(reason)")
            let depth2 = try #require(depth1["cause"]?.fields, "Expected depth-2 cause chain in \(reason)")
            expectNoDifference(depth0["name"], .string(String(reflecting: Wrapped.self)))
            expectNoDifference(depth1["name"], .string(String(reflecting: Wrapped.self)))
            expectNoDifference(depth2["name"], .string(String(reflecting: Wrapped.self)))
            expectNoDifference(depth2["cause"], nil)
            expectNoDifference(failed.rest, [])
        }
    }

    @Test func encodesAnUndecodableRequestAsAFailCauseNamingItsMethodMalformed() async throws {
        try await Session.run { session in
            let failed = try await session.failure(3, "missing", [:])
            let error = failed.reasons.first?["error"]?.fields ?? [:]
            expectNoDifference(failed.id, .integer(3))
            expectNoDifference(failed.reasons.map { reason in reason["_tag"] }, [.string("Fail")])
            let method: JSONValue? =
                switch error["values"] {
                case .array(let values): values.first
                default: nil
                }
            expectNoDifference([error["_tag"], error["reason"], method], [.string("JSONRPCError"), .string("malformed"), .string("missing")])
            expectNoDifference(failed.rest, [])
        }
    }

    @Test func interruptCancelsTheRunningCallAndAnswersItWithAnInterruptCause() async throws {
        try await Session.run { session in
            try session.call(6, "wait", ["id": .integer(6)])
            let started = await session.event()
            try session.control("@effect/rpc/Interrupt", 6)
            let cancelled = await session.event()
            let replies = try await session.closed()
            expectNoDifference([started, cancelled], [.started(6), .cancelled(6)])
            expectNoDifference(replies.map { reply in cause(of: reply).id }, [.integer(6)])
            expectNoDifference(replies.map { reply in cause(of: reply).reasons }, [[["_tag": .string("Interrupt"), "fiberId": .null]]])
        }
    }

    @Test func sendsEachStreamChunkOnlyAfterTheAckOfThePreviousOne() async throws {
        try await Session.run { session in
            try session.call(4, "count", ["to": .integer(3)])
            let first = try await session.reply()
            try session.control("@effect/rpc/Ack", 40)
            try session.call(5, "subtract", ["left": .integer(3), "right": .integer(1)])
            let concurrent = try await session.reply()
            let acknowledged = try await Array(
                (1...3).async.map { _ in
                    try session.control("@effect/rpc/Ack", 4)
                    return try await session.reply()
                })
            let closed = try await session.closed()
            expectNoDifference([first, concurrent] + acknowledged + closed, [chunk(4, 1), answer(5, .integer(2)), chunk(4, 2), chunk(4, 3), answer(4, .null)])
        }
    }

    @Test func dropsACallReusingTheIdOfARunningOne() async throws {
        try await Session.run { session in
            try session.call(7, "wait", ["id": .integer(7)])
            try session.call(7, "wait", ["id": .integer(70)])
            try session.call(8, "subtract", ["left": .integer(15), "right": .integer(5)])
            let first = try await session.reply()
            try session.control("@effect/rpc/Interrupt", 7)
            let rest = try await session.closed()
            let events = await Array(session.events)
            expectNoDifference(first, answer(8, .integer(10)))
            expectNoDifference(rest.map { reply in cause(of: reply).id }, [.integer(7)])
            expectNoDifference(events, [.started(7), .cancelled(7)])
        }
    }

    @Test func closingTheInputEndsAStreamWithoutItsNextChunkOrCompletion() async throws {
        try await Session.run { session in
            try session.call(9, "count", ["to": .integer(3)])
            let first = try await session.reply()
            let rest = try await session.closed()
            expectNoDifference([first] + rest, [chunk(9, 1)])
        }
    }

    @Test func interruptCancelsAStreamWhileItsNextChunkIsPending() async throws {
        try await Session.run { session in
            try session.call(10, "waitInStream", ["id": .integer(71)])
            let first = try await session.reply()
            try session.control("@effect/rpc/Ack", 10)
            let started = await session.event()
            try session.control("@effect/rpc/Interrupt", 10)
            let cancelled = await session.event()
            let rest = try await session.closed()
            expectNoDifference([started, cancelled], [.started(71), .cancelled(71)])
            expectNoDifference([first] + rest, [chunk(10, 71)])
        }
    }

    @Test func cancellingTheServerWhileItWaitsOnARunningCallAfterTheInputClosesInterruptsTheCall() async throws {
        try await Session.run { session in
            try session.call(13, "wait", ["id": .integer(13)])
            let started = await session.event()
            session.input.finish()
            session.serving.cancel()
            try await session.serving.value
            let events = await Array(session.events.map(Optional.some))
            expectNoDifference([started] + events, [.started(13), .cancelled(13)])
        }
    }

    enum InputEnd: Sendable {
        case closed
        case open
    }

    @Test(arguments: [InputEnd.closed, .open]) func endsWithTheWriterFailureWhetherOrNotTheInputCloses(closing: InputEnd) async throws {
        let (lines, input) = AsyncThrowingStream<Data, any Error>.makeStream()
        try [11, 12].forEach { id in
            let call = JSONValue.object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "method": .string("subtract"), "params": .object(["left": .integer(2), "right": .integer(1)])])
            input.yield(try JSONLines.encode(call, using: JSONEncoder()))
        }
        switch closing {
        case .closed: input.finish()
        case .open: break
        }
        let ended = try await #require(throws: JSONRPCError.self) {
            try await Server.serve(reading: lines, writing: { _ in throw POSIXError(.EPIPE) }, onDrop: { failure in Issue.record(failure) }, { (_: Request) in Server.Response.value(nil) })
        }
        expectNoDifference(((ended.reason[case: \.transport] as (any Error)?) as? POSIXError)?.code, .EPIPE)
    }
}
