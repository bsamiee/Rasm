internal import Encoding
internal import Foundation
internal import HIDDevices
internal import Host
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@dynamicMemberLookup nonisolated struct Device: Identifiable, Sendable {
    var entry: DeviceInventory<Tagged<Device, UUID>>.Entry
    var alias: String?

    var id: Tagged<Device, UUID> { entry.id }
    var name: String { alias ?? entry.record.title }
    subscript<Value>(dynamicMember field: KeyPath<DeviceInventory<ID>.Entry, Value>) -> Value { entry[keyPath: field] }

    private var active: DeviceInventory<ID>.Hardware? { entry.hardware.flatMap { $0.switching ? nil : $0 } }
    var hidpp: HIDPP.Device? { active?.device }
    var hosts: HIDPP.Hosts? { active?.hosts }
    var onboard: HIDPP.Onboard? { active?.onboard }
    var isLidClosed: Bool? { entry.proximity?.isLidClosed }
    var canToggleConnection: Bool { connectionTarget != nil }
    var connectionTarget: Bool? {
        switch (entry.hardware?.switching, entry.pairing) {
        case (true?, _), (_, nil): nil
        case (_, let link?) where !entry.kind.isMobile && entry.kind != .mac && link.canSetConnected: !link.isConnected
        case (_, .some): nil
        }
    }

    func reading(for part: BatteryLevel.Part) -> Battery? { entry.record.history.reading(for: part, preferring: Battery.Source.precedence) }
    var batteries: [Battery] { entry.record.history.readings(preferring: Battery.Source.precedence) }
    var battery: Battery? { BatteryLevel.summary(of: batteries, by: \.reading, isStale: \.isStale) }
    var symbol: String { entry.record.symbol() }
    func symbol(for part: BatteryLevel.Part) -> String { entry.record.symbol(for: part) }
}

@DefaultedCodable nonisolated struct DeviceSettings: Equatable, Sendable {
    var pinned: Device.ID?
    var favorite: Device.ID?
    private(set) var names: [Device.ID: String] = [:]
    private var thresholds: [Device.ID: [BatteryLevel.Part: JSONDocument<Battery.Alerts>]] = [:]

    mutating func rename(_ id: Device.ID, to name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        names[id] = title.isEmpty ? nil : title
    }

    mutating func replace(_ prior: Device.ID, with id: Device.ID) {
        let (name, levels) = (names.removeValue(forKey: prior), thresholds.removeValue(forKey: prior) ?? [:])
        names[id] = names[id] ?? name
        let merged = (thresholds[id] ?? [:]).merging(levels, uniquingKeysWith: { kept, _ in kept })
        thresholds[id] = merged.isEmpty ? nil : merged
        favorite = favorite == prior ? id : favorite
        pinned = pinned == prior ? id : pinned
    }

    func alerts(for id: Device.ID, battery: Battery) -> Battery.Alerts { thresholds[id]?[battery.part.rule]?.known ?? Battery.Alerts(low: battery.lowLevel) }

    mutating func setAlerts(_ alerts: Battery.Alerts, for id: Device.ID, part: BatteryLevel.Part) { thresholds[id, default: [:]][part.rule, default: JSONDocument(alerts)].known = alerts }
}
