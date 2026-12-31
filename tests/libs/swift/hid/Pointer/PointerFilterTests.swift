internal import CustomDump
internal import IOKit
internal import IOKit.hid
internal import IOKit.hidsystem
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let filter = PointerFilter(serviceID: 7)
private let curves = PointerFilter.Address.registry("UserPointerAccelCurvesKey")
private let index = PointerFilter.Address.service(kIOHIDMouseAccelerationTypeKey)
private let selector = PointerFilter.Address.service(kIOHIDPointerAccelerationTypeKey)
private let initial: [PointerFilter.Address: PointerFilter.Observation] = [curves: .absent, index: .value(.integer(32_768)), selector: .value(.string(kIOHIDMouseAccelerationTypeKey))]
private let snapshot = PointerFilter.Snapshot(serviceID: filter.serviceID, subject: .tracking, observations: initial)

private let lookups: [(ids: [UInt64?], found: Result<Int, PointerError>)] = [
    ([1, 2], .success(0)), ([], .failure(.service(1, matches: 0))), ([nil, 2], .failure(.service(1, matches: 0))), ([1, 1], .failure(.service(1, matches: 2)))
]

private final class Service {
    var values = initial
    private(set) var written: [PointerFilter.Address] = []
    private let refused: Set<PointerFilter.Address>
    private let intrusions: [PointerFilter.Address: [PointerFilter.Address: PointerFilter.Observation]]

    init(refusing refused: Set<PointerFilter.Address> = [], after intrusions: [PointerFilter.Address: [PointerFilter.Address: PointerFilter.Observation]] = [:]) {
        (self.refused, self.intrusions) = (refused, intrusions)
    }

    var port: PointerFilter.Port {
        let read: (PointerFilter.Address) -> PointerFilter.Observation = { [self] address in values[address] ?? .absent }
        return .init(isCancelled: { false }, read: read, write: write, observe: read)
    }

    private func write(_ address: PointerFilter.Address, _ value: PointerFilter.Value) -> PointerFilter.Update.Attempt {
        let isAccepted = !refused.contains(address)
        written.append(address)
        values[address] = isAccepted ? .value(value) : values[address]
        values.merge(intrusions[address] ?? [:]) { _, later in later }
        return address == curves ? .registry(isAccepted ? KERN_SUCCESS : KERN_FAILURE) : .service(isAccepted)
    }
}

private func change() throws -> PointerFilter.Change { .init(destination: .mouse, index: 0.6875, curves: [(0, try ParametricCurve(linear: 1))]) }

// --- [TESTS] ---------------------------------------------------------------------------

struct PointerFilterTests {

    // --- [DISCOVERY]

    @Test(arguments: lookups) func aServiceNeedsOneMatchingID(ids: [UInt64?], found: Result<Int, PointerError>) {
        let services = ids.enumerated().map { position, id in (id: id, service: position) }
        expectNoDifference(Result { () throws(PointerError) in try PointerFilter.unique(1, in: services) }, found)
    }

    // --- [APPLICATION]

    @Test func aRefusedIndexKeepsTheCurvesAndSkipsTheSelector() throws {
        let service = Service(refusing: [index])
        let update = try filter.apply(change(), replacing: snapshot, through: service.port)
        expectNoDifference(service.written, [curves, index])
        expectNoDifference(update.fields.map(\.attempt), [.registry(KERN_SUCCESS), .service(false), .skipped(.refused(index))])
        let row: PointerFilter.Value = .dictionary([
            kHIDAccelIndexKey: .integer(0), kHIDAccelGainLinearKey: .integer(65_536), kHIDAccelGainParabolicKey: .integer(0), kHIDAccelGainCubicKey: .integer(0),
            kHIDAccelGainQuarticKey: .integer(0), kHIDAccelTangentSpeedLinearKey: .integer(0), kHIDAccelTangentSpeedParabolicRootKey: .integer(0)
        ])
        expectNoDifference(update.fields.map(\.observed), [.value(.array([row])), .value(.integer(32_768)), .value(.string(kIOHIDMouseAccelerationTypeKey))])
    }

    @Test func curvesReplacedBetweenWritesStopTheIndex() throws {
        let service = Service(after: [curves: [curves: .value(.array([]))]])
        let update = try filter.apply(change(), replacing: snapshot, through: service.port)
        expectNoDifference(service.written, [curves])
        expectNoDifference(update.fields.map(\.attempt), [.registry(KERN_SUCCESS), .skipped(.conflict(curves)), .skipped(.conflict(curves))])
        expectNoDifference(try filter.restore(update, through: service.port).fields.map(\.attempt), [.unchanged, .unchanged, .skipped(.conflict(curves))])
        expectNoDifference(service.values[curves], .value(.array([])))
    }

    @Test func anEqualValueCostsNoWrite() throws {
        let service = Service()
        let update = try filter.apply(.init(destination: .mouse, index: 0.5), replacing: snapshot, through: service.port)
        expectNoDifference(update.fields.map(\.attempt), [.unchanged, .unchanged])
        expectNoDifference(service.written, [])
    }

    @Test func aStaleSnapshotWritesNothing() {
        let service = Service()
        service.values[index] = .value(.integer(57_344))
        #expect(throws: PointerError.conflict(index)) { try filter.apply(.init(index: 0.6875), replacing: snapshot, through: service.port) }
        #expect(throws: PointerError.staleSnapshot) { try PointerFilter(serviceID: 8).apply(.init(index: 0.6875), replacing: snapshot, through: service.port) }
        expectNoDifference(service.written, [])
    }

    // --- [RESTORATION]

    @Test(arguments: [(nil, .service(true), 32_768), (57_344, .skipped(.conflict(index)), 57_344)] as [(Int64?, PointerFilter.Update.Attempt, Int64)]) func aRestorationSparesALaterValue(
        later: Int64?, attempt: PointerFilter.Update.Attempt, value: Int64
    ) throws {
        let service = Service()
        let update = try filter.apply(.init(index: 0.6875), replacing: snapshot, through: service.port)
        expectNoDifference(update.fields.map(\.encoded), [.integer(45_056)])
        service.values[index] = later.map { later in .value(.integer(later)) } ?? service.values[index]
        expectNoDifference(try filter.restore(update, through: service.port).fields.map(\.attempt), [attempt])
        expectNoDifference(service.values[index], .value(.integer(value)))
    }
}
