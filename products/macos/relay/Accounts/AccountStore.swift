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

// --- [TYPES] ---------------------------------------------------------------------------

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

    private struct Host {
        var displayIsAwake: Bool
        var networkIsReachable: Bool

        var canRefresh: Bool { displayIsAwake && networkIsReachable }
    }

    private nonisolated struct ProviderTurn: Sendable {
        let provider: Provider
        let client: any ProviderClient
    }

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
    @ObservationIgnored private var host = Host(displayIsAwake: false, networkIsReachable: false)
    @ObservationIgnored private var savedRecords: Data?
    @ObservationIgnored private var unreadProviders = Set(Provider.allCases)

    private let turns = AsyncLock(keyedBy: Provider.self)
    private let writes = AsyncLock(keyedBy: URL.self)
    private let saves = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let locations: FileLocations
    private let claude: ClaudeClient
    private let codex: CodexClient
    private let antigravity: AntigravityClient
    private let colab: ColabClient
    private let logger = Logging.Logger(label: String(reflecting: AccountStore.self))
    private let signposter: OSSignposter
    private let decoder = JSONDecoder(
        dateDecodingStrategy: .custom { decoder in try decoder.singleValueContainer().decodeIfMatching(String.self).map { value in try Date(value, strategy: .iso8601) } ?? Date(from: decoder) })
    private let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])

    init(environment: [Subprocess.Environment.Key: String], identity: AppIdentity) {
        locations = FileLocations(environment: environment, state: identity.state)
        signposter = OSSignposter(subsystem: identity.identifier, category: String(reflecting: AccountStore.self))
        claude = ClaudeClient(locations: locations, environment: environment)
        codex = CodexClient(locations: locations, environment: environment)
        antigravity = AntigravityClient(locations: locations, environment: environment)
        colab = ColabClient(locations: locations, environment: environment)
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
        case .colab: colab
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
        await updateHost { host in host.displayIsAwake = CGDisplayIsAsleep(CGMainDisplayID()) == 0 }
        await withDiscardingTaskGroup { group in
            group.addTask(name: "Save") { await self.saves.stream.forEach { _ in await self.save() } }
            group.addTask(name: "Network") { await self.observeNetwork() }
            group.addTask(name: "Display sleep") { await self.observeDisplay(NSWorkspace.screensDidSleepNotification, isAwake: false) }
            group.addTask(name: "Display wake") { await self.observeDisplay(NSWorkspace.screensDidWakeNotification, isAwake: true) }
            group.addTask(name: "Refresh schedule") { await self.schedule() }
            Provider.allCases.forEach { provider in
                group.addTask(name: "\(provider.name) active store") {
                    await self.observe("active store", of: provider, { client async throws(AccountError) in try await client.activeLoginChanges() }, self.readActiveLocked)
                }
                group.addTask(name: "\(provider.name) switch conditions") {
                    await self.observe("switch conditions", of: provider, { client async throws(AccountError) in await client.switchConditionChanges() }, self.checkSwitchLocked)
                }
            }
        }
    }

    private func reconcile() async {
        let current = locations.accountsDirectory
        let previous = recordedDirectory?.filePath == current.filePath ? nil : recordedDirectory
        switch previous {
        case let moved?:
            logger.notice("accounts directory moved", metadata: ["from": "\(moved.path(percentEncoded: false), privacy: .private)", "to": "\(current.path(percentEncoded: false), privacy: .private)"])
        case nil: break
        }
        let reconciled = await Provider.allCases.concurrentMap { provider in
            await self.withTurn(provider) { turn in
                let reconciled = await turn.client.reconcile(self.models(provider).map(\.account), movedFrom: previous)
                await self.checkSwitchLocked(turn)
                return reconciled
            } ?? false
        }.allSatisfy(\.self)
        switch reconciled ? current : nil {
        case let directory? where directory != recordedDirectory:
            recordedDirectory = directory
            saves.continuation.yield()
        case .some, nil: break
        }
        await deleteOrphans()
    }

    private func deleteOrphans() async {
        do throws(AccountError) {
            let directory = locations.accountsDirectory
            let entries =
                try AccountError.catching(as: AccountError.Reason.file) { () throws(FileError) in
                    try FileError.ifPresent(directory) { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: []) }
                } ?? []
            let orphans = Set(entries.compactMap { UUID(uuidString: $0.lastPathComponent) }).subtracting(accounts.map(\.id))
            try await orphans.async.forEach { id async throws(AccountError) in
                let released = await Provider.allCases.concurrentMap { provider in
                    await self.withTurn(provider) { turn in
                        do throws(AccountError) {
                            try await turn.client.releaseStore(id: id)
                            return true
                        } catch {
                            self.logger.error("orphan private store delete failed", error: error, metadata: provider.metadata(id))
                            return false
                        }
                    } ?? false
                }.allSatisfy(\.self)
                switch released ? locations.accountDirectory(id) : nil {
                case let orphan?: try orphan.remove()
                case nil: break
                }
            }
        } catch { logger.error("orphan account reconciliation failed", error: error) }
    }

    func stop() async {
        switch lifecycle {
        case .starting, .ready: lifecycle = .stopping
        case .stopping: return
        }
        logger.notice("stopping account work")
        let tasks = [root, menuRead, authenticationTask].compactMap(\.self) + accounts.compactMap(\.running?.task)
        tasks.forEach { $0.cancel() }
        switch await Task.withDeadline(
            .now.advanced(by: .seconds(5)),
            { () async -> Void in
                await withDiscardingTaskGroup { group in tasks.forEach { task in group.addTask { await task.value } } }
                _ = await Provider.allCases.concurrentMap { provider in await self.client(for: provider).shutdown() }
            })
        {
        case .some: break
        case nil: logger.error("account work stop exceeded deadline", error: Errno.timedOut)
        }
        await save()
        logger.notice("stopped account work")
    }

    // --- [EXECUTION]

    @discardableResult private func withTurn<Value>(_ provider: Provider, _ work: @MainActor (ProviderTurn) async -> Value) async -> Value? {
        switch lifecycle {
        case .stopping: return nil
        case .starting, .ready: break
        }
        do throws(CancellationError) {
            return try await turns.withLock(for: provider, cancelled: CancellationError()) { () async throws(CancellationError) in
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
                case .refresh where !accounts.contains(where: { model in model.running?.kind == .refresh }):
                    saves.continuation.yield()
                    refreshWake?.yield()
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

    // --- [ACTIVE_ACCOUNTS]

    func activate(_ id: UUID) {
        switch accounts[id: id] {
        case let model? where canActivate(model):
            models(model.provider).filter { other in other !== model && other.running?.kind == .activate }.forEach { other in other.running?.task.cancel() }
            launch(.activate, id: id, provider: model.provider, model: model) { [self] token in
                switch await readUsage(model, token: token) {
                case let store? where model.signIn == nil:
                    await withUrgentTurn(model.provider, for: model) { turn in
                        switch (model.running?.token, model.loginStore) {
                        case (token, store) where model.signIn == nil && accounts[id: id] === model && !Task.isCancelled:
                            do throws(AccountError) {
                                try await relaunching(turn) { () async throws(AccountError) in
                                    do throws(AccountError) { try await self.switchLocked(to: model, turn: turn) } catch where error.cause.reason.is(\.activeAccountChanged) {
                                        await self.readActiveLocked(turn)
                                        try await self.switchLocked(to: model, turn: turn)
                                    }
                                }
                            } catch {
                                record(error, of: .activate, for: model)
                                await withTaskCancellationShield { await readActiveLocked(turn) }
                            }
                        default: ()
                        }
                    }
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

    @discardableResult private func relaunching<Value: Sendable>(_ turn: ProviderTurn, _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        let (value, reopened) = try await turn.client.relaunchApplications(around: work)
        reopened.forEach { application in
            logger.notice("reopened application", metadata: ["provider": "\(turn.provider.name, privacy: .public)", "application": "\(application.bundleIdentifier ?? "", privacy: .public)"])
        }
        return value
    }

    private func readActiveAccounts() async {
        await withDiscardingTaskGroup { group in
            Provider.allCases.forEach { provider in group.addTask(name: "\(provider.name) active account") { await self.withTurn(provider) { turn in await self.readActiveLocked(turn) } } }
        }
    }

    private func readActiveLocked(_ turn: ProviderTurn) async {
        do throws(AccountError) {
            let previous = active(turn.provider)
            let login = try await turn.client.activeLogin(replacing: previous?.account)
            let selected = try login.map { login throws(AccountError) in
                let model = matching(login.identity, provider: turn.provider) ?? register(login.identity, provider: turn.provider)
                let known = model.identity
                try model.update(login.identity)
                switch model.identity {
                case known: break
                default: saves.continuation.yield()
                }
                return model
            }
            select(selected, provider: turn.provider)
            unreadProviders.remove(turn.provider)
            switch (selected, login?.signIn) {
            case (let selected?, let cause?): record(AccountError(.signInRequired(turn.provider, cause)), of: .refresh, for: selected)
            case (let selected?, nil) where selected.signIn != nil && login?.isNew == true: launchUsage(selected)
            default: break
            }
            [previous].compactMap(\.self).filter { previous in previous !== selected }.forEach(launchUsage)
            refresh([previous, selected].compactMap(\.self))
        } catch {
            switch error.cause.reason {
            case .cancelled: break
            default:
                unreadProviders.insert(turn.provider)
                logger.error("active account read failed", error: error, metadata: ["provider": "\(turn.provider.name, privacy: .public)"])
            }
        }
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

    private func checkSwitchLocked(_ turn: ProviderTurn) async {
        switch models(turn.provider).first {
        case .some:
            do throws(AccountError) { try await turn.client.checkSwitch() } catch {
                logger.error("switch check failed", error: error, metadata: ["provider": "\(turn.provider.name, privacy: .public)"])
            }
        case nil: break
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
                    let connect = { @Sendable () async throws(AccountError) -> AccountModel? in try await self.connectLocked(identity, id: storeID, existing: existing, turn: turn) }
                    let entersActive =
                        active(provider) == nil || (existing ?? matching(identity, provider: provider)).map { target in target.isActive && target.identity.isSameAccount(as: identity) } == true
                    return await Result { () async throws(AccountError) in
                        switch entersActive {
                        case true: try await relaunching(turn, connect)
                        case false: try await connect()
                        }
                    }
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

    func remove(_ id: UUID) {
        switch accounts[id: id] {
        case let model? where canRemove(model):
            launch(.remove, id: id, provider: model.provider, model: model) { [self] _ in
                await withUrgentTurn(model.provider, for: model) { turn in
                    await readActiveLocked(turn)
                    do throws(AccountError) {
                        try AccountError.catching { try Task.checkCancellation() }
                        try await turn.client.signOut(model.account, from: model.loginStore)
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

    private func deletePrivateStore(_ id: UUID, provider: Provider) async throws(AccountError) {
        try await client(for: provider).releaseStore(id: id)
        try locations.accountDirectory(id).remove()
        logger.info("deleted private store", metadata: provider.metadata(id))
    }

    // --- [USAGE]

    private func refresh(_ candidates: some Sequence<AccountModel>) {
        let now = Date.now
        switch lifecycle {
        case .ready where host.canRefresh && !Task.isCancelled: candidates.filter { $0.needsUsage(at: now) }.forEach(launchUsage)
        default: break
        }
    }

    private func launchUsage(_ model: AccountModel) {
        switch lifecycle {
        case .ready where accounts[id: model.id] === model && model.acceptsOperation && !unreadProviders.contains(model.provider):
            launch(.refresh, id: model.id, provider: model.provider, model: model) { [self] token in _ = await readUsage(model, token: token) }
        default: break
        }
    }

    private func readUsage(_ model: AccountModel, token: UUID) async -> LoginStore? {
        let provider = model.provider
        let prepared = await withTurn(provider) { turn in
            let store = model.loginStore
            return (store, await Result { () async throws(AccountError) in try await turn.client.usage(of: model.account, in: store) })
        }
        switch prepared {
        case (let store, let request)?:
            let result = await Result { () async throws(AccountError) in try await request.get()() }
            func current() -> LoginStore? { model.running?.token == token && model.loginStore == store && accounts[id: model.id] === model && !Task.isCancelled ? store : nil }
            switch current() {
            case .some:
                await applyUsage(result, to: model)
                return current()
            case nil: return nil
            }
        case nil: return nil
        }
    }

    private func applyUsage(_ result: Result<(AccountIdentity, AccountUsage), AccountError>, to model: AccountModel) async {
        do throws(AccountError) {
            let (identity, usage) = try result.get()
            try model.update(identity)
            model.usageReadAt = .now
            model.recordUsage(usage)
            mark(model, signIn: nil)
            switch model.failure?.operation {
            case .activate: break
            default: clearFailure(for: model)
            }
            logger.debug("account usage read", metadata: model.account.metadata())
        } catch {
            switch error.cause.reason {
            case .activeAccountChanged, .unmanagedActiveLogin: await withTurn(model.provider) { turn in await readActiveLocked(turn) }
            default: break
            }
            switch error.cause.reason {
            case .cancelled: break
            case .activeAccountChanged where !model.isActive, .unmanagedActiveLogin where !model.isActive: break
            default:
                model.usageReadAt = .now
                record(error, of: .refresh, for: model)
            }
        }
    }

    // --- [OBSERVATION]

    private func observe(
        _ name: String, of provider: Provider, _ changes: (any ProviderClient) async throws(AccountError) -> [any AsyncSequence<Void, any Error> & Sendable],
        _ react: @escaping @MainActor (ProviderTurn) async -> Void
    ) async {
        let fields: Logging.Logger.Metadata = ["provider": "\(provider.name, privacy: .public)", "watch": "\(name, privacy: .public)"]
        do throws(AccountError) {
            let changes = try await changes(client(for: provider))
            await withDiscardingTaskGroup { group in
                changes.forEach { changes in
                    group.addTask(name: "\(provider.name) \(name)") {
                        do { try await changes.forEach { _ in await self.withTurn(provider, react) } } catch { self.logger.error("watch ended", error: error, metadata: fields) }
                    }
                }
            }
        } catch { logger.error("watch not started", error: error, metadata: fields) }
    }

    private func observeDisplay(_ notification: Notification.Name, isAwake: Bool) async {
        await NSWorkspace.shared.notificationCenter.notifications(named: notification).map { _ in () }.forEach { _ in await updateHost { host in host.displayIsAwake = isAwake } }
    }

    private func observeNetwork() async {
        await NWPathMonitor().map { path in path.status == .satisfied }.removeDuplicates().forEach { isReachable in await updateHost { host in host.networkIsReachable = isReachable } }
    }

    private func updateHost(_ change: (inout Host) -> Void) async {
        let couldRefresh = host.canRefresh
        change(&host)
        refreshWake?.yield()
        switch (couldRefresh, host.canRefresh) {
        case (false, true): await readAccounts()
        default: break
        }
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
                case .ready where !Task.isCancelled: await readAccounts()
                default: break
                }
            }
        default: break
        }
    }

    private func readAccounts() async {
        await readActiveAccounts()
        refresh(accounts)
    }

    private func schedule() async { await AsyncStream(unfolding: { await self.nextRefresh() }).filter { $0 == .due }.forEach { _ in await readAccounts() } }

    private func nextRefresh() async -> RefreshTick? {
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        refreshWake = wake
        defer { refreshWake = nil }
        let woke: Bool? =
            switch refreshDelay {
            case let delay?: await Task.withDeadline(.now.advanced(by: delay)) { await wakes.contains { _ in true } }
            case nil: await wakes.contains { @Sendable _ in true }
            }
        return Task.isCancelled ? nil : woke == nil ? .due : .rescheduled
    }

    private var refreshDelay: Duration? {
        let now = Date.now
        let reset = accounts.lazy.compactMap(\.usage.usage?.nextReset).filter { $0 > now }.min().map { date in Duration.seconds(date.timeIntervalSince(now) + 1) }
        return host.canRefresh && !accounts.isEmpty ? [menuVisibility.refreshSpacing, reset].compactMap(\.self).min() : nil
    }

    // --- [ARRANGEMENT]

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

    func moveAccounts(_ difference: ReorderDifference<UUID, ReorderableSingleCollectionIdentifier>) {
        switch (lifecycle, difference.move(in: accounts.ids)) {
        case (.ready, let plan?):
            accounts.move(fromOffsets: plan.from, toOffset: plan.to)
            saves.continuation.yield()
        default: break
        }
    }

    func moveAccount(_ model: AccountModel, toward edge: VerticalEdge) {
        let destination = neighbor(of: model, toward: edge).flatMap { accounts.index(id: $0.id) }
        switch (accounts.index(id: model.id), destination) {
        case (let index?, let destination?):
            accounts.swapAt(index, destination)
            saves.continuation.yield()
        default: break
        }
    }

    func neighbor(of model: AccountModel, toward edge: VerticalEdge) -> AccountModel? {
        let peers = models(model.provider)
        let position = peers.firstIndex { $0 === model }.map { index in edge == .top ? index - 1 : index + 1 }
        return canReorderAccounts ? position.flatMap { index in peers.indices.contains(index) ? peers[index] : nil } : nil
    }

    // --- [PERSISTENCE]

    private func load() {
        let file = locations.accountsFile
        do throws(AccountError) {
            let data = try file.contents()
            let stored = try data.map { data throws(AccountError) in try AccountError.catching { try decoder.decode(Records.self, from: data) } }
            (accounts, recordedDirectory, savedRecords) = (stored?.records ?? [], stored?.directory, data)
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
                    try await writes.withLock(for: file, cancelled: AccountError(.cancelled)) { () async throws(AccountError) in
                        let snapshot = account.map(inserting) ?? accounts
                        let records = try AccountError.catching { try encoder.encode(Records(records: snapshot, directory: recordedDirectory)) }
                        switch savedRecords {
                        case records: break
                        default:
                            try await records.write(to: file)
                            savedRecords = records
                            logger.debug("saved accounts", metadata: ["count": .stringConvertible(snapshot.count)])
                        }
                        switch account {
                        case let model?: accounts = inserting(model)
                        case nil: break
                        }
                    }
                    return .success(())
                } catch {
                    logger.error("accounts save failed", error: error, metadata: ["file": "\(file.lastPathComponent, privacy: .public)"])
                    return .failure(error)
                }
            }
        }
    }

    // --- [FAILURES]

    private func record(_ error: AccountError, of operation: AccountOperation, for model: AccountModel) {
        switch error.reason {
        case _ where error.isCancellation && !error.reason.is(\.cleanup): return
        default: break
        }
        let failure = FailureRecord(operation: operation, cause: error, after: model.failure)
        switch (model.failure?.operation, operation) {
        case (.activate, .refresh): break
        default: model.failure = failure
        }
        model.usage = operation == .refresh && failure.isConfirmed || error.signIn != nil ? model.usage.stale : model.usage
        let fields: Logging.Logger.Metadata = ["operation": "\(operation.name, privacy: .public)"]
        switch error.signIn {
        case let cause?: mark(model, signIn: cause)
        case nil where failure.isNews: logger.error("account operation failed", error: error, metadata: model.account.metadata(fields))
        case nil where !failure.isConfirmed: logger.info("usage read failed once", error: error, metadata: model.account.metadata(fields))
        case nil: break
        }
    }

    private func clearFailure(for model: AccountModel) {
        switch model.failure.take() {
        case let cleared? where cleared.isConfirmed && cleared.cause.signIn == nil:
            logger.notice("account failure cleared", metadata: model.account.metadata(["repeats": .stringConvertible(cleared.repeats)]))
        case .some, nil: break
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
