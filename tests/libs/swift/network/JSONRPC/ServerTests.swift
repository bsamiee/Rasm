internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import Search
internal import System
internal import TestSupport
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Wrapped: CustomNSError, LocalizedError {
    let cause: any Error

    var errorDescription: String? { "wrapped \(cause.localizedDescription)" }

    var errorUserInfo: [String: Any] { [NSUnderlyingErrorKey: cause] }
}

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

    let transport: LineTransport
    let events: AsyncStream<Event>
    let serving: Task<Void, any Error>
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        let transport = LineTransport()
        let (events, event) = AsyncStream<Event>.makeStream()
        (self.transport, self.events) = (transport, events)
        serving = Task {
            defer {
                transport.finishWriting()
                event.finish()
            }
            try await Server.serve(
                reading: transport.lines, writing: transport.write, onDrop: { failure in Issue.record(failure) },
                { (request: Request) async throws -> Server.Response in
                    switch request {
                    case .subtract(let left, let right): return .value(left - right)
                    case .find(let name): throw SearchError(subject: "application", query: name, candidates: ["Finder"])
                    case .wrapped(let name): throw Wrapped(cause: Wrapped(cause: SearchError(subject: "application", query: name, candidates: ["Finder"])))
                    case .deep: throw Wrapped(cause: Wrapped(cause: Wrapped(cause: Wrapped(cause: JSONRPCError(.atCapacity)))))
                    case .unreadable: throw Wrapped(cause: Errno.noSuchFileOrDirectory)
                    case .count(let limit): return .stream(stride(from: 1, through: limit, by: 1).async)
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
                    }
                })
        }
    }

    static func run(_ exercise: (Self) async throws -> Void) async throws {
        let session = Self()
        let test = await Result { try await exercise(session) }
        session.transport.input.finish()
        session.serving.cancel()
        let stopped = await session.serving.result
        try test.get()
        try stopped.get()
    }

    func send(_ message: JSONValue) throws { transport.input.yield(try encoder.encode(message) + [UInt8(ascii: "\n")]) }

    func call(_ id: Int, _ method: String, _ params: [String: JSONValue]) throws {
        try send(.object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "method": .string(method), "params": .object(params)]))
    }

    func control(_ method: String, _ id: Int) throws { try send(.object(["jsonrpc": .string("2.0"), "method": .string(method), "params": .object(["requestId": .integer(Int128(id))])])) }

    func reply() async throws -> JSONValue {
        let line = try #require(await transport.written.first { _ in true }, "Expected a response from the server")
        return try decoder.decode(JSONValue.self, from: line)
    }

    func reply(afterAcknowledging id: Int) async throws -> JSONValue {
        try control("@effect/rpc/Ack", id)
        return try await reply()
    }

    func event() async -> Event? { await events.first { _ in true } }

    func failure(_ id: Int, _ method: String, _ params: [String: JSONValue]) async throws -> (id: JSONValue?, reasons: [[String: JSONValue]], rest: [JSONValue]) {
        try call(id, method, params)
        let failed = cause(of: try await reply())
        return (failed.id, failed.reasons, try await closed())
    }

    func closed() async throws -> [JSONValue] {
        transport.input.finish()
        try await serving.value
        return try await Array(transport.written.map { try decoder.decode(JSONValue.self, from: $0) })
    }
}

private func answer(_ id: Int, _ result: JSONValue) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "result": result]) }

private func chunk(_ id: Int, _ value: Int128) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "chunk": .bool(true), "result": .array([.integer(value)])]) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ServerTests {
    enum InputEnd: Sendable {
        case closed
        case open
    }

    // --- [REQUESTS]

    @Test func answersARequestWithItsResultUnderItsId() async throws {
        try await Session.run { session in
            try session.call(31, "subtract", ["left": .integer(9), "right": .integer(4)])
            let replies = [try await session.reply()] + (try await session.closed())
            expectNoDifference(replies, [answer(31, .integer(5))])
        }
    }

    @Test func decodesScalarMethodParametersBeyond64BitsAndLeavesOtherKeysAbsent() async throws {
        let transport = LineTransport()
        async let server: Void = {
            defer { transport.finishWriting() }
            try await Server.serve(
                reading: transport.lines, writing: transport.write, onDrop: { Issue.record($0) }, { (request: WideRequest) in .value([request.wide.description, request.absent?.description]) })
        }()
        defer { transport.input.finish() }
        let call = #"{"jsonrpc":"2.0","id":1,"method":"wide","params":18446744073709551617}"#
        transport.input.yield(Data((call + "\n").utf8))
        transport.input.finish()
        try await server
        let decoder = JSONDecoder()
        let replies = try await Array(transport.written.map { try decoder.decode(JSONValue.self, from: $0) })
        expectNoDifference(replies, [answer(1, .array([.string("18446744073709551617"), .null]))])
    }

    @Test(arguments: [nil, JSONValue.null]) func decodesZeroArgumentCallsWithAbsentOrNullParams(params: JSONValue?) async throws {
        try await Session.run { session in
            let fields: [String: JSONValue?] = ["jsonrpc": .string("2.0"), "id": .integer(15), "method": .string("unreadable"), "params": params]
            try session.send(.object(fields.compactMapValues(\.self)))
            let failed = cause(of: try await session.reply())
            expectNoDifference(failed.id, .integer(15))
            expectNoDifference(failed.reasons.map { reason in reason["_tag"] }, [.string("Fail")])
            _ = try await session.closed()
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

    // --- [FAILURES]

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

    // --- [STREAMS]

    @Test func sendsEachStreamChunkOnlyAfterTheAckOfThePreviousOne() async throws {
        try await Session.run { session in
            try session.call(4, "count", ["to": .integer(3)])
            let first = try await session.reply()
            try #require(first == chunk(4, 1))
            try session.control("@effect/rpc/Ack", 40)
            try session.call(5, "subtract", ["left": .integer(3), "right": .integer(1)])
            let subtracted = try await session.reply()
            try #require(subtracted == answer(5, .integer(2)))
            let second = try await session.reply(afterAcknowledging: 4)
            try #require(second == chunk(4, 2))
            let third = try await session.reply(afterAcknowledging: 4)
            try #require(third == chunk(4, 3))
            let done = try await session.reply(afterAcknowledging: 4)
            try #require(done == answer(4, .null))
            let closed = try await session.closed()
            expectNoDifference(closed, [])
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

    // --- [CANCELLATION]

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

    @Test func cancellingTheServerWhileItWaitsOnARunningCallAfterTheInputClosesInterruptsTheCall() async throws {
        try await Session.run { session in
            try session.call(13, "wait", ["id": .integer(13)])
            let started = await session.event()
            session.transport.input.finish()
            session.serving.cancel()
            try await session.serving.value
            let events = await Array(session.events.map(Optional.some))
            expectNoDifference([started] + events, [.started(13), .cancelled(13)])
        }
    }

    @Test(arguments: [InputEnd.closed, .open]) func aBrokenPipeCancelsAnActiveCallWhetherOrNotInputCloses(input: InputEnd) async throws {
        let ended = try await #require(throws: JSONRPCError.self) {
            try await Session.run { session in
                try session.call(11, "wait", ["id": .integer(11)])
                let started = await session.event()
                expectNoDifference(started, .started(11))
                session.transport.finishWriting()
                try session.call(12, "subtract", ["left": .integer(2), "right": .integer(1)])
                switch input {
                case .closed: session.transport.input.finish()
                case .open: ()
                }
                let events = await Array(session.events)
                expectNoDifference(events, [.cancelled(11)])
            }
        }
        expectNoDifference(ended.reason[case: \.system], .brokenPipe)
    }
}
