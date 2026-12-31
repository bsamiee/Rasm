internal import Foundation
internal import IdentifiedCollections
internal import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct AccountNotice: Equatable, Sendable {
    struct Demand: Equatable, Sendable {
        let notices: [AccountNotice]?
        let openedAt: Date
    }

    static let switchAction = "switch"

    let name: String
    let title: String
    let body: String
    let account: UUID
    let provider: Provider
    var deliversAt: Date?
    var offersSwitch = false
}

extension AccountNotice {
    init?(signIn attempt: SignInAttempt) {
        switch attempt.phase {
        case .connected where attempt.isUnseen: (title, body) = ("Signed in to \(attempt.provider.name)", "Its usage shows in the menu bar.")
        case .refused where attempt.isUnseen: (title, body) = ("Sign-in to \(attempt.provider.name) did not finish", "Open Relay to see why.")
        case .connected, .refused, .pending, .cancelling: return nil
        }
        (name, account, provider) = (attempt.run.token.uuidString, attempt.id, attempt.provider)
    }

    static func resets(of accounts: some Sequence<AccountModel>, at now: Date) -> [Self] {
        accounts.flatMap { model -> [Self] in
            let usage = model.currentUsage(at: now)
            let blocked = usage?.windows.filter { window in usage?.isCurrent(window) == true && window.blocks(at: window.observedAt) } ?? []
            let resets = blocked.compactMap { window in window.resetsAt.map { (window: window, time: $0.timeIntervalSinceReferenceDate) } }
            return resets.filter { $0.time.rounded(.up) > now.timeIntervalSinceReferenceDate }.map { window, time in
                Self(
                    name: "\(model.id).\(window.kind.identifier).\(time.bitPattern)", title: "\(model.provider.name) limit reset", body: "\(window.name) usage is available again.",
                    account: model.id, provider: model.provider, deliversAt: Date(timeIntervalSinceReferenceDate: time.rounded(.up)), offersSwitch: !model.isActive)
            }
        }
    }

    // --- [REQUESTS]

    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: switchAction, actions: [UNNotificationAction(identifier: switchAction, title: "Switch to This Account")], intentIdentifiers: [])
    }

    var request: (name: String, content: UNNotificationContent, trigger: UNNotificationTrigger?) {
        let content = UNMutableNotificationContent()
        (content.title, content.body, content.categoryIdentifier) = (title, body, offersSwitch ? Self.switchAction : "")
        content.userInfo = ["account": account.uuidString, "provider": provider.rawValue]
        let trigger = deliversAt.map { date in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            let components = calendar.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: date)
            return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        }
        return (name, content, trigger)
    }
}
