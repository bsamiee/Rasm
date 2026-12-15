internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import IdentifiedCollections
internal import Interface
internal import Logging
internal import Network
internal import Observation
internal import Subprocess
internal import SwiftUI
internal import System
internal import Tracing
internal import os

// --- [SERVICES] ------------------------------------------------------------------------

@Observable final class AccountStore {
    private struct Records: Codable {
        let records: IdentifiedArrayOf<AccountModel>
        let directory: URL?
    }

    private enum Lifecycle { case starting, ready, stopping }

    private enum MenuVisibility {
        case hidden(lastOpened: ContinuousClock.Instant?)
        case visible(since: ContinuousClock.Instant)

        var isVisible: Bool {
            switch self {
            case .visible: true
            case .hidden: false
            }
        }

        var lastOpened: ContinuousClock.Instant? {
            switch self {
            case .visible(let opened): opened
            case .hidden(let opened): opened
            }
        }

        var refreshSpacing: Duration {
            switch self {
            case .visible: AccountModel.usageReadSpacing.active
            case .hidden(let opened):
                switch opened?.duration(to: .now) {
                case .some(..<Duration.seconds(15 * 60)): .seconds(5 * 60)
                case .some(..<Duration.seconds(60 * 60)): .seconds(15 * 60)
                default: AccountModel.usageReadSpacing.inactive
                }
            }
        }
    }

    private nonisolated enum RefreshTick: Equatable, Sendable { case due, rescheduled }

    private nonisolated struct ProviderTurn: Sendable {
        let provider: Provider
        let client: any ProviderClient
    }

    // --- [STATE]

    private(set) var accounts: IdentifiedArrayOf<AccountModel> = []
    private(set) var authentication: AuthenticationPresentation?
    private(set) var storageState: StorageState = .loading
    private var lifecycle = Lifecycle.starting
    private var authenticationTask: Task<Void, Never>?
    @ObservationIgnored private var root: Task<Void, Never>?
    @ObservationIgnored private var menuRead: Task<Void, Never>?
    @ObservationIgnored private var menuVisibility = MenuVisibility.hidden(lastOpened: nil)
    @ObservationIgnored private var recordedDirectory: URL?
    @ObservationIgnored private var refreshWake: AsyncStream<Void>.Continuation?

    private let turns = TurnQueue<Provider>()
    private let writes = TurnQueue<URL>()
    private let saves = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let locations: FileLocations
    private let claude: ClaudeClient
    private let codex: CodexClient
    private let antigravity: AntigravityClient
    private let logger = Logging.Logger(label: String(reflecting: AccountStore.self))
    private let signposter = OSSignposter(subsystem: AppIdentity.current.identifier, category: String(reflecting: AccountStore.self))
    private let decoder = JSONDecoder(
        dateDecodingStrategy: .custom { decoder in try decoder.singleValueContainer().decodeIfMatching(String.self).map { value in try Date(value, strategy: .iso8601) } ?? Date(from: decoder) })
    private let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])

    init(environment: [Subprocess.Environment.Key: String]) {
        locations = FileLocations(environment: environment)
        claude = ClaudeClient(locations: locations, environment: environment)
        codex = CodexClient(locations: locations, environment: environment)
        antigravity = AntigravityClient(locations: locations, environment: environment)
    }

    var canReorderAccounts: Bool { lifecycle == .ready && accounts.count > 1 }

    var canAddAccount: Bool { lifecycle == .ready && authenticationTask == nil }

    func canActivate(_ model: AccountModel) -> Bool { lifecycle == .ready && model.canActivate }

    func canSignIn(_ model: AccountModel) -> Bool { canAddAccount && model.acceptsOperation }

    func canRemove(_ model: AccountModel) -> Bool { lifecycle == .ready && model.acceptsOperation }

    private func models(_ provider: Provider) -> [AccountModel] { accounts.filter { model in model.provider == provider } }
    private func active(_ provider: Provider) -> AccountModel? { accounts.first { model in model.provider == provider && model.isActive } }
    private func matching(_ identity: AccountIdentity, provider: Provider) -> AccountModel? { accounts.first { model in model.provider == provider && model.identity.isSameAccount(as: identity) } }

    private func client(for provider: Provider) -> any ProviderClient {
        switch provider {
        case .claude: claude
        case .openAI: codex
        case .antigravity: antigravity
        }
    }

    // --- [OPERATIONS]

    @discardableResult private func withTurn<Value>(_ provider: Provider, _ work: @MainActor (ProviderTurn) async -> Value) async -> Value? {
        switch lifecycle {
        case .stopping: return nil
        case .starting, .ready: break
        }
        do throws(CancellationError) {
            return try await turns.perform(for: provider) {
                switch lifecycle {
                case .starting, .ready: Optional(await work(ProviderTurn(provider: provider, client: client(for: provider))))
                case .stopping: nil
                }
            }
        } catch { return nil }
    }

    @discardableResult private func withUrgentTurn<Value>(_ provider: Provider, for model: AccountModel?, _ work: @MainActor (ProviderTurn) async -> Value) async -> Value? {
        let interrupted = models(provider).filter { other in other !== model && other.running?.kind == .refresh }
        interrupted.forEach { other in other.running?.task.cancel() }
        defer { interrupted.forEach(launchUsage) }
        return await withTurn(provider, work)
    }

    @discardableResult private func launch(_ operation: AccountOperation, id: UUID, provider: Provider, model: AccountModel?, _ work: @escaping @MainActor (UUID) async -> Void) -> Task<Void, Never> {
        let previous = model?.running?.task
        previous?.cancel()
        let token = UUID()
        let task = Task(name: operation.name.description) { [self] in
            defer {
                switch (model, operation) {
                case (let model?, .activate) where model.running?.token == token && model.isActive && !Task.isCancelled:
                    model.running = nil
                    refresh([model])
                case (let model?, .signIn) where model.running?.token == token && model.isConnected && !Task.isCancelled:
                    model.running = nil
                    launchUsage(model)
                case (let model?, _) where model.running?.token == token: model.running = nil
                default: break
                }
                switch operation {
                case .signIn:
                    authenticationTask = nil
                    switch authentication {
                    case let pending? where pending.id == id && Task.isCancelled: authentication = nil
                    default: break
                    }
                case .activate, .refresh, .remove: break
                }
            }
            switch operation {
            case .refresh, .remove: await previous?.value
            case .activate, .signIn: break
            }
            switch lifecycle {
            case .ready where !Task.isCancelled && (model.map { accounts[id: id] === $0 } ?? true):
                let interval = signposter.beginInterval(operation.name, id: signposter.makeSignpostID(), "\(id, privacy: .public)")
                defer { signposter.endInterval(operation.name, interval) }
                let fields: Logging.Logger.Metadata = ["operation": "\(operation.name, privacy: .public)"]
                logger.log(level: operation.level, "account operation started", metadata: model?.account.metadata(fields) ?? provider.metadata(id, fields))
                await withSpan(operation.name.description) { span in
                    span.attributes["account.id"] = id.uuidString
                    await work(token)
                }
            default: break
            }
        }
        model?.running = (token, operation, task)
        return task
    }

    func activate(_ id: UUID) {
        switch accounts[id: id] {
        case let model? where canActivate(model):
            let superseded = models(model.provider).compactMap { other in other !== model && other.running?.kind == .activate ? other.running?.task : nil }
            superseded.forEach { $0.cancel() }
            launch(.activate, id: id, provider: model.provider, model: model) { [self] _ in
                let switched = await withUrgentTurn(model.provider, for: model) { turn -> AccountModel? in
                    do throws(AccountError) {
                        do throws(AccountError) { try await switchLocked(to: model, turn: turn) } catch where error.cause.reason.is(\.activeAccountChanged) {
                            await readActiveLocked(turn)
                            try await switchLocked(to: model, turn: turn)
                        }
                        return model
                    } catch {
                        record(error, of: .activate, for: model)
                        await withTaskCancellationShield { await readActiveLocked(turn) }
                        return nil
                    }
                }.flatMap(\.self)
                await superseded.async.forEach { task in await task.value }
                switch switched {
                case let model? where !Task.isCancelled: await relaunchApplications(using: model)
                default: break
                }
            }
        default: break
        }
    }

    private func switchLocked(to model: AccountModel, turn: ProviderTurn) async throws(AccountError) {
        try AccountError.catching { try Task.checkCancellation() }
        try model.update(await turn.client.activate(model.account, outgoing: active(turn.provider)?.account))
        clearFailure(for: model)
        select(model, provider: turn.provider)
        saves.continuation.yield()
        logger.notice("switched account", metadata: model.account.metadata())
    }

    private func relaunchApplications(using model: AccountModel) async {
        do throws(AccountError) {
            try await client(for: model.provider).relaunchApplications(using: model.account).forEach { application in
                logger.notice("reopened application", metadata: model.account.metadata(["application": "\(application.bundleIdentifier ?? "", privacy: .public)"]))
            }
        } catch { record(error, of: .activate, for: model) }
    }

    func remove(_ id: UUID) {
        switch accounts[id: id] {
        case let model? where canRemove(model):
            launch(.remove, id: id, provider: model.provider, model: model) { [self] _ in
                await withUrgentTurn(model.provider, for: model) { turn in
                    await readActiveLocked(turn)
                    do throws(AccountError) {
                        try AccountError.catching { try Task.checkCancellation() }
                        switch await Result(catching: { () async throws(AccountError) in try await turn.client.signOut(model.account, in: model.loginStore) }) {
                        case .success: break
                        case .failure(let error) where error.signIn != nil: break
                        case .failure(let error): throw error
                        }
                        try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStore(id, provider: turn.provider) }
                        accounts[id: id] = nil
                        switch authentication?.id {
                        case id: dismissAuthentication()
                        default: break
                        }
                        saves.continuation.yield()
                        logger.notice("removed account", metadata: model.account.metadata())
                    } catch { record(error, of: .remove, for: model) }
                    await withTaskCancellationShield { await readActiveLocked(turn) }
                }
            }
        default: break
        }
    }

    // --- [AUTHENTICATION]

    func addAccount(_ provider: Provider) {
        switch lifecycle {
        case .ready where canAddAccount: authenticate(nil, provider: provider)
        default: break
        }
    }

    func signIn(_ id: UUID) {
        switch accounts[id: id] {
        case let model? where canSignIn(model): authenticate(model, provider: model.provider)
        default: break
        }
    }

    func cancelAuthentication() {
        switch authentication {
        case let pending? where pending.phase.is(\.pending):
            logger.notice("sign-in cancel requested", metadata: pending.provider.metadata(pending.id))
            authentication?.phase = .cancelling
            authenticationTask?.cancel()
        default: break
        }
    }

    func dismissAuthentication() {
        switch authentication?.phase {
        case .refused, .connected: authentication = nil
        default: break
        }
    }

    private func authenticate(_ existing: AccountModel?, provider: Provider) {
        let storeID = UUID()
        let id = existing?.id ?? storeID
        authentication = AuthenticationPresentation(id: id, provider: provider, phase: .pending)
        authenticationTask = launch(.signIn, id: id, provider: provider, model: existing) { [self] _ in
            let outcome = await Result { () async throws(AccountError) -> AccountModel? in
                let identity = try await client(for: provider).signIn(id: storeID, as: existing?.identity)
                let connected = await withUrgentTurn(provider, for: existing) { turn in
                    await readActiveLocked(turn)
                    return await Result { () async throws(AccountError) in try await connectLocked(identity, id: storeID, existing: existing, turn: turn) }
                }
                switch connected {
                case let connected?: return try connected.get()
                case nil: throw AccountError(.cancelled)
                }
            }
            await releaseStore(storeID, provider: provider)
            switch outcome {
            case .success(let model?):
                authentication = existing == nil ? AuthenticationPresentation(id: model.id, provider: provider, phase: .connected) : nil
                switch existing {
                case nil: launchUsage(model)
                case .some: break
                }
                switch active(provider) {
                case let current? where current === model: await relaunchApplications(using: model)
                default: break
                }
            case .success(nil): break
            case .failure(let error) where error.isCancellation || Task.isCancelled:
                logger.notice("sign-in canceled", metadata: provider.metadata(id))
                authentication = nil
            case .failure(let error):
                switch existing {
                case let model?: record(error, of: .signIn, for: model)
                case nil: logger.error("sign-in failed for new account", error: error, metadata: provider.metadata(id))
                }
                authentication?.phase = .refused(.failure(error))
            }
        }
    }

    private func connectLocked(_ identity: AccountIdentity, id: UUID, existing: AccountModel?, turn: ProviderTurn) async throws(AccountError) -> AccountModel? {
        let connected: AccountModel
        switch existing ?? matching(identity, provider: turn.provider) {
        case let target? where !target.identity.isSameAccount(as: identity):
            let actual = Account(id: id, provider: turn.provider, identity: identity)
            authentication?.phase = .refused(.differentAccount(expected: target.account.identifyingName, signedInAs: actual.identifyingName))
            return nil
        case let target?:
            try await turn.client.renew(target.account, in: target.loginStore, from: id)
            try target.update(identity)
            target.usage = target.usage.afterSignIn
            mark(target, signIn: nil)
            try await save().get()
            connected = target
        case nil:
            connected = AccountModel(account: Account(id: id, provider: turn.provider, identity: identity), usage: .unavailable)
            try await save(installing: connected).get()
        }
        logger.notice("signed in account", metadata: connected.account.metadata())
        switch active(turn.provider) {
        case .some: break
        case nil: do throws(AccountError) { try await switchLocked(to: connected, turn: turn) } catch { record(error, of: .activate, for: connected) }
        }
        return connected
    }

    private func releaseStore(_ id: UUID, provider: Provider) async {
        switch accounts[id: id] {
        case .some: break
        case nil:
            do throws(AccountError) { try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStore(id, provider: provider) } } catch {
                logger.error("temporary sign-in removal failed", error: error, metadata: provider.metadata(id))
            }
        }
    }

    // --- [ACTIVE_ACCOUNTS]

    private func readActiveAccounts() async {
        await withDiscardingTaskGroup { group in
            Provider.allCases.forEach { provider in group.addTask(name: "\(provider.name) active account") { await self.withTurn(provider) { turn in await self.readActiveLocked(turn) } } }
        }
    }

    private func inserting(_ model: AccountModel) -> IdentifiedArrayOf<AccountModel> {
        var next = accounts
        switch next[id: model.id] {
        case .some: next[id: model.id] = model
        case nil:
            let position = accounts.lastIndex { $0.provider == model.provider }.map(accounts.index(after:)) ?? accounts.endIndex
            next.insert(model, at: position)
        }
        return next
    }

    private func register(_ identity: AccountIdentity, provider: Provider, id: UUID = UUID()) -> AccountModel {
        let model = AccountModel(account: Account(id: id, provider: provider, identity: identity), usage: .unavailable)
        accounts = inserting(model)
        saves.continuation.yield()
        logger.notice("registered account", metadata: model.account.metadata())
        return model
    }

    private func select(_ selected: AccountModel?, provider: Provider) {
        let previous = active(provider)
        switch selected {
        case _ where previous === selected: break
        default:
            previous?.isActive = false
            selected?.isActive = true
            logger.notice("active account changed", metadata: selected?.account.metadata() ?? ["provider": "\(provider.name, privacy: .public)"])
        }
    }

    private func readActiveLocked(_ turn: ProviderTurn) async {
        do throws(AccountError) {
            let previous = active(turn.provider)
            let identity = try await turn.client.activeIdentity(active: previous?.account)
            let selected = try identity.map { current throws(AccountError) in
                let record = matching(current, provider: turn.provider) ?? register(current, provider: turn.provider)
                switch current {
                case record.identity: break
                default:
                    try record.update(current)
                    saves.continuation.yield()
                }
                return record
            }
            select(selected, provider: turn.provider)
            refresh([previous, selected].compactMap(\.self))
        } catch {
            switch error.cause.reason {
            case .cancelled: break
            default: logger.error("active account read failed", error: error, metadata: ["provider": "\(turn.provider.name, privacy: .public)"])
            }
        }
    }

    // --- [USAGE]

    private func refresh(_ candidates: some Sequence<AccountModel>) {
        let now = Date.now
        switch lifecycle {
        case .ready where !Task.isCancelled: candidates.filter { $0.needsUsage(at: now) }.forEach(launchUsage)
        default: break
        }
    }

    private func launchUsage(_ model: AccountModel) {
        switch lifecycle {
        case .ready where accounts[id: model.id] === model && model.acceptsOperation:
            launch(.refresh, id: model.id, provider: model.provider, model: model) { [self] token in await readUsage(model, token: token) }
        default: break
        }
    }

    private func readUsage(_ model: AccountModel, token: UUID) async {
        let provider = model.provider
        let prepared = await withTurn(provider) { turn in
            let store = model.loginStore
            return (store, await Result { () async throws(AccountError) in try await turn.client.usage(of: model.account, in: store) })
        }
        switch prepared {
        case (let store, let request)?:
            let result = await Result { () async throws(AccountError) in try await request.get()() }
            switch model.running?.token {
            case token where model.loginStore == store && accounts[id: model.id] === model && !Task.isCancelled: await applyUsage(result, to: model)
            default: break
            }
        case nil: break
        }
    }

    private func applyUsage(_ result: Result<(AccountIdentity, AccountUsage), AccountError>, to model: AccountModel) async {
        do throws(AccountError) {
            let (identity, usage) = try result.get()
            try model.update(identity)
            model.recordUsage(usage)
            mark(model, signIn: nil)
            switch model.failure?.operation {
            case .activate: break
            default: clearFailure(for: model)
            }
            logger.debug("account usage read", metadata: model.account.metadata())
            saves.continuation.yield()
            refreshWake?.yield()
        } catch {
            record(error, of: .refresh, for: model)
            model.usage = error.isCancellation ? model.usage : model.usage.stale
            switch error.cause.reason {
            case .signInRequired where model.isActive, .activeAccountChanged where model.isActive: await withTurn(model.provider) { turn in await readActiveLocked(turn) }
            default: break
            }
        }
    }

    // --- [OBSERVATION]

    private func observe(file: URL, provider: Provider, _ react: @MainActor (ProviderTurn) async -> Void) async {
        let fields: Logging.Logger.Metadata = ["provider": "\(provider.name, privacy: .public)", "file": "\(file.lastPathComponent, privacy: .public)"]
        do {
            try await FileEvent.events(of: [file]).map { batch in
                _ = try batch.get()
                return try file.contents()
            }.removeDuplicates().debounce(for: .milliseconds(300)).forEach { _ in await withTurn(provider, react) }
        } catch { logger.error("active store watch failed", error: error, metadata: fields) }
    }

    private func observeCredentialWrites() async {
        let lock = ClaudeCredentialStore.storageWriteLockfile(in: claude.active.directory)
        do {
            try await FileEvent.presence(of: lock).map { present in try present.get() }.removeDuplicates().filter { !$0 }.forEach { _ in
                await withTurn(.claude) { turn in await readActiveLocked(turn) }
            }
        } catch { logger.error("Claude storage write lock watch failed", error: error) }
    }

    private func observeAntigravityItem() async {
        do {
            try await FileEvent.events(of: KeychainItem.userKeychains()).map { batch in _ = try batch.get() }.debounce(for: .milliseconds(300)).forEach { _ in
                await withTurn(.antigravity) { turn in await readActiveLocked(turn) }
            }
        } catch { logger.error("Antigravity Keychain watch failed", error: error) }
    }

    // --- [SCHEDULING]

    func setMenuBarExtraVisible(_ visible: Bool) {
        switch lifecycle {
        case .starting where visible != menuVisibility.isVisible, .ready where visible != menuVisibility.isVisible: break
        default: return
        }
        menuVisibility = visible ? .visible(since: .now) : .hidden(lastOpened: menuVisibility.lastOpened)
        switch menuVisibility {
        case .visible: break
        case .hidden:
            authentication = authentication?.phase.is(\.connected) == true ? nil : authentication
            accounts.filter { model in model.failure?.operation == .activate && !model.isBusy }.forEach(clearFailure(for:))
        }
        refreshWake?.yield()
        let previous = menuRead
        previous?.cancel()
        switch (menuVisibility, lifecycle) {
        case (.visible, .ready):
            menuRead = Task(name: "Menu bar extra opened") { [self] in
                await previous?.value
                switch lifecycle {
                case .ready where !Task.isCancelled:
                    await readActiveAccounts()
                    refresh(accounts)
                default: break
                }
            }
        default: break
        }
    }

    private func schedule() async {
        await AsyncStream(unfolding: { await self.nextRefresh() }).filter { $0 == .due }.forEach { _ in
            await readActiveAccounts()
            refresh(accounts)
        }
    }

    private func nextRefresh() async -> RefreshTick? {
        let scheduled = accounts
        switch scheduled.first {
        case nil: return await Observations({ !self.accounts.isEmpty }).contains(true) ? .rescheduled : nil
        case .some:
            let spacing = menuVisibility.refreshSpacing
            let now = Date.now
            let boundary = scheduled.lazy.compactMap(\.usage.usage?.nextReset).filter { $0 > now }.min().map { date in Duration.seconds(date.timeIntervalSince(now) + 1) }
            let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            refreshWake = wake
            defer { refreshWake = nil }
            let woke = await Task.withTimeout(min(spacing, boundary ?? spacing)) { await wakes.contains { _ in true } }
            switch woke {
            case _ where Task.isCancelled: return nil
            case .some: return .rescheduled
            case nil: return .due
            }
        }
    }

    func moveAccounts(_ difference: ReorderDifference<UUID, ReorderableSingleCollectionIdentifier>) {
        switch (lifecycle, difference.move(in: accounts.ids)) {
        case (.ready, let plan?):
            accounts.move(fromOffsets: plan.from, toOffset: plan.to)
            saves.continuation.yield()
        default: break
        }
    }

    func moveAccount(_ model: AccountModel, toward edge: VerticalEdge) {
        let step = edge == .top ? -1 : 1
        switch (lifecycle, accounts.index(id: model.id)) {
        case (.ready, let index?) where accounts[index] === model && accounts.indices.contains(index + step):
            accounts.swapAt(index, index + step)
            saves.continuation.yield()
        default: break
        }
    }

    // --- [LIFECYCLE]

    func start() {
        switch (root, lifecycle) {
        case (nil, .starting): root = Task(name: "Accounts") { await run() }
        default: break
        }
    }

    private func run() async {
        load()
        switch storageState {
        case .available where !Task.isCancelled:
            await reconcile()
            await readActiveAccounts()
        default: return
        }
        switch lifecycle {
        case .starting where !Task.isCancelled: lifecycle = .ready
        default: return
        }
        refresh(accounts)
        await withDiscardingTaskGroup { group in
            group.addTask(name: "Save") { await self.saves.stream.forEach { _ in await self.save() } }
            group.addTask(name: "Network") { await self.observeNetwork() }
            group.addTask(name: "Wake") { await self.observeWake() }
            group.addTask(name: "Claude active store") { await self.observe(file: self.claude.active.configFile, provider: .claude, self.readActiveLocked) }
            group.addTask(name: "Claude credential writes") { await self.observeCredentialWrites() }
            group.addTask(name: "Codex active store") { await self.observe(file: self.codex.activeAuthFile, provider: .openAI, self.readActiveLocked) }
            group.addTask(name: "Codex configuration") { await self.observe(file: self.codex.activeHome.appending(path: "config.toml"), provider: .openAI, self.readCodexPreconditionLocked) }
            group.addTask(name: "Antigravity active login") { await self.observe(file: self.antigravity.activeLoginFile, provider: .antigravity, self.readActiveLocked) }
            group.addTask(name: "Antigravity Keychain item") { await self.observeAntigravityItem() }
            group.addTask(name: "Refresh schedule") { await self.schedule() }
        }
    }

    func stop() async {
        switch lifecycle {
        case .starting, .ready: lifecycle = .stopping
        case .stopping: return
        }
        logger.notice("stopping account work")
        let tasks = [root, menuRead, authenticationTask].compactMap(\.self) + accounts.compactMap(\.running?.task)
        tasks.forEach { $0.cancel() }
        switch await Task.withTimeout(
            .seconds(5),
            { () async -> Void in
                await withDiscardingTaskGroup { group in tasks.forEach { task in group.addTask { await task.value } } }
                await self.codex.shutdown()
            })
        {
        case .some: break
        case nil: logger.error("account work stop exceeded deadline", error: Errno.timedOut)
        }
        await save()
        logger.notice("stopped account work")
    }

    private func reconcile() async {
        await withTurn(.claude) { _ in
            let current = locations.accountsDirectory
            let previous = recordedDirectory?.filePath == current.filePath ? nil : recordedDirectory
            switch previous {
            case let moved?:
                logger.notice(
                    "accounts directory moved", metadata: ["from": "\(moved.path(percentEncoded: false), privacy: .private)", "to": "\(current.path(percentEncoded: false), privacy: .private)"])
            case nil: break
            }
            let reconciled = await claude.reconcileStores(models(.claude).map(\.account), movedFrom: previous)
            switch reconciled ? current : nil {
            case let reconciled?:
                recordedDirectory = reconciled
                saves.continuation.yield()
            case nil: break
            }
            do throws(AccountError) {
                switch try claude.pendingSwitch() {
                case let pending?: try await claude.completePendingSwitch(pending)
                case nil: break
                }
            } catch { logger.error("pending Claude switch reconciliation failed", error: error) }
        }
        await withTurn(.openAI, readCodexPreconditionLocked)
        do throws(AccountError) {
            let directory = locations.accountsDirectory
            let entries =
                try AccountError.catching(as: AccountError.Reason.file) { () throws(FileError) in
                    try FileError.ifPresent(directory) { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: []) }
                } ?? []
            let orphans = Set(entries.compactMap { UUID(uuidString: $0.lastPathComponent) }).subtracting(accounts.map(\.id))
            try await orphans.async.forEach { id async throws(AccountError) in
                let deleted = await Provider.allCases.concurrentMap { provider in
                    await self.withTurn(provider) { turn in
                        do throws(AccountError) {
                            try await turn.client.deletePrivateStore(id: id)
                            return true
                        } catch {
                            self.logger.error("orphan private store delete failed", error: error, metadata: provider.metadata(id))
                            return false
                        }
                    } ?? false
                }.allSatisfy(\.self)
                switch deleted ? locations.accountDirectory(id) : nil {
                case let orphan?: try orphan.remove()
                case nil: break
                }
            }
        } catch { logger.error("orphan account reconciliation failed", error: error) }
    }

    private func observeNetwork() async {
        let status = NWPathMonitor().map(\.status).removeDuplicates()
        await status.filter { $0 == .satisfied }.forEach { _ in
            await readActiveAccounts()
            refresh(accounts)
        }
    }

    private func observeWake() async { await NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).forEach { _ in await readActiveAccounts() } }

    private func readCodexPreconditionLocked(_: ProviderTurn) async {
        switch models(.openAI).first {
        case .some:
            do throws(AccountError) {
                try await codex.preconditions()
                logger.debug("Codex switch preconditions hold")
            } catch { logger.error("Codex switch check failed", error: error) }
        case nil: break
        }
    }

    // --- [PERSISTENCE]

    private func load() {
        let file = locations.accountsFile
        do throws(AccountError) {
            let stored = try file.contents().map { data throws(AccountError) in try AccountError.catching { try decoder.decode(Records.self, from: data) } }
            (accounts, recordedDirectory) = (stored?.records ?? [], stored?.directory)
            storageState = .available
            logger.notice(
                "loaded accounts",
                metadata: [
                    "file": "\(file.lastPathComponent, privacy: .public)", "count": .stringConvertible(accounts.count),
                    "directory": "\(locations.stateDirectory.path(percentEncoded: false), privacy: .private)"
                ])
        } catch {
            storageState = .unavailable(error)
            logger.error("accounts load failed", error: error, metadata: ["file": "\(file.lastPathComponent, privacy: .public)"])
        }
    }

    @discardableResult private func save(installing account: AccountModel? = nil) async -> Result<Void, AccountError> {
        let file = locations.accountsFile
        switch storageState {
        case .loading, .unavailable: return .failure(AccountError(.cancelled))
        case .available:
            return await withTaskCancellationShield {
                do throws(AccountError) {
                    try await writes.perform(for: file, cancelled: AccountError(.cancelled)) { () async throws(AccountError) in
                        let snapshot = account.map(inserting) ?? accounts
                        let records = Records(records: snapshot, directory: recordedDirectory)
                        try await AccountError.catching { try encoder.encode(records) }.write(to: file)
                        switch account {
                        case let model?: accounts = inserting(model)
                        case nil: break
                        }
                        logger.debug("saved accounts", metadata: ["count": .stringConvertible(snapshot.count)])
                    }
                    return .success(())
                } catch {
                    logger.error("accounts save failed", error: error, metadata: ["file": "\(file.lastPathComponent, privacy: .public)"])
                    return .failure(error)
                }
            }
        }
    }

    private func deletePrivateStore(_ id: UUID, provider: Provider) async throws(AccountError) {
        try await client(for: provider).deletePrivateStore(id: id)
        try locations.accountDirectory(id).remove()
        logger.info("deleted private store", metadata: provider.metadata(id))
    }

    // --- [FAILURES]

    private func record(_ error: AccountError, of operation: AccountOperation, for model: AccountModel) {
        switch error.reason {
        case _ where error.isCancellation && !error.reason.is(\.cleanup): return
        default: break
        }
        let failure = FailureRecord(operation: operation, cause: error, after: model.failure)
        model.failure = failure
        switch failure.repeats {
        case 0: logger.error("account operation failed", error: error, metadata: model.account.metadata(["operation": "\(operation.name, privacy: .public)"]))
        default: break
        }
        switch error.signIn {
        case let cause?:
            mark(model, signIn: cause)
            model.usage = model.usage.stale
        case nil: break
        }
    }

    private func clearFailure(for model: AccountModel) {
        switch model.failure.take() {
        case let cleared?: logger.notice("account failure cleared", metadata: model.account.metadata(["repeats": .stringConvertible(cleared.repeats)]))
        case nil: break
        }
    }

    private func mark(_ model: AccountModel, signIn cause: SignInCause?) {
        switch cause {
        case model.signIn: break
        default:
            let fields: [String: Logging.Logger.MetadataValue?] = [
                "from": model.signIn.map { (previous: SignInCause) -> Logging.Logger.MetadataValue in "\(previous, privacy: .public)" },
                "to": cause.map { (cause: SignInCause) -> Logging.Logger.MetadataValue in "\(cause, privacy: .public)" },
                "loginEnds": model.usage.usage?.signInExpiresAt.map { (end: Date) -> Logging.Logger.MetadataValue in "\(end.formatted(.iso8601), privacy: .public)" }
            ]
            logger.notice(cause == nil ? "account connected" : "account marked for sign-in", metadata: model.account.metadata(fields.compactMapValues(\.self)))
            model.signIn = cause
            saves.continuation.yield()
        }
    }
}
