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
internal import OrderedCollections
internal import SwiftUI
internal import System
internal import Tracing

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class AccountStore {
    @TaskLocal private static var span: (any Span)?

    @CasePathable enum Phase {
        case connecting
        case unavailable(AccountError)
        case ready
        case stopping
    }

    private(set) var accounts: IdentifiedArrayOf<AccountModel> = []
    private(set) var signIn: SignInAttempt? { didSet { signInNotices = signIn?.run.token == oldValue?.run.token ? signInNotices : [] } }
    private(set) var resetNotices: [AccountNotice]?
    private(set) var signInNotices: [AccountNotice]?
    private(set) var phase = Phase.connecting
    private(set) var signInsCheckedAt: Date
    private var unreadProviders = Set(Provider.allCases)
    private var schedule = RefreshSchedule()
    @ObservationIgnored private var wake: AsyncStream<Void>.Continuation?

    private let clients = ProviderClients()
    private let operations = AccountOperations()
    private let readers: AsyncLock<Never>
    private let saves = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let locations: FileLocations
    private let file: AccountFile
    private let tracer: any Tracer
    let now: () -> Date
    private let logger = Logger(label: String(reflecting: AccountStore.self))

    init(state: URL, concurrentReads: Int = 2, tracer: any Tracer = InstrumentationSystem.tracer, now: @escaping () -> Date = { .now }) {
        let locations = FileLocations(state: state)
        (self.locations, file, readers) = (locations, AccountFile(locations.accountsFile), AsyncLock(width: concurrentReads))
        (self.tracer, self.now, signInsCheckedAt) = (tracer, now, now())
        do throws(AccountError) {
            accounts = try IdentifiedArray(uniqueElements: file.load().map { record in AccountModel(record) })
            logger.notice("loaded accounts", metadata: ["count": .stringConvertible(accounts.count), "directory": "\(state.path(percentEncoded: false), privacy: .private)"])
        } catch {
            phase = .unavailable(error)
            logger.error("accounts load failed", error: error)
        }
    }

    var canAddAccount: Bool { phase.is(\.ready) && signIn?.isRunning != true }

    func accepts(_ operation: AccountOperation, for model: AccountModel) -> Bool {
        let isPermitted =
            switch operation {
            case .activate: !model.isActive && model.isConnected(at: now())
            case .signIn: signIn?.isRunning != true
            case .refresh: !unreadProviders.contains(model.provider)
            case .remove: true
            }
        return isPermitted && phase.is(\.ready) && model.acceptsOperation && accounts[id: model.id] === model
    }

    var isRefreshing: Bool { accounts.contains { $0.refresh != nil } }
    var canCheckUsage: Bool { accounts.contains(where: canCheckUsage(_:)) }
    func canCheckUsage(_ model: AccountModel) -> Bool { model.running == nil && accepts(.refresh, for: model) }

    private func models(_ provider: Provider) -> some Collection<AccountModel> { accounts.lazy.filter { $0.provider == provider } }
    private func active(_ provider: Provider) -> AccountModel? { models(provider).first(where: \.isActive) }
    private func matching(_ identity: AccountIdentity, provider: Provider) -> AccountModel? { models(provider).first { $0.account.identity.isSameAccount(as: identity) } }

    // --- [REQUESTS]

    private func checkReadiness(allowingLaunch: Bool = false) throws(AccountError) {
        switch phase {
        case .unavailable, .stopping: throw .cancelled
        case .connecting where !allowingLaunch: throw .cancelled
        case .ready, .connecting: try AccountError.checkCancellation()
        }
    }

    private func settled(_ id: UUID) async throws(AccountError) -> AccountModel {
        _ = await Observations { [self] in phase.is(\.connecting) }.contains(false)
        try AccountError.checkCancellation()
        return switch (phase, accounts[id: id]) {
        case (.unavailable(let error), _): throw error
        case (.ready, let model?): model
        case (.ready, nil): throw .accountEntryMissing
        case (.connecting, _), (.stopping, _): throw .cancelled
        }
    }

    @discardableResult func switchAccount(to id: UUID) async throws(AccountError) -> AccountModel {
        let model = try await settled(id)
        func admit() throws(AccountError) {
            try checkReadiness()
            switch accounts[id: id] {
            case let current? where current === model && current.running?.kind != .remove: break
            case .some, nil: throw .cancelled
            }
        }
        try admit()
        return try await operations.start(.activate, on: id) { [self] _ async throws(AccountError) -> AccountModel in
            try await clients.withTurn(model.provider) { client async throws(AccountError) in
                try admit()
                try await readActiveLocked(client)
            }
            try admit()
            let selected: AccountModel? =
                switch (model.loginStore, model.signInPresentation(at: now()).cause) {
                case (_, let cause?): throw AccountError.signInRequired(model.provider, cause)
                case (.active, nil): model.acceptsOperation ? model : nil
                case (.saved, nil): try await activate(model)?.value()
                }
            try checkReadiness()
            return switch selected {
            case nil: throw .cancelled
            case let selected? where accounts[id: id] === selected && selected.isActive: selected
            case .some: throw .activeAccountChanged(model.provider)
            }
        }.value()
    }

    func readUse(of id: UUID) async throws(AccountError) -> Double {
        let model = try await settled(id)
        let reading = try await checkUsage(model)?.value()
        let now = now()
        return switch (reading, model.signInPresentation(at: now).cause) {
        case (nil, _): throw .cancelled
        case (.some, let cause?): throw .signInRequired(model.provider, cause)
        case (let usage?, nil):
            switch usage.usedFraction(at: now) {
            case let fraction?: fraction
            case nil: throw .usageUnavailable(model.provider)
            }
        }
    }

    // --- [LIFECYCLE]

    func run(
        clients connect: @escaping () async throws(AccountError) -> [any ProviderClient], conditions: some AsyncSequence<RefreshSchedule.Conditions, Never> & Sendable,
        clock: any Clock<Duration> = SuspendingClock(), shutDownWithin limit: Duration = .seconds(5)
    ) async {
        switch phase {
        case .unavailable: break
        case .connecting, .ready, .stopping:
            let ended = Deferred<Void, Never>()
            let work = Task(name: "Account work") {
                await self.work(clients: connect, conditions: conditions, clock: clock)
                ended.resolve()
            }
            _ = await ended.outcome()
            await withTaskCancellationShield { await stop(work, within: limit) }
        }
    }

    private func work(
        clients connect: () async throws(AccountError) -> [any ProviderClient], conditions: some AsyncSequence<RefreshSchedule.Conditions, Never> & Sendable, clock: any Clock<Duration>
    ) async {
        do throws(AccountError) {
            clients.connect(try await connect())
            try AccountError.checkCancellation()
        } catch where Task.isCancelled { return } catch {
            phase = .unavailable(error)
            logger.error("provider clients not started", error: error)
            return
        }
        await reconcile()
        await readActiveAccounts()
        switch phase {
        case .connecting: (phase, signInsCheckedAt) = (.ready, now())
        case .unavailable, .ready, .stopping: return
        }
        await withDiscardingTaskGroup { group in
            group.addTask(name: "Save accounts") { await self.saves.stream.filter { _ in await !self.isRefreshing }.forEach { _ in await self.save() } }
            group.addTask(name: "Refresh schedule") { await AsyncStream(unfolding: { await self.nextTurn(on: clock) }).filter { @Sendable isDue in isDue }.forEach { _ in await self.readAccounts() } }
            group.addTask(name: "Refresh conditions") { await conditions.forEach { conditions in await self.apply(conditions) } }
            clients.connected.values.forEach { client in
                group.addTask(name: "\(client.provider) active store") {
                    await self.observe("active store", of: client, { () async throws(AccountError) in try await client.activeLoginChanges() }, self.readActiveLocked)
                }
                group.addTask(name: "\(client.provider) switch conditions") { await self.observe("switch conditions", of: client, { await client.switchConditionChanges() }, self.checkSwitchLocked) }
            }
        }
    }

    private func reconcile() async {
        let current = locations.accountsDirectory
        let moved = file.directory.flatMap { directory in FilePath(directory) == FilePath(current) ? nil : directory }
        let directories: [String: URL?] = ["directory": current, "movedFrom": moved]
        logger.notice("reconciling provider stores", metadata: directories.compactMapValues { directory in directory.map { "\($0.path(percentEncoded: false), privacy: .private)" } })
        let reconciled = await Provider.allCases.concurrentMap { provider in
            try? await self.clients.withTurn(provider) { client in
                let reconciled = await client.reconcile(self.models(provider).map(\.account), movedFrom: moved)
                await self.checkSwitchLocked(client)
                return reconciled
            }
        }
        file.directory = reconciled.allSatisfy { $0 == true } ? current : file.directory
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
            let releases = await clients.connected.keys.concurrentMap { provider in
                await Result { () async throws(AccountError) in try await self.clients.withTurn(provider) { client async throws(AccountError) in try await client.releaseStore(id: id) } }
            }
            _ = try releases.mapCollectingErrors { release throws(AccountError) in try release.get() }
            _ = try AccountError.catching { try locations.accountDirectory(id).remove() }
        } catch { logger.error("orphan private store delete failed", error: error, metadata: ["account": "\(id, privacy: .public)"]) }
    }

    private func stop(_ work: Task<Void, Never>, within limit: Duration) async {
        phase = phase.is(\.unavailable) ? phase : .stopping
        logger.notice("stopping account work")
        work.cancel()
        let running = operations.cancelAll()
        let ended = Deferred<Void, Never>()
        Task(name: "Accounts shutdown") { [self] in
            await work.value
            await running.wait()
            await clients.close()
            ended.resolve()
        }
        switch await Task.withDeadline(in: limit, { await ended.outcome() }) {
        case .some(.some): logger.notice("stopped account work")
        case .some(nil), nil: logger.error("account work stop exceeded deadline", error: Errno.timedOut)
        }
        await save()
    }

    // --- [EXECUTION]

    private func withUrgentTurn<Value>(_ provider: Provider, for model: AccountModel?, _ work: @MainActor (any ProviderClient) async throws(AccountError) -> Value) async throws(AccountError) -> Value
    {
        let interrupted: [(account: AccountModel, run: AccountOperation.Run)] = models(provider).compactMap { other in other === model || Task.isCancelled ? nil : other.refresh.map { (other, $0) } }
        interrupted.forEach { $0.run.task.cancel() }
        defer { interrupted.filter { account, run in account.running == nil || account.running?.token == run.token }.forEach { checkUsage($0.account) } }
        return try await clients.withTurn(provider, work)
    }

    @discardableResult private func launch<Value: Sendable>(
        _ operation: AccountOperation, of model: AccountModel?, id: UUID, provider: Provider, _ work: @escaping @MainActor (UUID) async throws(AccountError) -> Value
    ) -> AccountOperation.Request<Value> {
        let awaited = operations.runs(before: operation, on: id)
        models(provider).filter { $0 === model || operation == .activate && $0.running?.kind == .activate }.forEach { $0.running?.task.cancel() }
        let request = operations.start(operation, on: id) { [self] token async throws(AccountError) -> Value in
            defer {
                model?.finish(token)
                signIn = signIn?.run.token == token && signIn?.isRunning == true ? nil : signIn
                reschedule()
                saves.continuation.yield()
            }
            await awaited.wait()
            try AccountError.checkCancellation()
            let fields: Logger.Metadata = ["operation": "\(operation.rawValue, privacy: .public)"]
            logger.log(level: operation == .refresh ? .debug : .notice, "account operation started", metadata: model?.account.metadata(fields) ?? provider.metadata(id, fields))
            return try await tracer.withSpan(operation.rawValue) { span in
                span.attributes["account.id"] = id.uuidString
                return await Self.$span.withValue(span) { await Result { () async throws(AccountError) in try await work(token) } }
            }.get()
        }
        model?.running = request.run
        return request
    }

    // --- [ACTIVE_ACCOUNTS]

    @discardableResult func activate(_ model: AccountModel) -> AccountOperation.Request<AccountModel>? {
        let work = { @MainActor [self] (_: UUID) async throws(AccountError) -> AccountModel in
            let store = model.loginStore
            do throws(AccountError) { _ = try await readUsage(of: model) } catch where error.signIn == nil && !error.isCancellation {}
            try await withUrgentTurn(model.provider, for: model) { client async throws(AccountError) in
                switch (model.loginStore, model.signInPresentation(at: now()).cause) {
                case (store, nil): try await activateLocked(model, through: client)
                case (_, let cause?): throw AccountError.signInRequired(model.provider, cause)
                default: throw AccountError.cancelled
                }
            }
            return model
        }
        return accepts(.activate, for: model) ? launch(.activate, of: model, id: model.id, provider: model.provider, work) : nil
    }

    private func activateLocked(_ model: AccountModel, through client: any ProviderClient) async throws(AccountError) {
        do throws(AccountError) {
            try await relaunching(client) { () async throws(AccountError) in
                do throws(AccountError) { try await self.switchLocked(to: model, through: client) } catch where error.cause.is(\.activeAccountChanged) {
                    try await self.readActiveLocked(client)
                    try await self.switchLocked(to: model, through: client)
                }
            }
        } catch {
            record(error, of: .activate, for: model)
            _ = await withTaskCancellationShield { try? await readActiveLocked(client) }
            throw error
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
        let fields: Logger.Metadata = ["provider": "\(client.provider, privacy: .public)"]
        do throws(AccountError) {
            let (value, reopened) = try await client.relaunchApplications(around: work)
            reopened.forEach { application in
                logger.notice("reopened application", metadata: fields.merging(["application": "\(application.bundleIdentifier ?? "", privacy: .public)"]) { _, stated in stated })
            }
            return value
        } catch where error.isCancellation && error.errors.count > 1 {
            logger.error("cleanup after cancellation failed", error: AccountError(Array(error.errors.dropFirst())), metadata: fields)
            throw error
        }
    }

    private func readActiveAccounts() async { await clients.connected.keys.concurrentForEach { provider in _ = try? await self.clients.withTurn(provider, self.readActiveLocked) } }

    private func readActiveLocked(_ client: any ProviderClient) async throws(AccountError) {
        let provider = client.provider
        try checkReadiness(allowingLaunch: true)
        do throws(AccountError) { try await client.activeLogin(replacing: active(provider)?.account) { login throws(AccountError) in try accept(login, from: provider) } } catch
            where error.isCancellation
        {
            logger.debug("active account read canceled", metadata: ["provider": "\(provider, privacy: .public)"])
            throw error
        } catch {
            try checkReadiness(allowingLaunch: true)
            unreadProviders.insert(provider)
            models(provider).compactMap(\.refresh).forEach { $0.task.cancel() }
            reschedule()
            logger.error("active account read failed", error: error, metadata: ["provider": "\(provider, privacy: .public)"])
            throw error
        }
    }

    private func accept(_ login: ActiveLogin?, from provider: Provider) throws(AccountError) {
        try checkReadiness(allowingLaunch: true)
        let selected = try login.map { login throws(AccountError) in
            let model = matching(login.identity, provider: provider) ?? register(login.identity, provider: provider)
            try model.update(login.identity)
            return model
        }
        let recovered = unreadProviders.remove(provider) != nil
        let replaced = select(selected, provider: provider)
        let renewed = models(provider).filter { $0 === selected && login?.isNew == true && ($0.signIn != nil || $0.refresh != nil) }
        chain(replaced, renewed).forEach { checkUsage($0) }
        switch (selected, login?.signIn) {
        case (let selected?, let cause?):
            selected.refresh?.task.cancel()
            record(.signInRequired(provider, cause), of: .refresh, for: selected)
        case (.some, nil), (nil, _): break
        }
        refresh(models(provider).filter { recovered || $0 === selected })
        reschedule()
        saves.continuation.yield()
    }

    private func register(_ identity: AccountIdentity, provider: Provider) -> AccountModel {
        let model = AccountModel(.init(account: Account(id: UUID(), provider: provider, identity: identity)))
        accounts = inserting(model)
        logger.notice("registered account", metadata: model.account.metadata())
        return model
    }

    @discardableResult private func select(_ selected: AccountModel?, provider: Provider) -> [AccountModel] {
        let changed = models(provider).filter { $0.isActive != ($0 === selected) }
        changed.forEach { $0.isActive = $0 === selected }
        let (replaced, entered) = changed.partitioned(by: \.isActive)
        entered.forEach { logger.notice("active account changed", metadata: $0.account.metadata()) }
        return replaced
    }

    private func checkSwitchLocked(_ client: any ProviderClient) async {
        switch models(client.provider).first {
        case nil: break
        case .some:
            do throws(AccountError) { try await client.checkSwitch() } catch { logger.error("switch check failed", error: error, metadata: ["provider": "\(client.provider, privacy: .public)"]) }
        }
    }

    // --- [SIGN_IN]

    func addAccount(_ provider: Provider) { signIn(nil, provider: provider) }

    func signIn(_ model: AccountModel) { signIn(model, provider: model.provider) }

    private func signIn(_ existing: AccountModel?, provider: Provider) {
        switch clients.connected[provider] {
        case let client? where existing.map({ model in accepts(.signIn, for: model) }) ?? canAddAccount:
            let storeID = UUID()
            let request = launch(.signIn, of: existing, id: existing?.id ?? storeID, provider: provider) { [self] token async throws(AccountError) in
                let outcome = await Result { () async throws(AccountError) in try await connect(existing, as: storeID, through: client) }
                await releaseStore(storeID, through: client)
                existing?.finish(token)
                try checkReadiness()
                switch signIn?.run.token {
                case token: finishSignIn(outcome, of: existing, provider: provider)
                default: throw AccountError.cancelled
                }
            }
            signIn = SignInAttempt(provider: provider, run: request.run)
        case .some, nil: break
        }
    }

    private func finishSignIn(_ outcome: Result<AccountModel, AccountError>, of existing: AccountModel?, provider: Provider) {
        let fields: Logger.Metadata = ["provider": "\(provider, privacy: .public)"]
        switch (outcome, existing) {
        case (.success(let model), _):
            signIn = existing == nil ? signIn.map { SignInAttempt(provider: provider, run: $0.run, phase: .connected(model.id)) } : nil
            checkUsage(model)
        case (.failure(let error), _) where error.isCancellation || Task.isCancelled: logger.notice("sign-in canceled", error: error, metadata: fields)
        case (.failure(let error), let model?):
            record(error, of: .signIn, for: model)
            signIn?.phase = .refused(error)
        case (.failure(let error), nil):
            trace(error)
            logger.error("sign-in failed for new account", error: error, metadata: fields)
            signIn?.phase = .refused(error)
        }
        signInNotices = schedule.menu.isVisible ? [] : [signIn.flatMap(AccountNotice.init(signIn:))].compactMap(\.self)
    }

    func dismissSignIn(_ attempt: SignInAttempt) {
        let dismissed = attempt.isRunning ? SignInAttempt(provider: attempt.provider, run: attempt.run, phase: .cancelling) : nil
        attempt.run.task.cancel()
        signIn = signIn?.run.token == attempt.run.token && signIn?.isRunning == attempt.isRunning ? dismissed : signIn
    }

    private func connect(_ existing: AccountModel?, as storeID: UUID, through client: any ProviderClient) async throws(AccountError) -> AccountModel {
        let identity = try await client.signIn(id: storeID, as: existing?.account.identity)
        return try await withUrgentTurn(client.provider, for: existing) { client async throws(AccountError) in
            try await readActiveLocked(client)
            try AccountError.checkCancellation()
            let target = existing ?? matching(identity, provider: client.provider)
            let connect = { @Sendable () async throws(AccountError) -> AccountModel in try await self.connectLocked(identity, from: storeID, existing: target, through: client) }
            return switch active(client.provider) {
            case let active? where active !== target: try await connect()
            default: try await relaunching(client, connect)
            }
        }
    }

    private func connectLocked(_ identity: AccountIdentity, from id: UUID, existing: AccountModel?, through client: any ProviderClient) async throws(AccountError) -> AccountModel {
        try AccountError.checkCancellation()
        let connected: AccountModel
        switch existing {
        case let target?:
            try await client.renew(target.account, in: target.loginStore, from: id)
            try target.update(identity)
            target.recordSignIn()
            mark(target, signIn: nil)
            connected = target
        case nil: connected = AccountModel(.init(account: Account(id: id, provider: client.provider, identity: identity)))
        }
        try await file.save({ records(of: inserting(connected)) }, publishing: { accounts = inserting(connected) })
        logger.notice("signed in account", metadata: connected.account.metadata())
        switch active(client.provider) {
        case .some: break
        case nil: do throws(AccountError) { try await switchLocked(to: connected, through: client) } catch { record(error, of: .activate, for: connected) }
        }
        return connected
    }

    private func releaseStore(_ id: UUID, through client: any ProviderClient) async {
        switch accounts[id: id] {
        case .some: break
        case nil:
            do throws(AccountError) { try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStore(id, through: client) } } catch {
                logger.error("temporary sign-in removal failed", error: error, metadata: client.provider.metadata(id))
            }
        }
    }

    // --- [REMOVAL]

    func remove(_ model: AccountModel, from store: LoginStore) {
        switch model.loginStore {
        case store where accepts(.remove, for: model):
            launch(.remove, of: model, id: model.id, provider: model.provider) { [self] _ async throws(AccountError) in
                try await withUrgentTurn(model.provider, for: model) { client in
                    do throws(AccountError) { try await removeLocked(model, from: store, through: client) } catch { record(error, of: .remove, for: model) }
                    _ = await withTaskCancellationShield { try? await readActiveLocked(client) }
                }
            }
        case .active, .saved: break
        }
    }

    private func removeLocked(_ model: AccountModel, from store: LoginStore, through client: any ProviderClient) async throws(AccountError) {
        try await readActiveLocked(client)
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
    }

    private func deletePrivateStore(_ id: UUID, through client: any ProviderClient) async throws(AccountError) {
        try await client.releaseStore(id: id)
        _ = try AccountError.catching { try locations.accountDirectory(id).remove() }
        logger.info("deleted private store", metadata: client.provider.metadata(id))
    }

    // --- [USAGE]

    private func refresh(_ candidates: some Sequence<AccountModel>) {
        let now = now()
        let spacing = schedule.spacing(at: now)
        checkUsage(in: candidates.filter { model in schedule.canRefresh && !Task.isCancelled && model.needsUsage(at: now, spacing: spacing) })
    }

    @discardableResult func checkUsage(_ model: AccountModel) -> AccountOperation.Request<AccountUsage>? {
        let work = { @MainActor [self] (_: UUID) async throws(AccountError) -> AccountUsage in try await readers.withLock { () async throws(AccountError) in try await readUsage(of: model) } }
        return accepts(.refresh, for: model) ? launch(.refresh, of: model, id: model.id, provider: model.provider, work) : nil
    }

    private func checkUsage(in candidates: some Sequence<AccountModel>) {
        let (current, stale) = candidates.filter(canCheckUsage(_:)).partitioned(by: \.usageIsStale)
        chain(stale, current).forEach { checkUsage($0) }
    }

    func checkUsage() { checkUsage(in: accounts) }

    func checkUsage(of provider: Provider) async {
        let refreshes = try? await clients.withTurn(provider) { client async throws(AccountError) in
            try checkReadiness()
            try await readActiveLocked(client)
            try checkReadiness()
            let shown = models(provider)
            checkUsage(in: shown)
            return shown.compactMap(\.refresh)
        }
        await refreshes?.wait()
    }

    private func readUsage(of model: AccountModel) async throws(AccountError) -> AccountUsage {
        let prepared = try await clients.withTurn(model.provider) { client in
            let store = model.loginStore
            return (store: store, read: await Result { () async throws(AccountError) in try await client.usage(of: model.account, in: store) })
        }
        let reading = await Result { () async throws(AccountError) in try await prepared.read.get()() }
        switch model.loginStore {
        case prepared.store where !Task.isCancelled: return try await recordUsage(reading, of: model)
        case .active, .saved: throw .cancelled
        }
    }

    private func recordUsage(_ reading: Result<(AccountIdentity, AccountUsage), AccountError>, of model: AccountModel) async throws(AccountError) -> AccountUsage {
        do throws(AccountError) {
            let (identity, usage) = try reading.get()
            try model.update(identity)
            model.recordUsage(usage, at: now())
            mark(model, signIn: nil)
            clearFailure(model.lastFailure.take(), for: model)
            logger.debug("account usage read", metadata: model.account.metadata())
            return usage
        } catch {
            let refusal = model.recordRefusedUsage(error, at: now())
            switch refusal.cause {
            case .activeAccountChanged, .unmanagedActiveLogin:
                _ = try? await clients.withTurn(model.provider, readActiveLocked)
                record(Task.isCancelled || !model.isActive ? .cancelled : refusal, of: .refresh, for: model)
            default: record(refusal, of: .refresh, for: model)
            }
            throw Task.isCancelled ? AccountError.cancelled : refusal
        }
    }

    // --- [OBSERVATION]

    private func observe(
        _ name: String, of client: any ProviderClient, _ changes: () async throws(AccountError) -> [any AsyncSequence<Void, any Error> & Sendable],
        _ react: @escaping @MainActor (any ProviderClient) async throws(AccountError) -> Void
    ) async {
        let fields: Logger.Metadata = ["provider": "\(client.provider, privacy: .public)", "watch": "\(name, privacy: .public)"]
        do throws(AccountError) {
            let changes = try await changes()
            await withDiscardingTaskGroup { group in
                changes.forEach { changes in
                    group.addTask(name: "\(client.provider) \(name)") {
                        do { try await changes.forEach { _ in _ = try? await self.clients.withTurn(client.provider, react) } } catch {
                            self.logger.error("watch ended", error: error, metadata: fields)
                        }
                    }
                }
            }
        } catch { logger.error("watch not started", error: error, metadata: fields) }
    }

    // --- [SCHEDULING]

    @discardableResult func menuOpened() -> Date {
        let date = now()
        signInNotices = []
        schedule.openMenu(at: date)
        reschedule()
        return date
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
        resetNotices = AccountNotice.resets(of: accounts, at: now)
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

    func moveAccounts(_ ids: [UUID], to destination: ReorderDifference<UUID, ReorderableSingleCollectionIdentifier>.Destination, in provider: Provider) {
        let shown = accounts.filter { $0.provider == provider }
        switch phase.is(\.ready) ? shown.moving(ids, to: destination) : nil {
        case let ordered? where ordered.ids != shown.ids:
            let replacements = Dictionary(uniqueKeysWithValues: zip(shown.ids, ordered))
            accounts = IdentifiedArray(uniqueElements: accounts.map { replacements[$0.id, default: $0] })
            saves.continuation.yield()
        case .some, nil: break
        }
    }

    private func records(of accounts: IdentifiedArrayOf<AccountModel>) -> IdentifiedArrayOf<AccountRecord> { IdentifiedArray(uniqueElements: accounts.map(\.record)) }

    private func save() async { do throws(AccountError) { try await file.save { records(of: accounts) } } catch { logger.error("accounts save failed", error: error) } }

    // --- [FAILURES]

    private func record(_ error: AccountError, of operation: AccountOperation, for model: AccountModel) {
        let failure = FailureRecord(operation: operation, cause: error, after: operation == .activate ? model.switchFailure : model.lastFailure)
        switch error.signIn {
        case nil where error.isCancellation: return
        case let cause?: mark(model, signIn: cause)
        case nil: logger.log(level: failure.level, "account operation failed", error: error, metadata: model.account.metadata(["operation": "\(operation.rawValue, privacy: .public)"]))
        }
        trace(error)
        model.confirmUsage(operation != .refresh && error.signIn == nil)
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
        case .some, nil: break
        }
    }

    private func mark(_ model: AccountModel, signIn cause: SignInCause?) {
        switch cause {
        case model.signIn: break
        default:
            let facts: [(String, String?)] = [
                ("from", model.signIn.map { previous in "\(previous)" }), ("to", cause.map { cause in "\(cause)" }), ("loginEnds", model.usage?.signInExpiresAt?.formatted(.iso8601))
            ]
            let fields: [(String, Logger.MetadataValue)] = facts.compactMap { name, fact in fact.map { fact in (name, "\(fact, privacy: .public)") } }
            logger.notice(cause == nil ? "account connected" : "account marked for sign-in", metadata: model.account.metadata(Logger.Metadata(uniqueKeysWithValues: fields)))
            model.record.signIn = cause
            saves.continuation.yield()
        }
    }
}
