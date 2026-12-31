internal import AsyncAlgorithms
internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let single = HIDConnection.Selection(capacity: 1, reportIDs: [HIDReportID.allReports])
private let sourceTime = SuspendingClock().systemEpoch + .milliseconds(30)
private let hardware: (numerator: UInt32, denominator: UInt32) = (125, 3)

private let conversions: [(start: HIDConnection.Event.Timestamp, end: HIDConnection.Event.Timestamp, ratio: (numerator: UInt32, denominator: UInt32)?, elapsed: Duration?)] = [
    (.ioKit(1_000_000), .ioKit(1_240_000), hardware, .milliseconds(10)), (.ioKit(1_000_000), .ioKit(1_240_000), (1, 1), .microseconds(240)), (.ioKit(1_000_000), .ioKit(1_240_000), nil, nil),
    (.ioKit(1_000_000), .ioKit(1_240_000), (0, 3), nil), (.ioKit(1_000_000), .ioKit(1_240_000), (125, 0), nil), (.ioKit(1_000_000), .ioKit(0), hardware, nil),
    (.ioKit(1_000_000), .coreHID(sourceTime), hardware, nil), (.coreHID(sourceTime), .coreHID(sourceTime + .microseconds(17)), nil, .microseconds(17))
]

private struct Series: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let samples: [(ticks: UInt64, ratio: (numerator: UInt32, denominator: UInt32)?)]
    let intervals: [(from: Int, to: Int, elapsed: Duration?)]
}

private let series: [Series] = [
    Series(testDescription: "40 ms between receipts of a 10 ms interval", samples: [(1_000_000, hardware), (1_240_000, hardware)], intervals: [(0, 1, .milliseconds(10)), (1, 0, nil)]),
    Series(testDescription: "an interval ending at the last tick", samples: [(.max - 240_000, hardware), (.max, hardware)], intervals: [(0, 1, .milliseconds(10))]),
    Series(
        testDescription: "a reversal dates the pair revealing it and starts over", samples: [(1_240_000, hardware), (1_000_000, hardware), (1_120_000, hardware)],
        intervals: [(0, 1, .milliseconds(-10)), (1, 2, .milliseconds(5)), (0, 2, nil)]),
    Series(testDescription: "a missing tick breaks the outer pair too", samples: [(1_000_000, hardware), (0, hardware), (1_240_000, hardware)], intervals: [(0, 1, nil), (1, 2, nil), (0, 2, nil)]),
    Series(
        testDescription: "an unknown ratio starts over", samples: [(1_000_000, hardware), (1_120_000, nil), (1_240_000, hardware), (1_360_000, hardware)],
        intervals: [(0, 1, nil), (1, 2, nil), (0, 2, nil), (2, 3, .milliseconds(5))]),
    Series(
        testDescription: "a changed ratio starts over", samples: [(1_000_000, hardware), (1_120_000, (125, 1)), (1_240_000, hardware), (1_360_000, hardware)],
        intervals: [(0, 1, nil), (1, 2, nil), (0, 2, nil), (2, 3, .milliseconds(5))])
]

private func overflow(_ connection: HIDConnection) { ["02 01 04", "02", "02 01 04"].forEach { packet in connection.deliver(packet) } }

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct EventTests {

    // --- [DELIVERY]

    @Test func anOmittedNotificationIDKeepsTheWireIDTheSourceTimeAndTheReceiptInstant() async throws {
        let fixture = DeviceFixture()
        let arrival = fixture.clock.now
        try await fixture.open(object: nil, observing: single) { connection in
            let receipt = connection.beginReceipt()
            fixture.clock.advance(by: .milliseconds(17))
            connection.receive(bytes: wire("02 01 04 @8"), id: nil, timestamp: .coreHID(sourceTime), receipt: receipt)
            let event = try #require(try await connection.events().first { _ in true })
            #expect(event.connectionID == connection.id)
            #expect(event.receivedAt == arrival)
            #expect(event.receivedID == nil)
            switch event.input {
            case .report(let report, let stamp, _):
                #expect(report.id?.rawValue == 2)
                #expect(stamp == .coreHID(sourceTime))
            default: Issue.record("Expected a report, received \(event.input)")
            }
        }
    }

    @Test func aGroupedElementOccurrenceKeepsEachNativeInstant() async throws {
        let keys = [HIDUsage.keyboardOrKeypad(.keyboardA), .keyboardOrKeypad(.keyboardB)].map { usage in HIDConnection.Element(type: .input, usage: usage, reportSize: 1) }
        try await DeviceFixture().open(object: nil, elements: keys, observing: .init(capacity: 1, elements: keys.map(\.id))) { connection in
            connection.receive(values: [
                .init(id: keys[1].id, bytes: Data([1]), timestamp: .coreHID(sourceTime)), .init(id: keys[0].id, bytes: Data([0]), timestamp: .coreHID(sourceTime + .milliseconds(7)))
            ])
            let event = try await connection.events().first { _ in true }
            let values = if case .elements(let values)? = event?.input { values } else { [HIDConnection.Value]() }
            expectNoDifference(values.map(\.id), [keys[1].id, keys[0].id])
            expectNoDifference(values.map(\.timestamp), [.coreHID(sourceTime), .coreHID(sourceTime + .milliseconds(7))])
        }
    }

    // --- [ENDING]

    @Test func aDroppedPacketEndsCaptureAheadOfTheBufferedPress() async throws {
        try await DeviceFixture().open(observing: single) { connection in
            overflow(connection)
            var reader = try connection.events().makeAsyncIterator()
            var refusal: (any Error)?
            do { _ = try await reader.next() } catch { refusal = error }
            #expect(refusal as? DeviceError == .inputLost)
            let ended = try await reader.next()
            #expect(ended == nil)
        }
    }

    @Test func aLossBehindAHeldWakeBelongsToTheBodyAndTheEscapedPullSeesTheEnd() async throws {
        let (executor, escaped) = (ManualExecutor(), Deferred<Task<Bool, any Error>, Never>())
        defer { executor.release() }
        await #expect(throws: DeviceError.inputLost) {
            try await DeviceFixture().open(observing: single) { connection in
                let events = try connection.events()
                escaped.resolve(Task(executorPreference: executor) { try await !events.contains { _ in true } })
                executor.runUntilIdle()
                overflow(connection)
            }
        }
        executor.release()
        let ended = try await escaped.value().value
        #expect(ended)
    }

    @Test func releasingTheIteratorEndsCaptureWhileItsSequenceSurvives() async throws {
        try await DeviceFixture().open(observing: single) { connection in
            let events = try connection.events()
            connection.deliver("02 01 04")
            let first = try await events.first { _ in true }
            #expect(first?.ordinal == 1)
            overflow(connection)
            #expect(!connection.acceptsInput)
            extendLifetime(events)
        }
    }

    @Test func cancellingASuspendedPullReportsOneCancellation() async throws {
        let executor = ManualExecutor()
        defer { executor.release() }
        try await DeviceFixture().open(observing: single) { connection in
            let events = try connection.events()
            let pull = Task(executorPreference: executor) {
                var reader = events.makeAsyncIterator()
                await #expect(throws: DeviceError.cancelled) { try await reader.next() }
                return try await reader.next() == nil
            }
            executor.runUntilIdle()
            pull.cancel()
            executor.release()
            let ended = try await pull.value
            #expect(ended)
        }
    }

    @Test func aRivalIteratorIsRefusedOnceAndLeavesTheFirstReading() async throws {
        try await DeviceFixture().open(observing: single) { connection in
            let events = try connection.events()
            var (first, rival) = (events.makeAsyncIterator(), events.makeAsyncIterator())
            var refusal: (any Error)?
            do { _ = try await rival.next() } catch { refusal = error }
            #expect(refusal as? DeviceError == .busy)
            let ended = try await rival.next()
            #expect(ended == nil)
            connection.deliver("02 01 04")
            let event = try await first.next()
            #expect(event?.ordinal == 1)
        }
    }

    @Test func captureEndsAtTheFirstAccessChangeEvenWhenSharedAccessReturns() async throws {
        let key = HIDConnection.Element(type: .input, usage: .keyboardOrKeypad(.keyboardA), reportSize: 8)
        try await DeviceFixture().open(object: nil, elements: [key], observing: .init(capacity: 2, reportIDs: [HIDReportID.allReports], elements: [key.id])) { connection in
            var reader = try connection.events().makeAsyncIterator()
            connection.seized()
            let unused = HIDConnection.Transport.updating { _ in
                Issue.record("A retired element reached the returned client")
                return .missing
            }
            connection.unseized(descriptor: connection.descriptor, elements: [key], transport: unused)
            connection.deliver("02 01 04")
            _ = await connection.update([.read([key.id], pollDevice: false)], until: deadline)
            let change = try #require(connection.lastAccessChange)
            #expect(change.ordinal == 1)
            var refusal: (any Error)?
            do { _ = try await reader.next() } catch { refusal = error }
            #expect(refusal as? DeviceError == .accessChanged(change))
            let ended = try await reader.next()
            #expect(ended == nil)
        }
    }

    // --- [TIMING]

    @Test(arguments: series) fileprivate func intervalsFollowTheSourceClockOfOneUninterruptedSeries(series: Series) async throws {
        let (id, count) = (HIDReportID(rawValue: 4), series.samples.count)
        let conversation = Conversation(with: device(0x1234, 0x5678, input: [4: 2], feature: [4: 2]), Array(repeating: "get 04 > 04 5A", count: count))
        try await conversation.open(observing: allReports) { connection in
            try await series.samples.async.forEach { sample in
                connection.receive(bytes: wire("04 01"), id: id, timestamp: .ioKit(sample.ticks), timebase: sample.ratio)
                _ = try await connection.report(.feature, id: id, until: deadline)
                conversation.fixture.clock.advance(by: .milliseconds(40))
            }
            let events = try await Array(connection.events().prefix(count))
            expectNoDifference(series.intervals.map { interval in events[interval.from].duration(to: events[interval.to]) }, series.intervals.map(\.elapsed))
        }
    }

    @Test func intervalsNeverSpanTwoReportsOrTwoOpenings() async throws {
        let fixture = DeviceFixture()
        let histories: [[(packet: String, ticks: UInt64)]] = [[("04 01", 1_000_000), ("02 01 04", 1_240_000)], [("04 01", 1_240_000)]]
        let events = try await Array(
            histories.async.map { history in
                try await fixture.open(observing: allReports) { connection in
                    history.forEach { packet, ticks in connection.deliver(packet, ticks: ticks) }
                    return try await Array(connection.events().prefix(history.count))
                }
            })
        expectNoDifference([events[0][0].duration(to: events[0][1]), events[0][0].duration(to: events[1][0])], [nil, nil])
    }

    @Test(arguments: conversions) func onlyNonzeroTicksOfOneClockWithAKnownRatioConvert(
        start: HIDConnection.Event.Timestamp, end: HIDConnection.Event.Timestamp, ratio: (numerator: UInt32, denominator: UInt32)?, elapsed: Duration?
    ) { #expect(start.duration(to: end, timebase: ratio) == elapsed) }
}
