internal import AsyncAlgorithms
internal import CasePathsCore
internal import CustomDump
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import System
internal import TestSupport
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONValue {
    var fields: [String: JSONValue]? {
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

private struct WideRequest: Decodable, Sendable {
    let wide: Int128
    let absent: UInt128?
}

struct Session: Sendable {
    enum Request: Decodable, Sendable {
        case subtract(left: Int, right: Int)
        case overflow(limit: Int)
        case unreadable
        case refuse(code: Int)
        case limited(Limited)
        case count(to: Int)
        case waitInStream(id: Int)
        case wait(id: Int)
    }

    struct Limited: Decodable, Sendable { init(from decoder: any Decoder) throws { throw Errno.outOfRange } }

    enum Event: Equatable, Sendable {
        case started(Int)
        case cancelled(Int)
    }

    let transport: LineTransport
    let events: AsyncStream<Event>
    let serving: Task<Void, any Error>
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init(dialect: Dialect, configuration: Server.Configuration, clock: any Clock<Duration>, onDrop: @escaping @Sendable (JSONRPCError) -> Void) {
        let transport = LineTransport()
        let (events, event) = AsyncStream<Event>.makeStream()
        (self.transport, self.events) = (transport, events)
        serving = Task {
            defer {
                transport.finishWriting()
                event.finish()
            }
            try await Server(
                on: .messages(transport.lines, write: transport.write), dialect: dialect, configuration: configuration, clock: clock, onDrop: onDrop,
                { (request: Request) async throws -> Server.Response in
                    switch request {
                    case .subtract(let left, let right): return .value(left - right)
                    case .overflow(let limit): throw JSONRPCError.overflow(limit: limit)
                    case .unreadable, .limited: throw Errno.noSuchFileOrDirectory
                    case .refuse(let code): throw JSONRPCError.refused(.init(code: .init(rawValue: code), message: "refused"))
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
                }
            ).run()
        }
    }

    static func run(
        dialect: Dialect = .effect, configuration: Server.Configuration = .init(), clock: any Clock<Duration> = SuspendingClock(), dropping expected: [JSONRPCError]? = [],
        _ exercise: (Self) async throws -> Void
    ) async throws {
        let (drops, drop) = AsyncStream<JSONRPCError>.makeStream()
        let session = Self(dialect: dialect, configuration: configuration, clock: clock) { failure in drop.yield(failure) }
        let test = await Result { try await exercise(session) }
        session.transport.input.finish()
        session.serving.cancel()
        let stopped = await session.serving.result
        drop.finish()
        let dropped = await Array(drops.map(\.reason))
        expected.map { expected in expectNoDifference(dropped, expected.map(\.reason)) }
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

func answer(_ id: Int, _ result: JSONValue) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "result": result]) }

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
            try await Server(on: .messages(transport.lines, write: transport.write), onDrop: { Issue.record($0) }) { (request: WideRequest) in
                .value([request.wide.description, request.absent?.description])
            }.run()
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
        try await Session.run(dropping: [.unexpected(.call)]) { session in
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

    @Test func servesACallReusingAnIdWhileItsAnswerIsStillBeingWritten() async throws {
        let call = { @Sendable (left: Int) in Data(#"{"jsonrpc":"2.0","id":1,"method":"subtract","params":{"left":\#(left),"right":0}}"#.utf8) }
        let ((input, incoming), (answers, answered), (performed, perform)) = (AsyncStream<Data>.makeStream(), AsyncStream<JSONValue>.makeStream(), AsyncStream<Int>.makeStream())
        incoming.yield(call(10))
        let server = Server(
            on: .messages(input) { message in
                let reply = try JSONDecoder().decode(JSONValue.self, from: message)
                answered.yield(reply)
                switch reply {
                case answer(1, .integer(10)):
                    incoming.yield(call(20))
                    incoming.finish()
                    _ = await performed.first { left in left == 20 }
                default: ()
                }
            }, configuration: .init(maxConcurrentCalls: 1)
        ) { (request: Session.Request) in
            switch request {
            case .subtract(let left, let right):
                perform.yield(left)
                return .value(left - right)
            default: return .value(nil)
            }
        }
        try await server.run()
        answered.finish()
        let received = await Array(answers)
        expectNoDifference(received, [answer(1, .integer(10)), answer(1, .integer(20))])
    }

    // --- [FAILURES]

    @Test func answersAThrownErrorAsTheFailCauseItsClientDecodes() async throws {
        try await Session.run { session in
            try session.call(2, "overflow", ["limit": .integer(7)])
            let line = try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(try await session.reply())
            expectNoDifference(
                String(decoding: line, as: UTF8.self),
                #"{"error":{"_tag":"Cause","code":0,"data":[{"_tag":"Fail","error":{"_tag":"JSONRPCError","message":"overflow 7","reason":"overflow","values":["7"]}}],"message":"overflow 7"},"id":2,"jsonrpc":"2.0"}"#
            )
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

    // --- [ADMISSION]

    @Test func refusesACallPastTheConcurrentLimitAndServesTheNextOnceOneEnds() async throws {
        try await Session.run(configuration: .init(maxConcurrentCalls: 1)) { session in
            try session.call(1, "wait", ["id": .integer(1)])
            _ = await session.event()
            try session.call(2, "subtract", ["left": .integer(3), "right": .integer(1)])
            let refused = cause(of: try await session.reply())
            try session.control("@effect/rpc/Interrupt", 1)
            let interrupted = cause(of: try await session.reply())
            try session.call(3, "subtract", ["left": .integer(3), "right": .integer(1)])
            let served = try await session.reply()
            expectNoDifference([refused.id, interrupted.id], [.integer(2), .integer(1)])
            expectNoDifference(refused.reasons.first?["error"]?.fields?["reason"], .string("atCapacity"))
            expectNoDifference(served, answer(3, .integer(2)))
        }
    }

    @Test func performsANotificationWithoutAnsweringIt() async throws {
        try await Session.run { session in
            try session.send(.object(["jsonrpc": .string("2.0"), "method": .string("wait"), "params": .object(["id": .integer(5)])]))
            let started = await session.event()
            session.serving.cancel()
            let rest = try await session.closed()
            expectNoDifference(started, .started(5))
            expectNoDifference(rest, [])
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

    @Test func anInputThatEndedLeavesARunningCallItsGraceAlone() async throws {
        let grace = Duration.seconds(10)
        try await Session.run(configuration: .init(inputEndGrace: grace), clock: HeldClock.passing([grace]), dropping: [.timedOut(grace)]) { session in
            try session.call(14, "wait", ["id": .integer(14)])
            let started = await session.event()
            session.transport.input.finish()
            try await session.serving.value
            let events = await Array(session.events.map(Optional.some))
            expectNoDifference([started] + events, [.started(14), .cancelled(14)])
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
        expectNoDifference(ended[case: \.system], .brokenPipe)
    }
}
