private import AsyncAlgorithms
internal import Containers
internal import Files
internal import Foundation
private import Host
internal import Hosting
internal import Observation
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class Usage {
    nonisolated enum Window: Int, CaseIterable, Codable, Identifiable, Sendable {
        case fortnight = 14
        case sixtyDays = 60

        static let retention = allCases.map(\.rawValue).max() ?? 0

        var id: Self { self }
    }

    nonisolated enum Outcome: Sendable {
        case began
        case cancelled
        case committed(delay: Duration, opposite: UUID? = nil)
    }

    nonisolated struct Point: Identifiable, Sendable {
        let id: UUID
        let begins: Int
        let cancellations: Int
        let fires: Int
        let misfires: Int
        let days: Int
        let median: Duration?
        let isMisfiring: Bool

        var perDay: Double? { days > 0 ? Double(fires) / Double(days) : nil }
    }

    nonisolated struct Candidate: Identifiable, Sendable {
        let rows: [UUID]
        let perDay: Double
        let duration: Duration

        var id: [UUID] { rows }
    }

    private enum Measure: String, Codable { case began, cancelled }

    struct Policy: Sendable {
        let misfireShare: Double
        let undoWindow: ClosedRange<Duration>
        let sequenceWindow: ClosedRange<Duration>
        let sequenceLengths: ClosedRange<Int>
        let macroFrequency: Double
        let dailyDelayBudget: Duration

        init(
            misfireShare: Double = 0.1, undoWindow: Duration = .seconds(1), sequenceWindow: Duration = .seconds(2), sequenceLengths: ClosedRange<Int> = 2...3, macroFrequency: Double = 5,
            dailyDelayBudget: Duration = .seconds(10)
        ) {
            self.misfireShare = min(1, max(0, misfireShare))
            self.undoWindow = .zero...max(.zero, undoWindow)
            self.sequenceWindow = .zero...max(.zero, sequenceWindow)
            self.sequenceLengths = sequenceLengths.clamped(to: 2...Int.max)
            self.macroFrequency = max(0, macroFrequency)
            self.dailyDelayBudget = max(.zero, dailyDelayBudget)
        }
    }

    private struct SummaryCache {
        let history: TumblingWindows<UUID, Device.ID, Measure>
        let days: ArraySlice<Date>
        let summary: TumblingWindows<UUID, Device.ID, Measure>.Summary
    }

    private let store: DocumentModel<TumblingWindows<UUID, Device.ID, Measure>>
    private let calendar: Calendar
    let policy: Policy
    private var period: CalendarPeriods
    @ObservationIgnored private var connected: Set<Device.ID> = []
    @ObservationIgnored private var recent: [TumblingWindows<UUID, Device.ID, Measure>.Sample<ContinuousClock.Instant>] = []
    @ObservationIgnored private var cache: SummaryCache?
    private let settings: DocumentModel<ApplicationPreferences>

    init(settings: DocumentModel<ApplicationPreferences>, directory: URL = AppIdentity.current.state, calendar: Calendar = .autoupdatingCurrent, now: Date = .now, policy: Policy = .init()) {
        self.settings = settings
        store = DocumentModel(.file(directory.appending(component: "usage.json")), initial: .init())
        (self.calendar, self.policy, period) = (calendar, policy, CalendarPeriods(.day, count: Window.retention, ending: now, in: calendar))
    }

    private var summary: TumblingWindows<UUID, Device.ID, Measure>.Summary {
        let (history, days) = (store.value, period.starts.prefix(settings.window.rawValue))
        switch cache {
        case let known? where known.history == history && known.days == days: return known.summary
        default:
            let summary = history.summary(in: days)
            cache = SummaryCache(history: history, days: days, summary: summary)
            return summary
        }
    }

    var candidates: [Candidate] {
        summary.sequences.filter { policy.sequenceLengths.contains($0.key.count) && $0.value.frequency >= policy.macroFrequency }.map { rows, sample in
            Candidate(rows: rows, perDay: sample.frequency, duration: sample.meanDuration)
        }.sorted { left, right in left.perDay == right.perDay ? left.rows.lexicographicallyPrecedes(right.rows) : left.perDay > right.perDay }
    }

    func point(for row: UUID) -> Point {
        let summary = summary
        let point = summary.statistics[row]
        let (fires, misfires) = (point?.samples ?? 0, point?.reversals ?? 0)
        return Point(
            id: row, begins: point?.counts[.began] ?? 0, cancellations: point?.counts[.cancelled] ?? 0, fires: fires, misfires: misfires, days: point?.periods ?? summary.periods,
            median: point?.median, isMisfiring: Double(misfires) > Double(fires) * policy.misfireShare)
    }

    // --- [RECORDING]

    func replace(_ previous: Device.ID, with current: Device.ID) {
        store.value.replaceSource(previous, with: current)
        recent.removeAll { $0.source == previous }
    }

    func present(_ devices: Set<Device.ID>, on date: Date = .now) {
        connected = devices
        advance(to: period.covering(date))
    }

    func record(_ outcome: Outcome, row: UUID, device: Device.ID? = nil, at time: ContinuousClock.Instant = .now, date: Date = .now) {
        advance(to: period.covering(date))
        let day = period.retainedStart(containing: date)
        switch (outcome, day) {
        case (.began, let day?): store.value.record(.began, for: row, source: device, in: day)
        case (.cancelled, let day?): store.value.record(.cancelled, for: row, source: device, in: day)
        case (.committed(let delay, let opposite), let day?):
            recent = store.value.sample(
                max(.zero, delay), for: row, inverse: opposite, source: device, in: day, at: time, after: recent, lengths: policy.sequenceLengths, within: policy.sequenceWindow
            ) { earlier in
                let isReversal = row == earlier.key || row == earlier.inverse || opposite == earlier.key
                return isReversal && device == earlier.source && policy.undoWindow.contains(earlier.time.duration(to: time))
            }
        case (.began, nil), (.cancelled, nil), (.committed, nil): return
        }
    }

    private func advance(to next: CalendarPeriods) {
        period = next
        recent = recent.filter { next.starts.contains($0.period) }
        store.value.observe(connected, during: next)
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        let center = NotificationCenter.default
        let days = center.messages(of: Calendar.self, for: .calendarDayChanged).map { @Sendable _ in () }
        let changes = merge(days, center.signals(of: Date.self, for: .systemClockDidChange), center.signals(of: TimeZone.self, for: .systemTimeZoneDidChange))
        func restart() { advance(to: CalendarPeriods(.day, count: Window.retention, ending: .now, in: calendar)) }
        restart()
        async let saving: Void = store.run { error in session.report(error) }
        await changes.forEach { _ in restart() }
        await saving
    }
}
