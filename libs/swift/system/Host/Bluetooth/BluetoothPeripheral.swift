public import CoreBluetooth
internal import Encoding
public import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct BluetoothServiceID: Hashable, Sendable {
    public static let battery = Self(CBUUID(string: "180F"))

    private let data: Data
    private let nativeHash: Int

    public init(_ uuid: CBUUID) {
        data = uuid.data
        nativeHash = uuid.hash
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.data.count == rhs.data.count ? lhs.data == rhs.data : lhs.uuid == rhs.uuid }

    public func hash(into hasher: inout Hasher) { hasher.combine(nativeHash) }

    public var uuid: CBUUID { CBUUID(data: data) }
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct BluetoothPeripheral: Hashable, Identifiable, Sendable {
    public struct Advertisement: Hashable, Sendable {
        public let peripheral: BluetoothPeripheral
        public let observedAt: Date
        public let rssi: Int?
        public let isConnectable: Bool?
        public let localName: String?
        public let transmitPower: Int?
        public let manufacturerData: Data?
        public let proximity: Proximity?
        public let services: Set<BluetoothServiceID>
        public let overflowServices: Set<BluetoothServiceID>
        public let solicitedServices: Set<BluetoothServiceID>
        public let serviceData: [BluetoothServiceID: Data]
        public let batteryStatus: Result<Battery.Status, HostError>?
        public internal(set) var missed = 0

        init(_ sender: CBPeripheral, data: [String: Any], rssi: NSNumber) {
            func identifiers(_ key: String) -> Set<BluetoothServiceID> { Set((data[key] as? [CBUUID] ?? []).map(BluetoothServiceID.init)) }

            let observedAt = Date.now
            let peripheral = BluetoothPeripheral(sender)
            self.observedAt = observedAt
            self.peripheral = peripheral
            self.rssi = decodedProperty(rssi, as: Int8.self).flatMap { $0 == .max ? nil : Int($0) }
            isConnectable = data[CBAdvertisementDataIsConnectable].flatMap { decodedProperty($0, as: Bool.self) }
            localName = data[CBAdvertisementDataLocalNameKey] as? String
            transmitPower = data[CBAdvertisementDataTxPowerLevelKey].flatMap { decodedProperty($0, as: Int.self) }
            manufacturerData = data[CBAdvertisementDataManufacturerDataKey] as? Data
            proximity = manufacturerData.flatMap(Proximity.init(manufacturerData:))
            services = identifiers(CBAdvertisementDataServiceUUIDsKey)
            overflowServices = identifiers(CBAdvertisementDataOverflowServiceUUIDsKey)
            solicitedServices = identifiers(CBAdvertisementDataSolicitedServiceUUIDsKey)
            let payloads = data[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]
            serviceData = Dictionary(uniqueKeysWithValues: payloads.map { (BluetoothServiceID($0.key), $0.value) })
            batteryStatus = serviceData[.battery].map { data in Result { () throws(HostError) in try peripheral.batteryStatus(from: data, observedAt: observedAt) } }
        }

        public func advertises(_ service: BluetoothServiceID) -> Bool { services.contains(service) || overflowServices.contains(service) || serviceData[service] != nil }
    }

    public let id: UUID
    public let name: String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BluetoothPeripheral {
    init(_ peripheral: CBPeripheral) { self.init(id: peripheral.identifier, name: peripheral.name) }

    public func batteryStatus(from serviceData: Data, observedAt: Date) throws(HostError) -> Battery.Status { try Battery.Status(serviceData, observedAt: observedAt, query: .bluetoothPeripheral(id)) }
}
