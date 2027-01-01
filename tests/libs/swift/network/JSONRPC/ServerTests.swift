internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Encoding
internal import Foundation
internal import System
internal import TestSupport
internal import Testing

@testable internal import JSONRPC

// --- [FIXTURES] ------------------------------------------------------------------------

private let invalidRequest = JSONValue.object(["jsonrpc": .string("2.0"), "id": .null, "error": .object(["code": .integer(-32_600), "message": .string("Invalid Request")])])

struct Session: Sendable {
    enum Request: Decodable, Sendable {
        case subtract(left: Int, right: Int)
        case overflow(limit: Int)
        case fortyTwo
        case unreadable
        case corrupted(Corrupted)
        case refuse(code: Int)
        case limited(Limited)
        case count(to: Int)
        case waitInStream(id: Int)
        case wait(id: Int)
    }

    struct Limited: Decodable, Sendable { init(from _: any Decoder) throws { throw Errno.outOfRange } }
    struct Corrupted: Decodable, Sendable { init(from decoder: any Decoder) throws { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "corrupted")) } }

    enum Event: Equatable, Sendable {
        case started(Int)
        case cancelled(Int)
    }

    struct Ending: Equatable, Sendable {
        var replies: [JSONValue] = []
        var events: [Event] = []
    }

    let transport: LineTransport
    let events: AsyncStream<Event>
    let serving: Task<Void, any Error>

    private init(dialect: Dialect, configuration: Server.Configuration, clock: any Clock<Duration>, onDrop: @escaping @Sendable (JSONRPCError) -> Void) {
        let transport = LineTransport()
        let (events, event) = AsyncStream<Event>.makeStream()
        (self.transport, self.events) = (transport, events)
        serving = Task {
            defer {
                transport.output.finish()
                event.finish()
            }
            try await Server(
                on: transport.transport(), dialect: dialect, configuration: configuration, clock: clock, onDrop: onDrop,
                { (request: Request) async throws -> Server.Response in
                    switch request {
                    case .subtract(let left, let right): return .value(left - right)
                    case .overflow(let limit): throw JSONRPCError.overflow(limit: limit)
                    case .fortyTwo: return .value(42)
                    case .unreadable, .limited, .corrupted: throw Errno.noSuchFileOrDirectory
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
        dialect: Dialect = .effect, configuration: Server.Configuration = .init(), clock: any Clock<Duration> = HeldClock.stopped, dropping expected: [JSONRPCError]? = [],
        _ exercise: (Self) async throws -> Void
    ) async throws {
        let drops = Recorded<JSONRPCError>()
        let session = Self(dialect: dialect, configuration: configuration, clock: clock) { failure in drops.append(failure) }
        let test = await Result { try await exercise(session) }
        session.transport.input.finish()
        session.serving.cancel()
        let stopped = await session.serving.result
        switch expected {
        case let expected?: expectNoDifference(drops.elements.map(\.reason), expected.map(\.reason))
        case nil: break
        }
        try test.get()
        try stopped.get()
    }

    func call(_ id: Int, _ method: String, _ params: [String: JSONValue]) throws { try transport.send(["id": .integer(Int128(id)), "method": .string(method), "params": .object(params)]) }

    func signal(_ method: String, _ id: Int) throws { try transport.send(control(method, .integer(Int128(id)))) }

    func acknowledge(_ id: Int, count: Int) async throws -> [JSONValue] {
        try await Array(
            (0..<count).async.map { _ in
                try signal("Ack", id)
                return try await transport.reply()
            })
    }

    func event() async -> Event? { await events.first { _ in true } }

    func closed() async throws -> [JSONValue] {
        transport.input.finish()
        try await serving.value
        return try await Array(transport.decoded(JSONValue.self))
    }

    func ended(after replies: [JSONValue] = []) async throws -> Ending { Ending(replies: replies + (try await closed()), events: await Array(events)) }
}

private struct WideRequest: Decodable, Sendable {
    let wide: Int128
    let absent: UInt128?
}

private struct ObservedParams: Decodable, Sendable {
    let member: Int?
    let field: String?
    let marker: String?

    init(from decoder: any Decoder) throws {
        let path = try decoder.container(keyedBy: StringCodingKey.self).codingPath
        (member, field) = (path.first?.intValue, path.last?.stringValue)
        marker = CodingUserInfoKey(rawValue: "marker").flatMap { key in decoder.userInfo[key] as? String }
    }
}

private struct ObservedRequest: Decodable, Sendable {
    struct Required: Decodable { let count: Int }

    let inspect: ObservedParams?
    let require: Required?
}

private enum StreamRequest: Decodable, Sendable { case s }

private struct SumRequest: Decodable, Sendable {
    private enum CodingKeys: CodingKey { case sum }

    let sum: Int

    init(from decoder: any Decoder) throws { sum = try decoder.container(keyedBy: CodingKeys.self).decode(OneOrMany<Int>.self, forKey: .sum).elements.reduce(0, +) }
}

private func cause(of reply: JSONValue) -> (id: JSONValue?, reasons: [JSONValue]) {
    let cause = reply["error"]
    return switch (cause?["_tag"], cause?["data"]) {
    case (.string("Cause"), .array(let reasons)): (reply["id"], reasons)
    default: (nil, [])
    }
}

private func chunk(_ id: Int, _ value: Int128) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "chunk": .bool(true), "result": .array([.integer(value)])]) }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ServerTests {

    // --- [REQUESTS]

    @Test func answersARequestWithItsResultUnderItsID() async throws {
        try await Session.run { session in
            try session.call(31, "subtract", ["left": .integer(9), "right": .integer(4)])
            let replies = try await session.closed()
            expectNoDifference(replies, [answer(31, .integer(5))])
        }
    }

    @Test(arguments: ["", #","params":null"#, #","params":{}"#]) func aCallWithoutArgumentsReachesItsHandler(params: String) async throws {
        try await Session.run { session in
            session.transport.push(#"{"jsonrpc":"2.0","id":15,"method":"fortyTwo"\#(params)}"#)
            let replies = try await session.closed()
            expectNoDifference(replies, [answer(15, .integer(42))])
        }
    }

    @Test func aThrownErrorIsTheFailCauseItsClientDecodes() async throws {
        try await Session.run { session in
            try session.call(2, "overflow", ["limit": .integer(7)])
            let overflow = try await session.transport.reply()
            expectNoDifference(
                try canonical(overflow),
                #"{"error":{"_tag":"Cause","code":0,"data":[{"_tag":"Fail","error":{"_tag":"JSONRPCError","message":"overflow 7","reason":"overflow","values":["7"]}}],"message":"overflow 7"},"id":2,"jsonrpc":"2.0"}"#
            )
            try session.call(15, "unreadable", [:])
            let foreign = cause(of: try await session.transport.reply())
            expectNoDifference([foreign.id, foreign.reasons.first?["_tag"], foreign.reasons.first?["error"]?["name"]], [.integer(15), .string("Fail"), .string("Errno")])
        }
    }

    @Test func anUnknownMethodIsNamedInAFailCause() async throws {
        try await Session.run { session in
            try session.call(3, "missing", [:])
            let reply = cause(of: try await session.transport.reply())
            let error = try #require(reply.reasons.first?["error"])
            expectNoDifference([reply.id, error["_tag"], error["reason"], error["values"]?[case: \.array]?.first], [.integer(3), .string("JSONRPCError"), .string("malformed"), .string("missing")])
        }
    }

    @Test func readsAScalarPast64BitsAndLeavesTheOtherFieldsAbsent() async throws {
        let replies = try await LineTransport.serving { (request: WideRequest) in
            .value([request.wide.description, request.absent?.description])
        } _: { wire in
            wire.push(#"{"jsonrpc":"2.0","id":1,"method":"wide","params":18446744073709551617}"#)
        }.get()
        expectNoDifference(replies, [answer(1, .array([.string("18446744073709551617"), .null]))])
    }

    @Test func absentArgumentsKeepTheirPlaceInTheBatchAndTheDecodersUserInfo() throws {
        let decoder = JSONDecoder()
        decoder.userInfo[try #require(CodingUserInfoKey(rawValue: "marker"))] = "kept"
        let batch = Data(#"[{"jsonrpc":"2.0","id":1,"method":"inspect"},{"jsonrpc":"2.0","id":2,"method":"inspect","params":null},{"jsonrpc":"2.0","id":3,"method":"require"}]"#.utf8)
        let places = try decoder.read(batch) { decoder in
            try Envelope.members(from: decoder, dialect: .effect).members.map { member -> (index: Int?, field: String?, marker: String?, missing: String?) in
                let (envelope, method) =
                    switch member {
                    case .call(let envelope, let method): (envelope, method)
                    default: throw Refusal()
                    }
                do {
                    let request = try envelope.request(ObservedRequest.self, method: method)
                    let params = try #require(request.inspect)
                    return (params.member, params.field, params.marker, nil)
                } catch DecodingError.keyNotFound(let key, let context) { return (context.codingPath.first?.intValue, context.codingPath.last?.stringValue, nil, key.stringValue) }
            }
        }
        expectNoDifference(places.map(\.index), [0, 1, 2])
        expectNoDifference(places.map(\.field), Array(repeating: "params", count: places.count))
        expectNoDifference(places.map(\.marker), ["kept", "kept", nil])
        expectNoDifference(places.map(\.missing), [nil, nil, "count"])
    }

    // --- [IDENTITY]

    @Test func dropsACallReusingTheIDOfARunningOne() async throws {
        try await Session.run(dropping: [.unexpected(.call)]) { session in
            try session.call(7, "wait", ["id": .integer(7)])
            _ = await session.event()
            try session.call(7, "wait", ["id": .integer(70)])
            try session.call(8, "subtract", ["left": .integer(15), "right": .integer(5)])
            let served = try await session.transport.reply()
            try session.signal("Interrupt", 7)
            let ended = try await session.ended()
            #expect((served, ended.replies.map { reply in cause(of: reply).id }, ended.events) == (answer(8, .integer(10)), [.integer(7)], [.cancelled(7)]))
        }
    }

    @Test func servesACallReusingAnIDWhileItsAnswerIsStillBeingWritten() async throws {
        let stall = Stall()
        let (performed, perform) = AsyncStream<Int>.makeStream()
        let replies = try await LineTransport.serving(configuration: .init(maxConcurrentCalls: 1), stalling: stall) { (request: SumRequest) in
            perform.yield(request.sum)
            return .value(request.sum)
        } _: { wire in
            wire.push(#"{"jsonrpc":"2.0","id":1,"method":"sum","params":10}"#)
            try await stall.taken.value()
            wire.push(#"{"jsonrpc":"2.0","id":1,"method":"sum","params":20}"#)
            _ = await performed.first { sum in sum == 20 }
        }.get()
        expectNoDifference(replies, [answer(1, .integer(10)), answer(1, .integer(20))])
    }

    // --- [BATCHES]

    @Test func aBatchIsAnsweredOnceInCompletionOrderWithItsInvalidMember() async throws {
        let (entered, finish) = (Deferred<Void, Never>(), Deferred<Void, Never>())
        let replies = try await LineTransport.serving(dialect: .standard) { (request: SumRequest) in
            switch request.sum {
            case 1:
                entered.resolve()
                try await finish.value()
            case 2:
                try await entered.value()
                finish.resolve()
            default: ()
            }
            return .value(request.sum)
        } _: { wire in
            wire.push(#"[{"jsonrpc":"2.0","method":"sum","params":[99]},{},{"jsonrpc":"2.0","id":1,"method":"sum","params":[1]},{"jsonrpc":"2.0","id":2,"method":"sum","params":[2]}]"#)
        }.get()
        expectNoDifference(replies, [.array([invalidRequest, answer(2, .integer(2)), answer(1, .integer(1))])])
    }

    @Test(arguments: [("[]", [invalidRequest]), (#"[{"jsonrpc":"2.0","method":"sum","params":[99]}]"#, [])]) private func aBatchWithoutCallsIsOneErrorOrSilence(
        batch: String, expected: [JSONValue]
    ) async throws {
        let replies = try await LineTransport.serving(dialect: .standard) { (request: SumRequest) in
            .value(request.sum)
        } _: { wire in
            wire.push(batch)
        }.get()
        expectNoDifference(replies, expected)
    }

    @Test func aStreamInterruptedInABatchLeavesTheAnswersBesideIt() async throws {
        try await Session.run { session in
            session.transport.push(#"[{"jsonrpc":"2.0","id":1,"method":"count","params":{"to":2}},{"jsonrpc":"2.0","id":2,"method":"subtract","params":{"left":5,"right":2}}]"#)
            let opening = try await session.transport.reply()
            try session.signal("Interrupt", 1)
            let answers = try await session.transport.reply()
            expectNoDifference([opening, answers], [chunk(1, 1), .array([answer(2, .integer(3))])])
        }
    }

    // --- [DISCARDS]

    @Test func aDiscardedCallIsAnsweredBeforeItsWorkEndsAndHoldsItsIDUntilThen() async throws {
        try await Session.run(dropping: [.unexpected(.call)]) { session in
            session.transport.push(#"[{"jsonrpc":"2.0","id":7,"method":"wait","params":{"id":7},"discard":true},{"jsonrpc":"2.0","id":8,"method":"subtract","params":{"left":5,"right":2}}]"#)
            let answers = try await session.transport.reply()
            let started = await session.event()
            try session.call(7, "subtract", ["left": .integer(1), "right": .integer(1)])
            try session.signal("Interrupt", 7)
            let cancelled = await session.event()
            let ended = try await session.ended()
            #expect((answers, [started, cancelled], ended) == (.array([answer(7, .null), answer(8, .integer(3))]), [.started(7), .cancelled(7)], .init()))
        }
    }

    @Test(arguments: [(#"{"limit":7}"#, [JSONValue.null, nil], [JSONRPCError.overflow(limit: 7)]), ("{}", [nil, .string("malformed")], [])] as [(String, [JSONValue?], [JSONRPCError])])
    func aDiscardedCallAnswersForItsArgumentsAndDropsItsLaterFailure(params: String, reply: [JSONValue?], drops: [JSONRPCError]) async throws {
        try await Session.run(dropping: drops) { session in
            session.transport.push(#"{"jsonrpc":"2.0","id":8,"method":"overflow","params":\#(params),"discard":true}"#)
            let replies = try await session.closed()
            let answers: [[JSONValue?]] = replies.map { answered in [answered["result"], cause(of: answered).reasons.first?["error"]?["reason"]] }
            expectNoDifference(answers, [reply])
        }
    }

    // --- [STREAMS]

    @Test func sendsEachChunkOnlyAfterTheAckOfTheOneBefore() async throws {
        try await Session.run { session in
            try session.call(4, "count", ["to": .integer(3)])
            let opening = try await session.transport.reply()
            try session.signal("Ack", 40)
            try session.call(5, "subtract", ["left": .integer(3), "right": .integer(1)])
            let served = try await session.transport.reply()
            let rest = try await session.acknowledge(4, count: 3)
            expectNoDifference([opening, served] + rest, [chunk(4, 1), answer(5, .integer(2)), chunk(4, 2), chunk(4, 3), answer(4, .null)])
        }
    }

    @Test func interruptCancelsAStreamWhoseNextChunkIsPending() async throws {
        try await Session.run { session in
            try session.call(10, "waitInStream", ["id": .integer(71)])
            let first = try await session.transport.reply()
            try session.signal("Ack", 10)
            _ = await session.event()
            try session.signal("Interrupt", 10)
            let ended = try await session.ended(after: [first])
            expectNoDifference(ended, .init(replies: [chunk(10, 71)], events: [.cancelled(71)]))
        }
    }

    @Test func closingTheInputEndsAStreamWithoutItsNextChunk() async throws {
        try await Session.run { session in
            try session.call(9, "count", ["to": .integer(3)])
            let ended = try await session.ended(after: [session.transport.reply()])
            expectNoDifference(ended, .init(replies: [chunk(9, 1)]))
        }
    }

    @Test func aStreamOpenedAfterTheInputEndedSendsNothing() async throws {
        let (grace, ended) = (Server.Configuration().inputEndGrace, Deferred<Void, Never>())
        let clock = HeldClock { duration in
            _ = duration == grace ? ended.resolve() : false
            try await Task.waitForCancellation()
        }
        let replies = try await LineTransport.serving(clock: clock) { (_: StreamRequest) in
            try await ended.value()
            return .stream([1].async)
        } _: { wire in
            wire.push(#"{"jsonrpc":"2.0","id":1,"method":"s"}"#)
        }.get()
        expectNoDifference(replies, [])
    }

    @Test func anAckReachesItsStreamBehindAStalledWriteAndAnExcessCall() async throws {
        let (stall, second) = (Stall(), Deferred<Void, Never>())
        let replies = try await LineTransport.serving(configuration: .init(maxConcurrentCalls: 1), stalling: stall) { (_: StreamRequest) in
            .stream(
                (1...2).async.map { @Sendable value in
                    _ = value == 2 ? second.resolve() : false
                    return value
                })
        } _: { wire in
            wire.push(#"{"jsonrpc":"2.0","id":1,"method":"s"}"#)
            try await stall.taken.value()
            [#"{"jsonrpc":"2.0","id":2,"method":"s"}"#, #"{"jsonrpc":"2.0","method":"@effect/rpc/Ping"}"#, #"{"jsonrpc":"2.0","method":"@effect/rpc/Ack","params":{"requestId":1}}"#].forEach(wire.push)
            try await second.value()
        }.get()
        expectNoDifference(replies.first, chunk(1, 1))
        #expect(replies.contains(.object(["jsonrpc": .string("2.0"), "method": .string("@effect/rpc/Pong")])))
    }

    @Test(arguments: [0, -1]) func aFiniteStreamFitsItsAnswerToTheByte(slack: Int) async throws {
        let limit = #"{"jsonrpc":"2.0","id":1,"result":[1,2,3]}"#.utf8.count + slack
        let batches: [[any Encodable & Sendable]] = [[1, 2], [], [3], []]
        let ended = try await confirmation(expectedCount: slack == 0 ? batches.count : batches.count - 1) { pulled in
            try await LineTransport.serving(dialect: .standard, configuration: .init(maxMessageBytes: limit)) { (_: StreamRequest) in
                .stream(
                    batches: batches.async.map { @Sendable batch in
                        pulled()
                        return batch
                    })
            } _: { wire in
                wire.push(#"{"jsonrpc":"2.0","id":1,"method":"s"}"#)
            }
        }
        switch slack {
        case 0: expectNoDifference(try ended.get(), [answer(1, .array([.integer(1), .integer(2), .integer(3)]))])
        default: expectNoDifference(ended.failure?[case: \.overflow], limit)
        }
    }

    // --- [LIMITS]

    @Test func refusesACallPastTheConcurrentLimitAndServesTheNextOnceOneEnds() async throws {
        try await Session.run(configuration: .init(maxConcurrentCalls: 1)) { session in
            try session.call(1, "wait", ["id": .integer(1)])
            _ = await session.event()
            try session.call(2, "subtract", ["left": .integer(3), "right": .integer(1)])
            let refused = cause(of: try await session.transport.reply())
            try session.signal("Interrupt", 1)
            let interrupted = cause(of: try await session.transport.reply())
            try session.call(3, "subtract", ["left": .integer(3), "right": .integer(1)])
            let served = try await session.transport.reply()
            #expect((refused.id, refused.reasons.first?["error"]?["reason"]) == (.integer(2), .string("atCapacity")))
            #expect((interrupted.id, interrupted.reasons, served) == (.integer(1), [.object(["_tag": .string("Interrupt"), "fiberId": .null])], answer(3, .integer(2))))
        }
    }

    @Test func aRepeatedRefusalCostsNothingAndTheNextOnePastTheAllowanceEndsThePeer() async throws {
        let refusal = #"{"jsonrpc":"2.0","id":9,"error":{"code":-32603,"message":"at capacity","data":{"_tag":"JSONRPCError","message":"at capacity","reason":"atCapacity","values":[]}}}"#
        let (started, drops) = (Deferred<Void, Never>(), AsyncStream<JSONRPCError>.makeStream())
        let ended = try await LineTransport.serving(
            dialect: .standard, configuration: .init(inputEndGrace: .zero, maxMessageBytes: 2 * (refusal.utf8.count + 2), maxConcurrentCalls: 1), dropping: drops.continuation
        ) { (_: SumRequest) in
            started.resolve()
            try await Task.waitForCancellation()
        } _: { wire in
            wire.push(#"[{"jsonrpc":"2.0","id":1,"method":"sum","params":[1]},{"jsonrpc":"2.0","id":9,"method":"sum","params":[1]}]"#)
            try await started.value()
            wire.push(#"{"jsonrpc":"2.0","id":9,"method":"sum","params":[1]}"#)
            let dropped = await drops.stream.first { _ in true }
            expectNoDifference(dropped?.reason, JSONRPCError.unexpected(.call).reason)
            wire.push(#"[{"jsonrpc":"2.0","id":2,"method":"sum","params":[1]},{"jsonrpc":"2.0","id":3,"method":"sum","params":[1]}]"#)
        }
        #expect(ended.failure?.is(\.atCapacity) == true)
    }

    @Test func aCombinedReplyPastTheLimitEndsThePeerWithNothingWritten() async {
        let batch = #"[{"jsonrpc":"2.0","id":1,"method":"s"},{"jsonrpc":"2.0","id":2,"method":"s"}]"#
        func overflow(limit: Int, messages: [String], calls: Int) async {
            let (reads, writes) = (Recorded<String>(), Recorded<Data>())
            let input = messages.async.map { @Sendable message in
                reads.append(message)
                return Data(message.utf8)
            }
            let failure = await confirmation(expectedCount: calls) { handled in
                await #expect(throws: JSONRPCError.self) {
                    try await Server(on: .messages(input, write: writes.append), dialect: .standard, configuration: .init(maxMessageBytes: limit)) { (_: StreamRequest) in
                        handled()
                        return .value("1234567890")
                    }.run()
                }
            }
            expectNoDifference(failure?[case: \.overflow], limit)
            expectNoDifference(reads.elements, [batch])
            #expect(writes.elements.isEmpty)
        }
        await overflow(limit: batch.utf8.count - 1, messages: [batch, #"{"jsonrpc":"2.0","id":3,"method":"s"}"#], calls: 0)
        await overflow(limit: batch.utf8.count, messages: [batch], calls: 2)
    }

    // --- [ENDINGS]

    @Test func aPeerThatEndedItsCallsStillAcknowledgesTheStreamsItOpened() async throws {
        try await Session.run { session in
            try session.call(4, "count", ["to": .integer(2)])
            let opening = try await session.transport.reply()
            try session.transport.send(["method": .string("@effect/rpc/Eof")])
            try session.call(5, "subtract", ["left": .integer(3), "right": .integer(1)])
            let rest = try await session.acknowledge(4, count: 2)
            try await session.serving.value
            expectNoDifference([opening] + rest, [chunk(4, 1), chunk(4, 2), answer(4, .null)])
        }
    }

    @Test func cancellingTheServerEndsANotificationItNeverAnswers() async throws {
        try await Session.run { session in
            try session.transport.send(["method": .string("wait"), "params": .object(["id": .integer(5)])])
            _ = await session.event()
            session.transport.input.finish()
            session.serving.cancel()
            let ended = try await session.ended()
            expectNoDifference(ended, .init(events: [.cancelled(5)]))
        }
    }

    @Test func anInputThatEndedLeavesARunningCallItsGraceAlone() async throws {
        let grace = Duration.seconds(10)
        try await Session.run(configuration: .init(inputEndGrace: grace), clock: HeldClock.passing([grace]), dropping: [.timedOut(grace)]) { session in
            try session.call(14, "wait", ["id": .integer(14)])
            _ = await session.event()
            let ended = try await session.ended()
            expectNoDifference(ended.events, [.cancelled(14)])
        }
    }

    @Test(arguments: [true, false]) func aBrokenPipeCancelsAnActiveCallWhetherOrNotInputCloses(closes: Bool) async throws {
        let ended = try await #require(throws: JSONRPCError.self) {
            try await Session.run { session in
                try session.call(11, "wait", ["id": .integer(11)])
                let started = await session.event()
                session.transport.output.finish()
                try session.call(12, "subtract", ["left": .integer(2), "right": .integer(1)])
                (closes ? session.transport.input : nil)?.finish()
                let events = await Array(session.events)
                expectNoDifference([started] + events, [.started(11), .cancelled(11)])
            }
        }
        expectNoDifference(ended[case: \.system], .brokenPipe)
    }
}
