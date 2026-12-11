internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Errors
internal import Files
internal import Foundation
internal import Logging
internal import OrderedCollections
internal import Processes
internal import Subprocess
internal import System
internal import Telemetry

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct ClaudePendingSwitch: Codable, Sendable {
    let incoming: UUID
    let outgoing: UUID?

    var copies: [UUID] { [incoming, outgoing].compactMap(\.self) }
}

private nonisolated struct ClaudeUsageReport: Decodable, Sendable {
    enum Meter: String, Sendable {
        case weeklyAll = "weekly_all"
        case weeklyScoped = "weekly_scoped"
    }

    struct Limit: Decodable, Sendable {
        struct Scope: Decodable, Sendable {
            struct Model: Decodable, Sendable {
                let displayName: String
            }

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

    struct RateLimits: Decodable, Sendable {
        let limits: [Limit]?
    }

    let rateLimits: RateLimits?

    func usage(observedAt: Date, signInExpiresAt: Date?) throws(AccountError) -> AccountUsage {
        guard let limits = rateLimits?.limits else { throw AccountError(subject: Provider.claude.tool, reason: .usageUnavailable) }
        let known = limits.compactMap { limit in limit.rateLimitKind.map { kind in (kind, limit) } }
        let usage = try AccountUsage(windows: known, subject: "Claude usage", ordinaryUsageAllowed: nil, observedAt: observedAt, signInExpiresAt: signInExpiresAt) { entry throws(AccountError) in
            try RateLimitWindow(kind: entry.0, percent: entry.1.percent, resetsAt: entry.1.resetsAt)
        }
        guard !usage.windows.isEmpty else { throw AccountError(subject: "Claude weekly usage", reason: .missing) }
        return usage
    }
}

private nonisolated struct ClaudeStreamMessage: Decodable {
    let usageReport: ClaudeUsageReport?
}

// --- [SERVICES] ------------------------------------------------------------------------

actor ClaudeClient {
    // --- [STATE]

    nonisolated let active: ClaudeCredentialStore
    private let locations: FileLocations
    private let environment: [Environment.Key: String]
    private let username: String
    private let logger = Logger(label: String(reflecting: ClaudeClient.self))
    private var lastCredential: ClaudeCredential?
    private let reports = TurnQueue<Provider>()

    private static let output: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
        let candidate = environment["USER"].flatMap { value in value.isEmpty ? nil : value } ?? NSUserName()
        username = candidate.contains(#/^[a-zA-Z0-9._-]+$/#) ? candidate : "claude-code-user"
        active = ClaudeCredentialStore(home: locations.home, environment: environment, username: username)
    }

    private func store(for account: Account, isActive: Bool) -> ClaudeCredentialStore {
        isActive ? active : privateStore(account.id)
    }

    private nonisolated func privateStore(_ id: UUID, under accounts: URL? = nil) -> ClaudeCredentialStore {
        let directory = locations.claudeDirectory(id, under: accounts).filePath.string
        return ClaudeCredentialStore(home: locations.home, environment: ["CLAUDE_CONFIG_DIR": directory], username: username)
    }

    func reconcileStores(_ accounts: [Account], movedFrom previous: URL?) async -> Bool {
        var reconciled = true
        for (id, source) in accounts.compactMap({ (account: Account) in previous.map { (previous: URL) in (account.id, privateStore(account.id, under: previous)) } }) {
            let store = privateStore(id)
            do throws(AccountError) {
                let moved = try await ClaudeCredentialStore.withLock(directories: [store.directory]) { () async throws(AccountError) in try await source.moveItems(to: store) }
                if moved { logger.notice("moved Claude login", metadata: Provider.claude.metadata(id, ["from": "\(source.service, privacy: .public)", "to": "\(store.service, privacy: .public)"])) }
            } catch {
                reconciled = false
                logger.error("Claude login move failed", error: error, metadata: Provider.claude.metadata(id, ["from": "\(source.service, privacy: .public)"]))
            }
        }
        let held = await Result { () async throws(AccountError) in try await active.read() }[case: \.success]?[case: \.credential]?.identity
        for account in accounts {
            let store = held.map(account.identity.isSameAccount(as:)) == true ? active : privateStore(account.id)
            let fields = Provider.claude.metadata(account.id, ["service": "\(store.service, privacy: .public)"])
            do throws(AccountError) {
                let content = try await store.read()
                let loginLabel: String =
                    switch content {
                        case .signedOut: "signedOut"
                        case .unidentified: "unidentified"
                        case .credential: "credential"
                    }
                let facts: [String: Logger.MetadataValue?] = [
                    "login": "\(loginLabel, privacy: .public)",
                    "cause": content[case: \.signedOut].map { (cause: SignInCause) -> Logger.MetadataValue in "\(cause, privacy: .public)" },
                    "tokenExpires": content.token?.expires.map { (expiry: Date) -> Logger.MetadataValue in "\(expiry.formatted(.iso8601), privacy: .public)" },
                    "loginEnds": content.token?.loginEnds.map { (end: Date) -> Logger.MetadataValue in "\(end.formatted(.iso8601), privacy: .public)" },
                ]
                logger.info("read Claude store", metadata: fields.merging(facts.compactMapValues(\.self)) { stated, _ in stated })
            } catch {
                logger.error("Claude store read failed", error: error, metadata: fields)
            }
        }
        return reconciled
    }

    nonisolated var driver: ProviderDriver {
        ProviderDriver(
            activeIdentity: { account async throws(AccountError) in try await self.activeIdentity(active: account) },
            activate: { account, outgoing, _ async throws(AccountError) in try await self.activate(account, outgoing: outgoing) },
            signIn: { target async throws(AccountError) in .identity(try await self.signIn(target)) },
            signOut: { account, isActive async throws(AccountError) in try await self.signOut(account, isActive: isActive) },
            deletePrivateStore: { id async throws(AccountError) in try await self.deletePrivateStore(id: id) },
            usage: .polling { account, isActive async throws(AccountError) in try await self.prepareUsage(for: account, isActive: isActive) },
        )
    }

    // --- [ACTIVE_ACCOUNT]

    func activeIdentity(active account: Account?) async throws(AccountError) -> AccountIdentity? {
        let content = try await active.read()
        let identity = if let held = content[case: \.credential] { held.identity } else { try active.identity() }
        if let account, let saved = lastCredential, saved.identity.isSameAccount(as: account.identity), !(identity.map(saved.identity.isSameAccount(as:)) ?? false) {
            let store = privateStore(account.id)
            let written = try await ClaudeCredentialStore.withLock(directories: [store.directory]) { () async throws(AccountError) -> Bool in
                let item = try await store.readItem()
                let stored = try item?.known.claudeAiOauth.flatMap(ClaudeOAuthToken.init)?.expires
                guard stored.map({ stored in saved.token.expires.map { expiry in expiry > stored } ?? false }) ?? true else { return false }
                try await store.write(saved, over: item)
                return true
            }
            logger.notice(
                written ? "saved credential to private store after outside sign-in" : "kept newer private store credential after outside sign-in",
                metadata: Provider.claude.metadata(account.id, ["service": "\(store.service, privacy: .public)"]),
            )
        }
        lastCredential = content[case: \.credential]
        return identity
    }

    nonisolated func pendingSwitch() throws(AccountError) -> ClaudePendingSwitch? {
        try locations.claudePendingSwitchFile.contents().flatMap { data throws(AccountError) in
            try JSONDecoder().decode(ClaudePendingSwitch?.self, from: data, subject: locations.claudePendingSwitchFile.lastPathComponent)
        }
    }

    func completePendingSwitch(_ pending: ClaudePendingSwitch) async throws(AccountError) {
        try await ClaudeCredentialStore.withLock(directories: ([active] + pending.copies.map { id in privateStore(id) }).map(\.directory)) { () async throws(AccountError) in
            try await self.finish(pending)
        }
    }

    private nonisolated func finish(_ pending: ClaudePendingSwitch) async throws(AccountError) {
        let current = try await active.read().token?.accessToken
        for id in pending.copies {
            let copy = privateStore(id)
            if let duplicate = try await copy.read()[case: \.credential], duplicate.token.accessToken == current {
                try await active.writeAccount(duplicate.account)
                try await copy.deleteItem()
                logger.notice("restored active account file from duplicate, deleted duplicate", metadata: Provider.claude.metadata(id))
            }
        }
        try await writePendingSwitch(nil)
    }

    private nonisolated func writePendingSwitch(_ pending: ClaudePendingSwitch?) async throws(AccountError) {
        try await JSONEncoder().encode(pending, subject: locations.claudePendingSwitchFile.lastPathComponent).write(to: locations.claudePendingSwitchFile)
    }

    // --- [SWITCHES]

    func activate(_ account: Account, outgoing: Account?) async throws(AccountError) -> AccountIdentity {
        let incoming = privateStore(account.id)
        let outgoingStore = outgoing.map { outgoing in privateStore(outgoing.id) }
        let pending = ClaudePendingSwitch(incoming: account.id, outgoing: outgoing?.id)
        let last = lastCredential
        for store in [active, incoming] {
            if let token = try await store.read()[case: \.unidentified] { _ = try await report(of: store, holding: token) }
        }
        let credential = try await ClaudeCredentialStore.withLock(directories: [active, incoming, outgoingStore].compactMap(\.self).map(\.directory)) {
            () async throws(AccountError) in
            let current = try await self.active.read()
            let held = try await incoming.read()
            let stored = held[case: \.credential]
            let activeCredential = current[case: \.credential].flatMap { held in held.identity.isSameAccount(as: account.identity) ? held : nil }
            let outgoingCredential = outgoing.flatMap { outgoing in
                [current[case: \.credential], last].lazy.compactMap(\.self).first { held in held.identity.isSameAccount(as: outgoing.identity) }
            }
            guard let entering = activeCredential ?? stored, entering.identity.isSameAccount(as: account.identity) else {
                throw switch held {
                    case .signedOut(let cause): AccountError(subject: incoming.service, reason: .signInRequired(cause))
                    case .unidentified: AccountError(subject: "Claude account entry", reason: .missing)
                    case .credential: AccountError(subject: incoming.service, reason: .signInRequired(.otherAccount))
                }
            }
            guard current.token.map({ token in [activeCredential, outgoingCredential].contains { held in held?.token.accessToken == token.accessToken } }) ?? true else {
                throw AccountError(.claude, .activeAccountChanged)
            }
            let activeItem = try await self.active.readItem()
            let outgoingItem = try await outgoingStore?.readItem()
            try await self.writePendingSwitch(pending)
            do throws(AccountError) {
                if let outgoingCredential { try await outgoingStore?.write(outgoingCredential, over: outgoingItem) }
                if activeCredential == nil { try await self.active.write(entering, over: activeItem) }
                try await incoming.deleteItem()
                try await self.writePendingSwitch(nil)
            } catch {
                throw error.releasing(await Result { () async throws(AccountError) in try await self.finish(pending) })
            }
            self.logger.notice(
                "switched active store to account",
                metadata: Provider.claude.metadata(account.id, ["outgoingSaved": .stringConvertible(outgoingCredential != nil), "activeItemReplaced": .stringConvertible(activeCredential == nil)]),
            )
            return entering
        }
        lastCredential = credential
        return credential.identity
    }

    // --- [SIGN_IN]

    func signIn(_ target: SignInTarget) async throws(AccountError) -> AccountIdentity {
        let (store, expected): (ClaudeCredentialStore, AccountIdentity?) =
            switch target {
                case .newAccount(let id): (privateStore(id), nil)
                case .account(let account, let isActive): (store(for: account, isActive: isActive), account.identity)
            }
        let email: [String] = expected.map { identity in ["--email", identity.email] } ?? []
        try await run(Arguments(["auth", "login", "--claudeai"] + email), store: store, within: .seconds(300), output: .discarded)
        let held = try await credential(in: store)
        guard expected.map(held.identity.isSameAccount(as:)) ?? true else {
            throw AccountError(subject: store.service, reason: .signInRequired(.otherAccount)).releasing(
                await Result { () async throws(AccountError) in try await run(["auth", "logout"], store: store, within: .seconds(60), output: .discarded) }
            )
        }
        return held.identity
    }

    func signOut(_ account: Account, isActive: Bool) async throws(AccountError) {
        if isActive { lastCredential = nil }
        try await run(["auth", "logout"], store: store(for: account, isActive: isActive), within: .seconds(60), output: .discarded)
    }

    func deletePrivateStore(id: UUID) async throws(AccountError) {
        try await privateStore(id).deleteItem()
    }

    // --- [USAGE]

    private func prepareUsage(for account: Account, isActive: Bool) async throws(AccountError) -> ProviderDriver.UsageRead {
        let store = store(for: account, isActive: isActive)
        let held = try await credential(in: store)
        guard held.identity.isSameAccount(as: account.identity) else {
            throw isActive ? AccountError(.claude, .activeAccountChanged) : AccountError(subject: store.service, reason: .signInRequired(.otherAccount))
        }
        if held.token.refreshesSoon {
            return .credentialRefresh(try await readUsage(of: store, holding: held))
        }
        return .request { () async throws(AccountError) in try await self.readUsage(of: store, holding: held) }
    }

    private func readUsage(of store: ClaudeCredentialStore, holding held: ClaudeCredential) async throws(AccountError) -> AccountUsage {
        let outcome = await Result { () async throws(AccountError) in try await report(of: store, holding: held.token) }
        guard case .success(.some(let report)) = outcome else {
            if case .success(.signedOut(let cause)) = await Result(catching: { () async throws(AccountError) in try await store.read() }) {
                throw AccountError(subject: store.service, reason: .signInRequired(cause))
            }
            _ = try outcome.get()
            throw AccountError(subject: "Claude Code usage report", reason: .missing)
        }
        let current = try await store.read()
        guard case .credential(let credential) = current, credential.identity.isSameAccount(as: held.identity) else {
            throw current[case: \.signedOut].map { cause in AccountError(subject: store.service, reason: .signInRequired(cause)) } ?? AccountError(.claude, .activeAccountChanged)
        }
        return try report.usage(observedAt: Date(), signInExpiresAt: credential.token.loginEnds)
    }

    // --- [CHILDREN]

    private func credential(in store: ClaudeCredentialStore) async throws(AccountError) -> ClaudeCredential {
        let first = try await store.read()
        if let token = first[case: \.unidentified] { _ = try await report(of: store, holding: token) }
        switch first.is(\.unidentified) ? try await store.read() : first {
            case .credential(let held): return held
            case .unidentified: throw AccountError(subject: "Claude account entry", reason: .missing)
            case .signedOut(let cause): throw AccountError(subject: store.service, reason: .signInRequired(cause))
        }
    }

    private func report(of store: ClaudeCredentialStore, holding token: ClaudeOAuthToken) async throws(AccountError) -> ClaudeUsageReport? {
        let shield = token.refreshesSoon
        return try await withTaskCancellationHandler { () async throws(AccountError) in
            try await reports.perform(for: .claude, cancelled: AccountError(.claude, .cancelled)) { () async throws(AccountError) in
                let read = { () async throws(AccountError) -> ClaudeUsageReport? in
                    guard try await store.read().token?.accessToken == token.accessToken else { throw AccountError(.claude, .activeAccountChanged) }
                    let printed: Data = try await self.run(
                        ["-p", "/usage", "--safe-mode", "--output-format", "stream-json", "--verbose", "--no-session-persistence"],
                        store: store,
                        within: shield ? .seconds(180) : .seconds(60),
                        output: .data(limit: 1 << 20),
                    )
                    let reports = try printed.split(separator: UInt8(ascii: "\n")).map { line throws(AccountError) -> ClaudeUsageReport? in
                        try Self.output.decode(ClaudeStreamMessage.self, from: line, subject: "Claude Code output").usageReport
                    }
                    return reports.lazy.compactMap(\.self).first
                }
                return if shield {
                    try await withTaskCancellationShield { () async throws(AccountError) in try await read() }
                } else {
                    try await read()
                }
            }
        } onCancel: { [logger] in
            if shield { logger.debug("usage read near token expiry runs past cancel", metadata: ["service": "\(store.service, privacy: .public)"]) }
        }
    }

    @discardableResult
    private func run<Output: OutputProtocol>(
        _ arguments: Arguments,
        store: ClaudeCredentialStore,
        within timeout: Duration,
        output: Output,
    ) async throws(AccountError) -> Output.OutputType {
        try store.directory.createDirectory()
        let invocation = Configuration(
            executable: .name("claude"),
            arguments: arguments,
            environment: .custom(environment.filter { key, _ in !["ANTHROPIC_", "CLAUDE_", "CCR_"].contains(where: key.rawValue.hasPrefix) }).updating(store.variables),
            platformOptions: .session(shutDownWithin: .seconds(2)),
        )
        do throws(DomainError<ProcessReason>) {
            return try await invocation.run(input: .none, output: output, error: .string(limit: 1 << 20), within: timeout) { _ in }.standardOutput
        } catch {
            throw AccountError(.claude, child: error)
        }
    }
}
