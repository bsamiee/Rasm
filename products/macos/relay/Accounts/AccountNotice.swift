internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct AccountNotice: Equatable, Sendable {
    let name: String
    let title: String
    let body: String
    let account: UUID
    let provider: Provider
    var deliversAt: Date?
    var offersSwitch = false
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccountNotice {
    init?(signIn attempt: SignInAttempt) {
        switch attempt.phase {
        case .connected: (title, body) = ("Signed in to \(attempt.provider.name)", "Its usage shows in the menu bar.")
        case .refused: (title, body) = ("Sign-in to \(attempt.provider.name) did not finish", "Open Relay to see why.")
        case .pending, .cancelling: return nil
        }
        (name, account, provider) = (attempt.id.uuidString, attempt.id, attempt.provider)
    }

    static func resets(of accounts: some Sequence<AccountModel>, at now: Date) -> [Self] {
        accounts.flatMap { model in
            (model.currentUsage(at: now)?.currentWindows(at: now) ?? []).lazy.filter { $0.blocks(at: now) }.compactMap { window in
                window.resetsAt.map { reset in
                    Self(
                        name: "\(model.id).\(window.kind.identifier)", title: "\(model.provider.name) limit reset", body: "\(window.name) usage is available again.", account: model.id,
                        provider: model.provider, deliversAt: reset, offersSwitch: !model.isActive)
                }
            }
        }
    }
}

extension [AccountNotice] {
    func keepingDelivered(_ earlier: Self, at now: Date) -> Self {
        let names = Set(map(\.name))
        return earlier.filter { notice in notice.isDelivered(at: now) && !names.contains(notice.name) } + self
    }

    mutating func removeDelivered(at now: Date) { removeAll { notice in notice.isDelivered(at: now) } }
}

extension AccountNotice { fileprivate func isDelivered(at now: Date) -> Bool { deliversAt.map { date in date <= now } ?? false } }
