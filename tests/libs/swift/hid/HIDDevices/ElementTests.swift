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
    private let log: Mutex<(steps: [String], budgets: [Duration], answers: ArraySlice<Result<HIDConnection.Outcome, DeviceError>>)>

    init(_ elements: [HIDConnection.Element], answering answers: Result<HIDConnection.Outcome, DeviceError>...) {
        self.elements = elements
        log = Mutex(([], [], answers[...]))
    }

    var steps: [String] { log.withLock(\.steps) }
    var budgets: [Duration] { log.withLock(\.budgets) }

    var transport: HIDConnection.Transport {
        HIDConnection.Transport(
            send: { _, _ throws(DeviceError) in throw .unsupportedReport }, report: { _, _, _ throws(DeviceError) in throw .unsupportedReport },
            update: { [self] step, admit throws(DeviceError) in
                let budget = try admit()
                fixture.clock.advance(by: .milliseconds(25))
                let answer = log.withLock { log in
                    log.steps.append(text(step))
                    log.budgets.append(budget)
                    return log.answers.popFirst() ?? .success(.written)
                }
                return try answer.get()
            })
    }

    func update(object: UInt64? = nil, _ steps: [HIDConnection.Update]) async throws -> [HIDConnection.Outcome] {
        try await fixture.open(object: object, elements: elements, transport: { [transport] _ in transport }, { connection in await connection.update(steps, until: deadline) })
    }

    private func text(_ step: HIDConnection.Update) -> String {
        switch step {
        case .read(let ids, let poll): "\(poll ? "poll" : "read") \(elements.indices.filter { index in ids.contains(elements[index].id) })"
        case .write(let values): "write \(elements.indices.compactMap { index in values[elements[index].id].map { bytes in [index] + bytes.map(Int.init) } })"
        }
    }
}

extension HIDConnection.Outcome {
    fileprivate var error: DeviceError? {
        switch self {
        case .failed(let error), .uncertain(let error), .skipped(let error): error
        case .values, .written, .missing: nil
        }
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
        let outcomes = try await batch.update([
            .read([battery], pollDevice: false), .write([second: Data([1])]), .write([second: Data([1])]), .read([battery], pollDevice: true), .write([first: Data([0])]), .write([second: Data([0])])
        ])
        expectNoDifference(batch.steps, ["read [0]", "write [[2, 1]]", "write [[2, 1]]", "poll [0]", "write [[1, 0]]"])
        try #require(outcomes.count == 6)
        let keptOrder =
            switch (outcomes[0], outcomes[1], outcomes[2], outcomes[3], outcomes[4], outcomes[5]) {
            case (.values(let values), .written, .missing, .failed(.ioKit(-17)), .uncertain(.coreHID(.aborted)), .skipped(.coreHID(.aborted))): values.count == 1 && values[0] == nil
            default: false
            }
        #expect(keptOrder)
        expectNoDifference(batch.budgets.prefix(2), [.seconds(60), .milliseconds(59_975)])
    }

    @Test func invalidStepsNeverReachTheClient() async throws {
        let batch = Batch([element(.output), element(.input, bits: 8), element(.output, bits: 9), element(.output, id: 4), element(.feature)])
        let ids = batch.elements.map(\.id)
        let (one, two) = (Data([1]), Data([1, 0]))
        let refused: [HIDConnection.Update] = [
            .read([], pollDevice: true), .write([:]), .write([ids[1]: one]), .write([ids[2]: one]), .write([ids[2]: two + one]), .write([ids[0]: one, ids[3]: one]), .write([ids[0]: one, ids[4]: one]),
            .read([HIDConnection.Element(type: .input, usage: .keyboardOrKeypad(.keyboardA), reportSize: 1).id], pollDevice: true)
        ]
        let outcomes = try await batch.update(refused + [.write([ids[0]: one, ids[2]: two])])
        expectNoDifference(batch.steps, ["write [[0, 1], [2, 1, 0]]"])
        expectNoDifference(outcomes.map(\.error), Array(repeating: .unsupportedReport, count: 7) + [.staleTarget, nil])
    }

    @Test func aReportCollectionHasNoElementTransport() async throws {
        let batch = Batch([element(.output)])
        let outcomes = try await batch.update(object: 101, [.write([batch.elements[0].id: Data([1])]), .read([batch.elements[0].id], pollDevice: true)])
        expectNoDifference(batch.steps, [])
        expectNoDifference(outcomes.map(\.error), [.unsupportedRoute, .unsupportedRoute])
    }

    @Test func returnedSharedAccessReplacesEveryDescriptionAndRetiresTheEarlierIDs() async throws {
        let (retired, returned) = (element(.output), element(.output))
        let batch = Batch([retired, returned])
        try await batch.fixture.open(object: nil, elements: [retired]) { connection in
            connection.seized()
            let loss = try #require(connection.lastAccessChange)
            connection.unseized(descriptor: .init(bytes: keyboardDescriptor, versionNumber: 3), elements: [returned], transport: batch.transport)
            let outcomes = await connection.update([.write([retired.id: Data([1])]), .write([returned.id: Data([1])])], until: deadline)
            expectNoDifference(outcomes.map(\.error), [.staleTarget, nil])
            expectNoDifference(connection.lastAccessChange?.ordinal, loss.ordinal + 1)
            #expect(connection.descriptor.versionNumber == 3)
            expectNoDifference(connection.elements.map(\.id), [returned.id])
        }
        expectNoDifference(batch.steps, ["write [[1, 1]]"])
    }

    @Test func cancellingAHeldWriteLeavesItUncertainAndItsSuffixUnsubmitted() async throws {
        let (native, led) = (Hold(), element(.output))
        let outcomes = try await DeviceFixture().open(
            object: nil, elements: [led],
            transport: { _ in
                .updating { _ async throws(DeviceError) in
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
        try #require(outcomes.count == 2)
        let cancelled = if case (.uncertain(.cancelled), .skipped(.cancelled)) = (outcomes[0], outcomes[1]) { true } else { false }
        #expect(cancelled)
    }
}
