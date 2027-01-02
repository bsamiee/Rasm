internal import CoreBluetooth
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private func payload(product: UInt16 = 8_212, status: UInt8 = 0x20, charges: UInt8 = 0xA8, flags: UInt8 = 0x14, lid: UInt8 = 0) -> Data {
    Data([0x4C, 0x00, 0x07, 0x19, 0x01, UInt8(truncatingIfNeeded: product), UInt8(product >> 8), status, charges, flags, lid]) + Data(count: 18)
}

private func advertisement(_ peripheral: BluetoothPeripheral, product: UInt16 = 8_212, charges: UInt8 = 0xA8, rssi: Int = -50) -> BluetoothPeripheral.Advertisement {
    BluetoothPeripheral.Advertisement(peripheral, data: [CBAdvertisementDataManufacturerDataKey: payload(product: product, charges: charges)], rssi: NSNumber(value: rssi), observedAt: .testEpoch)
}

private func battery(_ percentage: Result<UInt8, HostError>, _ position: BluetoothPeripheral.Battery.Position? = nil, status: Data? = nil, statusDate: Date = .testEpoch) -> BluetoothPeripheral.Battery
{
    BluetoothPeripheral.Battery(
        id: .service(UUID()), instance: 0, percentage: percentage, observedAt: .testEpoch, position: position.map { OpenEnum(rawValue: $0.rawValue) }, presentation: nil,
        notifications: .failure(.unsupported(.bluetooth)), status: status.map { data in Result { () throws(HostError) in try .init(data, observedAt: statusDate, query: .bluetooth) } },
        statusNotifications: nil)
}

private let (left, right) = ("04-00-00-00-00-01", "04-00-00-00-00-02")

private func pairing(_ id: String, product: UInt16 = 8_212) -> BluetoothDevice { BluetoothDevice(id: id, name: id, isConnected: false, vendorID: 76, productID: product) }
private func peripheral(at address: String? = nil) -> BluetoothPeripheral { BluetoothPeripheral(id: UUID(), name: nil, address: address.flatMap(BluetoothDevice.Address.init(_:))) }

// --- [TESTS] ---------------------------------------------------------------------------

struct BluetoothPeripheralTests {

    // --- [PROXIMITY]

    @Test(arguments: [(0x20, [80, 100]), (0x00, [100, 80])] as [(UInt8, [Double])]) func theSendingEarbudStatesItsOwnChargeFirst(status: UInt8, levels: [Double]) throws {
        let proximity = try #require(BluetoothPeripheral.Proximity(manufacturerData: payload(status: status)))
        expectNoDifference(proximity.batteries.map(\.part), [.left, .right, .chargingCase])
        expectNoDifference(proximity.batteries.map(\.level), levels + [40])
        expectNoDifference(proximity.batteries.map(\.isCharging), levels.map { level in level == 80 } + [false])
        expectNoDifference(Set(proximity.batteries.map(\.resolution)), [10])
        expectNoDifference(proximity.productID, 8_212)
    }

    @Test func theTransmittingEarbudCanItselfBeInTheChargingCase() throws {
        let reading = try #require(BluetoothPeripheral.Proximity(manufacturerData: payload(status: 0x62)))
        expectNoDifference(reading.placement.transmittingSide, .left)
        #expect(reading.placement.isInEar(.right))
        #expect(reading.placement.hasEarbudInCase)
        expectNoDifference(reading.placement.singleEarbudInCase, .left)
    }

    @Test func aPartWithoutAReadingIsLeftOut() throws {
        let proximity = try #require(BluetoothPeripheral.Proximity(manufacturerData: payload(charges: 0xF0, flags: 0x0F)))
        expectNoDifference(proximity.batteries.map(\.part), [.left])
        expectNoDifference(proximity.batteries.map(\.level), [0])
    }

    @Test(arguments: [(0x20, 0x08, nil), (0x24, 0x08, true), (0x24, 0x00, false), (0x60, 0x08, true)] as [(UInt8, UInt8, Bool?)]) func aLidIsToldOnlyFromACaseHoldingAnEarbud(
        status: UInt8, lid: UInt8, isClosed: Bool?
    ) throws { expectNoDifference(try #require(BluetoothPeripheral.Proximity(manufacturerData: payload(status: status, lid: lid))).isLidClosed, isClosed) }

    @Test(arguments: [(0, 0x4D), (2, 0x10), (3, 0x18), (4, 0x07)] as [(Int, UInt8)]) func anotherMessageIsNoProximityReading(offset: Int, byte: UInt8) {
        var other = payload()
        other[offset] = byte
        #expect(BluetoothPeripheral.Proximity(manufacturerData: other) == nil)
        #expect(BluetoothPeripheral.Proximity(manufacturerData: payload().dropLast()) == nil)
    }

    // --- [BATTERY_SERVICES]

    @Test func eachServiceIsThePartItsPositionNames() {
        let services = [battery(.success(40), .left), battery(.success(60), .right), battery(.success(80), .top)]
        let top = BatteryLevel.Part.position(BluetoothPeripheral.Battery.Position.top.rawValue)
        expectNoDifference(services.batteries.map(\.part), [.left, .right, top])
        expectNoDifference(services.batteries.map(\.level), [40, 60, 80])
        expectNoDifference([battery(.success(80), .top)].batteries.map(\.part), [top])
        let repeated = [battery(.success(40), .left), battery(.success(60), .left), battery(.success(90))]
        expectNoDifference(repeated.batteries.map(\.part), repeated.map { .service($0.id) })
    }

    @Test(arguments: [(1, [70, 1]), (-1, [40, 1])] as [(TimeInterval, [Double])]) func theLaterOfALevelAndItsStatusCounts(offset: TimeInterval, expected: [Double]) {
        let charging = Data([0x02, 0x21, 0x00, 70])
        let services = [battery(.success(40), status: charging, statusDate: .testEpoch.addingTimeInterval(offset))]
        expectNoDifference(services.batteries.map { reading in [reading.level, reading.isCharging == true ? 1 : 0] }, [expected])
    }

    @Test func aRemovedBatteryHasNeitherALevelNorAnIssue() {
        let services = [battery(.failure(.absent(.bluetooth)), status: Data([0x00, 0x00, 0x00]))]
        expectNoDifference(services.batteries, [])
        expectNoDifference(services.flatMap(\.issues), [])
        expectNoDifference(battery(.failure(.absent(.bluetooth))).issues, [.absent(.bluetooth)])
    }

    @Test func aNotificationDoesNotRedateItsReadOnlyPeer() {
        let later = Date.testEpoch.addingTimeInterval(60)
        let services = [battery(.success(40), .left), battery(.success(80), .right, status: Data([0x02, 0x21, 0x00, 70]), statusDate: later)]
        let device = peripheral().holding(services)
        expectNoDifference(Accessory(.connected(device)).batteries.map(\.observedAt), [.testEpoch, later])
        expectNoDifference(device.observedAt, later)
    }

    @Test func outOfRangeNibblesAreNotFullBatteries() throws {
        let proximity = try #require(BluetoothPeripheral.Proximity(manufacturerData: payload(charges: 0xBA, flags: 0x0E)))
        expectNoDifference(proximity.batteries.map(\.part), [.left])
        expectNoDifference(proximity.batteries.map(\.level), [100])
    }

    // --- [CONNECTIONS]

    @Test func failedReadsPreserveALinkUntilItLeaves() {
        var links = BluetoothPeripheral.Connections()
        let peripheral = peripheral()
        let services = [battery(.success(40))]
        let failure = HostError.timedOut(.bluetoothPeripheral(peripheral.id))
        let replies: [Result<[BluetoothPeripheral.Battery], HostError>] = [.success(services), .failure(failure), .failure(failure), .success(services), .failure(failure)]
        let told = replies.map { reply in links.receive(reply, from: peripheral) }
        let connected = Result<BluetoothPeripheral.Connection, HostError>.success(.connected(peripheral.holding(services)))
        expectNoDifference(told, [[connected], [.failure(failure)], [], [connected], [.failure(failure)]])
        expectNoDifference(links.remove(peripheral.id), [.success(.disconnected(peripheral.id))])
        expectNoDifference(links.remove(peripheral.id), [])
    }

    @Test func losingOneServiceDoesNotDisconnectTheWholePeripheral() {
        var links = BluetoothPeripheral.Connections()
        let peripheral = peripheral()
        let missing = HostError.absent(.bluetoothBattery(peripheral.id, 1))
        _ = links.receive(.success([]), from: peripheral)
        expectNoDifference(links.receive(.failure(missing), from: peripheral), [.failure(missing)])
        let left = links.receive(.failure(.absent(.bluetoothPeripheral(peripheral.id))), from: peripheral)
        expectNoDifference(left, [.success(.disconnected(peripheral.id))])
        expectNoDifference(links.remove(peripheral.id), [])
    }

    // --- [DISCOVERY]

    @Test func onlyTheMatchingPairingDescribesAnAdvertisement() {
        let sample = advertisement(peripheral(at: left))
        let match = Accessory(.advertisement(sample, pairing: pairing(left)))
        let mismatch = Accessory(.advertisement(sample, pairing: pairing(right)))
        expectNoDifference(match.name, left)
        expectNoDifference(match.isPaired, true)
        expectNoDifference(match.isNearby, true)
        expectNoDifference(match.isConnected, false)
        #expect(mismatch.pairing == nil)
        #expect(mismatch.isPaired == nil)
        #expect(mismatch.isConnected == nil)
        #expect(mismatch.name != right)
        expectNoDifference(match.batteries, mismatch.batteries)
        expectNoDifference(match.modelIdentifier?.productID, 8_212)
        expectNoDifference(match.kind, .headphones)
    }

    private let now = ContinuousClock().systemEpoch
    private let options = BluetoothPeripheral.ScanOptions(lifetime: .seconds(30), minimumSignal: -80, switchingMargin: 10)

    @Test func anAddressAloneCanClaimAPairing() {
        var scan = BluetoothPeripheral.Scan(options)
        let device = pairing(left)
        let (unknown, other, matching) = (advertisement(peripheral()), advertisement(peripheral(at: right)), advertisement(peripheral(at: left)))
        _ = scan.receive(.paired([device]), at: now)
        let seen = [unknown, other, matching].map { sample in scan.receive(.advertised(sample), at: now) }
        expectNoDifference(seen, [[.success(.discovered(unknown, pairing: nil))], [.success(.discovered(other, pairing: nil))], [.success(.discovered(matching, pairing: device))]])
    }

    @Test func aPairingChangeReconcilesTheExistingAdvertisementWithoutAnotherBroadcast() {
        var scan = BluetoothPeripheral.Scan(options)
        let (device, sample) = (pairing(left), advertisement(peripheral(at: left)))
        expectNoDifference(scan.receive(.advertised(sample), at: now), [.success(.discovered(sample, pairing: nil))])
        expectNoDifference(scan.receive(.paired([device]), at: now), [.success(.discovered(sample, pairing: device))])
        expectNoDifference(scan.receive(.paired([device, pairing(right)]), at: now), [])
        expectNoDifference(scan.receive(.paired([]), at: now), [.success(.discovered(sample, pairing: nil))])
    }

    @Test func ambiguousPairingsNeverSelectAnOwner() {
        var scan = BluetoothPeripheral.Scan(options)
        let sample = advertisement(peripheral(at: left))
        _ = scan.receive(.paired([pairing(left), pairing(left, product: 8_228)]), at: now)
        expectNoDifference(scan.receive(.advertised(sample), at: now), [.success(.discovered(sample, pairing: nil))])
    }

    @Test func onePeerCanReportALidChangeWithoutAChargeChange() {
        var scan = BluetoothPeripheral.Scan(options)
        let device = peripheral()
        let observations = [UInt8(0), 8].map { lid in
            BluetoothPeripheral.Advertisement(device, data: [CBAdvertisementDataManufacturerDataKey: payload(status: 0x24, lid: lid)], rssi: -50, observedAt: .testEpoch)
        }
        let told = observations.flatMap { sample in scan.receive(.advertised(sample), at: now) }
        expectNoDifference(told, observations.map { .success(.discovered($0, pairing: nil)) })
    }

    @Test func onlyAliasesOfOneAddressCompeteBySignal() {
        var scan = BluetoothPeripheral.Scan(options)
        let alias = peripheral(at: left)
        let (faint, first) = (advertisement(peripheral(), rssi: -81), advertisement(peripheral(at: left), rssi: -60))
        let (close, closer) = (advertisement(alias, rssi: -51), advertisement(alias, rssi: -50))
        let other = advertisement(peripheral(at: right), rssi: -80)
        let told = [faint, first, close, other, closer].map { sample in scan.receive(.advertised(sample), at: now) }
        expectNoDifference(told, [[], [.success(.discovered(first, pairing: nil))], [], [.success(.discovered(other, pairing: nil))], [.success(.discovered(closer, pairing: nil))]])
    }

    @Test func sameModelPeersExpireIndependentlyAndSilentRepeatsExtendOnlyTheirOwnDeadline() {
        var scan = BluetoothPeripheral.Scan(options)
        let (first, second) = (advertisement(peripheral()), advertisement(peripheral()))
        _ = scan.receive(.advertised(first), at: now)
        expectNoDifference(scan.receive(.advertised(second), at: now + .seconds(10)), [.success(.discovered(second, pairing: nil))])
        expectNoDifference(scan.receive(.advertised(first), at: now + .seconds(20)), [])
        #expect(scan.expiry == now + .seconds(40))
        expectNoDifference(scan.receive(.elapsed, at: now + .seconds(40)), [.success(.lost(second))])
        expectNoDifference(scan.receive(.elapsed, at: now + .seconds(50)), [.success(.lost(first))])
        #expect(scan.expiry == nil)
    }

    @Test func batteryServiceDataNeedsNeitherAModelNorAPairing() {
        var scan = BluetoothPeripheral.Scan(options)
        let data = [BluetoothServiceID.battery.uuid: Data([0x02, 0x21, 0x00, 70])]
        let sample = BluetoothPeripheral.Advertisement(peripheral(), data: [CBAdvertisementDataServiceDataKey: data], rssi: -64, observedAt: .testEpoch)
        expectNoDifference(scan.receive(.advertised(sample), at: now), [.success(.discovered(sample, pairing: nil))])
        expectNoDifference(Accessory(.advertisement(sample)).batteries.map(\.level), [70])
    }

    @Test func serviceDataReplacesOnlyTheEarbudItIdentifies() {
        let status = Data([0x03, 0x21, 0x00, 0x0D, 0x01, 73])
        let values: [String: Any] = [CBAdvertisementDataManufacturerDataKey: payload(), CBAdvertisementDataServiceDataKey: [BluetoothServiceID.battery.uuid: status]]
        let sample = BluetoothPeripheral.Advertisement(peripheral(), data: values, rssi: -50, observedAt: .testEpoch)
        let accessory = Accessory(.advertisement(sample))
        expectNoDifference(accessory.batteries.map(\.level), [73, 100, 40])
        expectNoDifference(accessory.batteries.map(\.resolution), [1, 10, 10])
        expectNoDifference(accessory.batteries.map(\.observedAt), [.testEpoch, .testEpoch, .testEpoch])
        expectNoDifference(accessory.transports, [.bluetoothLE])
        #expect(accessory.isConnected == nil)
    }

    @Test func anAbsentEarbudWithdrawsOnlyItsOwnProximityLevel() {
        let status = Data([0x01, 0, 0, 0x0E, 0x01])
        let values: [String: Any] = [CBAdvertisementDataManufacturerDataKey: payload(), CBAdvertisementDataServiceDataKey: [BluetoothServiceID.battery.uuid: status]]
        let sample = BluetoothPeripheral.Advertisement(peripheral(), data: values, rssi: -50)
        expectNoDifference(Accessory(.advertisement(sample)).batteries.map(\.part), [.left, .chargingCase])
    }

    @Test func aFailedPairingInventoryWithdrawsTheAssociationUntilRecovery() {
        var scan = BluetoothPeripheral.Scan(options)
        let (device, sample) = (pairing(left), advertisement(peripheral(at: left)))
        _ = scan.receive(.paired([device]), at: now)
        _ = scan.receive(.advertised(sample), at: now)
        let unavailable = HostError.bluetoothUnavailable(.poweredOff)
        expectNoDifference(scan.receive(.unavailable(unavailable), at: now), [.success(.discovered(sample, pairing: nil)), .failure(unavailable)])
        expectNoDifference(scan.receive(.paired([device]), at: now), [.success(.discovered(sample, pairing: device))])
    }

    @Test func aFailedScanEndsEveryPresenceBesideItsFailure() {
        var scan = BluetoothPeripheral.Scan(options)
        let sample = advertisement(peripheral())
        _ = scan.receive(.advertised(sample), at: now)
        expectNoDifference(scan.receive(.failed(.absent(.bluetooth)), at: now), [.success(.lost(sample)), .failure(.absent(.bluetooth))])
    }
}
