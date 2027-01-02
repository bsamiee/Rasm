private import Algorithms
private import Concurrency
public import CoreHID
private import Encoding
public import Foundation
public import Host
private import MemberwiseInit
public import Tagged

private import struct os.OSAllocatedUnfairLock

// --- [TYPES] ---------------------------------------------------------------------------

public struct DeviceInventory<ID: Codable & Hashable & Sendable>: Sendable {
    public struct Interface: Sendable {
        public let registryID: UInt64
        public let connectionID: HIDConnection.ID
        public let descriptor: HIDConnection.Descriptor
        public let usages: [HIDConnection.Element.ID: HIDUsage]
        public fileprivate(set) var serviceIDs: Set<UInt64>
        public let position: UInt8?
        fileprivate let recipient: OSAllocatedUnfairLock<ID>
        public var owner: ID { recipient.withLock { $0 } }
    }

    public struct Hardware: Sendable {
        public let device: HIDPP.Device
        public var hosts: HIDPP.Hosts?
        public var onboard: HIDPP.Onboard?
        public var switching = false
    }

    public struct Entry: Identifiable, Sendable {
        public fileprivate(set) var record: Accessory.Record<ID>
        public fileprivate(set) var interfaces: [HIDDiscovery.Attachment.ID: Interface] = [:]
        public fileprivate(set) var pairing: BluetoothDevice?
        public fileprivate(set) var mobile: (udid: String, accessory: Accessory)?
        public fileprivate(set) var gatt: UUID?
        public fileprivate(set) var power: PowerSources.Reading.Identity?
        public fileprivate(set) var advertisement: BluetoothPeripheral.Advertisement?
        public fileprivate(set) var firmware: HIDPP.Firmware.Revision?
        public var hardware: Hardware?
        public var output: Accessory?

        public init(_ record: Accessory.Record<ID>) { self.record = record }

        public var id: ID { record.id }
        public var kind: DeviceModel.Category { record.kind }
        public var model: DeviceModel.Identifier? { record.model }
        public var isBuiltIn: Bool { record.isBuiltIn }
        public var isPointing: Bool { kind == .mouse || kind == .trackpad }
        public var lastSeen: Date? { record.lastSeen }
        public var firmwareVersion: String? { firmware?.description ?? pairing?.firmwareVersion }
        public var isPaired: Bool { pairing != nil }
        public var isConnected: Bool { connection == .connected }
        public var connection: Accessory.Connection {
            let linked = kind == .mac || !interfaces.isEmpty || pairing?.isConnected == true || gatt != nil || mobile?.accessory.isConnected == true
            return .init(connected: linked, nearby: mobile != nil || power != nil || advertisement != nil)
        }

        public var proximity: BluetoothPeripheral.Proximity? { advertisement?.proximity }
        public var isWorn: Bool? { output?.earPlacement?.status?.success?.isWorn ?? proximity?.placement.isWorn }
        public var audioLink: BluetoothDevice? { pairing.flatMap { kind.isAudio && $0.isConnected ? $0 : nil } }
        public var endpoint: AudioDevice? { output?.endpoint }
        public var listening: AudioDevice.Listening? { output?.listening }
        public var serviceIDs: Set<UInt64> { Set(interfaces.values.flatMap(\.serviceIDs)) }
        public var registryIDs: Set<UInt64> { Set(interfaces.values.filter { $0.position == nil }.map(\.registryID)) }
        public var usages: [HIDConnection.Element.ID: HIDUsage] { Dictionary(interfaces.values.flatMap { $0.usages.map { ($0.key, $0.value) } }, uniquingKeysWith: { first, _ in first }) }
        public var descriptors: [HIDConnection.ID: HIDConnection.Descriptor] { Dictionary(interfaces.values.map { ($0.connectionID, $0.descriptor) }, uniquingKeysWith: { first, _ in first }) }

        public mutating func link(_ current: BluetoothDevice?) {
            output = current?.isConnected == true && current?.id == pairing?.id ? output : nil
            pairing = current
        }

        public mutating func seen(since previous: Accessory.Connection?, at date: Date = .now) {
            let changed = connection != previous && connection != .away
            record.lastSeen = [changed ? date : nil, record.history.lastObservation, advertisement?.observedAt, lastSeen].compactMap(\.self).max()
        }

        public mutating func setServices(_ services: Set<UInt64>, for attachment: HIDDiscovery.Attachment.ID) {
            let direct = interfaces[attachment]?.position == nil
            interfaces[attachment]?.serviceIDs = direct ? services : []
        }

        fileprivate mutating func absorb(_ other: Self) {
            record.merge(other.record)
            let owner = id
            other.interfaces.values.forEach { $0.recipient.withLock { $0 = owner } }
            interfaces.merge(other.interfaces, uniquingKeysWith: { existing, _ in existing })
            hardware = hardware ?? other.hardware
            firmware = firmware ?? other.firmware
            mobile = mobile ?? other.mobile
            power = power ?? other.power
            gatt = gatt ?? other.gatt
            advertisement = [advertisement, other.advertisement].compactMap(\.self).max { $0.observedAt < $1.observedAt }
            pairing = pairing ?? other.pairing
            output = output ?? other.output
        }
    }

    @MemberwiseInit(.private, optionalsDefaultNil: true) public struct Observation: Sendable {
        private let identities: Set<Accessory.Identity>
        private let kind: DeviceModel.Category
        private let name: String?
        private let model: DeviceModel.Identifier?
        private let code: String?
        @Init(default: false) private let builtIn: Bool
        private let registryID: UInt64?
        private let peer: BluetoothPeripheral?
        private let power: PowerSources.Reading.Identity?
        @Init(default: [:]) private let samples: [Battery.Source: [BatteryLevel]]
        private let receivedAt: ContinuousClock.Instant?
        private let apply: (@Sendable (inout Entry) -> Void)?

        public init(identities: Set<Accessory.Identity>, category: DeviceModel.Category, title: String? = nil, model: DeviceModel.Identifier? = nil, code: String? = nil, builtIn: Bool = false) {
            self.init(identities: identities, kind: category, name: title, model: model, code: code, builtIn: builtIn)
        }

        public init(_ accessory: Accessory, recordingBattery: Bool = true) {
            let peer: BluetoothPeripheral?
            let power: PowerSources.Reading.Identity?
            let apply: (@Sendable (inout Entry) -> Void)?
            switch accessory.source {
            case .connected(let device): (peer, power, apply) = (device, nil, { $0.gatt = device.id })
            case .advertisement(let sample, _): (peer, power, apply) = (sample.peripheral, nil, { $0.advertisement = sample })
            case .mobile(let device): (peer, power, apply) = (nil, nil, { $0.mobile = (device.udid, accessory) })
            case .bluetooth(let device): (peer, power, apply) = (nil, nil, { $0.link(device) })
            case .group(let group): (peer, power, apply) = (nil, group.primary.identity, { $0.power = group.primary.identity })
            case .power(let reading): (peer, power, apply) = (nil, reading.identity, { $0.power = reading.identity })
            case .audio: (peer, power, apply) = (nil, nil, { $0.output = accessory })
            case .proximity: (peer, power, apply) = (nil, nil, nil)
            }
            self.init(
                identities: accessory.identities, kind: accessory.kind ?? .other, name: accessory.name, model: accessory.modelIdentifier, code: accessory.modelCode, peer: peer, power: power,
                samples: recordingBattery ? accessory.batterySource.map { [$0: accessory.batteries] } ?? [:] : [:], apply: apply)
        }

        public init(_ connection: HIDConnection, usages: [HIDConnection.Element.ID: HIDUsage], services: Set<UInt64>, categories: [DeviceModel.Category]) {
            let descriptor = connection.descriptor
            self.init(
                identities: descriptor.identities, kind: categories.first(where: descriptor.categories.contains) ?? .other, name: descriptor.product, model: descriptor.model,
                builtIn: descriptor.isBuiltIn == true, registryID: connection.attachment.registryID
            ) { entry in entry.attach(connection, usages: usages, services: services, position: nil) }
        }

        public init(
            _ device: HIDPP.Device, slot: HIDPP.Slot?, services: Set<UInt64>, categories: [DeviceModel.Category], timeout: Duration, retries: UInt = 0, isolation _: isolated (any Actor)? = #isolation,
            onFailure: (DeviceError) -> Void
        ) async throws(DeviceError) {
            func value<Value>(_ result: Result<Value, DeviceError>) -> Value? {
                switch result {
                case .success(let value): return value
                case .failure(let error) where error.isMissingFeature: return nil
                case .failure(let error):
                    onFailure(error)
                    return nil
                }
            }
            let (info, labels, charge, hosts, firmware, onboard) = try await device.read(
                HIDPP.identity, HIDPP.names, HIDPP.unifiedBattery, HIDPP.hosts, HIDPP.firmware, HIDPP.onboardProfiles, timeout: timeout, retries: retries)
            try DeviceError.checkCancellation()
            let (identity, names, battery) = (value(info), value(labels), value(charge))
            let unit = identity?.unit ?? device.pairingUnit.flatMap(value) ?? nil
            let serial = identity?.serialNumber.flatMap(value) ?? nil
            let hardware = Hardware(device: device, hosts: value(hosts), onboard: value(onboard))
            let revision = value(firmware)?.compactMap(value).first(where: \.isActive)?.revision
            let physical = slot == nil ? device.connection.descriptor : nil
            let model = unit.flatMap { DeviceModel.Identifier(vendorID: $0.vendorID, productID: $0.modelIDs.first.map(UInt32.init)) }
            let identifiers: [Accessory.Identity?] = [unit.map { .unit(vendor: $0.vendorID, products: $0.modelIDs, serial: $0.id) }, serial.map(Accessory.Identity.hardwareSerial)]
            let name = names.flatMap { [$0.friendly, $0.marketing, $0.defaultName].firstNonNil { value($0).flatMap { $0.isEmpty ? nil : $0 } } } ?? slot?.name.flatMap(value)
            self.init(
                identities: (physical?.identities ?? []).union(identifiers.compactMap(\.self)), kind: names?.category ?? physical.flatMap { categories.first(where: $0.categories.contains) } ?? .other,
                name: name ?? physical?.product, model: model ?? physical?.model, builtIn: physical?.isBuiltIn == true, registryID: physical.map { _ in device.connection.attachment.registryID },
                samples: [.hidpp: [battery?.status.reading()].compactMap(\.self)], receivedAt: battery?.reading.receivedAt
            ) { entry in
                entry.attach(device.connection, usages: [:], services: services, position: slot?.position)
                entry.hardware = hardware
                entry.firmware = revision ?? entry.firmware
                entry.record.model = model ?? entry.model
                entry.record.kind = names?.category ?? entry.kind
            }
        }

        fileprivate func matches(_ entry: Entry) -> Bool {
            let advertisement = entry.advertisement?.peripheral
            let related = peer.map { peripheral in
                advertisement?.id == peripheral.id || entry.gatt == peripheral.id || entry.record.identities.contains(.peripheral(peripheral.id))
                    || peripheral.address.map { address in advertisement?.address == address || entry.record.identities.contains(.address(address)) } == true
            }
            return related == true || registryID.map(entry.registryIDs.contains) == true || power.flatMap { entry.power?.matches($0) } == true
        }

        public func resolve(in entries: some Sequence<Entry>, assigning id: @autoclosure () -> ID, using inventory: DeviceInventory, at date: Date = .now) -> (entry: Entry, replaced: [ID]) {
            let candidates = Accessory.Record<ID>.matches(in: entries, by: \.record, identities: identities, including: matches)
            let title = name.flatMap { $0.isEmpty ? nil : $0 }
            var entry = candidates.first ?? Entry(.init(id: id(), identities: identities, kind: kind, title: title ?? String(localized: kind.title), model: model, isBuiltIn: builtIn))
            candidates.dropFirst().forEach { entry.absorb($0) }
            entry.record.update(identities: identities, kind: kind, name: title, model: model, isBuiltIn: builtIn)
            entry.record.code = code ?? entry.record.code
            apply?(&entry)
            let sampled = receivedAt.map { date.addingTimeInterval(ContinuousClock.now.duration(to: $0) / .seconds(1)) } ?? date
            samples.forEach { source, levels in inventory.record(levels, from: source, in: &entry, at: sampled) }
            return (entry, candidates.dropFirst().map(\.id))
        }
    }

    private let retention: TimeInterval
    private let sources: [Battery.Source]

    public init(retaining interval: TimeInterval, preferring sources: [Battery.Source]) {
        retention = interval
        self.sources = sources
    }

    public static func serviceOwners(in entries: some Sequence<Entry>) -> [UInt64: ID] {
        let pairs = entries.flatMap { entry in entry.serviceIDs.filter { $0 != 0 }.map { (service: $0, owner: entry.id) } }
        return Dictionary(grouping: pairs, by: \.service).compactMapValues { rows in rows.count == 1 ? rows.first?.owner : nil }
    }

    public func withdraw(_ attachment: HIDDiscovery.Attachment.ID, from entry: inout Entry) {
        let removed = entry.interfaces.removeValue(forKey: attachment)
        switch (entry.hardware, removed) {
        case (let hardware?, let link?) where hardware.device.target.connectionID == link.connectionID: withdraw(.hidpp, from: &entry)
        case (.some, .some), (nil, _), (_, nil): return
        }
    }

    public func withdraw(_ source: Battery.Source, from entry: inout Entry, at date: Date? = nil) {
        switch source {
        case .gatt: entry.gatt = nil
        case .mobile: entry.mobile = nil
        case .power: entry.power = nil
        case .proximity:
            entry.record.lastSeen = [entry.lastSeen, date, entry.advertisement?.observedAt].compactMap(\.self).max()
            entry.advertisement = nil
        case .hidpp: entry.hardware = nil
        case .service:
            record([], from: source, in: &entry)
            return
        }
        record([], from: source, in: &entry)
    }

    public func record(_ event: HIDConnection.Event, in entry: inout Entry) {
        let target = event.notification?.target ?? event.target
        switch (event.notification?.kind, entry.hardware?.device.target) {
        case (.battery(let charge), let owner?) where target == owner:
            let date = Date.now.addingTimeInterval(ContinuousClock.now.duration(to: event.receivedAt) / .seconds(1))
            record([charge.reading()].compactMap(\.self), from: .hidpp, in: &entry, at: date)
        default: return
        }
    }

    public func record(_ readings: [BatteryLevel], from source: Battery.Source, in entry: inout Entry, at date: Date = .now) {
        entry.record.history.record(readings, from: source, at: date, retaining: retention, preferring: sources)
    }
}

extension DeviceInventory.Entry {
    fileprivate mutating func attach(_ connection: HIDConnection, usages: [HIDConnection.Element.ID: HIDUsage], services: Set<UInt64>, position: UInt8?) {
        let attachment = connection.attachment
        interfaces[attachment.id] = .init(
            registryID: attachment.registryID, connectionID: connection.id, descriptor: connection.descriptor, usages: usages, serviceIDs: position == nil ? services : [], position: position,
            recipient: .init(initialState: id))
    }
}
