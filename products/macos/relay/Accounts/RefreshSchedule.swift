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
    private var conditions = Conditions(displayIsAwake: false, networkIsReachable: false, savesEnergy: false)
    private var menu: (isVisible: Bool, openedAt: ContinuousClock.Instant?) = (false, nil)
    private var readAt: ContinuousClock.Instant?

    var canRefresh: Bool { conditions.displayIsAwake && conditions.networkIsReachable }

    mutating func apply(_ conditions: Conditions) {
        let couldRefresh = canRefresh
        self.conditions = conditions
        isOverdue = isOverdue || canRefresh && !couldRefresh
    }

    mutating func openMenu(at now: ContinuousClock.Instant) { (menu, isOverdue) = ((true, now), true) }

    mutating func closeMenu() { menu.isVisible = false }

    mutating func beginRead() { isOverdue = false }

    mutating func endRead(at now: ContinuousClock.Instant) { readAt = now }

    func next(resets: [Date], signInEnds: [Date], now: (date: Date, instant: ContinuousClock.Instant)) -> (wait: Duration, reads: Bool)? {
        func wait(for dates: [Date]) -> Duration? { dates.filter { date in date > now.date }.min().map { date in .seconds(date.timeIntervalSince(now.date) + 1) } }
        let rest = max(.zero, spacing(at: now.instant) - (readAt ?? now.instant).duration(to: now.instant))
        let read = isOverdue ? .zero : canRefresh ? [rest, wait(for: resets)].compactMap(\.self).min() : nil
        return [read.map { wait in (wait, true) }, wait(for: signInEnds).map { wait in (wait, false) }].compactMap(\.self).min { lhs, rhs in lhs.wait < rhs.wait }
    }

    private func spacing(at now: ContinuousClock.Instant) -> Duration {
        switch (menu.isVisible, conditions.savesEnergy ? nil : menu.openedAt?.duration(to: now)) {
        case (true, _): Self.spacing.active
        case (false, (..<Duration.seconds(15 * 60))?): .seconds(5 * 60)
        case (false, (..<Duration.seconds(60 * 60))?): .seconds(15 * 60)
        case (false, _): Self.spacing.inactive
        }
    }
}
