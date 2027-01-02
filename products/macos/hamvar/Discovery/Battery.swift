private import Algorithms
private import Concurrency
private import Encoding
internal import Foundation
private import HIDDevices
private import HamvarIntents
internal import Host
internal import IdentifiedCollections
internal import Tagged

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Battery {
    var percent: String { fraction.formatted(.percent.precision(.fractionLength(0))) }
    var symbol: String { isCharging == true ? "battery.100percent.bolt" : "battery.100percent" }

    func title(for device: Device) -> String { id.label.map { part in String(localized: "\(device.name) \(String(localized: part.title))") } ?? device.name }
}

nonisolated extension Battery.Source { static let precedence: [Self] = [.hidpp, .mobile, .power, .gatt, .proximity] }

extension Devices {
    func clear(_ source: Battery.Source, at date: Date? = nil, where isLinked: (Device) -> Bool) { update(where: isLinked) { inventory.withdraw(source, from: &$0.entry, at: date) } }

    func observePower() async {
        do throws(HostError) {
            let snapshots = try PowerSources.observations().compactMap { [self] sample in await reading(sample.result).map { ($0, sample.observedAt) } }
            await snapshots.forEach { sources, date in receive(sources, at: date) }
        } catch { session?.report(error) }
    }

    private func receive(_ sources: PowerSources, at date: Date) {
        let battery = sources.sources.first { $0.type == .internalBattery }.map { Accessory(.power($0.reading)) }
        ((battery?.issues ?? []) + sources.accessoryIssues).uniqued().forEach { session?.report($0) }
        let levels = battery?.batteries ?? []
        update(where: { $0.kind == .mac }, { inventory.record(levels, from: .power, in: &$0.entry, at: date) })
        let present = reading(sources.accessoryGroups).map { groups in Set(groups.map { receive(.init(Accessory(.group($0))), at: date).id }) }
        clear(.power) { row in row.power != nil && present?.contains(row.id) == false }
    }
}

nonisolated extension BatteryLevel.Part { var rule: Self { isEarbud ? .combined : self } }
