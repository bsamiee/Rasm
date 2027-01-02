internal import CustomDump
internal import Foundation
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
        return .init(isCancelled: { false }, read: read, write: write)
    }

    private func write(_ address: PointerFilter.Address, _ value: PointerFilter.Value) -> PointerFilter.Update.Attempt {
        let isAccepted = !refused.contains(address)
        written.append(address)
        values[address] = isAccepted ? .value(value) : values[address]
        values.merge(intrusions[address] ?? [:]) { _, later in later }
        return address == curves ? .registry(isAccepted ? KERN_SUCCESS : KERN_FAILURE) : .service(isAccepted)
    }
}

private func change() throws -> PointerFilter.Change { .init(destination: .mouse, index: 0.6875, curves: .interpolated([.init(index: 0, parameters: try ParametricCurve(linear: 1))])) }

// --- [TESTS] ---------------------------------------------------------------------------

struct PointerFilterTests {

    // --- [DIAGNOSIS]

    @Test func eitherPropertyRouteReportsItsNativeKey() { expectNoDifference([index.key, curves.key], [kIOHIDMouseAccelerationTypeKey, "UserPointerAccelCurvesKey"]) }

    @Test func aProbePreservesTheRunningDepthAlgorithmAndRestoresTheIndex() throws {
        let service = Service()
        let scrolling = PointerFilter.Address.service(kIOHIDMouseScrollAccelerationKey)
        service.values = [.service(kIOHIDScrollAccelerationTypeKey): .value(.string(kIOHIDMouseScrollAccelerationKey)), scrolling: .value(.integer(32_768))]
        let port = PointerFilter.Port(
            read: service.port.read,
            write: { address, speed in
                let running = PointerFilter.Value.dictionary(["Class": .string("IOHIDTableAcceleration"), "AccelIndex": speed])
                service.values[.service("ServiceFilterDebug")] = .value(
                    .dictionary(["Class": .string("IOHIDPointerScrollFilter"), "ScrollAccelerationValue": speed, "Scroll Accelerator ( axis: Z)": .dictionary(["Accelerator": running])]))
                return service.port.write(address, speed)
            })
        let probe = try filter.probe(.scrolling, along: .depth, index: 1, curve: nil, through: port)
        expectNoDifference(probe.algorithm, .table)
        expectNoDifference(probe.fields.map(\.observed), [.value(.integer(65_536))])
        expectNoDifference(service.values[scrolling], .value(.integer(32_768)))
        #expect(probe.isConfirmed)
        #expect(probe.isRestored)
        expectNoDifference(try JSONDecoder().decode(PointerFilter.Probe.self, from: JSONEncoder().encode(probe)), probe)
    }

    @Test func aFailedProbeStillClearsItsTemporaryCurve() throws {
        let service = Service(refusing: [index])
        let probe = try filter.probe(.tracking, along: .vertical, index: 1, curve: ParametricCurve(linear: 2), through: service.port)
        expectNoDifference(probe.failure, .refused(index))
        expectNoDifference(service.values[curves], .value(.array([])))
        #expect(!probe.isConfirmed)
        #expect(probe.isRestored)
        expectNoDifference(try JSONDecoder().decode(PointerFilter.Probe.self, from: JSONEncoder().encode(probe)), probe)
    }

    @Test func aRecordedFailureRetainsItsTableOffsetAndCurveTerm() throws {
        let failure = PointerError.aggregate([.malformedTable(offset: 9, .truncated), .malformedCurve(row: 3, .quarticRoot)])
        expectNoDifference(try JSONDecoder().decode(PointerError.self, from: JSONEncoder().encode(failure)), failure)
    }

    @Test func theRunningFilterConfirmsItsOwnCurveAlone() throws {
        let curve = try ParametricCurve(linear: 2, parabolic: 1)
        let terms = ParametricCurve.Term.allCases.map { term in (term.keys.diagnostic, PointerFilter.Value.integer(Int64(curve[term] * 65_536))) }
        let index = PointerFilter.Value.integer(Int64(0.6875 * 65_536))
        let running = PointerFilter.Value.dictionary(Dictionary(uniqueKeysWithValues: terms + [("Class", .string("IOHIDParametricAcceleration")), ("AccelIndex", index)]))
        let plugin = PointerFilter.Value.dictionary([
            "Class": .string("IOHIDPointerScrollFilter"), "PointerAccelerationValue": index, "Pointer Accelerator": .dictionary(["Class": .string("IOHIDAccelerator"), "Accelerator": running])
        ])
        let snapshot = PointerFilter.Snapshot(serviceID: filter.serviceID, subject: .tracking, observations: initial, record: .value(plugin))
        expectNoDifference(try snapshot.diagnostic()?.parameters, curve)
        expectNoDifference(try snapshot.confirms(.parametric, at: 0.6875, parameters: curve), true)
        expectNoDifference(try snapshot.confirms(.parametric, at: 0.6875, parameters: ParametricCurve(linear: 1)), false)
        expectNoDifference([try snapshot.confirms(.parametric, at: 1, parameters: curve), try snapshot.confirms(.table, at: 0.6875)], [false, false])
        expectNoDifference(try PointerFilter.Snapshot(serviceID: 7, subject: .tracking, observations: initial).confirms(.parametric, at: 0.6875), nil)
    }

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
            kHIDAccelIndexKey: .integer(0), kHIDAccelGainLinearKey: .integer(65_536), kHIDAccelGainParabolicKey: .integer(0), kHIDAccelGainCubicKey: .integer(0), kHIDAccelGainQuarticKey: .integer(0),
            kHIDAccelTangentSpeedLinearKey: .integer(0), kHIDAccelTangentSpeedParabolicRootKey: .integer(0), kHIDAccelTangentSpeedCubicRootKey: .integer(0),
            kHIDAccelTangentSpeedQuarticRootKey: .integer(0)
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

    @Test func aSettingIsWrittenInFixedPointAheadOfTheSelector() throws {
        let service = Service()
        let resolution = PointerFilter.Address.service(kIOHIDPointerResolutionKey)
        service.values[resolution] = .value(.integer(100 << 16))
        let current = PointerFilter.Snapshot(serviceID: filter.serviceID, subject: .tracking, observations: service.values)
        let update = try filter.apply(.init(destination: .trackpad, resolution: 400), replacing: current, through: service.port)
        expectNoDifference(service.written, [resolution, selector])
        expectNoDifference(update.fields.map(\.encoded), [.integer(400 << 16), .string(kIOHIDTrackpadAccelerationType)])
        let scrolling = PointerFilter.Snapshot(serviceID: filter.serviceID, subject: .scrolling, observations: [:])
        #expect(throws: PointerError.unresolvedDestination(.scrolling)) { try filter.apply(.init(usesLinearScaling: true), replacing: scrolling, through: service.port) }
    }

    @Test func changingTheTableSelectsTheAlgorithmAfterWritingItsDataAndReloadsLast() throws {
        let service = Service()
        let table = PointerFilter.Address.service(kIOHIDPointerAccelerationTableKey)
        let algorithm = PointerFilter.Address.service(kIOHIDPointerAccelerationAlgorithmKey)
        let previous = try AccelerationTable(scale: 1, rows: [(0, [SIMD2(1, 1)])])
        let next = try AccelerationTable(scale: 1, rows: [(0, [SIMD2(1, 2)])])
        service.values[table] = .value(.data(previous.data))
        service.values[algorithm] = .value(.integer(0))
        let current = PointerFilter.Snapshot(serviceID: filter.serviceID, subject: .tracking, observations: service.values)
        let update = try filter.apply(.init(table: next), replacing: current, through: service.port)
        expectNoDifference(service.written, [table, algorithm, selector])
        expectNoDifference(try update.confirmed.accelerationTable(), next)
        expectNoDifference(try filter.restore(update, through: service.port).confirmed.accelerationTable(), previous)
    }

    // --- [HOLDING]

    @Test func aHoldWritesAgainWhatAnotherWriterChangedAndGivesBackTheOriginal() throws {
        let service = Service()
        var hold = PointerFilter.Hold(filter, .tracking) { service.port }
        let request = PointerFilter.Change(multiplier: 2)
        let multiplier = PointerFilter.Address.service(kIOHIDPointerAccelerationMultiplierKey)
        service.values[multiplier] = .value(.integer(1 << 16))
        expectNoDifference(try hold.receive { _ in request }.replaced, nil)
        expectNoDifference(service.values[multiplier], .value(.integer(2 << 16)))
        expectNoDifference(try hold.receive { _ in request }.replaced, nil)
        expectNoDifference(service.written, [multiplier])
        service.values[multiplier] = .value(.integer(3 << 16))
        expectNoDifference(try hold.receive { _ in request }.replaced?[multiplier], .value(.integer(3 << 16)))
        expectNoDifference(service.values[multiplier], .value(.integer(2 << 16)))
        _ = try hold.receive { _ in nil }
        #expect(service.values[multiplier] != .value(.integer(2 << 16)))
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
