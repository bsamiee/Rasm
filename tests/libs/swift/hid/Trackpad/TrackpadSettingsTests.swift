internal import CustomDump
internal import Testing

@testable internal import Trackpad

// --- [FIXTURES] ------------------------------------------------------------------------

private let device = MultitouchDevice(id: 7, registryID: 9, isBuiltIn: true, supportsForce: true, supportsSilentClick: true)

private final class Preferences {
    var values: [TrackpadSettings.Address: TrackpadSettings.Observation]
    var forced: Set<TrackpadSettings.Key> = []
    private(set) var writes = 0
    private(set) var notified: Set<TrackpadSettings.Address> = []

    init() {
        let stated: [TrackpadSettings.Key: TrackpadSettings.Observation] = [
            .firstClickThreshold: .integer(1), .secondClickThreshold: .integer(1), .actuateDetents: .integer(1), .actuationStrength: .integer(1), .usbMouseStopsTrackpad: .integer(0),
            .tapBehavior: .integer(0), .momentumScroll: .boolean(true), .momentumScrollGesture: .boolean(true)
        ]
        let addresses = TrackpadSettings.Store.allCases.flatMap { store in store.keys.map { key in TrackpadSettings.Address(store: store, key: key) } }
        values = Dictionary(uniqueKeysWithValues: addresses.map { address in (address, (stated[address.key] ?? .boolean(false)).encoded(for: address)) })
    }

    var snapshot: TrackpadSettings.Snapshot {
        .init(device: device, domain: .trackpad, supportsMomentumScroll: true, supportsThreeFingerDrag: true, canDisable: true, forced: forced, observations: values)
    }

    var port: TrackpadSettings.Port {
        .init(
            read: { [self] () throws(TrackpadError) in snapshot },
            write: { [self] store, changes, _ in
                writes += 1
                changes.forEach { key, value in values[.init(store: store, key: key)] = value }
                return .submitted(nil)
            }, notify: { [self] _, addresses in notified.formUnion(addresses) })
    }

    func readings(of key: TrackpadSettings.Key) -> [TrackpadSettings.Observation?] { [.sharedDriver, .preferences].map { store in values[.init(store: store, key: key)] } }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TrackpadSettingsTests {
    @Test func aClickLevelSetsBothStagesUnlessTheSecondIsStated() throws {
        let preferences = Preferences()
        let firm = try preferences.port.apply(.init(click: .firm), replacing: preferences.snapshot)
        expectNoDifference(firm.failure, nil)
        expectNoDifference(preferences.readings(of: .firstClickThreshold) + preferences.readings(of: .secondClickThreshold), Array(repeating: .integer(2), count: 4))
        expectNoDifference([preferences.snapshot.driver.click, preferences.snapshot.driver.secondClick], [.firm, nil])
        _ = try preferences.port.apply(.init(click: .light, secondClick: .firm), replacing: preferences.snapshot)
        expectNoDifference([preferences.snapshot.driver.click, preferences.snapshot.driver.secondClick], [.light, .firm])
    }

    @Test(arguments: [true, false]) func forceClickMovesItsTwoSwitchesTogether(usesForceClick: Bool) throws {
        let preferences = Preferences()
        _ = try preferences.port.apply(.init(usesForceClick: usesForceClick), replacing: preferences.snapshot)
        expectNoDifference(preferences.readings(of: .forceSuppressed).first, .boolean(!usesForceClick))
        expectNoDifference(preferences.readings(of: .actuateDetents).first, .boolean(usesForceClick))
        expectNoDifference(preferences.snapshot.driver.usesForceClick, usesForceClick)
    }

    @Test func detentsCanBeDisabledWithoutSuppressingForceClick() throws {
        let preferences = Preferences()
        _ = try preferences.port.apply(.init(usesForceClick: true, actuatesDetents: false), replacing: preferences.snapshot)
        expectNoDifference(preferences.snapshot.driver.usesForceClick, true)
        expectNoDifference(preferences.snapshot.driver.actuatesDetents, false)
    }

    @Test func aDragLockNeedsTapping() throws {
        let preferences = Preferences()
        #expect(throws: TrackpadError.incompatibleTapping) { try preferences.port.apply(.init(usesTapToClick: false, dragging: .withDragLock), replacing: preferences.snapshot) }
        expectNoDifference(preferences.writes, 0)
        _ = try preferences.port.apply(.init(dragging: .threeFingerDrag), replacing: preferences.snapshot)
        expectNoDifference(preferences.readings(of: .threeFingerDrag), [.boolean(true), .boolean(true)])
        expectNoDifference(preferences.snapshot.driver.dragging, .threeFingerDrag)
    }

    @Test func aManagedKeyRefusesEveryWrite() {
        let preferences = Preferences()
        preferences.forced = [.momentumScroll]
        #expect(throws: TrackpadError.forced(.momentumScroll)) { try preferences.port.apply(.init(usesMomentumScroll: false), replacing: preferences.snapshot) }
        expectNoDifference([preferences.writes, preferences.notified.count], [0, 0])
    }

    @Test func oneRestorationReturnsWhatStoodBeforeTwoChanges() throws {
        let preferences = Preferences()
        let (original, port) = (preferences.values, preferences.port)
        let first = try port.apply(.init(click: .light), replacing: preferences.snapshot)
        let second = try port.apply(.init(click: .firm, usesMomentumScroll: false), replacing: preferences.snapshot)
        let merged = try first.coalescing(second)
        #expect(merged.isIntact(in: preferences.snapshot))
        expectNoDifference(try port.restore(merged).failure, nil)
        expectNoDifference(preferences.values, original)
    }

    @Test func aRestorationKeepsALaterValue() throws {
        let preferences = Preferences()
        let update = try preferences.port.apply(.init(usesMomentumScroll: false), replacing: preferences.snapshot)
        let address = TrackpadSettings.Address(store: .preferences, key: .momentumScroll)
        preferences.values[address] = .integer(1)
        #expect(!update.isIntact(in: preferences.snapshot))
        _ = try preferences.port.restore(update)
        expectNoDifference(preferences.values[address], .integer(1))
    }
}
