internal import CasePathsCore
internal import Foundation
internal import IdentifiedCollections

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
        case .connected:
            self.init(name: attempt.id.uuidString, title: "Signed in to \(attempt.provider.name)", body: "Its usage shows in the menu bar.", account: attempt.id, provider: attempt.provider)
        case .refused:
            self.init(name: attempt.id.uuidString, title: "Sign-in to \(attempt.provider.name) did not finish", body: "Open Relay to see why.", account: attempt.id, provider: attempt.provider)
        case .pending, .cancelling: return nil
        }
    }

    static func resets(of accounts: some Sequence<AccountModel>, at now: Date) -> [Self] {
        accounts.flatMap { model in
            (model.usage?.displayedWindows(at: now) ?? []).filter { window in window.blocks(at: now) }.compactMap { window in
                window.resetsAt.map { reset in
                    Self(
                        name: "\(model.id).\(window.kind)", title: "\(model.provider.name) limit reset", body: "\(window.name) usage is available again.", account: model.id, provider: model.provider,
                        deliversAt: reset, offersSwitch: !model.isActive)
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
