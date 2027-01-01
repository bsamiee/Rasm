internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct RefreshSchedule: Sendable {
    struct Conditions: Equatable, Sendable {
        var displayIsAwake: Bool
        var networkIsReachable: Bool
        var savesEnergy: Bool
    }

    static let spacing: (active: Duration, inactive: Duration) = (.seconds(180), .seconds(1800))

    private(set) var isOverdue = false
    private(set) var menu: (isVisible: Bool, openedAt: Date) = (false, .distantPast)
    private var conditions = Conditions(displayIsAwake: false, networkIsReachable: false, savesEnergy: false)
    private var readAt: Date?

    var canRefresh: Bool { conditions.displayIsAwake && conditions.networkIsReachable }

    mutating func apply(_ conditions: Conditions) {
        let couldRefresh = canRefresh
        self.conditions = conditions
        isOverdue = isOverdue || canRefresh && !couldRefresh
    }

    mutating func openMenu(at now: Date) { (menu, isOverdue) = ((true, now), true) }
    mutating func closeMenu() { menu.isVisible = false }
    mutating func beginRead() { isOverdue = false }
    mutating func endRead(at now: Date) { readAt = now }

    func next(resets: some Sequence<Date>, retryAt: Date? = nil, changes: some Sequence<Date>, now: Date) -> (wait: Duration, reads: Bool)? {
        func wait(for dates: some Sequence<Date>) -> Duration? { dates.lazy.filter { $0 > now }.min().map { .seconds($0.timeIntervalSince(now) + 1) } }
        let spacing = spacing(at: now)
        let rest = readAt.map { read in min(spacing, max(.zero, spacing - .seconds(now.timeIntervalSince(read)))) } ?? spacing
        let retry = retryAt.map { date in Duration.seconds(max(0, date.timeIntervalSince(now))) } ?? rest
        let read = isOverdue ? .zero : min(rest, wait(for: resets) ?? rest, retry)
        return switch wait(for: changes) {
        case let change? where !canRefresh || change < read: (change, false)
        default: canRefresh ? (read, true) : nil
        }
    }

    func spacing(at now: Date) -> Duration {
        switch (menu.isVisible, conditions.savesEnergy ? nil : now.timeIntervalSince(menu.openedAt)) {
        case (true, _): Self.spacing.active
        case (false, (..<(15 * 60))?): .seconds(5 * 60)
        case (false, (..<(60 * 60))?): .seconds(15 * 60)
        case (false, _): Self.spacing.inactive
        }
    }
}
