internal import Algorithms
internal import Applications
internal import AsyncAlgorithms
internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import Hosting
internal import IdentifiedCollections
internal import Instrumentation
internal import Interface
internal import Logging
internal import Observation
internal import SwiftUI
internal import System
internal import Tracing

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class AccountStore {
    @TaskLocal private static var span: (any Span)?

    private struct Records: Codable {
        let records: IdentifiedArrayOf<AccountModel>
        let directory: URL?
    }

    @CasePathable enum Phase {
        case restored
        case unavailable(AccountError)
        case connecting
        case ready
        case stopping
    }

    private(set) var accounts: IdentifiedArrayOf<AccountModel> = []
    private(set) var signIn: SignInAttempt?
    private(set) var phase = Phase.restored
    private(set) var resetNotices: [AccountNotice] = []
    private(set) var signInsCheckedAt: Date
    @ObservationIgnored private var operations: [UUID: AccountOperation.Run] = [:]
    @ObservationIgnored private var clients: [Provider: any ProviderClient] = [:]
    private var unreadProviders = Set(Provider.allCases)
    @ObservationIgnored private var schedule = RefreshSchedule()
    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var saved: (records: Data?, directory: URL?) = (nil, nil)

    private let turns = AsyncLock(keyedBy: Provider.self)
    private let readers: AsyncLock<Never>
    private let writes = AsyncLock()
    private let saves = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let locations: FileLocations
    private let tracer: any Tracer
    let now: () -> Date
    private let logger = Logger(label: String(reflecting: AccountStore.self))

    init(state: URL, concurrentReads: Int = 2, tracer: any Tracer = InstrumentationSystem.tracer, now: @escaping () -> Date = { .now }) {
        (locations, readers, self.tracer, self.now, signInsCheckedAt) = (FileLocations(state: state), AsyncLock(width: concurrentReads), tracer, now, now())
        let file = locations.accountsFile
        do throws(AccountError) {
            let data = try file.contents()
            let stored = try data.map { data throws(AccountError) in try AccountError.catching { try JSONDecoder().decode(Records.self, from: data) } }
            (accounts, saved) = (stored?.records ?? [], (data, stored?.directory))
            logger.notice(
                "loaded accounts",
                metadata: ["file": "\(file.lastPathComponent, privacy: .public)", "count": .stringConvertible(accounts.count), "directory": "\(state.path(percentEncoded: false), privacy: .private)"])
        } catch {
            phase = .unavailable(error)
            logger.error("accounts load failed", error: error, metadata: ["file": "\(file.lastPathComponent, privacy: .public)"])
        }
    }

    var canReorderAccounts: Bool { phase.is(\.ready) && accounts.count > 1 }
    var canAddAccount: Bool { phase.is(\.ready) && signIn?.isRunning != true }
    func canActivate(_ model: AccountModel) -> Bool { phase.is(\.ready) && model.canActivate(at: now()) }
    func canSignIn(_ model: AccountModel) -> Bool { canAddAccount && model.acceptsOperation }
    func canRemove(_ model: AccountModel) -> Bool { phase.is(\.ready) && model.acceptsOperation }
    var isRefreshing: Bool { accounts.contains { $0.running?.kind == .refresh } }
    var canCheckUsage: Bool { accounts.contains(where: canCheckUsage(_:)) }
    func canCheckUsage(_ model: AccountModel) -> Bool { phase.is(\.ready) && model.running == nil && !unreadProviders.contains(model.provider) }

    private func models(_ provider: Provider) -> some Collection<AccountModel> { accounts.lazy.filter { $0.provider == provider } }
    private func active(_ provider: Provider) -> AccountModel? { models(provider).first(where: \.isActive) }
    private func matching(_ identity: AccountIdentity, provider: Provider) -> AccountModel? { models(provider).first { $0.account.identity.isSameAccount(as: identity) } }

    // --- [REQUESTS]

    private func settled(_ id: UUID) async throws(AccountError) -> AccountModel {
        let settled = await Observations { [self] in !phase.is(\.restored) && !phase.is(\.connecting) }.contains(true)
        try AccountError.checkCancellation()
        switch (phase, accounts[id: id]) {
        case (.unavailable(let error), _): throw error
        case (.ready, let model?) where settled: return model
        case (.ready, nil): throw .accountEntryMissing
        default: throw .cancelled
        }
    }

    private func requested<Value: Sendable>(_ task: Task<Result<Value, AccountError>, Never>?) async throws(AccountError) -> Value {
        switch task {
        case let task?:
            let outcome = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            try AccountError.checkCancellation()
            return try outcome.get()
        case nil: throw .cancelled
        }
    }

    @discardableResult func switchAccount(to id: UUID) async throws(AccountError) -> AccountModel {
        let model = try await settled(id)
        try await (withTurn(model.provider, readActiveLocked) ?? .failure(.cancelled)).get()
        try AccountError.checkCancellation()
        switch (model.loginStore, model.signInPresentation(at: now()).cause) {
        case (_, let cause?): throw .signInRequired(model.provider, cause)
        case (.active, nil) where !model.acceptsOperation: throw .cancelled
        case (.active, nil): break
        case (.saved, nil): try await requested(activate(model))
        }
        switch accounts[id: id] {
        case let selected? where selected === model && selected.isActive: return selected
        default: throw .activeAccountChanged(model.provider)
        }
    }

    func readUse(of id: UUID) async throws(AccountError) -> Double {
        let model = try await settled(id)
        let reading = try await requested(checkUsage(model))
        let now = now()
        return switch (model.signInPresentation(at: now).cause, reading.usedFraction(at: now)) {
        case (let cause?, _): throw .signInRequired(model.provider, cause)
        case (nil, let fraction?): fraction
        case (nil, nil): throw .usageUnavailable(model.provider)
        }
    }

    // --- [LIFECYCLE]

    func run(
        clients connect: @escaping () async throws(AccountError) -> [any ProviderClient], conditions: some AsyncSequence<RefreshSchedule.Conditions, Never> & Sendable,
        clock: any Clock<Duration> = SuspendingClock(), shutDownWithin limit: Duration = .seconds(5)
    ) async {
        switch phase {
        case .unavailable, .connecting, .ready, .stopping: ()
        case .restored:
            phase = .connecting
            let ended = Deferred<Void, Never>()
            let work = Task(name: "Account work") {
                await self.work(clients: connect, conditions: conditions, clock: clock)
                ended.resolve()
            }
            switch await ended.outcome() {
            case .success?: ()
            case nil: await withTaskCancellationShield { await stop(work, within: limit) }
            }
        }
    }

    private func work(
        clients connect: () async throws(AccountError) -> [any ProviderClient], conditions: some AsyncSequence<RefreshSchedule.Conditions, Never> & Sendable, clock: any Clock<Duration>
    ) async {
        do throws(AccountError) {
            clients = Dictionary(uniqueKeysWithValues: try await connect().map { client in (client.provider, client) })
            try AccountError.checkCancellation()
        } catch where Task.isCancelled { return } catch {
            phase = .unavailable(error)
            logger.error("provider clients not started", error: error)
            return
        }
        await reconcile()
        await readActiveAccounts()
        switch phase {
        case .connecting: phase = .ready
        case .restored, .unavailable, .ready, .stopping: return
        }
        await withDiscardingTaskGroup { group in
            group.addTask(name: "Save accounts") { await self.saves.stream.filter { _ in await !self.isRefreshing }.forEach { _ in await self.save() } }
            group.addTask(name: "Refresh schedule") { await AsyncStream(unfolding: { await self.nextTurn(on: clock) }).filter { @Sendable isDue in isDue }.forEach { _ in await self.readAccounts() } }
            group.addTask(name: "Refresh conditions") { await conditions.forEach { conditions in await self.apply(conditions) } }
            clients.values.forEach { client in
                group.addTask(name: "\(client.provider) active store") {
                    await self.observe("active store", of: client, { () async throws(AccountError) in try await client.activeLoginChanges() }) { client in await self.readActiveLocked(client) }
                }
                group.addTask(name: "\(client.provider) switch conditions") { await self.observe("switch conditions", of: client, { await client.switchConditionChanges() }, self.checkSwitchLocked) }
            }
        }
    }

    private func reconcile() async {
        let current = locations.accountsDirectory
        let moved = saved.directory.flatMap { directory in directory.filePath == current.filePath ? nil : directory }
        switch moved {
        case nil: ()
        case let moved?:
            logger.notice("accounts directory moved", metadata: ["from": "\(moved.path(percentEncoded: false), privacy: .private)", "to": "\(current.path(percentEncoded: false), privacy: .private)"])
        }
        let reconciled = await Provider.allCases.concurrentMap { provider in
            await self.withTurn(provider) { client in
                let reconciled = await client.reconcile(self.models(provider).map(\.account), movedFrom: moved)
                await self.checkSwitchLocked(client)
                return reconciled
            }
        }
        saved.directory = reconciled.allSatisfy { $0 == true } ? current : saved.directory
        saves.continuation.yield()
        await deleteOrphans()
    }

    private func deleteOrphans() async {
        do throws(AccountError) {
            let directory = locations.accountsDirectory
            let entries = try AccountError.catching { try FileError.ifPresent(directory) { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: []) } ?? [] }
            let orphans = Set(entries.compactMap { entry in UUID(uuidString: entry.lastPathComponent) }).subtracting(accounts.ids)
            await orphans.sorted { first, second in first.uuidString < second.uuidString }.async.forEach { id in await deleteOrphan(id) }
        } catch { logger.error("accounts directory read failed", error: error) }
    }

    private func deleteOrphan(_ id: UUID) async {
        do throws(AccountError) {
            let failures = await clients.keys.concurrentMap { provider -> AccountError? in
                let released = await self.withTurn(provider) { client in await Result { () async throws(AccountError) in try await client.releaseStore(id: id) } }
                return switch released {
                case .success?: nil
                case .failure(let error)?: error
                case nil: .cancelled
                }
            }
            switch AccountError(failures) {
            case let error?: throw error
            case nil: _ = try AccountError.catching { try locations.accountDirectory(id).remove() }
            }
        } catch { logger.error("orphan private store delete failed", error: error, metadata: ["account": "\(id, privacy: .public)"]) }
    }

    private func stop(_ work: Task<Void, Never>, within limit: Duration) async {
        phase = .stopping
        logger.notice("stopping account work")
        let running = operations.values
        work.cancel()
        running.forEach { $0.cancel() }
        let ended = Deferred<Void, Never>()
        Task(name: "Accounts shutdown") { [self] in
            await work.value
            await running.async.forEach { await $0.wait() }
            let connected = exchange(&clients, with: [:]).values
            await withDiscardingTaskGroup { group in connected.forEach { client in group.addTask { await client.shutdown() } } }
            ended.resolve()
        }
        switch await Task.withDeadline(in: limit, { await ended.outcome() }) {
        case .some(.some): logger.notice("stopped account work")
        case .some(nil), nil: logger.error("account work stop exceeded deadline", error: Errno.timedOut)
        }
        await save()
    }

    // --- [EXECUTION]

    @discardableResult private func withTurn<Value>(_ provider: Provider, _ work: @MainActor (any ProviderClient) async -> Value) async -> Value? {
        do throws(CancellationError) {
            return try await turns.withLock(for: provider) { () async throws(CancellationError) in
                switch clients[provider] {
                case let client? where !phase.is(\.stopping): await work(client)
                case .some, nil: nil
                }
            }
        } catch { return nil }
    }

    @discardableResult private func withUrgentTurn<Value>(_ provider: Provider, for model: AccountModel?, _ work: @MainActor (any ProviderClient) async -> Value) async -> Value? {
        let interrupted: [(account: AccountModel, run: AccountOperation.Run)] = models(provider).compactMap { other in
            switch other.running {
            case let run? where other !== model && run.kind == .refresh: (other, run)
            default: nil
            }
        }
        interrupted.forEach { $0.run.cancel() }
        defer { interrupted.filter { account, run in account.running == nil || account.running?.token == run.token }.forEach { checkUsage($0.account) } }
        return await withTurn(provider, work)
    }

    @discardableResult private func launch<Value: Sendable>(
        _ operation: AccountOperation, of model: AccountModel?, id: UUID, provider: Provider, _ work: @escaping @MainActor (UUID) async throws(AccountError) -> Value
    ) -> Task<Result<Value, AccountError>, Never> {
        let token = UUID()
        let awaited: [AccountOperation.Run] =
            switch operation {
            case .refresh, .remove: operations.values.filter { $0.account == id && (operation == .remove || $0.kind == .refresh) }
            case .activate, .signIn: []
            }
        model?.running?.cancel()
        let task = Task(name: operation.rawValue) { [self] () -> Result<Value, AccountError> in
            defer {
                operations[token] = nil
                model?.finish(token)
                signIn = signIn?.run.token == token && signIn?.isRunning == true ? nil : signIn
                reschedule()
                saves.continuation.yield()
            }
            await awaited.async.forEach { await $0.wait() }
            switch phase {
            case .ready where !Task.isCancelled && accounts[id: id] === model:
                let fields: Logger.Metadata = ["operation": "\(operation.rawValue, privacy: .public)"]
                logger.log(level: operation == .refresh ? .debug : .notice, "account operation started", metadata: model?.account.metadata(fields) ?? provider.metadata(id, fields))
                return await tracer.withSpan(operation.rawValue) { span in
                    span.attributes["account.id"] = id.uuidString
                    return await Self.$span.withValue(span) { await Result { () async throws(AccountError) in try await work(token) } }
                }
            default: return .failure(.cancelled)
            }
        }
        let run = AccountOperation.Run(account: id, token: token, kind: operation, cancel: { task.cancel() }, wait: { _ = await task.value })
        operations[token] = run
        model?.running = run
        switch operation {
        case .signIn: signIn = SignInAttempt(id: id, provider: provider, run: run)
        case .activate, .refresh, .remove: break
        }
        return task
    }

    // --- [ACTIVE_ACCOUNTS]

    @discardableResult func activate(_ model: AccountModel) -> Task<Result<Void, AccountError>, Never>? {
        switch phase {
        case .ready where model.canActivate(at: now()):
            models(model.provider).filter { $0 !== model && $0.running?.kind == .activate }.forEach { $0.running?.cancel() }
            return launch(.activate, of: model, id: model.id, provider: model.provider) { [self] token async throws(AccountError) in
                let store = model.loginStore
                switch await readUsage(of: model, token: token) {
                case .failure(let error) where error.signIn != nil || error.isCancellation: throw error
                case .success, .failure:
                    let switched = await withUrgentTurn(model.provider, for: model) { client -> Result<Void, AccountError> in
                        switch (currentStore(of: model, token: token), model.signInPresentation(at: now()).cause) {
                        case (store, nil): await activateLocked(model, through: client)
                        case (_, let cause?): .failure(.signInRequired(model.provider, cause))
                        default: .failure(.cancelled)
                        }
                    }
                    try (switched ?? .failure(.cancelled)).get()
                }
            }
        default: return nil
        }
    }

    private func activateLocked(_ model: AccountModel, through client: any ProviderClient) async -> Result<Void, AccountError> {
        do throws(AccountError) {
            try await relaunching(client) { () async throws(AccountError) in
                do throws(AccountError) { try await self.switchLocked(to: model, through: client) } catch where error.cause.is(\.activeAccountChanged) {
                    try await self.readActiveLocked(client).get()
                    try await self.switchLocked(to: model, through: client)
                }
            }
            return .success(())
        } catch {
            record(error, of: .activate, for: model)
            _ = await withTaskCancellationShield { await readActiveLocked(client) }
            return .failure(error)
        }
    }

    private func switchLocked(to model: AccountModel, through client: any ProviderClient) async throws(AccountError) {
        try AccountError.checkCancellation()
        try model.update(await client.activate(model.account, outgoing: active(client.provider)?.account))
        clearFailure(model.switchFailure.take(), for: model)
        select(model, provider: client.provider)
        saves.continuation.yield()
        logger.notice("switched account", metadata: model.account.metadata())
    }

    private func relaunching<Value: Sendable>(_ client: any ProviderClient, _ work: @escaping @Sendable () async throws(AccountError) -> Value) async throws(AccountError) -> Value {
        let (value, reopened) = try await client.relaunchApplications(around: work)
        reopened.forEach { application in
            logger.notice("reopened application", metadata: ["provider": "\(client.provider, privacy: .public)", "application": "\(application.bundleIdentifier ?? "", privacy: .public)"])
        }
        return value
    }

    private func readActiveAccounts() async { await withDiscardingTaskGroup { group in clients.keys.forEach { provider in group.addTask { await self.withTurn(provider, self.readActiveLocked) } } } }

    @discardableResult private func readActiveLocked(_ client: any ProviderClient) async -> Result<Void, AccountError> {
        let provider = client.provider
        defer { reschedule() }
        do throws(AccountError) {
            let login = try await client.activeLogin(replacing: active(provider)?.account)
            switch phase {
            case .connecting, .ready: break
            default: return .failure(.cancelled)
            }
            let selected = try login.map { login throws(AccountError) in
                let model = matching(login.identity, provider: provider) ?? register(login.identity, provider: provider)
                try model.update(login.identity)
                return model
            }
            let recovered = unreadProviders.remove(provider)
            select(selected, provider: provider).forEach { checkUsage($0) }
            switch (selected, login?.signIn) {
            case (let selected?, let cause?):
                switch selected.running {
                case let run? where run.kind == .refresh: run.cancel()
                default: break
                }
                record(.signInRequired(provider, cause), of: .refresh, for: selected)
            case (let selected?, nil) where login?.isNew == true && (selected.signIn != nil || selected.running?.kind == .refresh): checkUsage(selected)
            case (.some, nil), (nil, _): ()
            }
            switch recovered {
            case let provider?: refresh(models(provider))
            case nil: refresh([selected].compactMap(\.self))
            }
            saves.continuation.yield()
            return .success(())
        } catch where error.isCancellation && Task.isCancelled {
            logger.debug("active account read canceled", metadata: ["provider": "\(provider, privacy: .public)"])
            return .failure(error)
        } catch {
            unreadProviders.insert(provider)
            models(provider).compactMap(\.running).filter { $0.kind == .refresh }.forEach { $0.cancel() }
            logger.error("active account read failed", error: error, metadata: ["provider": "\(provider, privacy: .public)"])
            return .failure(error)
        }
    }

    private func register(_ identity: AccountIdentity, provider: Provider) -> AccountModel {
        let model = AccountModel(Account(id: UUID(), provider: provider, identity: identity))
        accounts = inserting(model)
        logger.notice("registered account", metadata: model.account.metadata())
        return model
    }

    @discardableResult private func select(_ selected: AccountModel?, provider: Provider) -> [AccountModel] {
        let replaced = models(provider).filter { model in model.isActive && model !== selected }
        replaced.forEach { model in model.isActive = false }
        switch selected {
        case let selected? where !selected.isActive:
            selected.isActive = true
            logger.notice("active account changed", metadata: selected.account.metadata())
        case .some, nil: ()
        }
        return replaced
    }

    private func checkSwitchLocked(_ client: any ProviderClient) async {
        switch models(client.provider).first {
        case nil: ()
        case .some:
            do throws(AccountError) { try await client.checkSwitch() } catch { logger.error("switch check failed", error: error, metadata: ["provider": "\(client.provider, privacy: .public)"]) }
        }
    }

    // --- [SIGN_IN]

    func addAccount(_ provider: Provider) { signIn(nil, provider: provider) }

    func signIn(_ model: AccountModel) { signIn(model, provider: model.provider) }

    private func signIn(_ existing: AccountModel?, provider: Provider) {
        switch clients[provider] {
        case let client? where canAddAccount && existing?.acceptsOperation != false:
            let storeID = UUID()
            let id = existing?.id ?? storeID
            launch(.signIn, of: existing, id: id, provider: provider) { [self] token in
                let outcome = await Result { () async throws(AccountError) in try await connect(existing, as: storeID, through: client) }
                await releaseStore(storeID, through: client)
                existing?.finish(token)
                finishSignIn(outcome, of: existing, provider: provider)
            }
        case .some, nil: ()
        }
    }

    private func finishSignIn(_ outcome: Result<AccountModel, AccountError>, of existing: AccountModel?, provider: Provider) {
        switch (outcome, existing) {
        case (.success(let model), _):
            signIn = existing == nil ? signIn?.ended(.connected, id: model.id) : nil
            checkUsage(model)
        case (.failure(let error), _) where error.isCancellation || Task.isCancelled: logger.notice("sign-in canceled", metadata: ["provider": "\(provider, privacy: .public)"])
        case (.failure(let error), let model?):
            record(error, of: .signIn, for: model)
            signIn = signIn?.ended(.refused(error))
        case (.failure(let error), nil):
            signIn = signIn?.ended(.refused(error))
            trace(error)
            logger.error("sign-in failed for new account", error: error, metadata: ["provider": "\(provider, privacy: .public)"])
        }
    }

    func cancelSignIn() {
        switch signIn?.phase {
        case .pending:
            signIn?.phase = .cancelling
            signIn?.run.cancel()
        case .cancelling, .connected, .refused, nil: ()
        }
    }

    func dismissSignIn() { signIn = signIn?.isRunning == true ? signIn : nil }

    private func connect(_ existing: AccountModel?, as storeID: UUID, through client: any ProviderClient) async throws(AccountError) -> AccountModel {
        let identity = try await client.signIn(id: storeID, as: existing?.account.identity)
        let connected = await withUrgentTurn(client.provider, for: existing) { client in
            await Result { () async throws(AccountError) in
                try await readActiveLocked(client).get()
                try AccountError.checkCancellation()
                let target = existing ?? matching(identity, provider: client.provider)
                let connect = { @Sendable () async throws(AccountError) -> AccountModel in try await self.connectLocked(identity, from: storeID, existing: target, through: client) }
                return switch active(client.provider) {
                case let active? where active !== target: try await connect()
                default: try await relaunching(client, connect)
                }
            }
        }
        return try (connected ?? .failure(.cancelled)).get()
    }

    private func connectLocked(_ identity: AccountIdentity, from id: UUID, existing: AccountModel?, through client: any ProviderClient) async throws(AccountError) -> AccountModel {
        let new = Account(id: id, provider: client.provider, identity: identity)
        let connected: AccountModel
        switch existing {
        case let target?:
            try await client.renew(target.account, in: target.loginStore, from: id)
            try target.update(identity)
            target.recordSignIn()
            mark(target, signIn: nil)
            try await save().get()
            connected = target
        case nil:
            connected = AccountModel(new)
            try await save(installing: connected).get()
        }
        logger.notice("signed in account", metadata: connected.account.metadata())
        switch active(client.provider) {
        case .some: ()
        case nil: do throws(AccountError) { try await switchLocked(to: connected, through: client) } catch { record(error, of: .activate, for: connected) }
        }
        return connected
    }

    private func releaseStore(_ id: UUID, through client: any ProviderClient) async {
        switch accounts[id: id] {
        case .some: ()
        case nil:
            do throws(AccountError) { try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStore(id, through: client) } } catch {
                logger.error("temporary sign-in removal failed", error: error, metadata: client.provider.metadata(id))
            }
        }
    }

    // --- [REMOVAL]

    func remove(_ model: AccountModel, from store: LoginStore) {
        switch phase {
        case .ready where model.acceptsOperation && model.loginStore == store:
            launch(.remove, of: model, id: model.id, provider: model.provider) { [self] _ in
                await withUrgentTurn(model.provider, for: model) { client in
                    do throws(AccountError) {
                        try await readActiveLocked(client).get()
                        try AccountError.checkCancellation()
                        switch model.loginStore {
                        case store: try await client.signOut(model.account, from: store)
                        default: throw AccountError.activeAccountChanged(model.provider)
                        }
                        try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStore(model.id, through: client) }
                        accounts.remove(id: model.id)
                        signIn = signIn?.id == model.id && signIn?.isRunning == false ? nil : signIn
                        saves.continuation.yield()
                        logger.notice("removed account", metadata: model.account.metadata())
                    } catch { record(error, of: .remove, for: model) }
                    _ = await withTaskCancellationShield { await readActiveLocked(client) }
                }
            }
        case .ready, .restored, .unavailable, .connecting, .stopping: ()
        }
    }

    private func deletePrivateStore(_ id: UUID, through client: any ProviderClient) async throws(AccountError) {
        try await client.releaseStore(id: id)
        _ = try AccountError.catching { try locations.accountDirectory(id).remove() }
        logger.info("deleted private store", metadata: client.provider.metadata(id))
    }

    // --- [USAGE]

    private func refresh(_ candidates: some Sequence<AccountModel>) {
        let now = now()
        let spacing = schedule.usageSpacing(at: now)
        checkUsage(in: candidates.filter { model in schedule.canRefresh && !Task.isCancelled && model.needsUsage(at: now, spacing: spacing) })
    }

    @discardableResult func checkUsage(_ model: AccountModel) -> Task<Result<AccountUsage, AccountError>, Never>? {
        switch phase {
        case .ready where accounts[id: model.id] === model && model.acceptsOperation && !unreadProviders.contains(model.provider):
            return launch(.refresh, of: model, id: model.id, provider: model.provider) { [self] token async throws(AccountError) in
                try await readers.withLock { () async throws(AccountError) in try await readUsage(of: model, token: token).get() }
            }
        default: return nil
        }
    }

    private func checkUsage(in candidates: some Sequence<AccountModel>) {
        let (current, stale) = candidates.filter(canCheckUsage(_:)).partitioned(by: \.usageIsStale)
        chain(stale, current).forEach { checkUsage($0) }
    }

    func checkUsage() { checkUsage(in: accounts) }

    func checkUsage(of provider: Provider) async {
        switch await withTurn(provider, readActiveLocked) {
        case .success? where !Task.isCancelled:
            checkUsage(in: models(provider))
            await models(provider).compactMap(\.running).filter { $0.kind == .refresh }.async.forEach { await $0.wait() }
        default: break
        }
    }

    private func currentStore(of model: AccountModel, token: UUID) -> LoginStore? { model.running?.token == token && accounts[id: model.id] === model && !Task.isCancelled ? model.loginStore : nil }

    private func readUsage(of model: AccountModel, token: UUID) async -> Result<AccountUsage, AccountError> {
        let prepared = await withTurn(model.provider) { client in
            let store = model.loginStore
            return (store: store, read: await Result { () async throws(AccountError) in try await client.usage(of: model.account, in: store) })
        }
        let result = await Result { () async throws(AccountError) in try await (prepared?.read ?? .failure(.cancelled)).get()() }
        switch currentStore(of: model, token: token) {
        case let store? where store == prepared?.store: break
        default: return .failure(.cancelled)
        }
        do throws(AccountError) {
            let (identity, usage) = try result.get()
            try model.update(identity)
            model.recordUsage(usage, at: now())
            mark(model, signIn: nil)
            clearFailure(model.lastFailure.take(), for: model)
            logger.debug("account usage read", metadata: model.account.metadata())
            return .success(usage)
        } catch {
            let refusal = model.recordRefusedUsage(error, at: now())
            switch refusal.cause {
            case .activeAccountChanged, .unmanagedActiveLogin: await withTurn(model.provider, readActiveLocked)
            default: ()
            }
            switch (currentStore(of: model, token: token), refusal.cause) {
            case (nil, _): return .failure(.cancelled)
            case (.saved, .activeAccountChanged), (.saved, .unmanagedActiveLogin): break
            default: record(refusal, of: .refresh, for: model)
            }
            return .failure(error)
        }
    }

    // --- [OBSERVATION]

    private func observe(
        _ name: String, of client: any ProviderClient, _ changes: () async throws(AccountError) -> [any AsyncSequence<Void, any Error> & Sendable],
        _ react: @escaping @MainActor (any ProviderClient) async -> Void
    ) async {
        let fields: Logger.Metadata = ["provider": "\(client.provider, privacy: .public)", "watch": "\(name, privacy: .public)"]
        do throws(AccountError) {
            let changes = try await changes()
            await withDiscardingTaskGroup { group in
                changes.forEach { changes in
                    group.addTask(name: "\(client.provider) \(name)") {
                        do { try await changes.forEach { _ in await self.withTurn(client.provider, react) } } catch { self.logger.error("watch ended", error: error, metadata: fields) }
                    }
                }
            }
        } catch { logger.error("watch not started", error: error, metadata: fields) }
    }

    // --- [SCHEDULING]

    func menuOpened() {
        schedule.openMenu(at: now())
        resetNotices.removeDelivered(at: now())
        reschedule()
    }

    func menuClosed() {
        schedule.closeMenu()
        signIn = signIn?.phase.is(\.connected) == true ? nil : signIn
        accounts.filter { model in model.switchFailure != nil && model.running?.kind != .activate }.forEach { model in clearFailure(model.switchFailure.take(), for: model) }
        reschedule()
    }

    private func apply(_ conditions: RefreshSchedule.Conditions) {
        schedule.apply(conditions)
        reschedule()
    }

    private func readAccounts() async {
        schedule.beginRead()
        await readActiveAccounts()
        refresh(accounts)
        schedule.endRead(at: now())
    }

    func reschedule() { wake?.yield() }

    private func nextTurn(on clock: any Clock<Duration>) async -> Bool? {
        let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.wake = wake
        let now = now()
        signInsCheckedAt = now
        resetNotices = AccountNotice.resets(of: accounts, at: now).keepingDelivered(resetNotices, at: now)
        let hasReader = !accounts.isEmpty || schedule.isOverdue
        let idle = accounts.filter(canCheckUsage(_:)).map(\.pendingUsage)
        let resets = idle.compactMap(\.reset)
        let retry = idle.compactMap(\.retry).min()
        let changes = accounts.compactMap(\.knownSignInExpiry) + accounts.compactMap { $0.currentUsage(at: now)?.nextReset(after: now) }
        let next: (wait: Duration, reads: Bool)? =
            switch resets.min() {
            case let reset? where schedule.canRefresh && reset <= now: (.zero, true)
            case .some, nil: hasReader ? schedule.next(resets: resets, retryAt: retry, changes: changes, now: now) : nil
            }
        let wakesEarly: Bool? =
            switch next {
            case let next?: await Task.withDeadline(in: next.wait, clock: clock) { await wakes.contains { @Sendable _ in true } }
            case nil: await wakes.contains { @Sendable _ in true }
            }
        return Task.isCancelled ? nil : wakesEarly == nil && next?.reads == true
    }

    // --- [ARRANGEMENT]

    private func inserting(_ model: AccountModel) -> IdentifiedArrayOf<AccountModel> {
        var next = accounts
        next.insert(model, at: accounts.lastIndex { other in other.provider == model.provider }.map(accounts.index(after:)) ?? accounts.endIndex)
        return next
    }

    func moveAccounts(_ difference: ReorderDifference<UUID, ReorderableSingleCollectionIdentifier>) {
        switch accounts.elements.moving(difference.sources, to: difference.destination) {
        case let moved? where canReorderAccounts:
            accounts = IdentifiedArray(uniqueElements: moved)
            saves.continuation.yield()
        case .some, nil: ()
        }
    }

    func moveAccount(_ model: AccountModel, toward edge: VerticalEdge) {
        switch (accounts.index(id: model.id), neighbor(of: model, toward: edge).flatMap { neighbor in accounts.index(id: neighbor.id) }) {
        case (let index?, let destination?):
            accounts.swapAt(index, destination)
            saves.continuation.yield()
        case (.some, nil), (nil, _): ()
        }
    }

    func neighbor(of model: AccountModel, toward edge: VerticalEdge) -> AccountModel? {
        let pairs = models(model.provider).adjacentPairs()
        return switch (canReorderAccounts, edge) {
        case (false, _): nil
        case (true, .top): pairs.first { _, below in below === model }?.0
        case (true, .bottom): pairs.first { above, _ in above === model }?.1
        }
    }

    // --- [PERSISTENCE]

    @discardableResult private func save(installing account: AccountModel? = nil) async -> Result<Void, AccountError> {
        let file = locations.accountsFile
        return await withTaskCancellationShield {
            do throws(AccountError) {
                try await writes.withLock { () async throws(AccountError) in
                    let snapshot = account.map(inserting) ?? accounts
                    let records = try AccountError.catching {
                        try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]).encode(Records(records: snapshot, directory: saved.directory))
                    }
                    switch saved.records {
                    case records: ()
                    case .some, nil:
                        try await file.write(records)
                        saved.records = records
                        logger.debug("saved accounts", metadata: ["count": .stringConvertible(snapshot.count)])
                    }
                    accounts = account.map(inserting) ?? accounts
                }
                return .success(())
            } catch {
                logger.error("accounts save failed", error: error, metadata: ["file": "\(file.lastPathComponent, privacy: .public)"])
                return .failure(error)
            }
        }
    }

    // --- [FAILURES]

    private func record(_ error: AccountError, of operation: AccountOperation, for model: AccountModel) {
        let failure = FailureRecord(operation: operation, cause: error, after: operation == .activate ? model.switchFailure : model.lastFailure)
        let fields: Logger.Metadata = ["operation": "\(operation.rawValue, privacy: .public)"]
        switch error.signIn {
        case nil where error.isCancellation: return
        case let cause?: mark(model, signIn: cause)
        case nil where failure.isNews: logger.error("account operation failed", error: error, metadata: model.account.metadata(fields))
        case nil where !failure.isConfirmed: logger.info("usage read failed once", error: error, metadata: model.account.metadata(fields))
        case nil: ()
        }
        trace(error)
        model.confirmUsage(!(error.signIn != nil || operation == .refresh && failure.isConfirmed))
        switch operation {
        case .activate: model.switchFailure = failure
        case .refresh, .signIn, .remove: model.lastFailure = failure
        }
    }

    private func trace(_ error: AccountError) {
        Self.span?.recordError(error)
        Self.span?.setStatus(SpanStatus(code: .error))
    }

    private func clearFailure(_ failure: FailureRecord?, for model: AccountModel) {
        switch failure {
        case let cleared? where cleared.isConfirmed && cleared.cause.signIn == nil:
            logger.notice("account failure cleared", metadata: model.account.metadata(["repeats": .stringConvertible(cleared.repeats)]))
        case .some, nil: ()
        }
    }

    private func mark(_ model: AccountModel, signIn cause: SignInCause?) {
        switch cause {
        case model.signIn: ()
        default:
            let facts: [(String, String?)] = [
                ("from", model.signIn.map { previous in "\(previous)" }), ("to", cause.map { cause in "\(cause)" }), ("loginEnds", model.usage?.signInExpiresAt?.formatted(.iso8601))
            ]
            let fields: [(String, Logger.MetadataValue)] = facts.compactMap { name, fact in fact.map { fact in (name, "\(fact, privacy: .public)") } }
            logger.notice(cause == nil ? "account connected" : "account marked for sign-in", metadata: model.account.metadata(Logger.Metadata(uniqueKeysWithValues: fields)))
            model.signIn = cause
            saves.continuation.yield()
        }
    }
}
