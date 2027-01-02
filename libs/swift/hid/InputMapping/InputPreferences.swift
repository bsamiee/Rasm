internal import AsyncAlgorithms
internal import Foundation
internal import Host

// --- [TYPES] ---------------------------------------------------------------------------

extension RuleContext.Preferences {
    private enum Setting: String, CaseIterable, Sendable {
        case naturalScrolling = "com.apple.swipescrolldirection"
        case standardFunctionKeys = "com.apple.keyboard.fnState"

        var change: Notification.Name {
            switch self {
            case .naturalScrolling: Notification.Name("SwipeScrollDirectionDidChangeNotification")
            case .standardFunctionKeys: Notification.Name("com.apple.keyboard.fnstatedidchange")
            }
        }

        var value: Bool? { UserDefaults.standard.object(forKey: rawValue) as? Bool }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RuleContext.Preferences {
    public static var current: Self {
        let standing = Self()
        return Self(
            scrollsNaturally: Setting.naturalScrolling.value ?? standing.scrollsNaturally, usesStandardFunctionKeys: Setting.standardFunctionKeys.value ?? standing.usesStandardFunctionKeys,
            language: Bundle.main.preferredLocalizations.first)
    }

    public static func changes() -> some AsyncSequence<Self, Never> & Sendable {
        let changes = DistributedNotificationCenter.notifications(named: Set(Setting.allCases.map(\.change))) { _ in () }
        return chain(CollectionOfOne(()).async, changes).map { _ in Self.current }
    }
}
