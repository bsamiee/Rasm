internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import Logging
internal import Processes
internal import Subprocess
internal import System

// --- [MODELS] --------------------------------------------------------------------------

private nonisolated struct ClaudeUsageReport: Decodable, Sendable {
    enum Meter: String, Sendable {
        case weeklyAll = "weekly_all"
        case weeklyScoped = "weekly_scoped"
    }

    struct Limit: Decodable, Sendable {
        struct Scope: Decodable, Sendable {
            struct Model: Decodable, Sendable { let displayName: String }

            let model: Model?
        }

        let kind: Lenient<Meter>
        let percent: Double
        let resetsAt: Date?
        let scope: Scope?

        var rateLimitKind: RateLimitKind? {
            switch (kind, scope?.model) {
            case (.known(.weeklyAll), _): .weekly
            case (.known(.weeklyScoped), .some(let model)): .model(model.displayName)
            case (.known(.weeklyScoped), .none), (.unknown, _): nil
            }
        }
    }

    struct RateLimits: Decodable, Sendable { let limits: [Limit]? }

    let rateLimitsAvailable: Bool?
    let rateLimits: RateLimits?

    func usage(observedAt: Date, signInExpiresAt: Date?) throws(AccountError) -> AccountUsage {
        switch (rateLimitsAvailable, rateLimits?.limits?.compactMap { limit in limit.rateLimitKind.map { kind in (kind: kind, limit: limit) } }) {
        case (false?, _): throw AccountError(.weeklyUsageMissing)
        case (_, nil): throw AccountError(.usageUnavailable(.claude))
        case (_, let windows?) where windows.isEmpty: throw AccountError(.weeklyUsageMissing)
        case (_, let windows?):
            return try AccountUsage(windows: windows, ordinaryUsageAllowed: nil, observedAt: observedAt, signInExpiresAt: signInExpiresAt) { entry throws(AccountError) in
                try RateLimitWindow(kind: entry.kind, percent: entry.limit.percent, resetsAt: entry.limit.resetsAt)
            }
        }
    }
}

private nonisolated struct ClaudeStreamMessage: Decodable, Sendable {
    struct Reply: Decodable, Sendable { let response: ClaudeUsageReport? }

    let response: Reply?
}

// --- [SERVICES] ------------------------------------------------------------------------

actor ClaudeClient: ProviderClient {
    // --- [STATE]

    nonisolated static let provider: Provider = .claude

    var remembered: ClaudeCredential?
    private var lockedItems: [LoginStore: JSONDocument<ClaudeCredentialItem>?] = [:]
    private nonisolated let active: ClaudeCredentialStore
    private nonisolated let locations: FileLocations
    private let environment: [Environment.Key: String]
    private nonisolated let username: String
    private let children = TurnQueue<Provider>()
    private let logger = Logger(label: String(reflecting: ClaudeClient.self))

    private static let output = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
        let candidate = environment["USER"].flatMap { value in value.isEmpty ? nil : value } ?? NSUserName()
        username = candidate.contains(#/^[a-zA-Z0-9._-]+$/#) ? candidate : "claude-code-user"
        active = ClaudeCredentialStore(home: locations.home, environment: environment, username: username)
    }

    private nonisolated func credentials(in store: LoginStore, under accounts: URL? = nil) -> ClaudeCredentialStore {
        switch store {
        case .active: active
        case .saved(let id): ClaudeCredentialStore(home: locations.home, environment: ["CLAUDE_CONFIG_DIR": locations.claudeDirectory(id, under: accounts).filePath.string], username: username)
        }
    }

    // --- [STORES]

    private func stored(in store: LoginStore) async throws(AccountError) -> StoredLogin<ClaudeCredential> {
        let credentials = credentials(in: store)
        let current = { @Sendable () async throws(AccountError) in try await credentials.login(in: credentials.readItem()) }
        let stored = try await current()
        switch stored {
        case .ended(.missing, of: .some), .ended(.ended, of: .some): return try await ClaudeCredentialStore.withLock(directories: [credentials.directory], current)
        case .held, .unidentified, .ended: return stored
        }
    }

    func read(_ store: LoginStore) async throws(AccountError) -> StoredLogin<ClaudeCredential> {
        switch lockedItems[store] {
        case let held?: return try credentials(in: store).login(in: held)
        case nil:
            let current = try await stored(in: store)
            switch (store, current) {
            case (.active, .unidentified):
                try await identify([store])
                return try await stored(in: store)
            default: return current
            }
        }
    }

    func write(_ login: ClaudeCredential, to store: LoginStore) async throws(AccountError) {
        let written = try await credentials(in: store).write(login, over: lockedItems[store].flatMap(\.self))
        lockedItems.updateValue(written, forKey: store)
    }

    func locking<Value: Sendable>(_ stores: [LoginStore], _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        do throws(AccountError) { return try await holding(stores, work) } catch where error.cause.reason.is(\.accountEntryMissing) {
            try await identify(stores)
            return try await holding(stores, work)
        }
    }

    private func holding<Value: Sendable>(_ stores: [LoginStore], _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        try await ClaudeCredentialStore.withLock(directories: stores.map { store in credentials(in: store).directory }) { () async throws(AccountError) in
            try await self.hold(stores)
            switch await Result(catching: { () async throws(AccountError) in try await work() }) {
            case .success(let value):
                switch await withTaskCancellationShield(operation: { await self.finish(stores, rereading: []) }) {
                case .success: break
                case .failure(let error): self.logger.error("saved copy of the active Claude login not deleted", error: error)
                }
                return value
            case .failure(let error): throw error.releasing(await withTaskCancellationShield { await self.finish(stores, rereading: stores) })
            }
        }
    }

    private func hold(_ stores: [LoginStore]) async throws(AccountError) { lockedItems = try await items(in: stores) }

    private func finish(_ stores: [LoginStore], rereading changed: [LoginStore]) async -> Result<Void, AccountError> {
        defer { lockedItems = [:] }
        return await Result { () async throws(AccountError) in
            let reread = try await items(in: changed)
            lockedItems = lockedItems.merging(reread) { _, current in current }
            try await deleteCopies(among: stores)
        }
    }

    private func deleteCopies(among stores: [LoginStore]) async throws(AccountError) {
        switch try ClaudeCredentialStore.accessToken(in: lockedItems[.active].flatMap(\.self)) {
        case let current?:
            try await stores.filter { store in store != .active }.async.forEach { store async throws(AccountError) in
                let (copy, item) = (credentials(in: store), lockedItems[store].flatMap(\.self))
                switch try ClaudeCredentialStore.accessToken(in: item) {
                case current:
                    switch (try copy.readAccount(), try copy.identity(), try active.identity()) {
                    case (let account?, let named?, let shown) where shown.map(named.isSameAccount(as:)) != true: try await active.writeAccount(account)
                    default: break
                    }
                    try await copy.deleteItem(overflowing: item?.known.keychainOverflow != nil)
                default: break
                }
            }
        case nil: break
        }
    }

    private nonisolated func items(in stores: [LoginStore]) async throws(AccountError) -> [LoginStore: JSONDocument<ClaudeCredentialItem>?] {
        Dictionary(
            try await stores.concurrentMap { store async throws(AccountError) -> (LoginStore, JSONDocument<ClaudeCredentialItem>?) in (store, try await self.credentials(in: store).readItem()) }
        ) { first, _ in first }
    }

    func releaseStore(id: UUID) async throws(AccountError) { try await credentials(in: .saved(id)).deleteItem() }

    func activeLoginChanges() -> [any AsyncSequence<Void, any Error> & Sendable] {
        [
            FileEvent.changes(of: [active.configFile]) { [active] () throws(AccountError) in try active.identity() },
            FileEvent.presence(of: ClaudeCredentialStore.storageWriteLockfile(in: active.directory), selfEvents: .ignore).map { present in try present.get() }.filter { present in !present }.map { _ in
                ()
            }
        ]
    }

    // --- [LAUNCH]

    func reconcile(_ accounts: [Account], movedFrom previous: URL?) async -> Bool {
        let moved = await Array((previous == nil ? [] : accounts).async.map { @Sendable [self] account in await moveStore(of: account, from: previous) }).allSatisfy(\.self)
        let (shown, items) = await (readItem(of: .active), accounts.concurrentMap { account in await self.readItem(of: .saved(account.id)) })
        let token = accessToken(in: shown)
        let current = shown[case: \.success].flatMap { item in Result { () throws(AccountError) in try active.login(in: item) }[case: \.success]?.login?.identity }
        zip(accounts, items).forEach { account, saved in
            let isActive = current?.isSameAccount(as: account.identity) == true
            log(isActive ? shown : saved, in: isActive ? .active : .saved(account.id), of: account)
        }
        let copies: [LoginStore] = zip(accounts, items).compactMap { account, saved in token != nil && accessToken(in: saved) == token ? .saved(account.id) : nil }
        switch copies.first {
        case .some: do throws(AccountError) { try await locking([.active] + copies) {} } catch { logger.error("interrupted Claude switch not finished", error: error) }
        case nil: break
        }
        return moved && !Task.isCancelled
    }

    private nonisolated func accessToken(in item: Result<JSONDocument<ClaudeCredentialItem>?, AccountError>) -> String? {
        Result { () throws(AccountError) in try ClaudeCredentialStore.accessToken(in: item.get()) }[case: \.success]?.flatMap(\.self)
    }

    private nonisolated func readItem(of store: LoginStore) async -> Result<JSONDocument<ClaudeCredentialItem>?, AccountError> {
        await Result { () async throws(AccountError) in try await credentials(in: store).readItem() }
    }

    private func moveStore(of account: Account, from previous: URL?) async -> Bool {
        let (source, destination) = (credentials(in: .saved(account.id), under: previous), credentials(in: .saved(account.id)))
        do throws(AccountError) {
            try await ClaudeCredentialStore.withLock(directories: [destination.directory]) { () async throws(AccountError) in try await source.moveItems(to: destination) }.forEach { moved in
                logger.notice("moved Claude login", metadata: account.metadata(["from": "\(moved.service, privacy: .public)", "to": "\(destination.service, privacy: .public)"]))
            }
            return true
        } catch {
            logger.error("Claude login move failed", error: error, metadata: account.metadata(["from": "\(source.service, privacy: .public)"]))
            return false
        }
    }

    private func log(_ item: Result<JSONDocument<ClaudeCredentialItem>?, AccountError>, in store: LoginStore, of account: Account) {
        let credentials = credentials(in: store)
        let service: Logger.MetadataValue = "\(credentials.service, privacy: .public)"
        do throws(AccountError) {
            let facts: [String: Logger.MetadataValue?] =
                switch try credentials.login(in: item.get()) {
                case .held(let login):
                    [
                        "login": "credential", "tokenExpires": login.token.expires.map { expiry in "\(expiry.formatted(.iso8601), privacy: .public)" },
                        "loginEnds": login.token.loginEnds.map { end in "\(end.formatted(.iso8601), privacy: .public)" }
                    ]
                case .unidentified: ["login": "unidentified"]
                case .ended(let cause, _): ["login": "signedOut", "cause": "\(cause, privacy: .public)"]
                }
            logger.info("read Claude store", metadata: account.metadata(facts.compactMapValues(\.self).merging(["service": service]) { stated, _ in stated }))
        } catch { logger.error("Claude store read failed", error: error, metadata: account.metadata(["service": service])) }
    }

    // --- [SIGN_IN]

    func authenticate(id: UUID, as expected: AccountIdentity?) async throws(AccountError) {
        let store = LoginStore.saved(id)
        let email: [String] = expected?.email.map { ["--email", $0] } ?? []
        try await run(Arguments(["auth", "login", "--claudeai"] + email), in: store, within: .seconds(300), output: .discarded)
        switch try await stored(in: store) {
        case .unidentified: try await identify([store])
        case .held, .ended: break
        }
    }

    func endLogin(of _: Account, in store: LoginStore) async throws(AccountError) { try await run(["auth", "logout"], in: store, within: .seconds(60), output: .discarded) }

    // --- [USAGE]

    func usage(of account: Account, in store: LoginStore) -> @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        { () async throws(AccountError) in
            try await self.children.perform(for: .claude, cancelled: AccountError(.cancelled)) { () async throws(AccountError) in try await self.readUsage(of: account, in: store) }
        }
    }

    private func readUsage(of account: Account, in store: LoginStore) async throws(AccountError) -> (AccountIdentity, AccountUsage) {
        let held = try await identified(store).login(of: account, in: store)
        do throws(AccountError) {
            let usage = try await report(from: store, holding: held.token).usage(observedAt: .now, signInExpiresAt: held.token.loginEnds)
            switch try credentials(in: store).identity() {
            case let current? where current.isSameAccount(as: account.identity): return (held.identity, usage)
            case .some, nil: throw AccountError(.activeAccountChanged(.claude))
            }
        } catch where !error.isCancellation {
            switch await Result(catching: { () async throws(AccountError) in try await stored(in: store).login(of: account, in: store) }) {
            case .failure(let ended) where ended.signIn != nil || ended.cause.reason.is(\.activeAccountChanged): throw ended
            case .success, .failure: throw error
            }
        }
    }

    private func identify(_ stores: [LoginStore]) async throws(AccountError) {
        try await children.perform(for: .claude, cancelled: AccountError(.cancelled)) { () async throws(AccountError) in
            try await stores.async.forEach { store async throws(AccountError) in _ = try await identified(store) }
        }
    }

    private func identified(_ store: LoginStore) async throws(AccountError) -> StoredLogin<ClaudeCredential> {
        let current = try await stored(in: store)
        switch current {
        case .held, .ended: return current
        case .unidentified:
            _ = try await report(from: store, holding: nil)
            return try await stored(in: store)
        }
    }

    // --- [CHILDREN]

    private static let usageRequest: String = #"{"type":"control_request","request_id":"usage","request":{"subtype":"get_usage","skip_behaviors":true}}"# + "\n"

    private func report(from store: LoginStore, holding token: ClaudeOAuthToken?) async throws(AccountError) -> ClaudeUsageReport {
        func printed(within limit: Duration) async throws(AccountError) -> Data {
            try await run(
                ["-p", "--safe-mode", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose", "--no-session-persistence"], in: store, within: limit,
                output: .data(limit: Configuration.outputByteLimit), input: .string(Self.usageRequest))
        }
        let output =
            token?.refreshesSoon == false ? try await printed(within: .seconds(60)) : try await withTaskCancellationShield { () async throws(AccountError) in try await printed(within: .seconds(180)) }
        let reports = try output.split(separator: UInt8(ascii: "\n")).map { line throws(AccountError) in
            try AccountError.catching { try Self.output.decode(ClaudeStreamMessage.self, from: line).response?.response }
        }
        switch reports.firstNonNil(\.self) {
        case let report?: return report
        case nil: throw AccountError(.usageUnavailable(.claude))
        }
    }

    @discardableResult private func run<Output: OutputProtocol>(
        _ arguments: Arguments, in store: LoginStore, within timeout: Duration, output: Output, input: some InputProtocol = .none
    ) async throws(AccountError) -> Output.OutputType {
        let credentials = credentials(in: store)
        try credentials.directory.createDirectory()
        let invocation = Configuration(
            executable: .name("claude"), arguments: arguments,
            environment: .custom(environment.filter { key, _ in !["ANTHROPIC_", "CLAUDE_", "CCR_"].contains(where: key.rawValue.hasPrefix) }).updating(credentials.variables),
            platformOptions: .session(shutDownWithin: .seconds(2)))
        do throws(ProcessError) {
            return try await invocation.run(input: input, output: output, error: .string(limit: Configuration.outputByteLimit), within: timeout, clock: SuspendingClock()) { _ in }.standardOutput
        } catch { throw AccountError(.claude, child: error) }
    }
}
