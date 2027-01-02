private import Encoding
public import Foundation
private import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct BatteryLevel: Codable, Hashable, Sendable {
    public enum Part: Hashable, Codable, Comparable, Sendable {
        case single
        case combined
        case right
        case left
        case chargingCase
        case accessory(String)
        case position(UInt16)
        case service(BluetoothPeripheral.Battery.ID)

        init(power identifier: String) {
            self =
                switch identifier {
                case "Single": .single
                case "Combined": .combined
                case "Right": .right
                case "Left": .left
                case "Case": .chargingCase
                default: .accessory(identifier)
                }
        }

        public var isEarbud: Bool { self == .left || self == .right }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Status: Codable, Hashable, Sendable {
        public let isCharged: Bool?
        public let isFinishingCharge: Bool?
        public let isOptimizedChargingEngaged: Bool?
        public let isExternallyPowered: Bool?
        public let isChargeCapable: Bool?
        public let timeToEmpty: PowerSources.TimeRemaining?
        public let timeToFullCharge: PowerSources.TimeRemaining?
        public let health: PowerSources.Health?
        public let healthCondition: PowerSources.HealthCondition?
        public let failureModes: [PowerSources.FailureMode]?
        public let hasInternalFailure: Bool?
        public let reportedLevel: BluetoothPeripheral.Battery.Status.Level?
    }

    public static let percentage = 0.0...100.0
    public let part: Part
    public let level: Double
    public let resolution: Double
    public let isCharging: Bool?
    public let status: Status
    public private(set) var lowLevel: Double?
    public private(set) var shutdownLevel: Double?
    public internal(set) var observedAt: Date?

    public init?(
        part: Part, level: Double, maximum: Double = Self.percentage.upperBound, resolution: Double = 1, isCharging: Bool? = nil, lowLevel: Double? = nil, shutdownLevel: Double? = nil,
        observedAt: Date? = nil, status: Status = .init()
    ) {
        func percent(_ value: Double) -> Double { maximum == Self.percentage.upperBound ? value : value / maximum * Self.percentage.upperBound }
        let step = percent(resolution)
        let validWarnings = [lowLevel, shutdownLevel].compactMap(\.self).allSatisfy(Self.percentage.contains)
        switch level {
        case 0... where maximum.isFinite && maximum > 0 && level <= maximum && step > 0 && resolution <= maximum && validWarnings:
            self.part = part
            self.level = percent(level)
            self.resolution = step
            self.isCharging = isCharging
            self.status = status
            self.lowLevel = lowLevel
            self.shutdownLevel = shutdownLevel
            self.observedAt = observedAt
        default: return nil
        }
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let reading = try Self(
            part: values.decode(Part.self, forKey: .part), level: values.decode(Double.self, forKey: .level), resolution: values.decode(Double.self, forKey: .resolution),
            isCharging: values.decodeIfPresent(Bool.self, forKey: .isCharging), lowLevel: values.decodeIfPresent(Double.self, forKey: .lowLevel),
            shutdownLevel: values.decodeIfPresent(Double.self, forKey: .shutdownLevel), observedAt: values.decodeIfPresent(Date.self, forKey: .observedAt),
            status: values.decode(Status.self, forKey: .status))
        self = try DecodingError.require(reading, or: .dataCorrupted(.init(codingPath: values.codingPath, debugDescription: "Invalid battery percentage, resolution or warning level")))
    }

    public var isLow: Bool? { status.reportedLevel.map { $0 != .good } ?? lowLevel.map { level <= $0 } }
    public var isCritical: Bool? { status.reportedLevel.map { $0 == .critical } ?? shutdownLevel.map { level <= $0 } }

    public func duration(until threshold: Double, changingBy change: Double, per interval: Duration) -> Duration? {
        let seconds = (threshold - level) / change * (interval / .seconds(1))
        let direction = isCharging.map { $0 == (change > 0) } ?? true
        return direction && Self.percentage.contains(threshold) && interval > .zero && seconds > 0 && seconds < Double(Int64.max) ? .seconds(seconds) : nil
    }

    public func differsInLevel(from other: Self) -> Bool { abs(level - other.level) > max(resolution, other.resolution) }

    public func matches(_ other: Self) -> Bool {
        var reading = other
        reading.observedAt = observedAt
        return self == reading
    }

    public func withWarnings(from readings: some Collection<Self>) -> Self {
        let candidates = readings.lazy.filter { $0.part == part }
        var sample = self
        sample.lowLevel = candidates.compactMap(\.lowLevel).first ?? lowLevel
        sample.shutdownLevel = candidates.compactMap(\.shutdownLevel).first ?? shutdownLevel
        return sample
    }

    public static func summary<Sample>(of samples: some Sequence<Sample>, by reading: KeyPath<Sample, Self>, isStale: (Sample) -> Bool = { _ in false }) -> Sample? {
        func priority(_ sample: Sample) -> (Int, Int, Double) {
            let battery = sample[keyPath: reading]
            let stale = isStale(sample) ? 1 : 0
            return switch battery.part {
            case .single, .combined: (stale, 0, battery.level)
            case .left, .right, .accessory, .position, .service: (stale, 1, battery.level)
            case .chargingCase: (stale, 2, battery.level)
            }
        }
        return samples.min { first, second in priority(first) < priority(second) }
    }
}

// --- [OBSERVATIONS] --------------------------------------------------------------------

@dynamicMemberLookup public struct Battery: Identifiable, Codable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Alerts: Codable, Equatable, Sendable {
        public enum Crossing: Sendable { case low, charged }

        public var low: Double?
        public var charged: Double? = BatteryLevel.percentage.upperBound

        public func isLow(_ battery: Battery) -> Bool { !battery.isStale && low.map { battery.level <= $0 } == true }

        public func crossing(from previous: Battery?, to battery: Battery) -> Crossing? {
            switch previous {
            case let prior? where !prior.isStale && !battery.isStale && prior.part == battery.part && prior.date <= battery.date:
                switch (low, charged) {
                case (let value?, _) where prior.level > value && battery.level <= value: .low
                case (_, let value?) where prior.level < value && battery.level >= value: .charged
                default: nil
                }
            default: nil
            }
        }
    }

    public enum Source: Hashable, Codable, Sendable {
        case hidpp
        case mobile
        case power
        case gatt
        case proximity
        case service(UUID)
    }

    public let source: Source
    public let date: Date
    public let reading: BatteryLevel
    public let isStale: Bool
    public var id: BatteryLevel.Part { reading.part }
    public var fraction: Double { reading.level / BatteryLevel.percentage.upperBound }

    public subscript<Value>(dynamicMember field: KeyPath<BatteryLevel, Value>) -> Value { reading[keyPath: field] }

    public static func parts<Sample: Identifiable>(in samples: [Sample], isStale: (Sample) -> Bool) -> [Sample] where Sample.ID == BatteryLevel.Part {
        let whole = samples.filter { $0.id == .single || $0.id == .combined }
        let individual = samples.filter { $0.id != .single && $0.id != .combined && $0.id != .chargingCase }
        let selected: [Sample] =
            switch whole.first(where: { !isStale($0) }) {
            case _ where individual.contains(where: { !isStale($0) }): individual
            case let live?: [live]
            case nil: individual.isEmpty ? Array(whole.prefix(1)) : individual
            }
        return selected + samples.filter { $0.id == .chargingCase }
    }

    private static func latest(_ current: Self, _ incoming: Self) -> Self { current.date > incoming.date ? current : incoming }
    private func matches(_ sample: Self) -> Bool { source == sample.source && reading.matches(sample.reading) }

    public struct History: Equatable, Codable, Sendable {
        private enum CodingKeys: CodingKey { case series }

        private var series: [BatteryLevel.Part: [Battery]] = [:]
        private var live: [Source: [BatteryLevel.Part: Battery]] = [:]

        public init() {}

        var parts: Set<BatteryLevel.Part> { Set(series.keys).union(live.values.flatMap(\.keys)) }
        public var lastObservation: Date? { live.values.lazy.flatMap(\.values).map(\.date).max() }

        public func samples(for part: BatteryLevel.Part, since date: Date) -> [Battery] { series[part]?.filter { $0.date >= date } ?? [] }

        public func readings(preferring sources: [Source]) -> [Battery] { parts.sorted().compactMap { reading(for: $0, preferring: sources) } }

        public func reading(for part: BatteryLevel.Part, preferring sources: [Source]) -> Battery? {
            let prior = series[part]?.last
            let readings = sources.compactMap { live[$0]?[part] }
            let current = readings.reduce(Battery?.none) { held, next in held.map { next.date > $0.date && next.reading.differsInLevel(from: $0.reading) ? next : $0 } ?? next }
            return (current ?? prior).map { sample in
                let warnings = readings.map(\.reading) + [prior?.reading].compactMap(\.self)
                return Battery(source: sample.source, date: sample.date, reading: sample.reading.withWarnings(from: warnings), isStale: current == nil)
            }
        }

        public mutating func record(_ readings: [BatteryLevel], from source: Source, at date: Date, retaining interval: TimeInterval, preferring sources: [Source]) {
            let previous = live[source] ?? [:]
            let next = Dictionary(readings.map { ($0.part, Battery(source: source, date: $0.observedAt ?? date, reading: $0, isStale: false)) }, uniquingKeysWith: Battery.latest)
            live[source] = next.isEmpty ? nil : next.mapValues { sample in previous[sample.id].map { Battery.latest($0, sample) } ?? sample }
            let updates = Set(next.keys).union(previous.keys).compactMap { part -> (BatteryLevel.Part, [Battery])? in
                let samples = series[part] ?? []
                switch (part, reading(for: part, preferring: sources)) {
                case (.service(.service), _): return nil
                case (_, let sample?) where !sample.isStale && samples.last.map({ sample != $0 && sample.date >= $0.date }) != false:
                    let recent = samples.drop { $0.date < sample.date.addingTimeInterval(-interval) }
                    let plateau = recent.count > 1 && recent.suffix(2).allSatisfy(sample.matches)
                    return (part, Array(recent.dropLast(plateau || recent.last?.date == sample.date ? 1 : 0)) + [sample])
                default: return nil
                }
            }
            series.merge(updates, uniquingKeysWith: { _, incoming in incoming })
        }

        public mutating func trim(before date: Date) {
            series = series.mapValues { samples in
                let recent = samples.drop { $0.date < date }
                return Array(recent.isEmpty ? samples.suffix(1) : recent)
            }
        }

        public mutating func merge(_ other: Self) {
            series.merge(other.series) { current, incoming in Set(current + incoming).sorted { $0.date < $1.date } }
            live.merge(other.live) { current, incoming in current.merging(incoming, uniquingKeysWith: Battery.latest) }
        }
    }
}
