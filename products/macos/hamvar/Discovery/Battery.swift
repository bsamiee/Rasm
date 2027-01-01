private import Algorithms
private import Concurrency
private import Encoding
internal import Foundation
internal import Host
internal import IdentifiedCollections
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct Battery: Identifiable, Codable, Equatable, Sendable {
    enum Part: String, Codable, CaseIterable, Sendable {
        case single
        case combined
        case right
        case left
        case enclosure

        var isEarbud: Bool { self == .left || self == .right }
        var rule: Self { isEarbud ? .combined : self }
    }

    enum Source: String, Codable, CaseIterable, Sendable {
        case hidpp
        case mobile
        case power
        case gatt
        case proximity
    }

    struct Alerts: Codable, Equatable, Sendable {
        var low: Double?
        var charged: Double? = 100
    }

    static let retention = Measurement(value: 24, unit: UnitDuration.hours).converted(to: .seconds).value
    let part: Part
    let source: Source
    let date: Date
    let level: Double
    let resolution: Double?
    let charging: Bool?
    var lowWarningLevel: Double?
    var isStale = false
    var id: Part { part }

    static func latest(_ current: Self, _ incoming: Self) -> Self { current.date > incoming.date ? current : incoming }

    private func matches(_ sample: Self) -> Bool {
        source == sample.source && level == sample.level && charging == sample.charging && resolution == sample.resolution && lowWarningLevel == sample.lowWarningLevel
    }

    fileprivate func history(after samples: [Self]) -> [Self]? {
        switch samples.last {
        case _ where isStale: return nil
        case let last? where self == last || date < last.date: return nil
        case nil: return [self]
        case let last?:
            let cutoff = date.addingTimeInterval(-Self.retention)
            let recent = samples.drop { $0.date < cutoff }
            let plateau = recent.count > 1 && recent.suffix(2).allSatisfy(matches)
            return Array(recent.dropLast(plateau || last.date == date ? 1 : 0)) + [self]
        }
    }
}

// --- [READINGS] ------------------------------------------------------------------------

nonisolated extension Device {
    func reading(for part: Battery.Part) -> Battery? {
        let prior = record.samples[part]?.last
        let current = Battery.Source.allCases.firstNonNil { live[$0]?[part] }
        var reading = current ?? prior
        reading?.lowWarningLevel = live[.power]?[part]?.lowWarningLevel ?? current?.lowWarningLevel ?? prior?.lowWarningLevel
        reading?.isStale = current == nil
        return reading
    }

    mutating func receive(_ readings: [Battery], from source: Battery.Source) {
        let previous = live[source] ?? [:]
        let fresh = readings.lazy.filter { $0.source == source && (0...100).contains($0.level) }
        let next = Dictionary(fresh.map { ($0.part, $0) }, uniquingKeysWith: Battery.latest)
        let changed = Set(next.keys).union(previous.keys)
        live[source] = next.isEmpty ? nil : next.mapValues { sample in previous[sample.part].map { Battery.latest($0, sample) } ?? sample }
        let history = changed.compactMap { part -> (Battery.Part, [Battery])? in reading(for: part)?.history(after: record.samples[part] ?? []).map { (part, $0) } }
        record.samples.merge(history, uniquingKeysWith: { _, series in series })
    }
}

nonisolated extension PowerSources.Accessory {
    fileprivate var part: Battery.Part? {
        switch identity.part {
        case .known(.right): .right
        case .known(.left): .left
        case .known(.enclosure): .enclosure
        case .known(.combined): .combined
        case .known(.single), nil: .single
        default: nil
        }
    }

    fileprivate var identities: [Device.Identity] {
        let group = identity.groupIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        let identifier = identity.accessoryIdentifier.flatMap { $0.isEmpty ? nil : $0 }
        let vendor = vendorID.flatMap(UInt32.init(exactly:))
        return [group.map(Device.Identity.group), identifier.map(Device.Identity.accessory), identifier.flatMap(Device.Identity.address(of:)), .serial(hardwareSerialNumber, vendor: vendor)]
            .compactMap(\.self)
    }

    fileprivate func battery(at date: Date) -> Battery? {
        switch (part, capacity) {
        case (let part?, let level?):
            Battery(part: part, source: .power, date: date, level: level * 100, resolution: capacityResolution.map { $0 * 100 }, charging: isCharging, lowWarningLevel: lowWarningLevel)
        default: nil
        }
    }

    fileprivate var model: Device.Model? { .init(vendorID: vendorID.flatMap(UInt32.init(exactly:)), productID: productID.flatMap(UInt32.init(exactly:))) }

    fileprivate var kind: Device.Kind {
        switch category {
        case .known(.headphone), .known(.headset), .known(.audioBatteryCase), .known(.hearingAid): .headphones
        case .known(.keyboard): .keyboard
        case .known(.mouse): .mouse
        case .known(.trackpad): .trackpad
        case .known(.speaker): .speaker
        case .known(.gameController): .controller
        case .known(.watch): .watch
        default: .other
        }
    }
}

extension Devices {
    func observePower() async {
        do {
            try await PowerSources.observations().forEach { sample in
                let sources = self.reading(sample.result)
                let system = sources?.sources.first { $0.type == .internalBattery }?.reading
                system?.issues.forEach(self.report)
                switch self.mac {
                case let row? where system != nil || row.live[.power] != nil: self.update(row.id) { $0.receive([system?.battery(at: sample.observedAt)].compactMap(\.self), from: .power) }
                default: break
                }
                self.receive(sources?.accessoryReadings ?? .unavailable, at: sample.observedAt)
            }
        } catch { report(error) }
    }

    private func receive(_ readings: PowerSources.AccessoryReadings, at date: Date) {
        let (accessories, issues): ([PowerSources.Accessory], [HostError]) =
            switch readings {
            case .unavailable: ([], [])
            case .failed(let error): ([], [error])
            case .read(let sources, let issues): (sources.filter { $0.isPresent != false && $0.part == .combined } + sources.parts, issues)
            }
        Set(issues + accessories.flatMap(\.issues)).forEach(report)
        var groups = Dictionary(grouping: accessories, by: \.identities.first)
        let local = groups.removeValue(forKey: nil) ?? []
        let units = Array(groups.values) + local.filter { $0.identity.sourceID != nil }.map { [$0] }
        let present = Set(
            units.compactMap { parts -> Device.ID? in
                let primary = parts.first { $0.part != .enclosure } ?? parts.first
                return primary.map { source in
                    let identities = Set(parts.flatMap(\.identities))
                    var row = identify(identities, kind: source.kind, name: source.name, model: source.model, power: source.identity)
                    row.power = source.identity
                    row.receive(parts.compactMap { $0.battery(at: date) }, from: .power)
                    publish(row)
                    return row.id
                }
            })
        let departed = all.compactMap { $0.power != nil && !present.contains($0.id) ? $0.id : nil }
        departed.forEach { id in
            update(id) { device in
                device.power = nil
                device.receive([], from: .power)
            }
        }
    }
}
