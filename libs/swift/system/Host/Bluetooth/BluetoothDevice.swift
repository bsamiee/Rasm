private import AsyncAlgorithms
internal import Concurrency
private import CoreBluetooth
private import Encoding
public import Foundation
public import IOBluetooth
private import MacOSSPI
internal import MemberwiseInit
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.internal, optionalsDefaultNil: true) public struct BluetoothDevice: Hashable, Identifiable, Sendable {
    public struct Address: Hashable, Codable, Sendable {
        private static let byteCount = MemoryLayout<BluetoothDeviceAddress>.size

        public let bytes: Data

        public init?(_ text: String) {
            let separator: Character = text.contains(":") ? ":" : "-"
            let octets = text.split(separator: separator, maxSplits: Self.byteCount, omittingEmptySubsequences: false)
            let grouped = octets.count == Self.byteCount && octets.allSatisfy { $0.utf8.count == 2 }
            do { try self.init(bytes: Data(hexEncoded: grouped ? String(octets.joined()) : text), codingPath: []) } catch { return nil }
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let container = try decoder.singleValueContainer()
            try self.init(bytes: container.decode(Data.self), codingPath: container.codingPath)
        }

        private init(bytes: Data, codingPath: [any CodingKey]) throws(DecodingError) {
            try DecodingError.require(
                bytes.count == Self.byteCount && bytes.contains { $0 != .min } && bytes.contains { $0 != .max },
                .dataCorrupted(.init(codingPath: codingPath, debugDescription: "Expected a usable \(Self.byteCount)-byte Bluetooth address")))
            self.bytes = bytes
        }

        public func encode(to encoder: any Encoder) throws(any Error) {
            var container = encoder.singleValueContainer()
            try container.encode(bytes)
        }
    }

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

    public struct Classification: Hashable, Sendable {
        @MemberwiseInit(.public) public struct Services: OptionSet, Hashable, Sendable {
            public static let limitedDiscoverable = Self(rawValue: kBluetoothServiceClassMajorLimitedDiscoverableMode)
            public static let positioning = Self(rawValue: kBluetoothServiceClassMajorPositioning)
            public static let networking = Self(rawValue: kBluetoothServiceClassMajorNetworking)
            public static let rendering = Self(rawValue: kBluetoothServiceClassMajorRendering)
            public static let capturing = Self(rawValue: kBluetoothServiceClassMajorCapturing)
            public static let objectTransfer = Self(rawValue: kBluetoothServiceClassMajorObjectTransfer)
            public static let audio = Self(rawValue: kBluetoothServiceClassMajorAudio)
            public static let telephony = Self(rawValue: kBluetoothServiceClassMajorTelephony)
            public static let information = Self(rawValue: kBluetoothServiceClassMajorInformation)

            public let rawValue: Int
        }

        @MemberwiseInit(.public) public struct Peripheral: OptionSet, Hashable, Sendable {
            public static let keyboard = Self(rawValue: kBluetoothDeviceClassMinorPeripheral1Keyboard)
            public static let pointing = Self(rawValue: kBluetoothDeviceClassMinorPeripheral1Pointing)

            public let rawValue: Int
        }

        @MemberwiseInit(.public) public struct Imaging: OptionSet, Hashable, Sendable {
            public static let display = Self(rawValue: kBluetoothDeviceClassMinorImaging1Display)
            public static let camera = Self(rawValue: kBluetoothDeviceClassMinorImaging1Camera)
            public static let scanner = Self(rawValue: kBluetoothDeviceClassMinorImaging1Scanner)
            public static let printer = Self(rawValue: kBluetoothDeviceClassMinorImaging1Printer)

            public let rawValue: Int
        }

        private static let headsetServices = Set([kBluetoothSDPUUID16ServiceClassHeadset, kBluetoothSDPUUID16ServiceClassHeadset_HS].compactMap(\.serviceID))

        public let classOfDevice: BluetoothClassOfDevice?
        public let serviceClassIDs: Set<BluetoothServiceID>?
        public let major: Int?
        public let minor: Int?
        public let services: Services?
        public let peripheral: Peripheral?
        public let imaging: Imaging?

        public init(classOfDevice: BluetoothClassOfDevice? = nil, serviceClassIDs: Set<BluetoothServiceID>? = nil) {
            let code = classOfDevice == 0 ? nil : classOfDevice
            self.classOfDevice = code
            self.serviceClassIDs = serviceClassIDs
            switch code {
            case let raw? where raw & 0xFF00_0003 == 0:
                let major = Int(raw >> 8) & 0x1F
                let detail = Int(raw >> 2) & 0x3F
                let peripheral = major == kBluetoothDeviceClassMajorPeripheral ? Peripheral(rawValue: detail & kBluetoothDeviceClassMinorPeripheral1Combo) : nil
                let imaging = major == kBluetoothDeviceClassMajorImaging ? Imaging(rawValue: detail).intersection([.display, .camera, .scanner, .printer]) : nil
                self.major = major
                self.peripheral = peripheral
                self.imaging = imaging
                minor = detail & ~(peripheral?.rawValue ?? imaging?.rawValue ?? 0)
                services = Services(rawValue: Int(raw >> 13))
            default: (major, minor, services, peripheral, imaging) = (nil, nil, nil, nil, nil)
            }
        }

        public func matches(major: Int, minor: Int? = nil, services: Services = []) -> Bool {
            self.major == major && (minor == nil || self.minor == minor) && self.services?.isSuperset(of: services) == true
        }

        public func offers(_ service: SDPServiceClasses) -> Bool? { serviceClassIDs.flatMap { classes in service.serviceID.map(classes.contains) } }

        public var kind: DeviceModel.Category? {
            switch (major, minor) {
            case (kBluetoothDeviceClassMajorComputer?, _): .other
            case (kBluetoothDeviceClassMajorPhone?, _): .phone
            case (kBluetoothDeviceClassMajorWearable?, kBluetoothDeviceClassMinorWearableWristWatch?): .watch
            case (kBluetoothDeviceClassMajorAudio?, kBluetoothDeviceClassMinorAudioLoudspeaker?): .speaker
            case (kBluetoothDeviceClassMajorAudio?, let detail?)
            where [kBluetoothDeviceClassMinorAudioHeadphones, kBluetoothDeviceClassMinorAudioHeadset, kBluetoothDeviceClassMinorAudioHandsFree].contains(detail): .headphones
            case (kBluetoothDeviceClassMajorPeripheral?, _):
                switch (minor, peripheral) {
                case (kBluetoothDeviceClassMinorPeripheral2Gamepad?, _), (kBluetoothDeviceClassMinorPeripheral2Joystick?, _): .controller
                case (_, let flags?) where flags.contains(.keyboard): .keyboard
                case (_, .pointing?): .mouse
                default: nil
                }
            case (nil, _), (kBluetoothDeviceClassMajorMiscellaneous?, _), (kBluetoothDeviceClassMajorUnclassified?, _),
                (kBluetoothDeviceClassMajorAudio?, kBluetoothDeviceClassMinorAudioUnclassified?):
                serviceClassIDs?.isDisjoint(with: Self.headsetServices) == false ? .headphones : nil
            default: nil
            }
        }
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
    public let firmwareVersion: String?
    public let isClassicPaired: Bool?
    public let isLowEnergyPaired: Bool?
    public let rssi: Int?
    let pairing: Pairing?

    public var address: Address? { Address(id) }
    public var canSetConnected: Bool { isClassicPaired ?? (isLowEnergyPaired != true) }
}

extension BluetoothDevice {
    init(_ device: sending IOBluetoothDevice, id: String) {
        let records = (device.services as? [IOBluetoothSDPServiceRecord])?.map { (record: $0, classes: $0.serviceClassIDs) }
        let identifiers = records?.compactMap { record, classes in Self.deviceIdentification.map(classes.contains) == true ? record : nil } ?? []
        let primary = identifiers.count > 1 ? identifiers.filter(\.isPrimary) : identifiers
        let identification = Identification.read(primary.count == 1 ? primary.first : nil, from: device)
        let connected = device.isConnected()
        let signal = connected ? device.rawRSSI() : nil
        self.init(
            id: id, name: device.name, isConnected: connected, classification: Classification(classOfDevice: device.classOfDevice, serviceClassIDs: records.map { Set($0.lazy.flatMap(\.classes)) }),
            vendorID: identification.vendor, productID: identification.product, vendorIDSource: identification.source, productVersion: identification.version,
            firmwareVersion: device.firmwareVersion.flatMap { $0.isEmpty ? nil : $0 }, isClassicPaired: device.isBRPaired?.boolValue, isLowEnergyPaired: device.isLEPaired?.boolValue,
            rssi: signal.flatMap { $0 == BluetoothHCIRSSIValue.max ? nil : Int($0) }, pairing: Pairing(device))
    }

    // --- [READINGS] ---------------------------------------------------------------------

    public static func paired() async throws(HostError) -> [Self] { try await BluetoothLinks.shared.inventory() }
    public static func linkChanges() -> some AsyncSequence<Result<[Self], HostError>, Never> & Sendable { PerIterator(iterator: { BluetoothLinks.shared.linkChanges().makeAsyncIterator() }) }

    public func audioDevice(for route: AudioDevice.Route) async throws(HostError) -> AudioDevice? { try await BluetoothLinks.shared.audioDevice(for: route, id: id, matching: pairing) }

    public func audioDeviceChanges(for route: AudioDevice.Route) -> some AsyncSequence<Result<AudioDevice?, HostError>, Never> & Sendable {
        let inventories = AudioSystem.shared.observations(of: .devices, reading: .selection(route)) { system throws(HostError) in try system.allDevices().map(\.target) }
        return inventories.map { inventory -> Result<AudioDevice?, HostError> in
            switch inventory {
            case .failure(let error): .failure(error)
            case .success: await Result { () async throws(HostError) in try await audioDevice(for: route) }
            }
        }.removeDuplicates { previous, current in previous.map { $0?.target } == current.map { $0?.target } }
    }

    public func audioChanges(for route: AudioDevice.Route) -> some AsyncSequence<Result<Accessory?, HostError>, Never> & Sendable {
        PerIterator {
            ThrowingStream<Result<Accessory?, HostError>, Never> { output in
                await audioDeviceChanges(for: route).forEachLatest { result in
                    switch result {
                    case .failure(let error): output.yield(.failure(error))
                    case .success(nil): output.yield(.success(nil))
                    case .success(let endpoint?):
                        output.yield(.success(Accessory(endpoint: endpoint, pairing: self)))
                        let changes = combineLatest(endpoint.listeningChanges(), endpoint.earPlacementChanges())
                        await changes.prefix { _ in !Task.isCancelled }.forEach { listening, placement in
                            output.yield(.success(Accessory(endpoint: endpoint, pairing: self, listening: listening, placement: placement)))
                        }
                    }
                }
            }
        }
    }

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

        func identifier(_ value: NSNumber?, source: UInt16? = nil) -> UInt16? {
            switch (source, value?.uint16Value) {
            case (nil, UInt16.min?), (nil, UInt16.max?): nil
            case (_, let id): id
            }
        }

        func pnp() -> Self {
            let source = identifier(device.pnpVendorIDSource)
            return Self(
                vendor: vendor(identifier(device.pnpVendorID, source: source)), product: identifier(device.pnpProductID, source: source), source: source,
                version: identifier(device.pnpVersion, source: source))
        }

        let cached = Self(
            vendor: vendor(record?.number(kBluetoothSDPAttributeDeviceIdentifierVendorID)), product: record?.number(kBluetoothSDPAttributeDeviceIdentifierProductID),
            source: record?.number(kBluetoothSDPAttributeDeviceIdentifierVendorIDSource), version: record?.number(kBluetoothSDPAttributeDeviceIdentifierVersion))
        return cached.preferringComplete(over: pnp().preferringComplete(over: Self(vendor: identifier(device.vendorID), product: identifier(device.productID), source: nil, version: nil)))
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

extension IOBluetoothSDPUUID {
    var serviceID: BluetoothServiceID? {
        switch length {
        case MemoryLayout<BluetoothSDPUUID16>.size, MemoryLayout<BluetoothSDPUUID32>.size, MemoryLayout<UInt128>.size: BluetoothServiceID(CBUUID(data: Data(referencing: self)))
        default: nil
        }
    }
}

extension SDPServiceClasses { var serviceID: BluetoothServiceID? { BluetoothSDPUUID16(exactly: rawValue).flatMap { IOBluetoothSDPUUID(uuid16: $0)?.serviceID } } }
