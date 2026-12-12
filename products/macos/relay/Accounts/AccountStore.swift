internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import Logging
internal import Network
internal import Observation
internal import Subprocess
internal import SwiftUI
internal import System
internal import Hosting
internal import Tracing
internal import os

// --- [SERVICES] ------------------------------------------------------------------------

@Observable final class AccountStore {
    private struct Records: Codable {
        let records: IdentifiedArrayOf<AccountModel>
        let directory: URL?
        let antigravitySelection: UUID?
    }

    private enum Lifecycle { case starting, ready, stopping }

    private nonisolated struct ProviderTurn: Sendable {
        let provider: Provider
        let driver: ProviderDriver
    }

    // --- [STATE]

    private(set) var accounts: IdentifiedArrayOf<AccountModel> = []
    private(set) var authentication: AuthenticationPresentation?
    private(set) var storageState: StorageState = .loading
    private(set) var antigravityNotice: String?
    private var lifecycle = Lifecycle.starting
    private var authenticationTask: (provider: Provider, task: Task<Void, Never>)?
    private var antigravityRead: Task<Void, Never>?
    @ObservationIgnored private var root: Task<Void, Never>?
    @ObservationIgnored private var menuRead: Task<Void, Never>?
    @ObservationIgnored private var lastMenuOpen: ContinuousClock.Instant?
    @ObservationIgnored private var menuVisible = false
    @ObservationIgnored private var lastAntigravityCheck: ContinuousClock.Instant?
    @ObservationIgnored private var antigravitySelection: UUID?
    @ObservationIgnored private var recordedDirectory: URL?
    @ObservationIgnored private var refreshWake: AsyncStream<Void>.Continuation?

    private let turns = TurnQueue<Provider>()
    private let writes = TurnQueue<URL>()
    private let saves = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let locations: FileLocations
    private let claude: ClaudeClient
    private let codex: CodexClient
    private let antigravity: AntigravitySession
    private let observations: AntigravityObservation
    private let logger = Logging.Logger(label: String(reflecting: AccountStore.self))
    private let signposter = OSSignposter(subsystem: AppIdentity.current.identifier, category: String(reflecting: AccountStore.self))
    private let decoder = JSONDecoder(dateDecodingStrategy: .custom { decoder in try decoder.singleValueContainer().decodeIfMatching(String.self).map { value in try Date(value, strategy: .iso8601) } ?? Date(from: decoder) })
    private let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])

    init(environment: [Subprocess.Environment.Key: String]) {
        locations = FileLocations(environment: environment)
        claude = ClaudeClient(locations: locations, environment: environment)
        codex = CodexClient(locations: locations, environment: environment)
        antigravity = AntigravitySession(locations: locations, environment: environment)
        observations = AntigravityObservation(locations: locations)
    }

    var isManagingAntigravity: Bool {
        antigravityRead != nil || authenticationTask?.provider == .antigravity || models(.antigravity).contains { model in [.activate, .remove].contains(model.running?.kind) }
    }

    var canAddAccount: Bool { lifecycle == .ready && authenticationTask == nil && !isManagingAntigravity }

    func canActivate(_ model: AccountModel) -> Bool { lifecycle == .ready && model.canActivate && (model.provider != .antigravity || canAddAccount) }

    func canSignIn(_ model: AccountModel) -> Bool { !model.isBusy && canAddAccount }

    func canRemove(_ model: AccountModel) -> Bool { lifecycle == .ready && !model.isBusy && (model.provider != .antigravity || !isManagingAntigravity) }

    private func models(_ provider: Provider) -> [AccountModel] { accounts.filter { model in model.provider == provider } }
    private func active(_ provider: Provider) -> AccountModel? { accounts.first { model in model.provider == provider && model.isActive } }
    private func matching(_ identity: AccountIdentity, provider: Provider) -> AccountModel? {
        accounts.first { model in model.provider == provider && model.identity.isSameAccount(as: identity) }
    }

    private func driver(for provider: Provider) -> ProviderDriver {
        switch provider {
        case .claude: claude.driver
        case .openAI: codex.driver
        case .antigravity: antigravity.driver(observations: observations)
        }
    }

    // --- [OPERATIONS]

    @discardableResult private func withTurn<Value>(_ provider: Provider, _ work: @MainActor (ProviderTurn) async -> Value) async -> Value? {
        guard lifecycle != .stopping else { return nil }
        do throws(CancellationError) {
            return try await turns.perform(for: provider, cancelled: CancellationError()) { () async throws(CancellationError) -> Value? in
                guard lifecycle != .stopping else { return nil }
                return await work(ProviderTurn(provider: provider, driver: driver(for: provider)))
            }
        } catch { return nil }
    }

    private func perform(_ operation: AccountOperation, on model: AccountModel, _ work: @escaping @MainActor (ProviderTurn) async -> Void) {
        guard lifecycle == .ready, model.acceptsOperation, accounts[id: model.id] === model else { return }
        launch(operation, id: model.id, provider: model.provider, model: model) { [self] in await withTurn(model.provider, work) }
    }

    @discardableResult private func launch(_ operation: AccountOperation, id: UUID, provider: Provider, model: AccountModel?, _ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = model?.running?.task
        previous?.cancel()
        let token = UUID()
        let task = Task(name: operation.name.description) { [self] in
            defer {
                if model?.running?.token == token { model?.running = nil }
                if operation == .signIn {
                    authenticationTask = nil
                    if Task.isCancelled, authentication?.id == id { authentication = nil }
                }
            }
            await previous?.value
            guard !Task.isCancelled, lifecycle == .ready else { return }
            let interval = signposter.beginInterval(operation.name, id: signposter.makeSignpostID(), "\(id, privacy: .public)")
            defer { signposter.endInterval(operation.name, interval) }
            let fields: Logging.Logger.Metadata = ["operation": "\(operation.name, privacy: .public)"]
            logger.log(level: operation.level, "account operation started", metadata: model?.account.metadata(fields) ?? provider.metadata(id, fields))
            await withSpan(operation.name.description) { span in
                span.attributes["account.id"] = id.uuidString
                await work()
            }
        }
        model?.running = (token, operation, task)
        return task
    }

    func activate(_ id: UUID) {
        guard let model = accounts[id: id], canActivate(model) else { return }
        perform(.activate, on: model) { [self] turn in
            if turn.provider != .antigravity { await readActiveLocked(turn) }
            guard !Task.isCancelled, !model.isActive || turn.provider == .antigravity else { return }
            if turn.provider == .antigravity { antigravityNotice = nil }
            do throws(DomainError<AccountReason>) {
                let identity = try await turn.driver.activate(model.account, active(turn.provider)?.account) { [self] identity in await confirmAntigravity(identity, turn: turn).account.id }
                try model.update(identity)
                if turn.provider == .antigravity {
                    selectAntigravity(id)
                    _ = await confirmAntigravity(identity, turn: turn)
                }
                saves.continuation.yield()
                logger.notice("switched account", metadata: model.account.metadata())
            } catch {
                record(error, of: .activate, for: model)
                if turn.provider == .antigravity, !error.isCancellation, !error.cause.reason.is(\.activeAccountChanged) {
                    antigravityNotice = error.localizedDescription
                    return
                }
            }
            if turn.provider == .antigravity {
                if lifecycle == .ready, !Task.isCancelled { await refreshAntigravityLocked(turn) }
            } else {
                await withTaskCancellationShield { await readActiveLocked(turn) }
            }
        }
    }

    func remove(_ id: UUID) {
        guard let model = accounts[id: id], canRemove(model) else { return }
        perform(.remove, on: model) { [self] turn in
            if turn.provider != .antigravity { await readActiveLocked(turn) }
            guard !Task.isCancelled else { return }
            do throws(DomainError<AccountReason>) {
                do throws(DomainError<AccountReason>) { try await turn.driver.signOut(model.account, model.isActive) } catch  where turn.provider != .antigravity && error.signIn != nil {}
                if turn.provider == .antigravity, antigravitySelection == id { selectAntigravity(nil) }
                try await withTaskCancellationShield { () async throws(DomainError<AccountReason>) in try await deletePrivateStoreLocked(id, turn: turn) }
                if model.isActive, turn.provider != .antigravity { await withTaskCancellationShield { await readActiveLocked(turn) } }
                accounts[id: id] = nil
                saves.continuation.yield()
                logger.notice("removed account", metadata: model.account.metadata())
            } catch {
                if turn.provider == .antigravity, !error.isCancellation { antigravityNotice = error.localizedDescription }
                record(error, of: .remove, for: model)
                if turn.provider != .antigravity { await withTaskCancellationShield { await readActiveLocked(turn) } }
            }
        }
    }

    // --- [AUTHENTICATION]

    func addAccount(_ provider: Provider) {
        guard canAddAccount else { return }
        authenticate(UUID(), provider: provider)
    }

    func signIn(_ id: UUID) {
        guard let model = accounts[id: id], canSignIn(model) else { return }
        authenticate(id, provider: model.provider)
    }

    func cancelAuthentication() {
        guard let pending = authentication, pending.phase.is(\.pending) else { return }
        logger.notice("sign-in cancel requested", metadata: pending.provider.metadata(pending.id))
        authentication?.phase = .cancelling
        authenticationTask?.task.cancel()
    }

    func dismissAuthentication() { if authentication?.phase.is(\.refused) == true { authentication = nil } }

    private func authenticate(_ id: UUID, provider: Provider) {
        let existing = accounts[id: id]
        authentication = AuthenticationPresentation(id: id, provider: provider, phase: .pending)
        let task = launch(.signIn, id: id, provider: provider, model: existing) { [self] in
            if provider == .antigravity { antigravityNotice = nil }
            let isolatedLogin: Result<AntigravityLogin, DomainError<AccountReason>>? =
                if provider == .antigravity { await Result { () async throws(DomainError<AccountReason>) in try await antigravity.signIn() } } else { nil }
            let connected = await withTurn(provider) { turn -> AccountModel? in
                if provider != .antigravity { await readActiveLocked(turn) }
                defer { if provider != .antigravity { await withTaskCancellationShield { await readActiveLocked(turn) } } }
                let target = existing.map { model in SignInTarget.account(model.account, isActive: model.isActive) } ?? .newAccount(id)
                do throws(DomainError<AccountReason>) {
                    let login: ProviderDriver.Login = if let isolatedLogin { .antigravity(try isolatedLogin.get()) } else { try await turn.driver.signIn(target) }
                    guard !Task.isCancelled else { throw .init(provider, .cancelled) }
                    let connected =
                        switch login {
                        case .identity(let identity): try await connectLocked(identity, id: id, existing: existing, turn: turn)
                        case .antigravity(let login): try await connectAntigravityLocked(login, id: id, existing: existing, turn: turn)
                        }
                    guard let connected else { return nil }
                    authentication = nil
                    if provider == .antigravity { await refreshAntigravityLocked(turn) }
                    return connected
                } catch {
                    let failure =
                        if existing == nil, provider != .antigravity {
                            error.releasing(await withTaskCancellationShield { await Result { () async throws(DomainError<AccountReason>) in try await deletePrivateStoreLocked(id, turn: turn) } })
                        } else { error }
                    if failure == error, error.isCancellation || Task.isCancelled {
                        logger.notice("sign-in canceled", metadata: provider.metadata(id))
                        authentication = nil
                        return nil
                    }
                    if let existing { record(failure, of: .signIn, for: existing) } else { logger.error("sign-in failed for new account", error: failure, metadata: provider.metadata(id)) }
                    authentication?.phase = .refused(
                        existing.flatMap { model in failure.signIn == .otherAccount && failure == error ? .differentAccount(email: model.identity.email) : nil } ?? .failure(failure))
                    if provider == .antigravity, error.cause.reason.is(\.activeAccountChanged) { await refreshAntigravityLocked(turn) }
                    return nil
                }
            }
            guard let connected = connected.flatMap(\.self), provider != .antigravity, !Task.isCancelled, lifecycle == .ready else { return }
            if existing == nil { launchUsage(connected) } else { await readUsage(connected, for: .signIn) }
        }
        authenticationTask = (provider, task)
    }

    private func connectLocked(_ identity: AccountIdentity, id: UUID, existing: AccountModel?, turn: ProviderTurn) async throws(DomainError<AccountReason>) -> AccountModel? {
        let tracked = matching(identity, provider: turn.provider)
        let connected: AccountModel
        switch (existing, tracked) {
        case (let target?, _):
            try target.update(identity)
            connected = target
        case (nil, let duplicate?) where duplicate.isConnected || duplicate.isBusy:
            try await withTaskCancellationShield { () async throws(DomainError<AccountReason>) in try await deletePrivateStoreLocked(id, turn: turn) }
            authentication?.phase = .refused(.alreadyConnected(email: identity.email))
            logger.notice("sign-in refused, another account holds identity", metadata: turn.provider.metadata(id, ["holder": "\(duplicate.id, privacy: .public)"]))
            return nil
        case (nil, let disconnected?):
            let index = accounts.index(id: disconnected.id)
            accounts[id: disconnected.id] = nil
            connected = register(identity, provider: turn.provider, id: id, at: index)
            connected.usage = disconnected.usage
            await save()
            do throws(DomainError<AccountReason>) {
                try await withTaskCancellationShield { () async throws(DomainError<AccountReason>) in try await deletePrivateStoreLocked(disconnected.id, turn: turn) }
            } catch { logger.error("replaced private store delete failed", error: error, metadata: disconnected.account.metadata()) }
        case (nil, nil): connected = register(identity, provider: turn.provider, id: id)
        }
        mark(connected, signIn: nil)
        await save()
        logger.notice("signed in account", metadata: connected.account.metadata())
        return connected
    }

    // --- [ACTIVE_ACCOUNTS]

    private func readActiveAccounts() async {
        await withDiscardingTaskGroup { group in
            for provider in Provider.allCases where provider != .antigravity {
                group.addTask(name: "\(provider.name) active account") { await self.withTurn(provider) { turn in await self.readActiveLocked(turn) } }
            }
        }
    }

    private func register(_ identity: AccountIdentity, provider: Provider, id: UUID = UUID(), at index: Int? = nil) -> AccountModel {
        let model = AccountModel(account: Account(id: id, provider: provider, identity: identity), usage: .unavailable)
        let insertion = index ?? accounts.lastIndex { $0.provider == provider }.map(accounts.index(after:)) ?? accounts.endIndex
        accounts.insert(model, at: insertion)
        saves.continuation.yield()
        logger.notice("registered account", metadata: model.account.metadata())
        return model
    }

    private func select(_ selected: AccountModel?, provider: Provider) {
        let previous = active(provider)
        switch previous === selected {
        case true: break
        case false:
            previous?.isActive = false
            selected?.isActive = true
            logger.notice("active account changed", metadata: selected?.account.metadata() ?? ["provider": "\(provider.name, privacy: .public)"])
        }
    }

    private func readActiveLocked(_ turn: ProviderTurn) async {
        do throws(DomainError<AccountReason>) {
            let previous = active(turn.provider)
            let identity = try await turn.driver.activeIdentity(previous?.account)
            let selected = try identity.map { current throws(DomainError<AccountReason>) in
                let record = matching(current, provider: turn.provider) ?? register(current, provider: turn.provider)
                switch record.identity == current {
                case true: break
                case false:
                    try record.update(current)
                    saves.continuation.yield()
                }
                return record
            }
            select(selected, provider: turn.provider)
            switch (lifecycle, previous === selected) {
            case (.ready, false):
                [previous, selected].compactMap(\.self).filter(\.acceptsOperation).forEach(launchUsage)
            case (.ready, true): refresh([selected].compactMap(\.self))
            case (.starting, _), (.stopping, _): break
            }
        } catch where !error.isCancellation { logger.error("active account read failed", error: error, metadata: ["provider": "\(turn.provider.name, privacy: .public)"]) } catch {}
    }

    // --- [USAGE]

    private func refresh(_ candidates: some Sequence<AccountModel>) {
        let now = Date.now
        switch lifecycle {
        case .ready: candidates.filter { $0.provider != .antigravity && $0.needsUsage(at: now) }.forEach(launchUsage)
        case .starting, .stopping: break
        }
    }

    private func launchUsage(_ model: AccountModel) {
        switch accounts[id: model.id] === model && model.acceptsOperation {
        case true: launch(.refresh, id: model.id, provider: model.provider, model: model) { [self] in await readUsage(model, for: .refresh) }
        case false: break
        }
    }

    private func readUsage(_ model: AccountModel, for operation: AccountOperation) async {
        let provider = model.provider
        let pending = await withTurn(provider) {
            turn -> (token: UUID, account: Account, active: Bool, request: @Sendable () async throws(DomainError<AccountReason>) -> AccountUsage)? in
            guard let token = model.running?.token, !Task.isCancelled, case .polling(let prepare) = turn.driver.usage else { return nil }
            let account = model.account
            let active = model.isActive
            do throws(DomainError<AccountReason>) {
                switch try await prepare(account, active) {
                case .reading(let usage): await applyUsage(.success(usage), to: model, operation: operation, token: token, turn: turn)
                case .request(let read): return (token, account, active, read)
                }
            } catch { await applyUsage(.failure(error), to: model, operation: operation, token: token, turn: turn) }
            return nil
        }
        guard let pending = pending.flatMap(\.self), !Task.isCancelled else { return }
        let result = await Result { () async throws(DomainError<AccountReason>) in try await pending.request() }
        await withTurn(provider) { turn in
            switch (model.isActive, model.identity.isSameAccount(as: pending.account.identity)) {
            case (pending.active, true): await applyUsage(result, to: model, operation: operation, token: pending.token, turn: turn)
            default: break
            }
        }
    }

    private func applyUsage(_ result: Result<AccountUsage, DomainError<AccountReason>>, to model: AccountModel, operation: AccountOperation, token: UUID, turn: ProviderTurn) async {
        guard model.running?.token == token, accounts[id: model.id] === model else { return }
        switch result {
        case .success(let usage):
            model.usage = .current(usage)
            mark(model, signIn: nil)
            clearFailure(for: model)
            logger.log(level: operation.level, "account operation succeeded", metadata: model.account.metadata(["operation": "\(operation.name, privacy: .public)"]))
            saves.continuation.yield()
            refreshWake?.yield()
        case .failure(let error):
            record(error, of: operation, for: model)
            guard !error.isCancellation else { return }
            model.usage = model.usage.usage.map(UsageState.stale) ?? .unavailable
            if model.isActive, error.signIn != nil || error.cause.reason.is(\.activeAccountChanged) { await readActiveLocked(turn) }
        }
    }

    // --- [ANTIGRAVITY]

    private func selectAntigravity(_ id: UUID?) {
        guard id != antigravitySelection else { return }
        antigravitySelection = id
        saves.continuation.yield()
    }

    private func confirmAntigravity(_ identity: AccountIdentity, turn: ProviderTurn) async -> AccountModel {
        let tracked = matching(identity, provider: turn.provider)
        let model = tracked ?? register(identity, provider: turn.provider)
        select(model, provider: turn.provider)
        mark(model, signIn: nil)
        if tracked == nil { await trackAntigravity(identity) }
        return model
    }

    private func trackAntigravity(_ identity: AccountIdentity) async {
        do throws(DomainError<AccountReason>) { try await observations.track(identity) } catch {
            antigravityNotice = error.localizedDescription
            logger.error("Antigravity status line setup failed", error: error)
        }
    }

    private func connectAntigravityLocked(_ login: AntigravityLogin, id: UUID, existing: AccountModel?, turn: ProviderTurn) async throws(DomainError<AccountReason>) -> AccountModel? {
        if let expected = existing?.account.identity, !expected.isSameAccount(as: login.identity) {
            authentication?.phase = .refused(.differentAccount(email: expected.email, signedInAs: login.identity.email))
            return nil
        }
        let tracked = matching(login.identity, provider: turn.provider)
        try await antigravity.save(login, for: tracked?.id ?? id)
        let model = tracked ?? register(login.identity, provider: turn.provider, id: id)
        mark(model, signIn: nil)
        await save()
        try await antigravity.activate(login) { [self] identity in await confirmAntigravity(identity, turn: turn).account.id }
        selectAntigravity(model.id)
        _ = await confirmAntigravity(login.identity, turn: turn)
        await trackAntigravity(login.identity)
        await save()
        return model
    }

    private func preserveAntigravityLocked(_ turn: ProviderTurn) async {
        guard let id = antigravitySelection, let selected = accounts[id: id], selected.account.provider == turn.provider else { return }
        do throws(DomainError<AccountReason>) {
            let identity = try await antigravity.preserveSelection(selected.account)
            if identity.map(selected.identity.isSameAccount(as:)) != true { selectAntigravity(nil) }
            if let identity { _ = await confirmAntigravity(identity, turn: turn) } else { selected.isActive = false }
        } catch {
            guard !error.isCancellation, !error.cause.reason.is(\.activeAccountChanged) else { return }
            logger.error("Antigravity selection could not be restored", error: error, metadata: selected.account.metadata())
        }
    }

    private func refreshAntigravityIfDue() {
        guard lifecycle == .ready, !isManagingAntigravity, !models(.antigravity).isEmpty else { return }
        if let elapsed = lastAntigravityCheck?.duration(to: .now) {
            guard elapsed >= AccountModel.usageReadSpacing.active else { return }
            if elapsed < AccountModel.usageReadSpacing.inactive, let model = active(.antigravity), model.usage.is(\.current), let due = model.usageReadAfter, due > .now { return }
        }
        antigravityRead = Task(name: "Read current Antigravity account") { [self] in
            defer { antigravityRead = nil }
            await withTurn(.antigravity) { turn in await refreshAntigravityLocked(turn) }
        }
    }

    private func refreshAntigravityLocked(_ turn: ProviderTurn) async {
        await preserveAntigravityLocked(turn)
        let previous = active(.antigravity)
        let startedAt = Date.now
        lastAntigravityCheck = .now
        antigravityNotice = nil
        do throws(DomainError<AccountReason>) {
            let reading = try await antigravity.reading()
            guard !Task.isCancelled else { return }
            if antigravitySelection != nil {
                let identity = try await turn.driver.activeIdentity(previous?.account)
                if let identity { _ = await confirmAntigravity(identity, turn: turn) } else { select(nil, provider: turn.provider) }
                if let model = matching(reading.identity, provider: .antigravity) { accept(reading, for: model) }
            } else {
                accept(reading, for: await confirmAntigravity(reading.identity, turn: turn))
            }
        } catch {
            guard !error.isCancellation, !Task.isCancelled else { return }
            antigravityNotice = error.localizedDescription
            let tracked = models(.antigravity)
            let affected = previous ?? (error.signIn != nil && tracked.count == 1 ? tracked.first : nil)
            if error.signIn != nil { previous?.isActive = false }
            guard let affected else {
                logger.error("Antigravity account read failed", error: error)
                return
            }
            if affected.usage.usage.map({ usage in usage.observedAt >= startedAt }) == true { return }
            do throws(DomainError<AccountReason>) {
                if let passive = try observations.reading(for: affected.identity) {
                    accept(passive, for: affected)
                    let age = Duration.seconds(Date.now.timeIntervalSince(passive.usage.observedAt))
                    if passive.usage.observedAt >= startedAt || error.signIn == nil && age < AccountModel.usageReadSpacing.active { return }
                }
            } catch { logger.error("Antigravity snapshot read failed", error: error) }
            affected.usage = affected.usage.usage.map(UsageState.stale) ?? .unavailable
            record(error, of: .refresh, for: affected)
        }
    }

    private func accept(_ reading: AntigravityReading, for model: AccountModel) {
        guard model.usage.usage.map({ usage in usage.observedAt < reading.usage.observedAt }) ?? true else { return }
        let changed = model.identity != reading.identity || model.usage.usage?.windows != reading.usage.windows
        if !model.usage.is(\.current) { antigravityNotice = nil }
        do throws(DomainError<AccountReason>) { try model.update(reading.identity) } catch {
            logger.error("Antigravity reading belongs to another account", error: error, metadata: model.account.metadata())
            return
        }
        model.usage = .current(reading.usage)
        mark(model, signIn: nil)
        clearFailure(for: model)
        if changed { saves.continuation.yield() }
    }

    // --- [OBSERVATION]

    private func observe(file: URL, provider: Provider) async {
        let fields: Logging.Logger.Metadata = ["provider": "\(provider.name, privacy: .public)", "file": "\(file.lastPathComponent, privacy: .public)"]
        do {
            for try await _ in FileEvent.events(of: [file]).map({ batch in
                _ = try batch.get()
                return try file.contents()
            }).removeDuplicates().debounce(for: .milliseconds(300)) {
                await withTurn(provider) { turn in
                    await readActiveLocked(turn)
                    if provider == .openAI { await readCodexPreconditionLocked() }
                }
            }
        } catch { logger.error("active store watch failed", error: error, metadata: fields) }
    }

    private func observeCredentialWrites() async {
        let lock = ClaudeCredentialStore.storageWriteLockfile(in: claude.active.directory)
        do {
            for try await present in FileEvent.presence(of: lock).map({ present in try present.get() }).removeDuplicates() where !present {
                await withTurn(.claude) { turn in await readActiveLocked(turn) }
            }
        } catch { logger.error("Claude storage write lock watch failed", error: error) }
    }

    private func observeAntigravitySelection() async {
        do {
            for await delivery in FileEvent.events(of: try await KeychainItem.userKeychains()) {
                switch delivery {
                case .success: await withTurn(.antigravity) { turn in await preserveAntigravityLocked(turn) }
                case .failure(let error): logger.error("Antigravity Keychain watch failed", error: error)
                }
            }
        } catch { logger.error("Antigravity Keychain watch failed", error: error) }
    }

    private func observeAntigravity() async {
        for await enabled in Observations({ !self.models(.antigravity).isEmpty }) where enabled { break }
        guard !Task.isCancelled else { return }
        do throws(DomainError<AccountReason>) { try observations.directory.createDirectory() } catch {
            logger.error("Antigravity observations directory unavailable", error: error)
            return
        }
        for await delivery in FileEvent.events(of: [observations.directory], latency: .milliseconds(300)) {
            do {
                let files: Set<URL> =
                    switch try delivery.get() {
                    case .fresh, .resumed: try Set(observations.snapshotFiles())
                    case .events(let events, _) where events.contains(where: \.mustScanSubDirs): try Set(observations.snapshotFiles())
                    case .events(let events, _): Set(events.map(\.url))
                    }
                for file in files {
                    do throws(DomainError<AccountReason>) {
                        guard let reading = try observations.reading(at: file) else { continue }
                        await withTurn(.antigravity) { _ in if let tracked = matching(reading.identity, provider: .antigravity) { accept(reading, for: tracked) } }
                    } catch { logger.error("Antigravity snapshot read failed", error: error) }
                }
            } catch { logger.error("Antigravity observations read failed", error: error) }
        }
    }

    // --- [SCHEDULING]

    func setMenuBarExtraVisible(_ visible: Bool) {
        guard lifecycle != .stopping, visible != menuVisible else { return }
        menuVisible = visible
        refreshWake?.yield()
        let previous = menuRead
        previous?.cancel()
        guard visible else { return }
        lastMenuOpen = .now
        guard lifecycle == .ready else { return }
        refreshAntigravityIfDue()
        menuRead = Task(name: "Menu bar extra opened") { [self] in
            await previous?.value
            guard !Task.isCancelled, lifecycle == .ready else { return }
            await readActiveAccounts()
            guard !Task.isCancelled else { return }
            refresh(accounts)
        }
    }

    private func schedule() async {
        while !Task.isCancelled {
            let scheduled = accounts.filter { model in model.provider != .antigravity }
            if scheduled.isEmpty {
                for await ready in Observations({ self.accounts.contains { model in model.provider != .antigravity } }) where ready { break }
                continue
            }
            let base: Duration =
                switch (menuVisible, lastMenuOpen?.duration(to: .now)) {
                case (true, _): AccountModel.usageReadSpacing.active
                case (false, .some(..<Duration.seconds(15 * 60))): .seconds(5 * 60)
                case (false, .some(..<Duration.seconds(60 * 60))): .seconds(15 * 60)
                case (false, _): AccountModel.usageReadSpacing.inactive
                }
            let now = Date.now
            let boundary = scheduled.compactMap(\.usage.usage?.nextReset).filter { $0 > now }.min().map { date in Duration.seconds(date.timeIntervalSince(now) + 1) }
            let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            refreshWake = wake
            let woke = await Task.withTimeout(min(base, boundary ?? base)) { await wakes.contains { _ in true } }
            if woke == nil, !Task.isCancelled { refresh(accounts) }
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
        guard root == nil, lifecycle == .starting else { return }
        root = Task(name: "Accounts") { [self] in
            load()
            guard storageState == .available, !Task.isCancelled else { return }
            await reconcile()
            await readActiveAccounts()
            guard !Task.isCancelled, lifecycle == .starting else { return }
            lifecycle = .ready
            refresh(accounts)
            if menuVisible { refreshAntigravityIfDue() }
            await withDiscardingTaskGroup { group in
                group.addTask(name: "Save") { for await _ in self.saves.stream { await self.save() } }
                group.addTask(name: "Network") { await self.observeNetwork() }
                group.addTask(name: "Wake") { await self.observeWake() }
                group.addTask(name: "Claude active store") { await self.observe(file: self.claude.active.configFile, provider: .claude) }
                group.addTask(name: "Claude credential writes") { await self.observeCredentialWrites() }
                group.addTask(name: "Codex active store") { await self.observe(file: self.codex.activeAuthFile, provider: .openAI) }
                group.addTask(name: "Codex configuration") { await self.observe(file: self.codex.activeHome.appending(path: "config.toml"), provider: .openAI) }
                group.addTask(name: "Antigravity selection") { await self.observeAntigravitySelection() }
                group.addTask(name: "Antigravity observations") { await self.observeAntigravity() }
                group.addTask(name: "Refresh schedule") { await self.schedule() }
            }
        }
    }

    func stop() async {
        guard lifecycle != .stopping else { return }
        lifecycle = .stopping
        logger.notice("stopping account work")
        let tasks = [root, menuRead, authenticationTask?.task, antigravityRead].compactMap(\.self) + accounts.compactMap(\.running?.task)
        for task in tasks { task.cancel() }
        do throws(Errno) {
            try await Task.withTimeout(.seconds(5), expired: .timedOut) { () async throws(Errno) in
                for task in tasks { await task.value }
                await self.codex.shutdown()
            }
        } catch { logger.error("account work stop exceeded deadline", error: error) }
        await save()
        logger.notice("stopped account work")
    }

    private func reconcile() async {
        await withTurn(.claude) { _ in
            let current = locations.accountsDirectory
            let previous = recordedDirectory?.filePath == current.filePath ? nil : recordedDirectory
            if let previous {
                logger.notice(
                    "accounts directory moved", metadata: ["from": "\(previous.path(percentEncoded: false), privacy: .private)", "to": "\(current.path(percentEncoded: false), privacy: .private)"])
            }
            if await claude.reconcileStores(models(.claude).map(\.account), movedFrom: previous) {
                recordedDirectory = current
                saves.continuation.yield()
            }
            do throws(DomainError<AccountReason>) { if let pending = try claude.pendingSwitch() { try await claude.completePendingSwitch(pending) } } catch {
                logger.error("pending Claude switch reconciliation failed", error: error)
            }
        }
        await withTurn(.openAI) { _ in await readCodexPreconditionLocked() }
        do {
            let entries = try locations.accountsDirectory.ifPresent { try FileManager.default.contentsOfDirectory(at: locations.accountsDirectory, includingPropertiesForKeys: []) } ?? []
            let known = accounts.ids
            for id in entries.compactMap({ entry in UUID(uuidString: entry.lastPathComponent) }) where !known.contains(id) {
                guard !Task.isCancelled else { return }
                let deleted = await withTaskGroup(of: Bool.self) { group in
                    for provider in Provider.allCases {
                        group.addTask {
                            await self.withTurn(provider) { turn in
                                do throws(DomainError<AccountReason>) {
                                    try await turn.driver.deletePrivateStore(id)
                                    return true
                                } catch {
                                    self.logger.error("orphan private store delete failed", error: error, metadata: provider.metadata(id))
                                    return false
                                }
                            } ?? false
                        }
                    }
                    var allDeleted = true
                    for await succeeded in group where !succeeded { allDeleted = false }
                    return allDeleted
                }
                if deleted { try locations.accountDirectory(id).remove() }
            }
        } catch { logger.error("orphan account reconciliation failed", error: error) }
    }

    private func observeNetwork() async {
        for await status in NWPathMonitor().map(\.status).removeDuplicates() where status == .satisfied {
            await readActiveAccounts()
            refresh(accounts)
        }
    }

    private func observeWake() async { for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) { await readActiveAccounts() } }

    private func readCodexPreconditionLocked() async {
        guard !models(.openAI).isEmpty else { return }
        do throws(DomainError<AccountReason>) {
            try await codex.preconditions()
            logger.debug("Codex switch preconditions hold")
        } catch { logger.error("Codex switch check failed", error: error) }
    }

    // --- [PERSISTENCE]

    private func load() {
        let file = locations.accountsFile
        do throws(DomainError<AccountReason>) {
            let stored = try file.contents().map { data throws(DomainError<AccountReason>) in
                try DomainError<AccountReason>.catching(subject: file.lastPathComponent, as: { (error: any Error) in .unreadable(error as NSError) }) { try decoder.decode(Records.self, from: data) }
            }
            (accounts, recordedDirectory, antigravitySelection) = (stored?.records ?? [], stored?.directory, stored?.antigravitySelection)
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

    private func save() async {
        guard storageState == .available else { return }
        let file = locations.accountsFile
        await withTaskCancellationShield {
            do {
                try await writes.perform(for: file, cancelled: DomainError<AccountReason>(subject: file.lastPathComponent, reason: .cancelled)) { () async throws(DomainError<AccountReason>) in
                    let records = Records(records: accounts, directory: recordedDirectory, antigravitySelection: antigravitySelection)
                    try await DomainError<AccountReason>.catching(subject: file.lastPathComponent) { try encoder.encode(records) }.write(to: file)
                    logger.debug("saved accounts", metadata: ["count": .stringConvertible(accounts.count)])
                }
            } catch { logger.error("accounts save failed", error: error, metadata: ["file": "\(file.lastPathComponent, privacy: .public)"]) }
        }
    }

    private func deletePrivateStoreLocked(_ id: UUID, turn: ProviderTurn) async throws(DomainError<AccountReason>) {
        try await turn.driver.deletePrivateStore(id)
        try locations.accountDirectory(id).remove()
        logger.info("deleted private store", metadata: turn.provider.metadata(id))
    }

    // --- [FAILURES]

    private func record(_ error: DomainError<AccountReason>, of operation: AccountOperation, for model: AccountModel) {
        guard !error.isCancellation || error.reason.is(\.cleanup) else { return }
        let failure = FailureRecord(operation: operation, cause: error, after: model.failure)
        model.failure = failure
        if failure.repeats == 0 { logger.error("account operation failed", error: error, metadata: model.account.metadata(["operation": "\(operation.name, privacy: .public)"])) }
        if let cause = error.signIn {
            mark(model, signIn: cause)
            model.usage = model.usage.usage.map(UsageState.stale) ?? .unavailable
        }
    }

    private func clearFailure(for model: AccountModel) {
        guard let cleared = model.failure.take() else { return }
        logger.notice("account failure cleared", metadata: model.account.metadata(["repeats": .stringConvertible(cleared.repeats)]))
    }

    private func mark(_ model: AccountModel, signIn cause: SignInCause?) {
        guard model.signIn != cause else { return }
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
