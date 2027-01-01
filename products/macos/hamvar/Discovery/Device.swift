internal import CoreHID
internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Host
internal import Tagged

internal import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct Device: Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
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

        var symbol: String {
            switch self {
            case .mac: "desktopcomputer"
            case .mouse: "computermouse.fill"
            case .trackpad: "rectangle.and.hand.point.up.left"
            case .keyboard: "keyboard"
            case .headphones: "headphones"
            case .phone: "iphone"
            case .tablet: "ipad"
            case .watch: "applewatch"
            case .controller: "gamecontroller"
            case .speaker: "hifispeaker"
            case .other: "dot.radiowaves.left.and.right"
            }
        }

        var isAudio: Bool { self == .headphones || self == .speaker }
        var isMobile: Bool { self == .phone || self == .tablet || self == .watch }
    }

    struct Model: Hashable, Codable, Sendable {
        let vendorID: UInt32
        let productID: UInt32

        init?(vendorID: UInt32?, productID: UInt32?) {
            switch (vendorID, productID) {
            case (let vendor?, let product?): (self.vendorID, self.productID) = (vendor, product)
            default: return nil
            }
        }
    }

    enum Connection: String, Codable, Sendable {
        case connected
        case nearby
        case away
    }

    enum Identity: Hashable, Codable, Sendable {
        case computer
        case builtIn(Kind)
        case address(BluetoothDevice.Address)
        case serial(UInt32, String)
        case physical(String)
        case unique(String)
        case unit(HIDPP.Identity.Unit)
        case hardwareSerial(Data)
        case group(String)
        case accessory(String)
        case pairing(String)
        case peripheral(UUID)
        case mobile(String)

        static func address(of value: String) -> Self? { BluetoothDevice.Address(value).map(Self.address) }

        static func serial(_ value: String?, vendor: UInt32?) -> Self? { if let vendor, let value, !value.isEmpty, !value.allSatisfy({ $0 == "0" }) { .serial(vendor, value) } else { nil } }

        func conflicts(with other: Self) -> Bool {
            switch (self, other) {
            case (.unit, .unit), (.hardwareSerial, .hardwareSerial), (.address, .address), (.mobile, .mobile), (.peripheral, .peripheral), (.builtIn, .builtIn): self != other
            default: false
            }
        }
    }

    struct Record: Codable, Equatable, Sendable {
        let id: Tagged<Device, UUID>
        var identities: Set<Identity>
        var kind: Kind
        var title: String
        var model: Model?
        var isBuiltIn: Bool
        var lastSeen: Date?
        var samples: [Battery.Part: [Battery]] = [:]

        func accepts(_ incoming: Set<Identity>) -> Bool { !incoming.contains { fact in !identities.contains(fact) && identities.contains(where: fact.conflicts) } }
    }

    struct Interface: Sendable {
        let registryID: UInt64
        let connectionID: HIDConnection.ID
        let descriptor: HIDConnection.Descriptor
        let usages: [HIDConnection.Element.ID: HIDUsage]
        var serviceIDs: Set<UInt64>
        let position: UInt8?
        var recipient: OSAllocatedUnfairLock<Device.ID>?
    }

    struct Hardware: Sendable {
        let device: HIDPP.Device
        var hosts: HIDPP.Hosts?
        var onboard: HIDPP.Onboard?
        var switching = false
    }

    struct Output: Sendable {
        let endpoint: AudioDevice
        var listening: AudioDevice.Listening?
        var placement: AudioDevice.EarPlacement.Status?
    }

    var record: Record
    var alias: String?
    var interfaces: [HIDDiscovery.Attachment.ID: Interface] = [:]
    var pairing: BluetoothDevice?
    var mobile: MobileDevice?
    var gatt: UUID?
    var power: PowerSources.Accessory.Identity?
    var live: [Battery.Source: [Battery.Part: Battery]] = [:]
    var hardware: Hardware?
    private var active: Hardware? { hardware.flatMap { $0.switching ? nil : $0 } }
    var hidpp: HIDPP.Device? { active?.device }
    var hosts: HIDPP.Hosts? { active?.hosts }
    var onboard: HIDPP.Onboard? { active?.onboard }
    var firmware: String?
    var output: Output?
    var endpoint: AudioDevice? { output?.endpoint }
    var listening: AudioDevice.Listening? { output?.listening }
    var advertisement: BluetoothPeripheral.Advertisement?
    var proximity: BluetoothPeripheral.Proximity? { advertisement?.proximity }

    var id: Tagged<Device, UUID> { record.id }
    var name: String { alias ?? record.title }
    var kind: Kind { record.kind }
    var model: Model? { record.model }
    var isBuiltIn: Bool { record.isBuiltIn }
    var isPointing: Bool { kind == .mouse || kind == .trackpad }
    var lastSeen: Date? { record.lastSeen }
    var isPaired: Bool { pairing != nil }
    var isConnected: Bool { connection == .connected }
    var connection: Connection {
        let linked = kind == .mac || !interfaces.isEmpty || pairing?.isConnected == true || gatt != nil
        let reachable = linked || mobile != nil || power != nil || advertisement != nil
        return linked && !kind.isMobile ? .connected : reachable ? .nearby : .away
    }

    var isLidClosed: Bool?
    var isWorn: Bool? { output?.placement?.isWorn ?? proximity?.placement.isWorn }
    var canToggleConnection: Bool { canSetConnected(pairing?.isConnected != true) }

    func canSetConnected(_ connected: Bool) -> Bool {
        switch kind {
        case _ where hardware?.switching == true: false
        case .mac, .phone, .tablet, .watch: false
        case .keyboard, .mouse, .trackpad: !connected && pairing?.canSetConnected == true
        default: pairing?.canSetConnected == true
        }
    }

    var serviceIDs: Set<UInt64> { Set(interfaces.values.flatMap(\.serviceIDs)) }
    var registryIDs: Set<UInt64> { Set(interfaces.values.compactMap { $0.position == nil ? $0.registryID : nil }) }
    var usages: [HIDConnection.Element.ID: HIDUsage] { Dictionary(uniqueKeysWithValues: interfaces.values.flatMap(\.usages)) }
    var descriptors: [HIDConnection.ID: HIDConnection.Descriptor] { Dictionary(uniqueKeysWithValues: interfaces.values.map { ($0.connectionID, $0.descriptor) }) }

    var batteries: [Battery] { Battery.Part.allCases.compactMap(reading) }
    var battery: Battery? {
        let readings = batteries
        let current = readings.lazy.filter { !$0.isStale }
        let summary = current.first { $0.part == .single || $0.part == .combined }
        let earbuds = current.filter(\.part.isEarbud)
        return summary ?? earbuds.min { candidate, minimum in candidate.level < minimum.level } ?? current.first ?? readings.first
    }

    var symbol: String {
        switch kind {
        case .mac where record.samples[.single] != nil: "macbook"
        case .headphones where proximity != nil || record.samples[.right] != nil || record.samples[.left] != nil: "airpods"
        default: kind.symbol
        }
    }

    mutating func incorporate(_ other: Device) {
        record.identities.formUnion(other.record.identities)
        record.samples.merge(other.record.samples) { current, incoming in (current + incoming).sorted(using: KeyPathComparator(\.date)) }
        record.lastSeen = [lastSeen, other.lastSeen].compactMap(\.self).max()
        record.model = model ?? other.model
        record.isBuiltIn = isBuiltIn || other.isBuiltIn
        record.kind = kind == .other ? other.kind : kind
        let owner = id
        other.interfaces.values.forEach { $0.recipient?.withLock { $0 = owner } }
        interfaces.merge(other.interfaces, uniquingKeysWith: { current, _ in current })
        hardware = hardware ?? other.hardware
        firmware = firmware ?? other.firmware
        mobile = mobile ?? other.mobile
        power = power ?? other.power
        gatt = gatt ?? other.gatt
        advertisement = advertisement ?? other.advertisement
        isLidClosed = isLidClosed ?? other.isLidClosed
        pairing = pairing ?? other.pairing
        output = output ?? other.output
        live.merge(other.live) { current, incoming in current.merging(incoming, uniquingKeysWith: Battery.latest) }
    }
}

@DefaultedCodable nonisolated struct DeviceSettings: Equatable, Sendable {
    enum Menu: Hashable, Codable, Sendable {
        case off
        case lastUsed
        case device(Device.ID)
    }

    var menu = Menu.lastUsed
    var favorite: Device.ID?
    private(set) var names: [Device.ID: String] = [:]
    private var thresholds: [Device.ID: [Battery.Part: JSONDocument<Battery.Alerts>]] = [:]

    mutating func rename(_ id: Device.ID, to name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names[id] = title.isEmpty ? nil : title
    }

    func alerts(for id: Device.ID, battery: Battery) -> Battery.Alerts { thresholds[id]?[battery.part.rule]?.known ?? Battery.Alerts(low: battery.lowWarningLevel) }

    mutating func setAlerts(_ alerts: Battery.Alerts, for id: Device.ID, part: Battery.Part) { thresholds[id, default: [:]][part.rule, default: JSONDocument(alerts)].known = alerts }
}
