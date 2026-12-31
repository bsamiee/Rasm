internal import CasePathsCore
internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private let led = HIDConnection.Element(type: .output, usage: .led(.capsLock), reportID: HIDReportID(rawValue: 2), reportSize: 1)
private let stranger = HIDConnection.Element(type: .input, usage: .keyboardOrKeypad(.keyboardA), reportSize: 1)
private let lossy = HIDConnection.Selection(capacity: 1, reportIDs: [HIDReportID.allReports])

private let invalidSelections: [(descriptor: Data, selection: HIDConnection.Selection, error: DeviceError)] = [
    (keyboardDescriptor, .init(capacity: 0, reportIDs: [HIDReportID.allReports]), .unsupportedReport), (keyboardDescriptor, .init(capacity: 1), .unsupportedReport),
    (keyboardDescriptor, .init(capacity: 1, reportIDs: [reportIDs(3...3)]), .unsupportedReport), (keyboardDescriptor, .init(capacity: 1, reportIDs: [reportIDs(0...3)]), .unsupportedReport),
    (keyboardDescriptor, .init(capacity: 1, elements: [led.id]), .unsupportedReport), (keyboardDescriptor, .init(capacity: 1, elements: [stranger.id]), .unsupportedReport),
    (keyboardDescriptor, .init(capacity: 1, unnumbered: true), .unsupportedRoute), (truncatedKeyboard, .init(capacity: 1, reportIDs: [reportIDs(2...2)]), .unsupportedReport)
]

private let invalidations: [(phase: String, invalidate: @Sendable (DeviceFixture, HIDDiscovery) -> Void, error: DeviceError, log: [String])] = [
    ("select", { fixture, _ in fixture.clock.advance(by: .seconds(60)) }, .deadline, ["open", "select", "close"]),
    ("select", { _, devices in devices.watch.remove(deviceID: 41) }, .closed, ["open", "select", "close"]),
    ("select", { fixture, _ in HIDDiscovery.exclude(deviceID: 41, registry: fixture.registry).cancel() }, .excluded, ["open", "select", "close"]),
    ("seize", { fixture, _ in fixture.clock.advance(by: .seconds(60)) }, .deadline, ["open", "select", "close"]),
    ("monitor", { fixture, _ in fixture.clock.advance(by: .seconds(60)) }, .deadline, ["open", "select", "seize", "close"])
]

private let refusedOpens: [(cause: any Error, error: DeviceError)] = [
    (DeviceError.openFailed, .openFailed), (DeviceError.ioKit(-536_850_432), .ioKit(-536_850_432)), (HIDDeviceError.busy, .coreHID(.busy)),
    (HIDDeviceError.exclusiveAccess, .coreHID(.exclusiveAccess)), (HIDDeviceError.notPermitted, .coreHID(.notPermitted)), (HIDDeviceError.unknown(-17), .coreHID(.unknown(-17)))
]

private final class Recorder: Sendable {
    private let phases = Recorded<String>()
    let closed = Deferred<Void, Never>()

    var log: [String] { phases.elements }

    func record(_ phase: String) { phases.append(phase) }

    func client(
        _ descriptor: Data = keyboardDescriptor, elements: [HIDConnection.Element] = [], closing failure: DeviceError? = nil, before: @escaping @Sendable (String) -> Void = { _ in }
    ) -> HIDConnection.Client {
        record("open")
        return HIDConnection.Client(
            descriptor: HIDConnection.Descriptor(bytes: descriptor), elements: elements,
            transport: HIDConnection.Transport(
                send: { [self] report, admit throws(DeviceError) in
                    _ = try admit()
                    record("send \(Array(report.wireBytes))")
                }, report: { _, _, _ throws(DeviceError) in throw .unsupportedReport }, update: { _, _ in .missing }),
            seize: { [self] admit throws(DeviceError) in
                before("seize")
                try admit()
                record("seize")
            },
            monitor: { [self] selection, admit throws(DeviceError) in
                before("monitor")
                try admit()
                record("monitor \(selection.map { selection in selection.reportIDs.map(\.lowerBound.rawValue) } ?? [])")
            },
            close: { [self] () throws(DeviceError) in
                defer { closed.resolve() }
                record("close")
                try (failure.map(Result.failure) ?? .success(())).get()
            })
    }

    func seizing(_ selection: HIDConnection.Selection = allReports, before: @escaping @Sendable (String) -> Void = { _ in }) -> HIDConnection.Access<Void> {
        .seized { [self] _, _ in
            record("select")
            before("select")
            return (selection, ())
        }
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ConnectionTests {

    // --- [MONITORING]

    @Test func aSharedQueryMonitorsWithoutSelectingOrSeizingAndRetiresItsOpening() async throws {
        let (devices, recorder) = (DeviceFixture().discovery(), Recorder())
        let attachment = try devices.attach { _ in recorder.client() }
        let previous = try await devices.open(attachment) { connection in
            await #expect(throws: DeviceError.busy) { try await devices.open(attachment) { nested in nested.id } }
            #expect(throws: DeviceError.unsupportedRoute) { try connection.events() }
            return connection
        }
        await #expect(throws: DeviceError.closed) { try await previous.report(.input, id: HIDReportID(rawValue: 4), until: deadline) }
        let reopened = try await devices.open(attachment) { connection in
            previous.removed()
            try connection.confirm()
            return connection.id
        }
        #expect(reopened != previous.id)
        #expect(devices.revision == 1)
        expectNoDifference(recorder.log, ["open", "monitor []", "close", "open", "monitor []", "close"])
    }

    @Test func seizureFollowsOneSelectionOfTheOpenedClientAndPrecedesItsMonitorAndWrites() async throws {
        let (devices, recorder) = (DeviceFixture().discovery(), Recorder())
        let key = HIDConnection.Element(type: .input, usage: .keyboardOrKeypad(.keyboardA), reportID: HIDReportID(rawValue: 2), reportSize: 1)
        let attachment = try devices.attach { _ in recorder.client(elements: [key]) }
        let access = HIDConnection.Access<Int>.seized { descriptor, elements in
            recorder.record("select \(elements.map(\.id) == [key.id])")
            return (.init(capacity: 3, reportIDs: [HIDReportID.allReports], elements: elements.map(\.id)), descriptor.wireLength(.input, id: key.reportID) ?? 0)
        }
        try await devices.withConnection(to: attachment, access: access, until: deadline) { connection, length async throws(DeviceError) in
            recorder.record("body \(length)")
            _ = try await connection.send(HIDReport(type: .output, id: key.reportID, payload: Data([2])), until: deadline)
        }
        expectNoDifference(recorder.log, ["open", "select true", "seize", "monitor [2, 4]", "body 8", "send [2, 2]", "close"])
    }

    @Test func monitoringBuffersOnlySelectedReportsBeforeTheirSingleReaderPulls() async throws {
        let (devices, recorder) = (DeviceFixture().discovery(), Recorder())
        let attachment = try devices.attach { connection in recorder.client { _ in ["04 08", "02 01 04"].forEach { packet in connection.deliver(packet) } } }
        try await devices.open(attachment, observing: .init(capacity: 1, reportIDs: [reportIDs(2...3), reportIDs(2...2)])) { connection in
            let events = try connection.events()
            #expect(throws: DeviceError.busy) { try connection.events() }
            let event = try await events.first { _ in true }
            #expect(event?.ordinal == 2)
            #expect(event?.packet == wire("02 01 04 @8"))
        }
        expectNoDifference(recorder.log, ["open", "monitor [2]", "close"])
    }

    // --- [ADMISSION]

    @Test func everyExclusionBlocksCaptureAndAnInterruptedOpeningNeverResumes() async throws {
        let (fixture, recorder) = (DeviceFixture(), Recorder())
        let devices = fixture.discovery()
        let attachment = try devices.attach { _ in recorder.client() }
        let (first, second) = (HIDDiscovery.exclude(deviceID: 41, registry: fixture.registry), HIDDiscovery.exclude(deviceID: 41, registry: fixture.registry))
        [first, first].forEach { exclusion in exclusion.cancel() }
        await #expect(throws: DeviceError.excluded) { try await devices.open(attachment, observing: allReports) { connection in connection.id } }
        expectNoDifference(recorder.log, [])
        second.cancel()
        try await devices.open(attachment, observing: allReports) { connection in
            let events = try connection.events()
            HIDDiscovery.exclude(deviceID: 41, registry: fixture.registry).cancel()
            await #expect(throws: DeviceError.excluded) { try await events.first { _ in true } }
            #expect(!connection.acceptsInput)
        }
        #expect(try await devices.open(attachment, observing: allReports) { connection in connection.acceptsInput })
        #expect(devices.revision == 1)
    }

    @Test(arguments: invalidations) func captureRechecksItsAuthorityAtEveryHandoff(
        phase: String, invalidate: @escaping @Sendable (DeviceFixture, HIDDiscovery) -> Void, error: DeviceError, log: [String]
    ) async throws {
        let (fixture, recorder) = (DeviceFixture(), Recorder())
        let devices = fixture.discovery()
        let hooks = [phase: { @Sendable in invalidate(fixture, devices) }]
        let attachment = try devices.attach { _ in recorder.client { reached in hooks[reached]?() } }
        let access = recorder.seizing { reached in hooks[reached]?() }
        await #expect(throws: error) { try await devices.withConnection(to: attachment, access: access, until: deadline) { _, _ in recorder.record("body") } }
        try await recorder.closed.value()
        expectNoDifference(recorder.log, log)
    }

    @Test(arguments: invalidSelections) func anIncompleteSelectionIsRefusedBeforeSeizure(descriptor: Data, selection: HIDConnection.Selection, error: DeviceError) async throws {
        let (devices, recorder) = (DeviceFixture().discovery(), Recorder())
        let attachment = try devices.attach { _ in recorder.client(descriptor, elements: [led]) }
        await #expect(throws: error) { try await devices.withConnection(to: attachment, access: recorder.seizing(selection), until: deadline) { connection, _ in connection.id } }
        expectNoDifference(recorder.log, ["open", "select", "close"])
    }

    @Test(arguments: refusedOpens) func aRefusedOpenKeepsItsCauseWithoutAnotherAttempt(cause: any Error, error: DeviceError) async throws {
        let (devices, recorder) = (DeviceFixture().discovery(), Recorder())
        let attachment = try devices.attach { _ throws(DeviceError) in
            recorder.record("open")
            throw DeviceError(classifying: cause)
        }
        await #expect(throws: error) { try await devices.open(attachment) { connection in connection.id } }
        expectNoDifference(recorder.log, ["open"])
        #expect(devices.revision == 1)
    }

    @Test func aServiceClaimSpansWatchesButNotAnotherFrameworksDevice() async throws {
        let fixture = DeviceFixture()
        let (first, second) = (fixture.discovery(), fixture.discovery())
        let (held, contender, client) = (try first.attach(object: 101), try second.attach(object: 102), try second.attach())
        try await first.open(held) { _ in
            await #expect(throws: DeviceError.busy) { try await second.open(contender) { connection in connection.id } }
            let shared = try await second.open(client) { connection in connection.attachment.id }
            #expect(shared == client.id)
        }
        #expect(try await second.open(contender) { connection in connection.attachment.id } == contender.id)
    }

    // --- [RELEASE]

    @Test(arguments: interruptions) func aStalledOpenIsLeftAtOnceAndKeepsItsClaimUntilTheLateClientCloses(
        error: DeviceError, interrupt: @escaping @Sendable (DeviceFixture, Task<Void, any Error>) async -> Void
    ) async throws {
        let (fixture, recorder, acquisition) = (DeviceFixture(), Recorder(), Hold())
        let devices = fixture.discovery()
        let attachment = try devices.attach { _ async throws(DeviceError) in
            try await acquisition.wait()
            return recorder.client()
        }
        let limit = fixture.clock.now + .milliseconds(40)
        let opening = Task { try await devices.open(attachment, until: limit) { _ in recorder.record("body") } }
        try await acquisition.entered.value()
        await interrupt(fixture, opening)
        await #expect(throws: error) { try await opening.value }
        let held = try await #require(throws: DeviceError.self) { try await devices.open(attachment) { connection in connection.id } }
        let released = try #require(held[case: \.closePending])
        expectNoDifference(recorder.log, [])
        acquisition.release.resolve()
        try await released()
        expectNoDifference(recorder.log, ["open", "close"])
    }

    @Test(arguments: [true, false]) func cleanupJoinsTheBodyAnUnreadLossAndTheCloseInOrder(pulled: Bool) async throws {
        let (devices, recorder) = (DeviceFixture().discovery(), Recorder())
        let attachment = try devices.attach { _ in recorder.client(closing: .ioKit(-91)) }
        await #expect(throws: DeviceError.aggregate(pulled ? [.inputLost, .ioKit(-91)] : [.conflict, .inputLost, .ioKit(-91)])) {
            try await devices.open(attachment, observing: lossy) { connection in
                ["04 01", "04 00"].forEach { packet in connection.deliver(packet) }
                _ = pulled ? try await connection.events().first { _ in true } : nil
                throw DeviceError.conflict
            }
        }
    }

    @Test func aFailedCloseRetainsTheLastSubmission() async throws {
        let (devices, recorder) = (DeviceFixture().discovery(), Recorder())
        let attachment = try devices.attach { _ in recorder.client(closing: .ioKit(-91)) }
        let report = HIDReport(type: .output, id: HIDReportID(rawValue: 2), payload: Data([2]))
        let error = try await #require(throws: DeviceError.self) { try await devices.open(attachment) { connection in try await connection.send(report, until: deadline) } }
        let cleanup = try #require(error[case: \.cleanup])
        #expect(cleanup.cause == .ioKit(-91))
        #expect(cleanup.lastWrite.request == report)
        #expect(try cleanup.lastWrite.submission.get().report == report)
        #expect(cleanup.lastWrite.acknowledgment == nil)
    }

    @Test func pendingCloseWaitsShareOneReleaseWhenOneIsCancelled() async throws {
        let (fixture, recorder, closing, executor) = (DeviceFixture(), Recorder(), Hold(), ManualExecutor())
        let devices = fixture.discovery()
        let attachment = try devices.attach { _ in
            .supplied(close: { () async throws(DeviceError) in
                recorder.record("close")
                try await closing.wait()
            })
        }
        let opening = Task { try await devices.open(attachment) { connection in connection.id } }
        try await closing.entered.value()
        let expired = try await fixture.elapsing(.seconds(60)) { try await #require(throws: DeviceError.self) { try await opening.value } }
        let refused = try await #require(throws: DeviceError.self) { try await devices.open(attachment, until: deadline + .seconds(60)) { connection in connection.id } }
        let (first, second) = (try #require(expired[case: \.closePending]), try #require(refused[case: \.closePending]))
        let ignored = Task(executorPreference: executor) { try await first() }
        executor.runUntilIdle()
        ignored.cancel()
        executor.release()
        await #expect(throws: DeviceError.cancelled) { try await ignored.value }
        closing.release.resolve(with: .failure(.ioKit(-17)))
        await #expect(throws: DeviceError.ioKit(-17)) { try await second() }
        expectNoDifference(recorder.log, ["close"])
    }
}
