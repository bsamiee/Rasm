private import Algorithms
private import AsyncAlgorithms
private import Concurrency
private import Files
internal import Foundation
private import Host
internal import Hosting
internal import Observation
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Usage {
    nonisolated enum Window: Int, CaseIterable, Identifiable, Sendable {
        case fortnight = 14
        case twoMonths = 60

        var id: Self { self }
    }

    nonisolated enum Outcome: Sendable {
        case began
        case cancelled
        case committed(delay: Duration, opposite: UUID? = nil)
        case undone
    }

    nonisolated struct Point: Identifiable, Sendable {
        let id: UUID
        let begins: Int
        let cancellations: Int
        let fires: Int
        let misfires: Int
        let days: Int
        let median: Duration?

        var perDay: Double? { days > 0 ? Double(fires) / Double(days) : nil }
        var isMisfiring: Bool { Double(misfires) > Double(fires) / 10 }
        var isCostly: Bool { (median ?? .zero) * (perDay ?? 0) > .seconds(UsageReadings.budget) }
    }

    nonisolated struct Candidate: Identifiable, Sendable {
        let rows: [UUID]
        let perDay: Double
        let duration: Duration

        var id: [UUID] { rows }
    }

    private nonisolated enum Write: Sendable {
        case loading
        case idle
        case pending(SuspendingClock.Instant)
        case retry
    }

    private struct Commit {
        let row: UUID
        let opposite: UUID?
        let device: Device.ID?
        let day: DateComponents
        let time: ContinuousClock.Instant
        let delay: Duration

        func reversed(by row: UUID, opposite: UUID?, device: Device.ID?, at now: ContinuousClock.Instant) -> Bool {
            device == self.device && (self.row == row || self.row == opposite || self.opposite == row) && (.zero...Duration.seconds(1)).contains(time.duration(to: now))
        }
    }

    private nonisolated struct Counts: Codable, Sendable {
        var begins = 0
        var cancellations = 0
        var misfires = 0
        var delays: [Duration: Int] = [:]

        static func + (lhs: Self, rhs: Self) -> Self {
            Self(
                begins: lhs.begins + rhs.begins, cancellations: lhs.cancellations + rhs.cancellations, misfires: lhs.misfires + rhs.misfires,
                delays: lhs.delays.merging(rhs.delays, uniquingKeysWith: +))
        }
    }

    private nonisolated struct Repetition: Codable, Sendable {
        let count: Int
        let time: Duration

        static func + (lhs: Self, rhs: Self) -> Self { Self(count: lhs.count + rhs.count, time: lhs.time + rhs.time) }
    }

    private nonisolated struct Day: Codable, Sendable {
        var devices: Set<Device.ID> = []
        var rows: [UUID: [Device.ID?: Counts]] = [:]
        var sequences: [[UUID]: Repetition] = [:]

        static func + (lhs: Self, rhs: Self) -> Self {
            let rows = lhs.rows.merging(rhs.rows) { first, second in first.merging(second, uniquingKeysWith: +) }
            return Self(devices: lhs.devices.union(rhs.devices), rows: rows, sequences: lhs.sequences.merging(rhs.sequences, uniquingKeysWith: +))
        }

        func includes(_ units: Set<Device.ID>) -> Bool { units.isEmpty || !devices.isDisjoint(with: units) }
    }

    private let calendar: Calendar
    private let file: JSONFile<[DateComponents: Day]>
    private let writeDelay: Duration
    private var write = Write.loading
    @ObservationIgnored private var connected: Set<Device.ID> = []
    @ObservationIgnored private var recent: [Commit] = []
    @ObservationIgnored private var cache: (points: [UUID: Point], candidates: [Candidate]?) = ([:], nil)
    @ObservationIgnored private var today: Date
    private var dates: [DateComponents]
    private var days: [DateComponents: Day] = [:] {
        didSet {
            cache = ([:], nil)
            switch write {
            case .idle, .retry: write = .pending(.now.advanced(by: writeDelay))
            case .loading, .pending: break
            }
        }
    }

    var window = Window.fortnight { didSet { cache = ([:], nil) } }

    init(directory: URL = AppIdentity.current.state, calendar: Calendar = .autoupdatingCurrent, now: Date = .now, writeDelay: Duration = .seconds(1)) {
        self.calendar = calendar
        self.writeDelay = writeDelay
        today = calendar.startOfDay(for: now)
        dates = Self.period(ending: now, in: calendar)
        file = JSONFile(directory.appending(component: "usage.json"))
    }

    // --- [RECORDING]

    func present(_ devices: Set<Device.ID>, on date: Date = .now) {
        connected = devices
        let day = calendar.dateComponents([.era, .year, .month, .day], from: date)
        switch days[day] {
        case _ where dates.first != day: advance(to: date)
        case let recorded? where devices.isSubset(of: recorded.devices): break
        default: days[day, default: Day()].devices.formUnion(devices)
        }
    }

    func record(_ outcome: Outcome, row: UUID, device: Device.ID? = nil, at time: ContinuousClock.Instant = .now, date: Date = .now) {
        let day = calendar.dateComponents([.era, .year, .month, .day], from: date)
        switch dates.first {
        case day: break
        case _ where date >= today: advance(to: date)
        case _ where !dates.contains(day): return
        default: break
        }
        switch outcome {
        case .undone: reverse(row, device: device, at: time)
        case .began: days[day, default: Day()].rows[row, default: [:]][device, default: Counts()].begins += 1
        case .cancelled: days[day, default: Day()].rows[row, default: [:]][device, default: Counts()].cancellations += 1
        case .committed(let delay, let opposite): commit(Commit(row: row, opposite: opposite, device: device, day: day, time: time, delay: max(.zero, delay)))
        }
        switch (outcome, device) {
        case (.undone, _), (_, nil): break
        case (_, let id?) where days[day]?.devices.contains(id) != true: days[day]?.devices.insert(id)
        default: break
        }
    }

    private func reverse(_ row: UUID, device: Device.ID?, at time: ContinuousClock.Instant) {
        switch recent.last {
        case let prior? where prior.row == row && prior.reversed(by: row, opposite: nil, device: device ?? prior.device, at: time):
            days[prior.day]?.rows[prior.row]?[prior.device]?.misfires += 1
            recent.removeAll(keepingCapacity: true)
        default: break
        }
    }

    private func commit(_ event: Commit) {
        days[event.day, default: Day()].rows[event.row, default: [:]][event.device, default: Counts()].delays[event.delay, default: 0] += 1
        let preceding = recent.suffix { previous in (.zero...Duration.seconds(2)).contains(previous.time.duration(to: event.time)) }
        switch preceding.last {
        case let prior? where prior.reversed(by: event.row, opposite: event.opposite, device: event.device, at: event.time): days[prior.day]?.rows[prior.row]?[prior.device]?.misfires += 1
        default: break
        }
        let sequences = preceding.indices.map { index in
            let start = preceding[index]
            let duration = start.delay + start.time.duration(to: event.time)
            return (preceding[index...].map(\.row) + [event.row], Repetition(count: 1, time: duration))
        }
        days[event.day]?.sequences.merge(sequences, uniquingKeysWith: +)
        recent = preceding.last.map { [$0, event] } ?? [event]
    }

    // --- [WINDOWS]

    private static func period(ending date: Date, in calendar: Calendar) -> [DateComponents] {
        chain([date], calendar.dates(byAdding: .day, value: -1, startingAt: date)).prefix(Window.twoMonths.rawValue).map { calendar.dateComponents([.era, .year, .month, .day], from: $0) }
    }

    private func advance(to date: Date) {
        today = calendar.startOfDay(for: date)
        dates = Self.period(ending: date, in: calendar)
        let retained = Set(dates)
        days = days.filter { retained.contains($0.key) }
        days[calendar.dateComponents([.era, .year, .month, .day], from: date), default: Day()].devices.formUnion(connected)
    }

    private var visible: some Sequence<Day> { dates.prefix(window.rawValue).lazy.compactMap { [days] in days[$0] } }

    private func participating(in samples: some Sequence<[Device.ID?: Counts]>) -> Set<Device.ID> {
        let devices = Set(samples.lazy.flatMap(\.keys))
        return devices.contains(nil) ? [] : Set(devices.compactMap(\.self))
    }

    func point(for row: UUID, devices: Set<Device.ID> = []) -> Point {
        let records = visible
        switch cache.points[row] {
        case let known? where devices.isEmpty: return known
        default: break
        }
        let samples = records.compactMap { $0.rows[row] }
        let active = devices.isEmpty ? participating(in: samples) : devices
        let counts = samples.flatMap { units in units.compactMap { id, counts in devices.isEmpty || id.map(devices.contains) == true ? counts : nil } }
        let delays = counts.flatMap(\.delays).sorted { first, second in first.key < second.key }
        let fires = delays.lazy.map(\.value).reduce(0, +)
        let ranks = zip(delays.indices, delays.lazy.map(\.value).reductions(+))
        let median = ranks.first { _, end in end > (fires - 1) / 2 }.map { index, end in
            let lower = delays[index].key
            return end > fires / 2 ? lower : lower + (delays[index + 1].key - lower) / 2
        }
        let point = Point(
            id: row, begins: counts.lazy.map(\.begins).reduce(0, +), cancellations: counts.lazy.map(\.cancellations).reduce(0, +), fires: fires, misfires: counts.lazy.map(\.misfires).reduce(0, +),
            days: records.count { $0.includes(active) }, median: median)
        switch devices.first {
        case nil: cache.points[row] = point
        case .some: break
        }
        return point
    }

    var candidates: [Candidate] {
        let records = visible
        switch cache.candidates {
        case let saved?: return saved
        case nil: break
        }
        let available = Dictionary(grouping: records.lazy.flatMap(\.rows), by: \.key).mapValues { participating(in: $0.lazy.map(\.value)) }
        let grouped = Dictionary(records.lazy.flatMap(\.sequences).map { ($0.key, $0.value) }, uniquingKeysWith: +)
        let candidates = grouped.compactMap { rows, repetitions -> Candidate? in
            let required = rows.compactMap { available[$0] }
            let present = records.count { day in required.allSatisfy(day.includes) }
            let frequency = present > 0 ? Double(repetitions.count) / Double(present) : 0
            return frequency >= 5 ? Candidate(rows: rows, perDay: frequency, duration: repetitions.time / repetitions.count) : nil
        }.sorted { left, right in left.perDay == right.perDay ? left.rows.lexicographicallyPrecedes(right.rows) : left.perDay > right.perDay }
        cache.candidates = candidates
        return candidates
    }

    // --- [PERSISTENCE]

    func run(in session: Session) async {
        let center = NotificationCenter.default
        let changes = merge(
            center.signals(of: Calendar.self, for: .calendarDayChanged), center.signals(of: Date.self, for: .systemClockDidChange), center.signals(of: TimeZone.self, for: .systemTimeZoneDidChange))
        do throws(FileError) {
            let existing = try await withTaskCancellationShield { () async throws(FileError) in try await Self.read(file) }
            let retained = Set(dates)
            let active = existing.filter { retained.contains($0.key) }
            let clean = days.isEmpty && active.count == existing.count
            days = active.merging(days, uniquingKeysWith: +)
            write = clean ? .idle : .pending(.now)
            present(connected, on: today)
        } catch {
            session.report(error)
            return
        }
        async let presence: Void = changes.forEach { _ in await self.advance(to: .now) }
        let deadlines = Observations { [self] () -> SuspendingClock.Instant? in
            switch write {
            case .pending(let instant): instant
            case .idle, .loading, .retry: nil
            }
        }
        await deadlines.compactMap(\.self).forEach { next in
            do { try await Task.sleep(until: next, clock: .suspending) } catch { return }
            await flush(in: session)
        }
        await presence
        await flush(in: session)
    }

    func flush(in session: Session) async {
        switch write {
        case .loading, .idle: return
        case .pending, .retry: write = .idle
        }
        do throws(FileError) { try await withTaskCancellationShield { () async throws(FileError) in try await Self.write(days, to: file) } } catch {
            switch write {
            case .idle: write = .retry
            default: break
            }
            session.report(error)
        }
    }

    @concurrent private nonisolated static func read(_ file: JSONFile<[DateComponents: Day]>) async throws(FileError) -> [DateComponents: Day] { try file.readWithRevision()?.value ?? [:] }
    @concurrent private nonisolated static func write(_ days: [DateComponents: Day], to file: JSONFile<[DateComponents: Day]>) async throws(FileError) { try file.write(days) }
}
