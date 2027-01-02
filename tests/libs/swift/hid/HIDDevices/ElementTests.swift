internal import Concurrency
internal import CoreHID
internal import CustomDump
internal import Foundation
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import HIDDevices

// --- [FIXTURES] ------------------------------------------------------------------------

private final class Batch: Sendable {
    let elements: [HIDConnection.Element]
    let fixture = DeviceFixture()
    private let answers: [Result<HIDConnection.Outcome, DeviceError>]
    private let log = Mutex<[(step: HIDConnection.Update, budget: Duration)]>([])

    init(_ elements: [HIDConnection.Element], answering answers: Result<HIDConnection.Outcome, DeviceError>...) { (self.elements, self.answers) = (elements, answers) }

    var steps: [HIDConnection.Update] { log.withLock(\.self).map(\.step) }
    var budgets: [Duration] { log.withLock(\.self).map(\.budget) }

    var transport: HIDConnection.Transport {
        .updating { [self] step, budget throws(DeviceError) in
            fixture.clock.advance(by: .milliseconds(25))
            let answer = log.withLock { log in
                defer { log.append((step, budget)) }
                return answers.dropFirst(log.count).first ?? .success(.written)
            }
            return try answer.get()
        }
    }

    func update(object: UInt64? = nil, _ steps: [HIDConnection.Update]) async throws -> [HIDConnection.Outcome] {
        try await fixture.open(object: object, elements: elements, transport: { [transport] _ in transport }, { connection in await connection.update(steps, until: deadline) })
    }
}

private func element(_ type: HIDReportType, id: UInt8 = 2, bits: UInt32 = 1, usage: HIDUsage = .led(.capsLock)) -> HIDConnection.Element {
    HIDConnection.Element(type: type, usage: usage, reportID: HIDReportID(rawValue: id), reportSize: bits)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct ElementTests {
    @Test func aBatchKeepsItsOrderPastAFailureAndStopsAtAnInterruptedHandoff() async throws {
        let batch = Batch(
            [element(.input, bits: 8, usage: .genericDeviceControls(.batteryStrength)), element(.output), element(.output)], answering: .success(.values([nil])), .success(.written),
            .success(.missing), .success(.failed(.ioKit(-17))), .failure(.coreHID(.aborted)))
        let (battery, first, second) = (batch.elements[0].id, batch.elements[1].id, batch.elements[2].id)
        let steps: [HIDConnection.Update] = [
            .read([battery], pollDevice: false), .write([second: Data([1])]), .write([second: Data([1])]), .read([battery], pollDevice: true), .write([first: Data([0])]), .write([second: Data([0])])
        ]
        let outcomes = try await batch.update(steps)
        expectNoDifference(batch.steps, Array(steps.dropLast()))
        expectNoDifference(outcomes, [.values([nil]), .written, .missing, .failed(.ioKit(-17)), .uncertain(.coreHID(.aborted)), .skipped(.coreHID(.aborted))])
        expectNoDifference(batch.budgets.prefix(2), [.seconds(60), .milliseconds(59_975)])
    }

    @Test func invalidStepsNeverReachTheClient() async throws {
        let batch = Batch([element(.output), element(.input, bits: 8), element(.output, bits: 9), element(.output, id: 4), element(.feature), element(.output, bits: 0)])
        let ids = batch.elements.map(\.id)
        let (one, two) = (Data([1]), Data([1, 0]))
        let unsupported: [HIDConnection.Update] = [
            .read([], pollDevice: true), .write([:]), .write([ids[1]: one]), .write([ids[2]: one]), .write([ids[2]: two + one]), .write([ids[0]: one, ids[3]: one]), .write([ids[0]: one, ids[4]: one]),
            .write([ids[5]: Data()]), .write([ids[5]: one])
        ]
        let stale = HIDConnection.Update.read([element(.input, usage: .keyboardOrKeypad(.keyboardA)).id], pollDevice: true)
        let valid = HIDConnection.Update.write([ids[0]: one, ids[2]: two])
        let outcomes = try await batch.update(unsupported + [stale, valid])
        expectNoDifference(batch.steps, [valid])
        expectNoDifference(outcomes, unsupported.map { _ in .failed(.unsupportedReport) } + [.failed(.staleTarget), .written])
    }

    @Test func elementsFollowTheirDescriptorFieldThenTheirPosition() {
        let places: [(field: Int?, position: Int?)] = [(nil, nil), (2, 0), (1, 1), (1, 0), (1, nil), (nil, nil)]
        let elements = places.map { field, position in HIDConnection.Element(type: .output, usage: .led(.capsLock), reportSize: 1, fieldIndex: field, position: position) }
        expectNoDifference(elements.inDescriptorOrder.map(\.id), [3, 2, 4, 1, 0, 5].map { index in elements[index].id })
    }

    @Test func anUnmappableElementUpdateEndsCaptureAsLostInput() async throws {
        let key = element(.input, usage: .keyboardOrKeypad(.keyboardA))
        try await DeviceFixture().open(object: nil, elements: [key], observing: .init(capacity: 2, elements: [key.id])) { connection in
            connection.receive { () throws(DeviceError) in throw .inputLost }
            var reader = try connection.events().makeAsyncIterator()
            try await reader.expectEnd(throwing: .inputLost)
        }
    }

    @Test func aReportCollectionHasNoElementTransport() async throws {
        let batch = Batch([element(.output)])
        let outcomes = try await batch.update(object: 101, [.write([batch.elements[0].id: Data([1])]), .read([batch.elements[0].id], pollDevice: true)])
        expectNoDifference(batch.steps, [])
        expectNoDifference(outcomes, [.failed(.unsupportedRoute), .failed(.unsupportedRoute)])
    }

    @Test func returnedSharedAccessReplacesEveryDescriptionAndRetiresTheEarlierIDs() async throws {
        let (retired, returned) = (element(.output), element(.output))
        let batch = Batch([retired, returned])
        let write = HIDConnection.Update.write([returned.id: Data([1])])
        try await batch.fixture.open(object: nil, elements: [retired]) { connection in
            connection.seized()
            let loss = try #require(connection.lastAccessChange)
            connection.unseized(descriptor: .init(bytes: keyboardDescriptor, .init(versionNumber: 3)), elements: [returned], transport: batch.transport)
            let outcomes = await connection.update([.write([retired.id: Data([1])]), write], until: deadline)
            expectNoDifference(outcomes, [.failed(.staleTarget), .written])
            expectNoDifference(connection.lastAccessChange?.ordinal, loss.ordinal + 1)
            #expect(connection.descriptor.versionNumber == 3)
            expectNoDifference(connection.elements.map(\.id), [returned.id])
        }
        expectNoDifference(batch.steps, [write])
    }

    @Test func cancellingAHeldWriteLeavesItUncertainAndItsSuffixUnsubmitted() async throws {
        let (native, led) = (Hold(), element(.output))
        let outcomes = try await DeviceFixture().open(
            object: nil, elements: [led],
            transport: { _ in
                .updating { _, _ async throws(DeviceError) in
                    try await native.wait()
                    return .written
                }
            },
            { connection in
                let steps = Task { await connection.update([.write([led.id: Data([1])]), .write([led.id: Data([1])])], until: deadline) }
                try await native.entered.value()
                steps.cancel()
                let outcomes = await steps.value
                native.release.resolve()
                await connection.queue.drain()
                return outcomes
            })
        expectNoDifference(outcomes, [.uncertain(.cancelled), .skipped(.cancelled)])
    }
}
