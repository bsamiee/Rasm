internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreHID
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let command = report("10 02 40 03 @7", .output)
private let reply = report("10 02 A5 @7")
private let success = HIDReport.Reply.answer(id: command.id, length: 7, offset: 1, bytes: wire("00 02 A0").dropFirst(), mask: wire("00 FF F0").dropFirst())
private let refusal = HIDReport.Reply.refusal(id: command.id, length: 7, offset: 2, bytes: wire("B0"), mask: wire("F0"))
private let zeroID = reportIDs(0...1).lowerBound

private let refusedRequests: [(request: HIDReport, error: DeviceError)] = [
    (HIDReport(type: .output, id: zeroID, payload: wire("02 40 03 @6")), .unsupportedReport), (report("12 02 40 03 @7", .output), .unsupportedReport),
    (report("10 02 40 03 @7", .input), .unsupportedReport), (report("10 02 40", .output), .malformed(wire("10 02 40"), offset: 3))
]

private let refusedPatterns: [(offset: Int, bytes: String, mask: String)] = [
    (1, "", ""), (1, "02", "00"), (1, "02 A0", "FF"), (0, "11", "FF"), (-1, "02", "FF"), (6, "02 01", "FF FF"), (.max, "01", "FF")
]

private let refusedMessages: [(route: HIDPP.Centurion.Route, packet: String, error: DeviceError)] = [
    (.addressed(2), "50 02 02 00 0F 28 @64", .malformed(wire("50 02 02 00 0F 28 @64"), offset: 2)), (.addressed(2), "50 02 3E 00 0F 28 @64", .malformed(wire("50 02 3E 00 0F 28 @64"), offset: 2)),
    (.addressed(3), "50 02 03 00 0F 28 @64", .unsupportedRoute), (.addressed(2), "51 03 01 34 34 33 D0 01 @21", .unsupportedRoute),
    (.direct, "51 03 01 34 34 33 D0 01 @21", .malformed(wire("51 03 01 34 34 33 D0 01 @21"), offset: 1))
]

private let lateCompletions: [(receipt: Int, submission: Int, acknowledgment: Result<HIDReport, DeviceError>)] = [
    (99, 100, .success(reply)), (99, 101, .success(reply)), (100, 100, .failure(.deadline)), (101, 101, .failure(.deadline))
]

private let terminalReplies: [(packet: String, error: DeviceError)] = [
    ("11 FF FF 00 05 07", .refused(report("11 FF FF 00 05 07 @20"))), ("11 FF 00 05 0E 00 01", .unexpectedReply(report("11 FF 00 05 0E 00 01 @20")))
]

private func unit(_ serial: String? = nil) -> HIDConnection.Descriptor { device(0x1234, 0x5678, input: [0x10: 7, 0x11: 20], output: [0x10: 7, 0x11: 20], feature: [0x11: 20], serial: serial) }

private func transaction<Value>(_ operation: () async throws -> Value) async throws -> (write: HIDConnection.Write, cause: DeviceError) {
    let error = try await #require(throws: DeviceError.self) { try await operation() }
    let (write, cause) = try #require(error[case: \.transaction])
    return (write, cause)
}

private func exchange(receivedAfter receipt: Int, submittedAfter submission: Int) async throws -> HIDConnection.Event {
    let fixture = DeviceFixture()
    let setter = Exchange("10 02 40 03").then { connection in
        fixture.clock.advance(by: .milliseconds(receipt))
        connection.deliver("10 02 A5")
        fixture.clock.advance(by: .milliseconds(submission - receipt))
    }
    return try await Conversation(with: unit(), [setter], on: fixture).open { connection in try await connection.exchange(command, matching: [success], until: fixture.clock.now + .milliseconds(100)) }
}

private func expire(_ serial: String, on fixture: DeviceFixture) async throws {
    let lost = Exchange("10 02 40 03").then { _ in fixture.clock.advance(by: .milliseconds(100)) }
    let expired = try await transaction {
        try await Conversation(with: unit(serial), [lost], on: fixture).open { connection in
            try await connection.exchange(command, matching: [success, refusal], until: fixture.clock.now + .milliseconds(100))
        }
    }
    #expect(expired.cause == .deadline)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct TransactionTests {

    // --- [FRAMING]

    @Test func aPayloadMayBeginWithItsOwnReportIDOrAGenuineZero() throws {
        let (id, payload) = (HIDReportID(rawValue: 0x11), wire("AA 11 02").dropFirst())
        let numbered = HIDReport(type: .output, id: id, payload: payload)
        #expect(numbered.wireBytes == wire("11 11 02"))
        #expect(HIDReport(type: .output, id: nil, payload: payload).wireBytes == wire("11 02"))
        #expect(HIDReport(type: .feature, id: nil, payload: wire("00 02")).wireBytes == wire("00 02"))
        let parsed = try HIDReport(type: .output, id: id, wireBytes: wire("BB 11 11 02").dropFirst())
        #expect(parsed == numbered)
        #expect(parsed.payload == payload)
        #expect(throws: DeviceError.malformed(wire("10 11 02"), offset: 0)) { try HIDReport(type: .output, id: id, wireBytes: wire("10 11 02")) }
        #expect(throws: DeviceError.malformed(wire("00 02"), offset: 0)) { try HIDReport(type: .input, id: zeroID, wireBytes: wire("00 02")) }
    }

    @Test(arguments: refusedRequests) func aRequestOutsideTheDescriptorIsNeverSubmitted(request: HIDReport, error: DeviceError) async throws {
        try await Conversation(with: unit()).open { connection in await #expect(throws: error) { try await connection.send(request, until: deadline) } }
    }

    @Test(arguments: [7, 19]) func aSuccessfulGETStillNeedsEveryDeclaredByte(count: Int) async throws {
        try await Conversation(with: unit(), ["get 11 > 11 11 02 @\(count) !"]).open { connection in
            await #expect(throws: DeviceError.malformed(wire("11 11 02 @\(count)"), offset: count)) { try await connection.report(.feature, id: HIDReportID(rawValue: 0x11), until: deadline) }
        }
    }

    @Test(arguments: [(HIDPP.Centurion.Route.direct, "51 03 00 0F 28 @64", UInt8?.none), (.addressed(2), "50 02 03 00 0F 28 @64", 2)]) func centurionCountsItsFlagsAndLeavesItsAddressOut(
        route: HIDPP.Centurion.Route, packet: String, address: UInt8?
    ) throws {
        let message = try HIDPP.Centurion(report(packet), route: route)
        #expect(message.address == address)
        #expect(message.flags == 0)
        #expect(message.feature == 0x0F)
        #expect(message.function == 0x28)
        #expect(message.payload == wire("0F 28"))
    }

    @Test(arguments: refusedMessages) func aCenturionLengthOrAddressThatCannotFitIsRefused(route: HIDPP.Centurion.Route, packet: String, error: DeviceError) {
        #expect(throws: error) { try HIDPP.Centurion(report(packet), route: route) }
    }

    // --- [PATTERNS]

    @Test(arguments: refusedPatterns) func aMalformedReplyPatternIsRefusedBeforeSubmission(offset: Int, bytes: String, mask: String) async throws {
        let pattern = HIDReport.Reply.answer(id: command.id, length: 7, offset: offset, bytes: wire(bytes), mask: wire(mask))
        try await Conversation(with: unit()).open { connection in await #expect(throws: DeviceError.unsupportedReport) { try await connection.exchange(command, matching: [pattern], until: deadline) }
        }
    }

    @Test(arguments: [(UInt8(0x12), 7), (0x10, 6), (0x11, 7)]) func anUndeclaredReplyCannotRideBesideAValidAnswer(id: UInt8, length: Int) async throws {
        let invalid = HIDReport.Reply.refusal(id: HIDReportID(rawValue: id), length: length, offset: 2, bytes: wire("B0"), mask: wire("F0"))
        try await Conversation(with: unit()).open { connection in
            await #expect(throws: DeviceError.unsupportedReport) { try await connection.exchange(command, matching: [success, invalid], until: deadline) }
        }
    }

    @Test func onlyACollectionCanMatchReportsOutsideItsObservation() async throws {
        let selection = HIDConnection.Selection(capacity: 1, reportIDs: [reportIDs(0x11...0x11)])
        try await Conversation(with: unit()).open(observing: selection, object: nil) { connection in
            await #expect(throws: DeviceError.unsupportedRoute) { try await connection.exchange(command, matching: [success], until: deadline) }
        }
        try await Conversation(with: unit(), ["10 02 40 03 > 10 02 A5"]).open(observing: selection) { connection in
            let event = try await connection.exchange(command, matching: [success], until: deadline)
            #expect(event.packet == reply.wireBytes)
        }
    }

    @Test func anExchangeNeedsAnAnswerDisjointFromItsRefusals() async throws {
        let overlapping = HIDReport.Reply.refusal(id: command.id, length: 7, offset: 2, bytes: wire("05"), mask: wire("0F"))
        try await Conversation(with: unit(), ["10 02 40 03 > 10 02 A5"]).open { connection in
            await #expect(throws: DeviceError.ambiguousReply) { try await connection.exchange(command, matching: [success, overlapping], until: deadline) }
            await #expect(throws: DeviceError.ambiguousReply) { try await connection.exchange(command, matching: [refusal], until: deadline) }
            let event = try await connection.exchange(command, matching: [success, refusal], until: deadline)
            #expect(event.ordinal == 1)
            #expect(event.packet == reply.wireBytes)
        }
    }

    @Test(arguments: terminalReplies) func aKnownTerminalOutsideTheRequestedAnswersEndsTheExchange(packet: String, error: DeviceError) async throws {
        let request = report("11 FF 00 05 22 01 @20", .output)
        let selected = HIDReport.Reply.answer(id: request.id, length: 20, offset: 1, bytes: wire("FF 00 05 0D"), mask: wire("FF FF FF FF"))
        let conversation = Conversation(with: bluetoothMouse, directMouse, ["11 FF 00 05 22 01 > \(packet)", "11 FF 00 05 22 01 > 11 FF 00 05 0D 00 02"])
        try await conversation.mouse { mouse in
            let (write, cause) = try await transaction { try await mouse.connection.exchange(request, to: mouse.target, matching: [selected], until: deadline) }
            #expect(cause == error)
            #expect(write.acknowledgment == .failure(error))
            #expect(try write.submission.get().report == request)
            let event = try await mouse.connection.exchange(request, to: mouse.target, matching: [selected], until: deadline)
            #expect(event.target == mouse.target)
        }
    }

    // --- [HANDOFF]

    @Test func cancellingASendCannotReleaseTheNextOneAheadOfAnIncomingReport() async throws {
        let conversation = Conversation(with: unit(), ["10 02 40 03"])
        try await conversation.open { connection in
            let receipt = connection.beginReceipt()
            @Sendable func waiting() -> Bool { connection.state.withLock { state in state.capture.waiting?.isResolved == false } }
            let first = Task { try await connection.send(command, until: conversation.fixture.clock.now + .seconds(1)) }
            await conversation.fixture.reached(.seconds(1), when: waiting)
            first.cancel()
            await #expect(throws: DeviceError.cancelled) { try await first.value }
            let second = Task { try await connection.send(command, until: conversation.fixture.clock.now + .seconds(2)) }
            await conversation.fixture.reached(.seconds(2), when: waiting)
            #expect(conversation.count == 0)
            connection.deliver("10 02 A5", receipt: receipt)
            let sent = try await second.value
            #expect(sent.report == command)
        }
    }

    @Test(arguments: interruptions) func anInterruptionBeforeFinalAdmissionLeavesTheSameExchangeAvailable(
        error: DeviceError, interrupt: @escaping @Sendable (DeviceFixture, Task<Void, any Error>) async -> Void
    ) async throws {
        let (fixture, admission) = (DeviceFixture(), Hold())
        defer { admission.release.resolve() }
        let conversation = Conversation(with: unit(), ["10 02 40 03 > 10 02 A5"], on: fixture) { _, _ in
            admission.entered.resolve()
            _ = await admission.release.wait()
        }
        try await conversation.open { connection in
            let limit = fixture.clock.now + .milliseconds(40)
            let first = Task { _ = try await connection.exchange(command, matching: [success], until: limit) }
            try await admission.entered.value()
            await interrupt(fixture, first)
            admission.release.resolve()
            await #expect(throws: error) { try await first.value }
            await connection.queue.drain()
            let event = try await connection.exchange(command, matching: [success], until: deadline)
            #expect(event.ordinal == 1)
        }
    }

    @Test func aReplyBesideAFailedSetterIsEvidenceOnlyForAnExchange() async throws {
        let failing = Exchange("10 02 40 03 > 10 02 A5").failing(with: .ioKit(-17))
        try await Conversation(with: unit(), [failing, failing]).open { connection in
            let exchanged = try await transaction { try await connection.exchange(command, matching: [success], until: deadline) }
            let sent = try await transaction { try await connection.send(command, until: deadline) }
            #expect([exchanged.cause, sent.cause] == [.ioKit(-17), .ioKit(-17)])
            #expect(throws: DeviceError.ioKit(-17)) { try exchanged.write.submission.get() }
            #expect(exchanged.write.request == command)
            #expect(exchanged.write.acknowledgment == .success(reply))
            #expect(sent.write.acknowledgment == nil)
        }
    }

    @Test func anExchangeCompletingJustBeforeItsDeadlineSucceeds() async throws {
        let event = try await exchange(receivedAfter: 99, submittedAfter: 99)
        #expect(event.packet == reply.wireBytes)
    }

    @Test(arguments: lateCompletions) func aCompletionAtOrAfterTheDeadlineFailsWithTheTimerStillBlocked(receipt: Int, submission: Int, acknowledgment: Result<HIDReport, DeviceError>) async throws {
        let (write, cause) = try await transaction { try await exchange(receivedAfter: receipt, submittedAfter: submission) }
        #expect(cause == .deadline)
        #expect(throws: DeviceError.unanswered) { try write.submission.get() }
        #expect(write.acknowledgment == acknowledgment)
    }

    @Test func anExpiredQueuedRequestNeverReachesTheClient() async throws {
        let (fixture, native) = (DeviceFixture(), Hold())
        defer { native.release.resolve() }
        try await Conversation(with: unit(), [Exchange("10 02 40 03").then { _ async throws(DeviceError) in try await native.wait() }], on: fixture).open { connection in
            let head = Task { try await connection.send(command, until: deadline) }
            try await native.entered.value()
            let limit = fixture.clock.now + .milliseconds(40)
            await fixture.elapsing(.milliseconds(40)) { await #expect(throws: DeviceError.deadline) { try await connection.send(command, until: limit) } }
            native.release.resolve()
            let sent = try await head.value
            #expect(sent.report == command)
        }
    }

    @Test(arguments: interruptions) func aBlockedSetterHasOneLogicalResultAndHoldsBackOnlyItsOwnDevice(
        error: DeviceError, interrupt: @escaping @Sendable (DeviceFixture, Task<Void, any Error>) async -> Void
    ) async throws {
        let (fixture, native) = (DeviceFixture(), Hold())
        defer { native.release.resolve() }
        let blocked = Exchange("10 02 40 03").then { _ async throws(DeviceError) in try await native.wait() }
        try await Conversation(with: unit("A"), [blocked, "10 02 40 03"], on: fixture).open { connection in
            let limit = fixture.clock.now + .milliseconds(40)
            let waiting = Task { _ = try await connection.exchange(command, matching: [success], until: limit) }
            try await native.entered.value()
            await interrupt(fixture, waiting)
            let (write, cause) = try await transaction { try await waiting.value }
            #expect(cause == error)
            #expect(throws: DeviceError.unanswered) { try write.submission.get() }
            await #expect(throws: DeviceError.busy) { try await connection.send(command, until: deadline) }
            try await Conversation(with: unit("B"), ["10 02 40 03 > 10 02 A5"], on: fixture).open(id: 42) { neighbor in
                let event = try await neighbor.exchange(command, matching: [success], until: deadline)
                #expect(event.packet == reply.wireBytes)
            }
            native.release.resolve()
            await connection.queue.drain()
            let sent = try await connection.send(command, until: deadline)
            #expect(sent.report == command)
        }
    }

    @Test func leavingABlockedWriteReturnsItsAttemptBesideTheOutstandingRelease() async throws {
        let (fixture, native) = (DeviceFixture(), Hold())
        defer { native.release.resolve() }
        let conversation = Conversation(with: unit(), [Exchange("10 02 40 03").then { _ async throws(DeviceError) in try await native.wait() }], on: fixture)
        let limit = fixture.clock.now + .milliseconds(40)
        let opening = Task { try await conversation.open { connection in try await connection.send(command, until: limit) } }
        try await native.entered.value()
        let error = try await fixture.elapsing(.milliseconds(40)) { try await #require(throws: DeviceError.self) { try await opening.value } }
        let errors = try #require(error[case: \.aggregate])
        try #require(errors.count == 2)
        #expect(errors[0][case: \.transaction]?.cause == .deadline)
        let released = try #require(errors[1][case: \.closePending])
        native.release.resolve()
        try await released()
    }

    // --- [LATE_REPLIES]

    @Test func anUnattributedTerminalFreesNeitherProvenUnit() async throws {
        let fixture = DeviceFixture()
        try await expire("A", on: fixture)
        try await expire("B", on: fixture)
        let disjoint = HIDReport.Reply.answer(id: command.id, length: 7, offset: 2, bytes: wire("C0"), mask: wire("F0"))
        try await Conversation(with: unit(), ["10 02 40 03 > 10 02 C1"], on: fixture).open { connection in
            connection.deliver("10 02 A5")
            await #expect(throws: DeviceError.ambiguousReply) { try await connection.exchange(command, matching: [success], until: deadline) }
            let event = try await connection.exchange(command, matching: [disjoint], until: deadline)
            #expect(event.ordinal == 2)
        }
        try await Conversation(with: unit("A"), ["10 02 40 03 > 10 02 A5"], on: fixture).open { connection in
            connection.deliver("10 02 A5")
            let event = try await connection.exchange(command, matching: [success], until: deadline)
            #expect(event.ordinal == 2)
        }
        try await [unit("B"), unit()].async.forEach { origin in
            try await Conversation(with: origin, on: fixture).open { connection in
                await #expect(throws: DeviceError.ambiguousReply) { try await connection.exchange(command, matching: [success], until: deadline) }
            }
        }
    }

    @Test func anOldRefusalBlocksANewAnswerWithItsBytesUntilItArrives() async throws {
        let fixture = DeviceFixture()
        try await expire("A", on: fixture)
        let answer = HIDReport.Reply.answer(id: command.id, length: 7, offset: 1, bytes: wire("02 B5"), mask: wire("FF FF"))
        try await Conversation(with: unit("A"), ["10 02 40 03 > 10 02 B5"], on: fixture).open { connection in
            await #expect(throws: DeviceError.ambiguousReply) { try await connection.exchange(command, matching: [answer], until: deadline) }
            connection.deliver("10 02 B5")
            let event = try await connection.exchange(command, matching: [answer], until: deadline)
            #expect(event.ordinal == 2)
        }
    }

    @Test(arguments: ["10 02 A5", "10 02 B5"]) func anEarlierReceiptCannotAnswerAReplacementExchange(packet: String) async throws {
        let fixture = DeviceFixture()
        try await expire("A", on: fixture)
        try await fixture.open(unit("A"), id: 42) { copying in
            let receipt = copying.beginReceipt()
            try await fixture.open(unit("A"), id: 43) { other in other.deliver(packet) }
            let setter = Exchange("10 02 40 03").then { connection in
                copying.deliver(packet, receipt: receipt)
                connection.deliver("10 02 A6")
            }
            try await Conversation(with: unit("A"), [setter], on: fixture).open { connection in
                let event = try await connection.exchange(command, matching: [success, refusal], until: deadline)
                #expect(event.connectionID == connection.id)
                #expect(event.packet == wire("10 02 A6 @7"))
            }
        }
    }

    @Test func repeatedSubmissionsShareOneRecordThatOneEchoCannotRetire() async throws {
        try await Conversation(with: unit(), ["10 02 40 03", "10 02 40 03"]).open { connection in
            let targets = [try await connection.send(command, until: deadline).target, try await connection.send(command, until: deadline).target]
            #expect(targets == [connection.target, connection.target])
            connection.deliver("10 02 A5")
            await #expect(throws: DeviceError.ambiguousReply) { try await connection.exchange(command, matching: [success], until: deadline) }
            let records = connection.watch.registry.state.withLock { registry in registry.replies.values.flatMap(\.values).count(where: { reservation in reservation.expectation.path == .interrupt }) }
            #expect(records == 1)
        }
    }
}
