internal import AppIntents
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

struct AccountEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Account")
    static let defaultQuery = AccountEntityQuery()

    let id: UUID
    @Property(title: "Name") var name: String
    @Property(title: "Service") var service: String
    @Property(title: "Active") var isActive: Bool
    @Property(title: "Used") var used: Double?

    @MainActor init(_ model: AccountModel, at now: Date) {
        id = model.id
        name = model.account.identifyingName
        service = model.provider.name
        isActive = model.isActive
        used = model.currentUsage(at: now)?.usedFraction(at: now)
    }

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(service)") }
}

struct AccountEntityQuery: EntityStringQuery, EnumerableEntityQuery {
    static let allowedExecutionTargets: IntentExecutionTargets = .main

    @Dependency private var store: AccountStore

    func entities(for identifiers: [UUID]) async -> [AccountEntity] { await store.entities { [wanted = Set(identifiers)] in wanted.contains($0.id) } }

    func entities(matching text: String) async -> [AccountEntity] {
        await store.entities { model in model.account.identifyingName.localizedStandardContains(text) || model.provider.name.localizedStandardContains(text) }
    }

    func allEntities() async -> [AccountEntity] { await store.entities() }
}

struct SwitchAccountIntent: AppIntent {
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    static let title: LocalizedStringResource = "Switch Account"
    static let description: IntentDescription? = IntentDescription("Signs the command line tool and app of a service in with another account.")

    @Parameter(title: "Account", description: "The account to use from now on.") var account: AccountEntity
    @Dependency var store: AccountStore

    static var parameterSummary: some ParameterSummary { Summary("Switch to \(\.$account)") }

    @MainActor func perform() async throws(AccountError) -> some IntentResult & ReturnsValue<AccountEntity> {
        let selected = try await store.switchAccount(to: account.id)
        return .result(value: AccountEntity(selected, at: store.now()))
    }
}

struct CheckUsageIntent: AppIntent {
    static let allowedExecutionTargets: IntentExecutionTargets = .main
    static let supportedModes: IntentModes = [.background]
    static let title: LocalizedStringResource = "Check Usage"
    static let description: IntentDescription? = IntentDescription("Reads how much of its limit an account has used.")

    @Parameter(title: "Account", description: "The account to read.") var account: AccountEntity
    @Dependency private var store: AccountStore

    static var parameterSummary: some ParameterSummary { Summary("Check usage of \(\.$account)") }

    func perform() async throws(AccountError) -> some IntentResult & ReturnsValue<Double> { .result(value: try await store.readUse(of: account.id)) }
}

struct RelayShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SwitchAccountIntent(), phrases: ["Switch to \(\.$account) in \(.applicationName)"], shortTitle: "Switch Account", systemImageName: "person.2")
        AppShortcut(intent: CheckUsageIntent(), phrases: ["Check usage of \(\.$account) in \(.applicationName)"], shortTitle: "Check Usage", systemImageName: "gauge")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension AccountError: CustomLocalizedStringResourceConvertible { var localizedStringResource: LocalizedStringResource { "\(presentation)" } }

extension AccountStore {
    fileprivate func entities(matching matches: @MainActor (AccountModel) -> Bool = { _ in true }) -> [AccountEntity] {
        let date = now()
        return accounts.compactMap { matches($0) ? AccountEntity($0, at: date) : nil }
    }
}
