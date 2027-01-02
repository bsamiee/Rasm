private import CoreAudio
private import Encoding
public import Foundation
private import IOKit.hid
private import IOKit.ps
private import MacOSSPI
private import MemberwiseInit
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct DeviceModel: Hashable, Sendable {
    public enum Category: String, Codable, CaseIterable, Sendable {
        case mac
        case mouse
        case trackpad
        case keyboard
        case headphones
        case phone
        case tablet
        case watch
        case controller
        case speaker
        case other

        public var isAudio: Bool { self == .headphones || self == .speaker }
        public var isMobile: Bool { self == .phone || self == .tablet || self == .watch }

        private var label: (title: LocalizedStringResource, symbol: String) {
            switch self {
            case .mac: ("Mac", "desktopcomputer")
            case .mouse: ("Mouse", "computermouse.fill")
            case .trackpad: ("Trackpad", "rectangle.and.hand.point.up.left")
            case .keyboard: ("Keyboard", "keyboard")
            case .headphones: ("Headphones", "headphones")
            case .phone: ("Phone", "iphone")
            case .tablet: ("Tablet", "ipad")
            case .watch: ("Watch", "applewatch")
            case .controller: ("Controller", "gamecontroller")
            case .speaker: ("Speaker", "hifispeaker")
            case .other: ("Device", "dot.radiowaves.left.and.right")
            }
        }

        public var title: LocalizedStringResource { label.title }
        public var symbol: String { label.symbol }

        fileprivate static let families: [(type: UTType, category: Self)] = [
            ("public.headphones", Self.headphones), ("public.speaker", .speaker), ("com.apple.iphone", .phone), ("com.apple.ipad", .tablet), ("com.apple.watch", .watch), ("com.apple.mac", .mac),
            ("com.apple.magic-mouse", .mouse)
        ].compactMap { identifier, category in UTType(identifier).map { ($0, category) } }
    }

    public struct Identifier: Codable, Hashable, Sendable {
        public let vendorID: UInt32
        public let productID: UInt32

        public init?<ID: BinaryInteger>(vendorID: ID?, productID: ID?) {
            switch (vendorID.flatMap { UInt32(exactly: $0) }, productID.flatMap { UInt32(exactly: $0) }) {
            case (let vendor?, let product?): (self.vendorID, self.productID) = (vendor, product)
            default: return nil
            }
        }

        public var model: DeviceModel? { DeviceModel("\(vendorID):\(productID)", tagClass: "public.bluetooth-vendor-product-id") }
    }

    public let type: UTType
    public var kind: Category? { Category.families.first { type.conforms(to: $0.type) }?.category }
    public var name: String? { type.localizedDescription }

    public init?(code: String?, identifier: Identifier? = nil) {
        switch code.flatMap({ Self($0, tagClass: "com.apple.device-model-code") }) ?? identifier?.model {
        case let model?: self = model
        case nil: return nil
        }
    }

    private init?(_ tag: String, tagClass: String) {
        switch UTType(tag: tag, tagClass: UTTagClass(rawValue: tagClass), conformingTo: nil) {
        case let type? where type.isDeclared: self.type = type
        default: return nil
        }
    }

    public func symbol(for part: BatteryLevel.Part = .single) -> String? {
        let variant: String? =
            switch part {
            case .single, .combined, .position, .service: nil
            case .accessory(let identifier): identifier
            case .left: "left"
            case .right: "right"
            case .chargingCase: "chargingcase"
            }
        return symbolName(of: type, variant: variant, allowingNonVariantMatch: false)
    }
}

@MemberwiseInit(.private, optionalsDefaultNil: true) public struct Accessory: Sendable {
    public enum Connection: Codable, Hashable, Sendable {
        case connected
        case nearby
        case away

        public init(connected: Bool, nearby: Bool) { self = connected ? .connected : nearby ? .nearby : .away }
    }

    public enum Identity: Hashable, Codable, Sendable {
        case computer
        case builtIn(DeviceModel.Category)
        case address(BluetoothDevice.Address)
        case serial(UInt32, String)
        case physical(String)
        case unique(String)
        case unit(vendor: UInt32, products: [UInt16], serial: Data)
        case hardwareSerial(Data)
        case group(String)
        case accessory(String)
        case pairing(String)
        case peripheral(UUID)
        case mobile(String)

        public static func address(of value: String) -> Self? { BluetoothDevice.Address(value).map(Self.address) }

        public static func serial(_ value: String?, vendor: UInt32?) -> Self? {
            switch (vendor, value?.trimmingCharacters(in: .whitespacesAndNewlines)) {
            case (let vendor?, let serial?) where !serial.utf8.allSatisfy({ $0 == UInt8(ascii: "0") }): .serial(vendor, serial)
            default: nil
            }
        }

        fileprivate enum Attribute: Hashable { case unit, hardwareSerial, address, mobile, peripheral, builtIn }

        fileprivate var exclusive: Attribute? {
            switch self {
            case .unit: .unit
            case .hardwareSerial: .hardwareSerial
            case .address: .address
            case .mobile: .mobile
            case .peripheral: .peripheral
            case .builtIn: .builtIn
            default: nil
            }
        }
    }

    public struct Record<ID: Codable & Hashable & Sendable>: Identifiable, Codable, Equatable, Sendable {
        public let id: ID
        public private(set) var identities: Set<Identity>
        private var merged: Set<ID>?
        public var formerIDs: Set<ID> { merged ?? [] }
        public var kind: DeviceModel.Category
        public var title: String
        public var model: DeviceModel.Identifier?
        public private(set) var isBuiltIn: Bool
        public var code: String?
        public var lastSeen: Date?
        public var history = Battery.History()

        public init(id: ID, identities: Set<Identity>, kind: DeviceModel.Category, title: String, model: DeviceModel.Identifier?, isBuiltIn: Bool) {
            (self.id, self.identities, self.kind, self.title, self.model, self.isBuiltIn) = (id, identities, kind, title, model, isBuiltIn)
        }

        private static func compatible(_ identities: Set<Identity>) -> Bool {
            let keys = identities.compactMap(\.exclusive)
            return Set(keys).count == keys.count
        }

        private func accepts(_ incoming: Set<Identity>) -> Bool { Self.compatible(identities.union(incoming)) }

        public static func matches<Row>(in rows: some Sequence<Row>, by record: KeyPath<Row, Self>, identities: Set<Identity>, including related: (Row) -> Bool = { _ in false }) -> [Row] {
            let candidates = rows.filter { row in
                let owner = row[keyPath: record]
                return (!owner.identities.isDisjoint(with: identities) || related(row)) && owner.accepts(identities)
            }
            let evidence = Set(candidates.flatMap { $0[keyPath: record].identities })
            return compatible(evidence) ? candidates : candidates.filter { !identities.isEmpty && $0[keyPath: record].identities == identities }
        }

        package mutating func update(identities: Set<Identity>, kind: DeviceModel.Category, name: String?, model: DeviceModel.Identifier?, isBuiltIn: Bool) {
            self.identities.formUnion(identities)
            self.kind =
                switch (self.kind, kind) {
                case (_, .other): self.kind
                case (.other, _), (.mouse, .trackpad), (_, .phone), (_, .tablet), (_, .watch): kind
                default: self.kind
                }
            self.model = self.model ?? model
            title = name ?? title
            self.isBuiltIn = self.isBuiltIn || isBuiltIn
        }

        package mutating func merge(_ other: Self) {
            merged = formerIDs.union(other.formerIDs).union([other.id]).subtracting([id])
            update(identities: other.identities, kind: other.kind, name: nil, model: other.model, isBuiltIn: other.isBuiltIn)
            lastSeen = [lastSeen, other.lastSeen].compactMap(\.self).max()
            code = code ?? other.code
            history.merge(other.history)
        }

        public func symbol(for part: BatteryLevel.Part = .single) -> String {
            let type = DeviceModel(code: code, identifier: model)
            let fallback = history.parts.contains(where: \.isEarbud) ? "earbuds" : kind.symbol
            return type?.symbol(for: part) ?? (part == .single ? nil : type?.symbol()) ?? fallback
        }
    }

    public enum Source: Sendable {
        case bluetooth(BluetoothDevice)
        case connected(BluetoothPeripheral)
        case advertisement(BluetoothPeripheral.Advertisement, pairing: BluetoothDevice? = nil)
        case proximity(BluetoothPeripheral.Proximity)
        case power(PowerSources.Reading)
        case group(PowerSources.AccessoryGroup)
        case mobile(MobileDevice)
        case audio(AudioDevice)
    }

    public enum Transport: Hashable, Sendable {
        case builtIn
        case bluetooth
        case bluetoothLE
        case usb
        case network
        case serial
        case direct
        case companion
        case aggregate
        case virtual
        case pci
        case fireWire
        case hdmi
        case displayPort
        case airPlay
        case avb
        case thunderbolt
        case continuityCaptureWired
        case continuityCaptureWireless
        case remoteScreen
        case remoteStreaming
        case aid
        case i2c
        case spi
        case iAP
        case spu
        case bluetoothAACP
        case fifo
        case inductiveInBand
        case mobile(Int32)
        case audio(UInt32)
        case power(String)

        init(audio type: UInt32) {
            self =
                switch type {
                case kAudioDeviceTransportTypeBuiltIn: .builtIn
                case kAudioDeviceTransportTypeBluetooth: .bluetooth
                case kAudioDeviceTransportTypeBluetoothLE: .bluetoothLE
                case kAudioDeviceTransportTypeUSB: .usb
                case kAudioDeviceTransportTypeAggregate: .aggregate
                case kAudioDeviceTransportTypeVirtual: .virtual
                case kAudioDeviceTransportTypePCI: .pci
                case kAudioDeviceTransportTypeFireWire: .fireWire
                case kAudioDeviceTransportTypeHDMI: .hdmi
                case kAudioDeviceTransportTypeDisplayPort: .displayPort
                case kAudioDeviceTransportTypeAirPlay: .airPlay
                case kAudioDeviceTransportTypeAVB: .avb
                case kAudioDeviceTransportTypeThunderbolt: .thunderbolt
                case kAudioDeviceTransportTypeContinuityCaptureWired: .continuityCaptureWired
                case kAudioDeviceTransportTypeContinuityCaptureWireless: .continuityCaptureWireless
                case kAudioDeviceTransportTypeRemoteScreen: .remoteScreen
                case kAudioDeviceTransportTypeRemoteStreaming: .remoteStreaming
                default: .audio(type)
                }
        }

        init(power type: String) {
            self =
                switch type {
                case kIOPSInternalType: .builtIn
                case kIOHIDTransportBluetoothValue: .bluetooth
                case kIOHIDTransportBluetoothLowEnergyValue: .bluetoothLE
                case kIOPSUSBTransportType: .usb
                case kIOPSNetworkTransportType: .network
                case kIOPSSerialTransportType: .serial
                case kIOHIDTransportAIDBValue: .aid
                case kIOHIDTransportI2CValue: .i2c
                case kIOHIDTransportSPIValue: .spi
                case kIOHIDTransportIAPValue: .iAP
                case kIOHIDTransportAirPlayValue: .airPlay
                case kIOHIDTransportSPUValue: .spu
                case kIOHIDTransportBTAACPValue: .bluetoothAACP
                case kIOHIDTransportFIFOValue: .fifo
                case kIOHIDTransportVirtualValue: .virtual
                case kIOHIDTransportInductiveInBandValue: .inductiveInBand
                default: .power(type)
                }
        }

        var isLocal: Bool { self == .usb || self == .direct }
        var isBluetooth: Bool { self == .bluetooth || self == .bluetoothLE || self == .bluetoothAACP }
    }

    public let source: Source
    public let pairing: BluetoothDevice?
    public let address: BluetoothDevice.Address?
    public let modelIdentifier: DeviceModel.Identifier?
    public let modelCode: String?
    public let transports: Set<Transport>
    public let isConnected: Bool?
    public let isNearby: Bool?
    public let isAvailable: Bool?
    @Init(default: []) public let batteries: [BatteryLevel]
    public let listening: AudioDevice.Listening?
    public let earPlacement: AudioDevice.EarPlacement?
    @Init(default: []) public let issues: [HostError]
    private let reportedName: String?
    private let category: DeviceModel.Category?

    public init(_ source: Source) {
        switch source {
        case .bluetooth(let device):
            let transports: [Transport?] = [device.isClassicPaired == true ? .bluetooth : nil, device.isLowEnergyPaired == true ? .bluetoothLE : nil]
            self.init(
                source: source, pairing: device, address: device.address, modelIdentifier: device.modelIdentifier, transports: Set(transports.compactMap(\.self)), isConnected: device.isConnected,
                isNearby: device.isConnected ? true : nil, reportedName: device.name, category: device.classification.kind)
        case .connected(let peripheral):
            self.init(
                source: source, address: peripheral.address, transports: [.bluetoothLE], isConnected: true, isNearby: true, batteries: peripheral.batteryServices.batteries, issues: peripheral.issues,
                reportedName: peripheral.name)
        case .advertisement(let sample, let candidate):
            let address = sample.peripheral.address
            let paired = candidate.flatMap { address != nil && $0.address == address ? $0 : nil }
            self.init(
                source: .advertisement(sample, pairing: paired), pairing: paired, address: address, modelIdentifier: paired?.modelIdentifier ?? sample.proximity?.modelIdentifier,
                transports: [.bluetoothLE], isConnected: paired?.isConnected, isNearby: true, batteries: sample.batteries, issues: [sample.batteryStatus?.failure].compactMap(\.self),
                reportedName: paired?.name ?? sample.peripheral.name ?? sample.localName, category: paired?.classification.kind ?? sample.proximity.map { _ in .headphones })
        case .proximity(let proximity):
            self.init(source: source, modelIdentifier: proximity.modelIdentifier, transports: [.bluetoothLE], isNearby: true, batteries: proximity.batteries, category: .headphones)
        case .power(let device): self.init(source: source, primary: device, members: CollectionOfOne(device))
        case .group(let group): self.init(source: source, primary: group.primary, members: group.members)
        case .mobile(let device):
            let links = Set(device.interfaces)
            let local = links.contains(where: \.isLocal)
            self.init(
                source: source, address: device.bluetoothAddress, modelCode: device.modelCode, transports: links, isConnected: local ? true : nil, isNearby: local ? true : nil,
                isAvailable: !links.isEmpty, batteries: [device.power?.battery].compactMap(\.self), issues: device.issues, reportedName: device.name, category: device.category)
        case .audio(let device): self.init(endpoint: device, pairing: nil)
        }
    }

    init(
        endpoint: AudioDevice, pairing: BluetoothDevice?, listening: Result<AudioDevice.Listening?, HostError> = .success(nil), placement: Result<AudioDevice.EarPlacement?, HostError> = .success(nil)
    ) {
        let mode = listening.success ?? nil
        let ears = placement.success ?? nil
        self.init(
            source: .audio(endpoint), pairing: pairing, address: pairing?.address, modelIdentifier: pairing?.modelIdentifier, transports: [.init(audio: endpoint.transportType)],
            isConnected: pairing.map { _ in true }, isNearby: pairing.map { _ in true }, isAvailable: endpoint.isAlive, listening: mode, earPlacement: ears,
            issues: [listening.failure, placement.failure].compactMap(\.self) + (mode?.issues ?? []) + (ears?.issues ?? []), reportedName: endpoint.name, category: pairing?.classification.kind)
    }

    private init(source: Source, primary: PowerSources.Reading, members: some Collection<PowerSources.Reading>) {
        let models = Set(members.compactMap { DeviceModel.Identifier(vendorID: $0.vendorID, productID: $0.productID) })
        let addresses = Set(members.compactMap { $0.identity.accessoryIdentifier.flatMap(BluetoothDevice.Address.init(_:)) })
        self.init(
            source: source, address: addresses.count == 1 ? addresses.first : nil, modelIdentifier: models.count == 1 ? models.first : nil, transports: Set(members.compactMap(\.transport)),
            isAvailable: primary.isPresent, batteries: members.batteries, issues: members.flatMap { $0.issues + $0.combinedParts.flatMap(\.issues) },
            reportedName: primary.name ?? members.lazy.compactMap(\.name).first, category: primary.kind ?? members.lazy.compactMap(\.kind).first)
    }

    public var endpoint: AudioDevice? {
        switch source {
        case .audio(let endpoint): endpoint
        default: nil
        }
    }

    public var batterySource: Battery.Source? {
        switch source {
        case .connected: .gatt
        case .advertisement, .proximity: .proximity
        case .power, .group: .power
        case .mobile: .mobile
        case .bluetooth, .audio: nil
        }
    }

    public var identities: Set<Identity> {
        func facts(_ reading: PowerSources.Reading) -> [Identity] {
            let id = reading.identity
            let vendor = reading.vendorID.flatMap(UInt32.init(exactly:))
            return [
                id.groupIdentifier.map(Identity.group), id.accessoryIdentifier.map(Identity.accessory), id.accessoryIdentifier.flatMap(Identity.address(of:)),
                Identity.serial(reading.hardwareSerialNumber, vendor: vendor)
            ].compactMap(\.self)
        }
        let key = address.map(Identity.address)
        return switch source {
        case .connected(let peripheral): Set([key, .peripheral(peripheral.id)].compactMap(\.self))
        case .mobile(let device): Set([key, .mobile(device.udid)].compactMap(\.self))
        case .group(let group): Set(group.members.flatMap(facts))
        case .power(let reading): Set(facts(reading))
        case .advertisement, .bluetooth, .audio: Set([pairing.map { key ?? .pairing($0.id) }].compactMap(\.self))
        case .proximity: []
        }
    }

    public var isPaired: Bool? { pairing.map { _ in true } }
    public var model: DeviceModel? { DeviceModel(code: modelCode, identifier: modelIdentifier) }
    public var kind: DeviceModel.Category? { model?.kind ?? category }
    public var name: String? { reportedName ?? model?.name }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension BluetoothDevice { fileprivate var modelIdentifier: DeviceModel.Identifier? { .init(vendorID: vendorID, productID: productID) } }

extension BluetoothPeripheral.Proximity { fileprivate var modelIdentifier: DeviceModel.Identifier? { .init(vendorID: Self.vendorID, productID: productID) } }
