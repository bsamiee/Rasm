internal import Concurrency
private import Encoding
private import Foundation
internal import IOBluetooth
private import MacOSSPI
internal import MemberwiseInit
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.internal, optionalsDefaultNil: true) public struct BluetoothDevice: Hashable, Identifiable, Sendable {
    final class Pairing: Hashable, Sendable {
        let identity: ObjectIdentifier
        private let owner: Disconnected<IOBluetoothDevice>

        init(_ device: sending IOBluetoothDevice) {
            identity = ObjectIdentifier(device)
            owner = Disconnected(device)
        }

        static func == (lhs: Pairing, rhs: Pairing) -> Bool { lhs.identity == rhs.identity }
        func hash(into hasher: inout Hasher) { hasher.combine(identity) }
    }

    private static let deviceIdentification = kBluetoothSDPUUID16ServiceClassPnPInformation.serviceID

    public let id: String
    public let name: String?
    public let isConnected: Bool
    @Init(default: Classification()) public let classification: Classification
    public let vendorID: UInt16?
    public let productID: UInt16?
    public let vendorIDSource: UInt16?
    public let productVersion: UInt16?
    public let isClassicPaired: Bool?
    public let isLowEnergyPaired: Bool?
    public let rssi: Int?
    let pairing: Pairing?

    public var canSetConnected: Bool { isClassicPaired ?? (isLowEnergyPaired != true) }
}

extension BluetoothDevice {
    init(_ device: sending IOBluetoothDevice, id: String) {
        let records = (device.services as? [IOBluetoothSDPServiceRecord])?.map { (record: $0, classes: $0.serviceClassIDs) }
        let identifiers = records?.compactMap { record, classes in Self.deviceIdentification.map(classes.contains) == true ? record : nil } ?? []
        let primary = identifiers.count > 1 ? identifiers.filter(\.isPrimary) : identifiers
        let identification = Identification.read(primary.count == 1 ? primary.first : nil, from: device)
        var paired = false
        let connected = device.isConnected()
        let signal = connected ? device.rawRSSI() : nil
        self.init(
            id: id, name: device.name, isConnected: connected, classification: Classification(classOfDevice: device.classOfDevice, serviceClassIDs: records.map { Set($0.lazy.flatMap(\.classes)) }),
            vendorID: identification.vendor, productID: identification.product, vendorIDSource: identification.source, productVersion: identification.version,
            isClassicPaired: unsafe device.getBRPaired(&paired) ? paired : nil, isLowEnergyPaired: unsafe device.getLEPaired(&paired) ? paired : nil,
            rssi: signal.flatMap { $0 == BluetoothHCIRSSIValue.max ? nil : Int($0) }, pairing: Pairing(device))
    }

    // --- [READINGS] ---------------------------------------------------------------------

    public static func paired() async throws(HostError) -> [Self] { try await BluetoothLinks.shared.inventory() }
    public static func linkChanges() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable { PerIterator(iterator: { BluetoothLinks.shared.linkChanges().makeAsyncIterator() }) }

    public func audioDevice(for route: AudioDevice.Route) async throws(HostError) -> AudioDevice? { try await BluetoothLinks.shared.audioDevice(for: route, id: id, matching: pairing) }

    // --- [REQUESTS] ---------------------------------------------------------------------

    public func setConnected(_ connected: Bool, until deadline: ContinuousClock.Instant) async throws(HostError) -> Self {
        try await BluetoothLinks.shared.setConnected(connected, id, matching: pairing, until: deadline, clock: ContinuousClock())
    }

    public func forget(until deadline: ContinuousClock.Instant) async throws(HostError) { try await BluetoothLinks.shared.forget(id, matching: pairing, until: deadline, clock: ContinuousClock()) }
}

// --- [DEVICE_IDENTIFICATION] -----------------------------------------------------------

private struct Identification {
    let vendor: UInt16?
    let product: UInt16?
    let source: UInt16?
    let version: UInt16?

    private func preferringComplete(over fallback: @autoclosure () -> Self) -> Self {
        switch (vendor, product) {
        case (.some, .some): return self
        case (nil, nil) where source == nil && version == nil: return fallback()
        default:
            let candidate = fallback()
            return switch (candidate.vendor, candidate.product) {
            case (.some, .some): candidate
            case (nil, nil): self
            default: vendor == nil && product == nil ? candidate : self
            }
        }
    }

    static func read(_ record: IOBluetoothSDPServiceRecord?, from device: IOBluetoothDevice) -> Self {
        func vendor(_ value: UInt16?) -> UInt16? { value == UInt16(kBluetoothCompanyIdentiferInteropIdentifier.rawValue) ? nil : value }

        func identifier(from source: UInt16? = nil, _ read: (inout UInt16) -> Bool) -> UInt16? {
            var value: UInt16 = 0
            return read(&value) && (source != nil || value != 0 && value != UInt16.max) ? value : nil
        }

        func pnp() -> Self {
            let source = identifier { unsafe device.getPnPVendorIDSource(&$0) }
            return Self(
                vendor: vendor(identifier(from: source) { unsafe device.getPnPVendorID(&$0) }), product: identifier(from: source) { unsafe device.getPnPProductID(&$0) }, source: source,
                version: identifier(from: source) { unsafe device.getPnPVersion(&$0) })
        }

        let cached = Self(
            vendor: vendor(record?.number(kBluetoothSDPAttributeDeviceIdentifierVendorID)), product: record?.number(kBluetoothSDPAttributeDeviceIdentifierProductID),
            source: record?.number(kBluetoothSDPAttributeDeviceIdentifierVendorIDSource), version: record?.number(kBluetoothSDPAttributeDeviceIdentifierVersion))
        return cached.preferringComplete(
            over: pnp().preferringComplete(over: Self(vendor: identifier { unsafe device.getVendorID(&$0) }, product: identifier { unsafe device.getProductID(&$0) }, source: nil, version: nil)))
    }
}

extension IOBluetoothSDPServiceRecord {
    fileprivate var serviceClassIDs: [BluetoothServiceID] {
        let attribute = BluetoothSDPServiceAttributeID(kBluetoothSDPAttributeIdentifierServiceClassIDList.rawValue)
        let elements = getAttributeDataElement(attribute)?.getArrayValue() ?? []
        return elements.compactMap { ($0 as? IOBluetoothSDPDataElement)?.getUUIDValue()?.serviceID }
    }

    fileprivate var isPrimary: Bool {
        let id = BluetoothSDPServiceAttributeID(kBluetoothSDPAttributeDeviceIdentifierPrimaryRecord.rawValue)
        let value = getAttributeDataElement(id)
        return value?.getTypeDescriptor() == BluetoothSDPDataElementTypeDescriptor(kBluetoothSDPDataElementTypeBoolean) && value?.getNumberValue()?.boolValue == true
    }

    fileprivate func number(_ id: SDPAttributeDeviceIdentificationRecord) -> UInt16? {
        let element = getAttributeDataElement(BluetoothSDPServiceAttributeID(id.rawValue))
        let unsigned = element?.getTypeDescriptor() == BluetoothSDPDataElementTypeDescriptor(kBluetoothSDPDataElementTypeUnsignedInt)
        let value: NSNumber? = unsigned && element?.getSize() == UInt32(MemoryLayout<UInt16>.size) ? element?.getNumberValue() : nil
        return value.flatMap { decodedProperty($0, as: UInt16.self) }
    }
}
