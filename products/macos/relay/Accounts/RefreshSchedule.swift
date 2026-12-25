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

    var canRefresh: Bool { conditions.displayIsAwake && conditions.networkIsReachable }

    mutating func apply(_ conditions: Conditions) {
        let couldRefresh = canRefresh
        self.conditions = conditions
        isOverdue = isOverdue || canRefresh && !couldRefresh
    }

    mutating func openMenu(at now: ContinuousClock.Instant) { (menu, isOverdue) = ((true, now), true) }

    mutating func closeMenu() { menu.isVisible = false }

    mutating func beginRead() { isOverdue = false }

    func delay(until reset: Date?, now: (date: Date, instant: ContinuousClock.Instant)) -> Duration? {
        let untilReset = reset.map { reset in Duration.seconds(reset.timeIntervalSince(now.date) + 1) }
        return isOverdue ? .zero : canRefresh ? min(spacing(at: now.instant), untilReset ?? Self.spacing.inactive) : nil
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
