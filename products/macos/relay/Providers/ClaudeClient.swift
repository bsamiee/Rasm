internal import Algorithms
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

    let rateLimits: RateLimits?

    func usage(observedAt: Date, signInExpiresAt: Date?) throws(AccountError) -> AccountUsage {
        switch rateLimits?.limits?.compactMap({ limit in limit.rateLimitKind.map { kind in (kind: kind, limit: limit) } }) {
        case nil: throw .init(subject: Provider.claude.tool, reason: .usageUnavailable)
        case let windows? where windows.isEmpty: throw .init(subject: "Claude weekly usage", reason: .missing)
        case let windows?:
            return try AccountUsage(windows: windows, subject: "Claude usage", ordinaryUsageAllowed: nil, observedAt: observedAt, signInExpiresAt: signInExpiresAt) { entry throws(AccountError) in
                try RateLimitWindow(kind: entry.kind, percent: entry.limit.percent, resetsAt: entry.limit.resetsAt)
            }
        }
    }
}

private nonisolated struct ClaudeStreamMessage: Decodable { let usageReport: ClaudeUsageReport? }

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

    private static let output = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)

    init(locations: FileLocations, environment: [Environment.Key: String]) {
        self.locations = locations
        self.environment = environment
        let candidate = environment["USER"].flatMap { value in value.isEmpty ? nil : value } ?? NSUserName()
        username = candidate.contains(#/^[a-zA-Z0-9._-]+$/#) ? candidate : "claude-code-user"
        active = ClaudeCredentialStore(home: locations.home, environment: environment, username: username)
    }

    private func store(for account: Account, isActive: Bool) -> ClaudeCredentialStore { isActive ? active : privateStore(account.id) }

    private nonisolated func privateStore(_ id: UUID, under accounts: URL? = nil) -> ClaudeCredentialStore {
        let directory = locations.claudeDirectory(id, under: accounts).filePath.string
        return ClaudeCredentialStore(home: locations.home, environment: ["CLAUDE_CONFIG_DIR": directory], username: username)
    }

    func reconcileStores(_ accounts: [Account], movedFrom previous: URL?) async -> Bool {
        let moves = previous.map { directory in accounts.map { account in (id: account.id, source: privateStore(account.id, under: directory)) } } ?? []
        let reconciled = await Array(
            moves.async.map { @Sendable [self] move in
                let (id, source) = move
                let store = privateStore(id)
                let outcome = await Result { () async throws(AccountError) in
                    try await ClaudeCredentialStore.withLock(directories: [store.directory]) { () async throws(AccountError) in try await source.moveItems(to: store) }
                }
                switch outcome {
                case .success(true):
                    logger.notice("moved Claude login", metadata: Provider.claude.metadata(id, ["from": "\(source.service, privacy: .public)", "to": "\(store.service, privacy: .public)"]))
                    return true
                case .success(false): return true
                case .failure(let error):
                    logger.error("Claude login move failed", error: error, metadata: Provider.claude.metadata(id, ["from": "\(source.service, privacy: .public)"]))
                    return false
                }
            })
        let held = await Result { () async throws(AccountError) in try await active.read() }[case: \.success]?[case: \.credential]?.identity
        await accounts.async.forEach { account in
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
                    "login": "\(loginLabel, privacy: .public)", "cause": content[case: \.signedOut].map { (cause: SignInCause) -> Logger.MetadataValue in "\(cause, privacy: .public)" },
                    "tokenExpires": content.token?.expires.map { (expiry: Date) -> Logger.MetadataValue in "\(expiry.formatted(.iso8601), privacy: .public)" },
                    "loginEnds": content.token?.loginEnds.map { (end: Date) -> Logger.MetadataValue in "\(end.formatted(.iso8601), privacy: .public)" }
                ]
                logger.info("read Claude store", metadata: fields.merging(facts.compactMapValues(\.self)) { stated, _ in stated })
            } catch { logger.error("Claude store read failed", error: error, metadata: fields) }
        }
        return reconciled.allSatisfy(\.self) && !Task.isCancelled
    }

    nonisolated var driver: ProviderDriver {
        ProviderDriver(
            activeIdentity: { account async throws(AccountError) in try await self.activeIdentity(active: account) },
            activate: { account, outgoing, _ async throws(AccountError) in try await self.activate(account, outgoing: outgoing) },
            signOut: { account, isActive async throws(AccountError) in try await self.signOut(account, isActive: isActive) },
            deletePrivateStore: { id async throws(AccountError) in try await self.deletePrivateStore(id: id) },
            usage: .polling { account, isActive async throws(AccountError) in try await self.prepareUsage(for: account, isActive: isActive) })
    }

    // --- [ACTIVE_ACCOUNT]

    func activeIdentity(active account: Account?) async throws(AccountError) -> AccountIdentity? {
        let content = try await active.read()
        let identity: AccountIdentity? =
            switch content {
            case .credential(let held): held.identity
            case .signedOut, .unidentified: try active.identity()
            }
        switch (account, lastCredential) {
        case let (account?, saved?) where saved.identity.isSameAccount(as: account.identity) && identity.map(saved.identity.isSameAccount(as:)) != true:
            let store = privateStore(account.id)
            let written = try await ClaudeCredentialStore.withLock(directories: [store.directory]) { () async throws(AccountError) -> Bool in
                let item = try await store.readItem()
                let stored = try item?.known.claudeAiOauth.flatMap(ClaudeOAuthToken.init)?.expires
                switch stored {
                case let expiry? where saved.token.expires.map({ $0 > expiry }) != true: return false
                default:
                    try await store.write(saved, over: item)
                    return true
                }
            }
            logger.notice(
                written ? "saved credential to private store after outside sign-in" : "kept newer private store credential after outside sign-in",
                metadata: Provider.claude.metadata(account.id, ["service": "\(store.service, privacy: .public)"]))
        default: break
        }
        lastCredential = content[case: \.credential]
        return identity
    }

    nonisolated func pendingSwitch() throws(AccountError) -> ClaudePendingSwitch? {
        try locations.claudePendingSwitchFile.contents().flatMap { data throws(AccountError) in
            try AccountError.catching(subject: locations.claudePendingSwitchFile.lastPathComponent) { try JSONDecoder().decode(ClaudePendingSwitch?.self, from: data) }
        }
    }

    func completePendingSwitch(_ pending: ClaudePendingSwitch) async throws(AccountError) {
        try await ClaudeCredentialStore.withLock(directories: ([active] + pending.copies.map { id in privateStore(id) }).map(\.directory)) { () async throws(AccountError) in
            try await self.finish(pending)
        }
    }

    private nonisolated func finish(_ pending: ClaudePendingSwitch) async throws(AccountError) {
        let current = try await active.read().token?.accessToken
        try await AccountError.catching {
            try await pending.copies.async.forEach { id in
                let copy = privateStore(id)
                switch try await copy.read() {
                case .credential(let duplicate) where duplicate.token.accessToken == current:
                    try await active.writeAccount(duplicate.account)
                    try await copy.deleteItem()
                    logger.notice("restored active account file from duplicate, deleted duplicate", metadata: Provider.claude.metadata(id))
                default: break
                }
            }
            try Task.checkCancellation()
        }
        try await writePendingSwitch(nil)
    }

    private nonisolated func writePendingSwitch(_ pending: ClaudePendingSwitch?) async throws(AccountError) {
        let file = locations.claudePendingSwitchFile
        try await AccountError.catching(subject: file.lastPathComponent) { try JSONEncoder().encode(pending) }.write(to: file)
    }

    // --- [SWITCHES]

    func activate(_ account: Account, outgoing: Account?) async throws(AccountError) -> AccountIdentity {
        let incoming = privateStore(account.id)
        let outgoingStore = outgoing.map { outgoing in privateStore(outgoing.id) }
        let pending = ClaudePendingSwitch(incoming: account.id, outgoing: outgoing?.id)
        let last = lastCredential
        try await AccountError.catching {
            try await [active, incoming].async.forEach { store in
                switch try await store.read() {
                case .unidentified(let token): _ = try await report(of: store, holding: token)
                case .signedOut, .credential: break
                }
            }
            try Task.checkCancellation()
        }
        let credential = try await ClaudeCredentialStore.withLock(directories: [active, incoming, outgoingStore].compactMap(\.self).map(\.directory)) { () async throws(AccountError) in
            let current = try await self.active.read()
            let held = try await incoming.read()
            let stored = held[case: \.credential]
            let activeCredential = current[case: \.credential].flatMap { held in held.identity.isSameAccount(as: account.identity) ? held : nil }
            let outgoingCredential = outgoing.flatMap { outgoing in [current[case: \.credential], last].lazy.compactMap(\.self).first { held in held.identity.isSameAccount(as: outgoing.identity) } }
            let entering: ClaudeCredential =
                switch (activeCredential ?? stored, held) {
                case (let credential?, _) where credential.identity.isSameAccount(as: account.identity): credential
                case (_, .signedOut(let cause)): throw .init(subject: incoming.service, reason: .signInRequired(cause))
                case (_, .unidentified): throw .init(subject: "Claude account entry", reason: .missing)
                case (_, .credential): throw .init(subject: incoming.service, reason: .signInRequired(.otherAccount))
                }
            switch current.token {
            case let token? where ![activeCredential, outgoingCredential].contains(where: { $0?.token.accessToken == token.accessToken }): throw .init(.claude, .activeAccountChanged)
            default: break
            }
            let activeItem = try await self.active.readItem()
            let outgoingItem = try await outgoingStore?.readItem()
            try await self.writePendingSwitch(pending)
            do throws(AccountError) {
                switch outgoingCredential {
                case let saved?: try await outgoingStore?.write(saved, over: outgoingItem)
                case nil: break
                }
                switch activeCredential {
                case nil: try await self.active.write(entering, over: activeItem)
                case .some: break
                }
                try await incoming.deleteItem()
                try await self.writePendingSwitch(nil)
            } catch { throw error.releasing(await Result { () async throws(AccountError) in try await self.finish(pending) }) }
            self.logger.notice(
                "switched active store to account",
                metadata: Provider.claude.metadata(account.id, ["outgoingSaved": .stringConvertible(outgoingCredential != nil), "activeItemReplaced": .stringConvertible(activeCredential == nil)]))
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
        let email: [String] = expected?.email.map { ["--email", $0] } ?? []
        try await run(Arguments(["auth", "login", "--claudeai"] + email), store: store, within: .seconds(300), output: .discarded)
        let held = try await credential(in: store)
        switch expected {
        case let account? where !held.identity.isSameAccount(as: account):
            throw .init(subject: store.service, reason: .signInRequired(.otherAccount)).releasing(
                await Result { () async throws(AccountError) in try await run(["auth", "logout"], store: store, within: .seconds(60), output: .discarded) })
        default: return held.identity
        }
    }

    func signOut(_ account: Account, isActive: Bool) async throws(AccountError) {
        lastCredential = isActive ? nil : lastCredential
        try await run(["auth", "logout"], store: store(for: account, isActive: isActive), within: .seconds(60), output: .discarded)
    }

    func deletePrivateStore(id: UUID) async throws(AccountError) { try await privateStore(id).deleteItem() }

    // --- [USAGE]

    private func prepareUsage(for account: Account, isActive: Bool) async throws(AccountError) -> ProviderDriver.UsageRead {
        let store = store(for: account, isActive: isActive)
        let held = try await credential(in: store)
        return switch held.identity {
        case let identity where identity.isSameAccount(as: account.identity): .reading(try await readUsage(of: store, holding: held))
        default: throw isActive ? .init(.claude, .activeAccountChanged) : .init(subject: store.service, reason: .signInRequired(.otherAccount))
        }
    }

    private func readUsage(of store: ClaudeCredentialStore, holding held: ClaudeCredential) async throws(AccountError) -> AccountUsage {
        let outcome = await Result { () async throws(AccountError) in try await report(of: store, holding: held.token) }
        let report: ClaudeUsageReport
        switch outcome {
        case .success(let usage?): report = usage
        case .failure, .success(nil):
            let current = await Result { () async throws(AccountError) in try await store.read() }
            switch (current, outcome) {
            case (.success(.signedOut(let cause)), _): throw .init(subject: store.service, reason: .signInRequired(cause))
            case (_, .failure(let error)): throw error
            case (_, .success): throw .init(subject: "Claude Code usage report", reason: .missing)
            }
        }
        switch try await store.read() {
        case .credential(let credential) where credential.identity.isSameAccount(as: held.identity): return try report.usage(observedAt: Date(), signInExpiresAt: credential.token.loginEnds)
        case .signedOut(let cause): throw .init(subject: store.service, reason: .signInRequired(cause))
        case .credential, .unidentified: throw .init(.claude, .activeAccountChanged)
        }
    }

    // --- [CHILDREN]

    private func credential(in store: ClaudeCredentialStore) async throws(AccountError) -> ClaudeCredential {
        let first = try await store.read()
        let identified: ClaudeStoreContent
        switch first {
        case .unidentified(let token):
            _ = try await report(of: store, holding: token)
            identified = try await store.read()
        case .credential, .signedOut: identified = first
        }
        switch identified {
        case .credential(let held): return held
        case .unidentified: throw .init(subject: "Claude account entry", reason: .missing)
        case .signedOut(let cause): throw .init(subject: store.service, reason: .signInRequired(cause))
        }
    }

    private func report(of store: ClaudeCredentialStore, holding token: ClaudeOAuthToken) async throws(AccountError) -> ClaudeUsageReport? {
        let shield = token.refreshesSoon
        let policy: CancellationPolicy = shield ? .shield : .propagate
        return try await withTaskCancellationHandler { () async throws(AccountError) in
            try await reports.perform(for: .claude, cancelled: AccountError(.claude, .cancelled), cancellation: policy) { () async throws(AccountError) -> ClaudeUsageReport? in
                switch try await store.read().token {
                case let current? where current.accessToken == token.accessToken:
                    let printed: Data = try await self.run(
                        ["-p", "/usage", "--safe-mode", "--output-format", "stream-json", "--verbose", "--no-session-persistence"], store: store, within: shield ? .seconds(180) : .seconds(60),
                        output: .data(limit: Configuration.outputByteLimit))
                    let reports = try printed.split(separator: UInt8(ascii: "\n")).map { line throws(AccountError) -> ClaudeUsageReport? in
                        try AccountError.catching(subject: "Claude Code output") { try Self.output.decode(ClaudeStreamMessage.self, from: line).usageReport }
                    }
                    return reports.firstNonNil(\.self)
                default: throw .init(.claude, .activeAccountChanged)
                }
            }
        } onCancel: { [logger] in
            switch policy {
            case .propagate: break
            case .shield: logger.debug("usage read near token expiry runs past cancel", metadata: ["service": "\(store.service, privacy: .public)"])
            }
        }
    }

    @discardableResult private func run<Output: OutputProtocol>(
        _ arguments: Arguments, store: ClaudeCredentialStore, within timeout: Duration, output: Output
    ) async throws(AccountError) -> Output.OutputType {
        try store.directory.createDirectory()
        let invocation = Configuration(
            executable: .name("claude"), arguments: arguments,
            environment: .custom(environment.filter { key, _ in !["ANTHROPIC_", "CLAUDE_", "CCR_"].contains(where: key.rawValue.hasPrefix) }).updating(store.variables),
            platformOptions: .session(shutDownWithin: .seconds(2)))
        do throws(ProcessError) { return try await invocation.run(input: .none, output: output, error: .string(limit: Configuration.outputByteLimit), within: timeout) { _ in }.standardOutput } catch {
            throw .init(.claude, child: error)
        }
    }
}
