public import AppIntents
internal import Foundation
internal import IdentifiedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public nonisolated struct RelayIntents: AppIntentsPackage, Sendable {}

nonisolated struct AccountEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Account")
    static let defaultQuery = AccountEntityQuery()

    let id: UUID
    @Property(title: "Name") var name: String
    @Property(title: "Service") var service: String
    @Property(title: "Active") var isActive: Bool
    @Property(title: "Used") var used: Double

    init(id: UUID, name: String, service: String, isActive: Bool, used: Double) {
        self.id = id
        (self.name, self.service, self.isActive, self.used) = (name, service, isActive, used)
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(service)") }
}

nonisolated struct AccountEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Dependency private var store: AccountStore

    func entities(for identifiers: [UUID]) async -> [AccountEntity] { await allEntities().filter { [wanted = Set(identifiers)] account in wanted.contains(account.id) } }

    func entities(matching text: String) async -> [AccountEntity] {
        await allEntities().filter { account in account.name.localizedStandardContains(text) || account.service.localizedStandardContains(text) }
    }

    func allEntities() async -> [AccountEntity] { await store.entities }
}

nonisolated struct SwitchAccountIntent: AppIntent {
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    static let title: LocalizedStringResource = "Switch Account"
    static let description = IntentDescription("Signs the command line tool and app of a service in with another account.")
    static var parameterSummary: some ParameterSummary { Summary("Switch to \(\.$account)") }

    @Parameter(title: "Account", description: "The account to use from now on.") var account: AccountEntity
    @Dependency private var store: AccountStore

    func perform() async throws(AccountError) -> some IntentResult & ReturnsValue<AccountEntity> {
        try await store.switchAccount(to: account.id)
        return .result(value: account)
    }
}

nonisolated struct CheckUsageIntent: AppIntent {
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    static let title: LocalizedStringResource = "Check Usage"
    static let description = IntentDescription("Reads how much of its limit an account has used.")
    static var parameterSummary: some ParameterSummary { Summary("Check usage of \(\.$account)") }

    @Parameter(title: "Account", description: "The account to read.") var account: AccountEntity
    @Dependency private var store: AccountStore

    func perform() async throws(AccountError) -> some IntentResult & ReturnsValue<Double> { .result(value: try await store.readUse(of: account.id)) }
}

nonisolated struct RelayShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SwitchAccountIntent(), phrases: ["Switch to \(\.$account) in \(.applicationName)"], shortTitle: "Switch Account", systemImageName: "person.2")
        AppShortcut(intent: CheckUsageIntent(), phrases: ["Check usage of \(\.$account) in \(.applicationName)"], shortTitle: "Check Usage", systemImageName: "gauge")
    }
}

nonisolated extension AccountError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource { "\([cause.errorDescription, recoverySuggestion].compactMap(\.self).joined(separator: ". "))" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AccountStore {
    fileprivate var entities: [AccountEntity] {
        accounts.map { model in AccountEntity(id: model.id, name: model.account.identifyingName, service: model.provider.name, isActive: model.isActive, used: model.usedFraction(at: signInsCheckedAt))
        }
    }
}
