internal import Foundation
internal import IdentifiedCollections
internal import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct AccountNotice: Equatable, Sendable {
    enum Scope: String, CaseIterable, Sendable {
        case reset
        case signIn = "sign-in"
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
        case .connected: (title, body) = ("Signed in to \(attempt.provider.name)", "Its usage shows in the menu bar.")
        case .refused: (title, body) = ("Sign-in to \(attempt.provider.name) did not finish", "Open Relay to see why.")
        case .pending, .cancelling: return nil
        }
        (name, account, provider) = (attempt.run.token.uuidString, attempt.id, attempt.provider)
    }

    static func resets(of accounts: some Sequence<AccountModel>, at now: Date) -> [Self] {
        accounts.flatMap { model -> [Self] in
            let blocked = model.currentUsage(at: now).map { usage in usage.windows.lazy.filter { usage.isCurrent($0) && $0.blocks(at: usage.observedAt) } }
            return blocked?.compactMap { window -> Self? in
                window.resetsAt.flatMap { reset in
                    let time = reset.timeIntervalSinceReferenceDate
                    let trigger = Date(timeIntervalSinceReferenceDate: time.rounded(.up))
                    return trigger > now
                        ? Self(
                            name: "\(model.id).\(window.kind.identifier).\(time.bitPattern)", title: "\(model.provider.name) limit reset", body: "\(window.name) usage is available again.",
                            account: model.id, provider: model.provider, deliversAt: trigger, offersSwitch: !model.isActive) : nil
                }
            } ?? []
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
