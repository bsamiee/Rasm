private import Algorithms
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct CalendarPeriods: Equatable, Sendable {
    public let starts: [Date]
    private let calendar: Calendar
    private let component: Calendar.Component

    public init(_ component: Calendar.Component, count: Int, ending date: Date, in calendar: Calendar = .autoupdatingCurrent) {
        (self.calendar, self.component) = (calendar, component)
        let start = calendar.dateInterval(of: component, for: date)?.start
        starts = start.map { date in Array(chain(CollectionOfOne(date), calendar.dates(byAdding: component, value: -1, startingAt: date)).prefix(max(0, count))) } ?? []
    }

    public func start(containing date: Date) -> Date? { calendar.dateInterval(of: component, for: date)?.start }

    public func retainedStart(containing date: Date) -> Date? { start(containing: date).flatMap { starts.contains($0) ? $0 : nil } }

    public func covering(_ date: Date) -> Self {
        let isCovered = starts.first.map { latest in date < latest || start(containing: date) == latest } == true
        return isCovered ? self : Self(component, count: starts.count, ending: date, in: calendar)
    }
}

public struct TumblingWindows<Key: Hashable & Codable & Sendable, Source: Hashable & Codable & Sendable, Measure: Hashable & Codable & Sendable>: Codable, Equatable, Sendable {
    public struct Sample<Instant: InstantProtocol>: Sendable where Instant.Duration == Duration {
        public let key: Key
        public let inverse: Key?
        public let source: Source?
        public let period: Date
        public let time: Instant
        public let duration: Duration
    }

    public struct Statistics: Sendable {
        public let counts: [Measure: Int]
        public let samples: Int
        public let median: Duration?
        public let reversals: Int
        public let periods: Int
    }

    public struct SequenceStatistics: Sendable {
        public let count: Int
        public let periods: Int
        public let meanDuration: Duration
        public var frequency: Double { Double(count) / Double(periods) }
    }

    public struct Summary: Sendable {
        public let statistics: [Key: Statistics]
        public let periods: Int
        public let sequences: [[Key]: SequenceStatistics]
    }

    private struct Histogram: Codable, Equatable, Sendable {
        var counts: [Measure: Int] = [:]
        var reversals = 0
        var durations: [Duration: Int] = [:]

        static func + (lhs: Self, rhs: Self) -> Self {
            Self(counts: lhs.counts.merging(rhs.counts, uniquingKeysWith: +), reversals: lhs.reversals + rhs.reversals, durations: lhs.durations.merging(rhs.durations, uniquingKeysWith: +))
        }

        func statistics(over periods: Int) -> Statistics {
            let samples = durations.filter { $0.value > 0 }.sorted { $0.key < $1.key }
            let total = samples.lazy.map(\.value).reduce(0, +)
            let ranks = zip(samples.indices, samples.lazy.map(\.value).reductions(+))
            let median = ranks.first { _, end in end > (total - 1) / 2 }.map { index, end in
                let lower = samples[index].key
                return end > total / 2 ? lower : lower + (samples[index + 1].key - lower) / 2
            }
            return Statistics(counts: counts, samples: total, median: median, reversals: reversals, periods: periods)
        }
    }

    private struct Repetition: Codable, Equatable, Sendable {
        let count: Int
        let duration: Duration

        static func + (lhs: Self, rhs: Self) -> Self { Self(count: lhs.count + rhs.count, duration: lhs.duration + rhs.duration) }
    }

    private struct Bucket: Codable, Equatable, Sendable {
        var sources: Set<Source> = []
        var samples: [Key: [Source?: Histogram]] = [:]
        var sequences: [[Key]: Repetition] = [:]

        func includes(_ group: Set<Source>) -> Bool { group.isEmpty || !sources.isDisjoint(with: group) }
    }

    private var buckets: [Date: Bucket] = [:]

    public init() {}

    // --- [RECORDING]

    public mutating func replaceSource(_ previous: Source, with current: Source) {
        buckets = buckets.mapValues { bucket in
            let sources = Set(bucket.sources.map { $0 == previous ? current : $0 })
            let samples = bucket.samples.mapValues { counts in Dictionary(counts.map { ($0.key == previous ? current : $0.key, $0.value) }, uniquingKeysWith: +) }
            return Bucket(sources: sources, samples: samples, sequences: bucket.sequences)
        }
    }

    public mutating func observe(_ sources: Set<Source>, during horizon: CalendarPeriods) {
        let retained = Set(horizon.starts)
        buckets = buckets.filter { retained.contains($0.key) }
        let active = horizon.starts.first.map { [$0: Bucket(sources: sources)] } ?? [:]
        buckets.merge(active) { existing, new in Bucket(sources: existing.sources.union(new.sources), samples: existing.samples, sequences: existing.sequences) }
    }

    public mutating func record(_ measure: Measure, for key: Key, by count: Int = 1, source: Source? = nil, in period: Date) {
        buckets[period, default: Bucket()].sources.formUnion([source].compactMap(\.self))
        buckets[period, default: Bucket()].samples[key, default: [:]][source, default: Histogram()].counts[measure, default: 0] += count
    }

    @discardableResult public mutating func sample<Instant: InstantProtocol>(
        _ duration: Duration, for key: Key, inverse: Key? = nil, source: Source? = nil, in period: Date, at time: Instant, after recent: [Sample<Instant>], lengths: ClosedRange<Int>,
        within interval: ClosedRange<Duration>, reversing reverses: (Sample<Instant>) -> Bool = { _ in false }
    ) -> [Sample<Instant>] where Instant.Duration == Duration {
        let sample = Sample(key: key, inverse: inverse, source: source, period: period, time: time, duration: duration)
        buckets[period, default: Bucket()].sources.formUnion([source].compactMap(\.self))
        buckets[period, default: Bucket()].samples[key, default: [:]][source, default: Histogram()].durations[duration, default: 0] += 1
        recent.suffix(1).filter(reverses).forEach { prior in buckets[prior.period]?.samples[prior.key]?[prior.source]?.reversals += 1 }
        let maximum = max(1, lengths.upperBound)
        let events = recent.suffix(maximum - 1) + [sample]
        let groups = events.indices.compactMap { index -> ([Key], Repetition)? in
            let first = events[index]
            let elapsed = first.time.duration(to: time)
            let valid = lengths.contains(events.endIndex - index) && interval.contains(elapsed)
            return valid ? (events[index...].map(\.key), Repetition(count: 1, duration: first.duration + elapsed)) : nil
        }
        buckets[period]?.sequences.merge(groups, uniquingKeysWith: +)
        return Array(events.suffix(max(1, maximum - 1)))
    }

    // --- [SUMMARIES]

    public func summary(in periods: some Sequence<Date>) -> Summary {
        let records = periods.uniqued().compactMap { buckets[$0] }
        func combined<Index: Hashable, Value>(_ path: KeyPath<Bucket, [Index: Value]>, by combine: (Value, Value) -> Value) -> [Index: Value] {
            let entries = records.lazy.flatMap { $0[keyPath: path] }
            return Dictionary(entries.map { ($0.key, $0.value) }, uniquingKeysWith: combine)
        }
        let samples = combined(\.samples) { $0.merging($1, uniquingKeysWith: +) }
        let sources = samples.mapValues { counts in counts.keys.contains(nil) ? Set<Source>() : Set(counts.keys.compactMap(\.self)) }
        func observed(_ keys: [Key]) -> Int {
            let required = keys.compactMap { sources[$0] }
            return required.count == keys.count ? records.count { group in required.allSatisfy(group.includes) } : 0
        }
        let points = samples.mapKeyedValues { key, values in values.values.reduce(Histogram(), +).statistics(over: observed([key])) }
        let totals = combined(\.sequences, by: +)
        let sequences = totals.compactMapKeyedValues { keys, total -> SequenceStatistics? in
            let periods = observed(keys)
            return periods > 0 && total.count > 0 ? SequenceStatistics(count: total.count, periods: periods, meanDuration: total.duration / total.count) : nil
        }
        return Summary(statistics: points, periods: records.count, sequences: sequences)
    }
}
