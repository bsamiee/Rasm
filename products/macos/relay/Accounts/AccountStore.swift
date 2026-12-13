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
        let antigravitySelection: UUID?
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
        let driver: ProviderDriver
    }

    // --- [STATE]

    private(set) var accounts: IdentifiedArrayOf<AccountModel> = []
    private(set) var authentication: AuthenticationPresentation?
    private(set) var storageState: StorageState = .loading
    private(set) var antigravityNotice: AccountError?
    private var lifecycle = Lifecycle.starting
    private var authenticationTask: (provider: Provider, task: Task<Void, Never>)?
    private var antigravityRead: Task<Void, Never>?
    @ObservationIgnored private var root: Task<Void, Never>?
    @ObservationIgnored private var menuRead: Task<Void, Never>?
    @ObservationIgnored private var menuVisibility = MenuVisibility.hidden(lastOpened: nil)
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
    private let decoder = JSONDecoder(
        dateDecodingStrategy: .custom { decoder in try decoder.singleValueContainer().decodeIfMatching(String.self).map { value in try Date(value, strategy: .iso8601) } ?? Date(from: decoder) })
    private let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted])

    init(environment: [Subprocess.Environment.Key: String]) {
        locations = FileLocations(environment: environment)
        claude = ClaudeClient(locations: locations, environment: environment)
        codex = CodexClient(locations: locations, environment: environment)
        antigravity = AntigravitySession(locations: locations, environment: environment)
        observations = AntigravityObservation(locations: locations)
    }

    private var isManagingAntigravity: Bool {
        antigravityRead != nil || authenticationTask?.provider == .antigravity || accounts.contains { model in model.provider == .antigravity && [.activate, .remove].contains(model.running?.kind) }
    }

    var canReorderAccounts: Bool { lifecycle == .ready && accounts.count > 1 }

    var canAddAccount: Bool { lifecycle == .ready && authenticationTask == nil && !isManagingAntigravity }

    func canActivate(_ model: AccountModel) -> Bool { lifecycle == .ready && model.canActivate && (model.provider != .antigravity || canAddAccount) }

    func canSignIn(_ model: AccountModel) -> Bool { !model.isBusy && canAddAccount }

    func canRemove(_ model: AccountModel) -> Bool { lifecycle == .ready && !model.isBusy && (model.provider != .antigravity || !isManagingAntigravity) }

    private func models(_ provider: Provider) -> [AccountModel] { accounts.filter { model in model.provider == provider } }
    private var pollingAccounts: [AccountModel] { accounts.filter { model in model.provider != .antigravity } }
    private func active(_ provider: Provider) -> AccountModel? { accounts.first { model in model.provider == provider && model.isActive } }
    private func matching(_ identity: AccountIdentity, provider: Provider) -> AccountModel? { accounts.first { model in model.provider == provider && model.identity.isSameAccount(as: identity) } }

    private func driver(for provider: Provider) -> ProviderDriver {
        switch provider {
        case .claude: claude.driver
        case .openAI: codex.driver
        case .antigravity: antigravity.driver(observations: observations)
        }
    }

    // --- [OPERATIONS]

    @discardableResult private func withTurn<Value>(_ provider: Provider, _ work: @MainActor (ProviderTurn) async -> Value) async -> Value? {
        switch lifecycle {
        case .stopping: return nil
        case .starting, .ready: break
        }
        do throws(CancellationError) {
            return try await turns.perform(for: provider, cancelled: CancellationError()) { () async -> Value? in
                switch lifecycle {
                case .starting, .ready: await work(ProviderTurn(provider: provider, driver: driver(for: provider)))
                case .stopping: nil
                }
            }
        } catch { return nil }
    }

    @discardableResult private func launch(_ operation: AccountOperation, id: UUID, provider: Provider, model: AccountModel?, _ work: @escaping @MainActor (UUID) async -> Void) -> Task<Void, Never> {
        let previous = model?.running?.task
        previous?.cancel()
        let token = UUID()
        let task = Task(name: operation.name.description) { [self] in
            defer {
                switch (model, operation) {
                case (let model?, .activate) where model.running?.token == token && model.isActive && model.provider != .antigravity && !Task.isCancelled:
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
            await previous?.value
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

    private func perform(_ operation: AccountOperation, on id: UUID, admitting canStart: (AccountModel) -> Bool, _ work: @escaping @MainActor (AccountModel, ProviderTurn) async -> Void) {
        switch accounts[id: id] {
        case let model? where canStart(model):
            launch(operation, id: id, provider: model.provider, model: model) { [self] _ in
                await withTurn(model.provider) { turn in
                    await readPollingActiveLocked(turn)
                    switch lifecycle {
                    case .ready where !Task.isCancelled && accounts[id: id] === model: await work(model, turn)
                    default: break
                    }
                }
            }
        default: break
        }
    }

    func activate(_ id: UUID) {
        perform(.activate, on: id, admitting: canActivate) { [self] model, turn in
            switch turn.driver.usage {
            case .polling where model.isActive: return
            case .polling: break
            case .statusLine: antigravityNotice = nil
            }
            do throws(AccountError) {
                let identity = try await turn.driver.activate(model.credential, active(turn.provider)?.credential) { [self] identity in await confirmAntigravity(identity, turn: turn).credential.id }
                try model.update(identity)
                switch turn.provider {
                case .antigravity:
                    selectAntigravity(id)
                    _ = await confirmAntigravity(identity, turn: turn)
                case .claude, .openAI: break
                }
                saves.continuation.yield()
                logger.notice("switched account", metadata: model.account.metadata())
            } catch {
                record(error, of: .activate, for: model)
                switch turn.provider {
                case .antigravity where !error.isCancellation && !error.cause.reason.is(\.activeAccountChanged):
                    antigravityNotice = error
                    return
                default: break
                }
            }
            switch turn.provider {
            case .claude, .openAI: await readPollingActiveLocked(turn, cancellation: .shield)
            case .antigravity where lifecycle == .ready && !Task.isCancelled: await refreshAntigravityLocked(turn)
            case .antigravity: break
            }
        }
    }

    func remove(_ id: UUID) {
        perform(.remove, on: id, admitting: canRemove) { [self] model, turn in
            do throws(AccountError) {
                switch await Result({ () async throws(AccountError) in try await turn.driver.signOut(model.credential, model.isActive) }) {
                case .success: break
                case .failure(let error) where turn.provider != .antigravity && error.signIn != nil: break
                case .failure(let error): throw error
                }
                switch (turn.provider, antigravitySelection) {
                case (.antigravity, .some(id)): selectAntigravity(nil)
                default: break
                }
                try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStoreLocked(model.credential.id, turn: turn) }
                switch turn.driver.usage {
                case .polling where model.isActive: await readPollingActiveLocked(turn, cancellation: .shield)
                default: break
                }
                accounts[id: id] = nil
                switch authentication?.id {
                case id: dismissAuthentication()
                default: break
                }
                saves.continuation.yield()
                logger.notice("removed account", metadata: model.account.metadata())
            } catch {
                switch turn.provider {
                case .antigravity where !error.isCancellation: antigravityNotice = error
                default: break
                }
                record(error, of: .remove, for: model)
                await readPollingActiveLocked(turn, cancellation: .shield)
            }
        }
    }

    // --- [AUTHENTICATION]

    func addAccount(_ provider: Provider) {
        switch lifecycle {
        case .ready where canAddAccount: authenticate(UUID(), provider: provider)
        default: break
        }
    }

    func signIn(_ id: UUID) {
        switch accounts[id: id] {
        case let model? where canSignIn(model): authenticate(id, provider: model.provider)
        default: break
        }
    }

    func cancelAuthentication() {
        switch authentication {
        case let pending? where pending.phase.is(\.pending):
            logger.notice("sign-in cancel requested", metadata: pending.provider.metadata(pending.id))
            authentication?.phase = .cancelling
            authenticationTask?.task.cancel()
        default: break
        }
    }

    func dismissAuthentication() {
        switch authentication?.phase {
        case .refused, .connected: authentication = nil
        default: break
        }
    }

    private func authenticate(_ id: UUID, provider: Provider) {
        let existing = accounts[id: id]
        authentication = AuthenticationPresentation(id: id, provider: provider, phase: .pending)
        let task = launch(.signIn, id: id, provider: provider, model: existing) { [self] token in
            let storeID = provider == .openAI && existing != nil ? UUID() : id
            let isolatedLogin: Result<ProviderDriver.Login, AccountError>?
            switch provider {
            case .antigravity:
                antigravityNotice = nil
                isolatedLogin = await Result { () async throws(AccountError) in .antigravity(try await antigravity.signIn()) }
            case .openAI: isolatedLogin = await Result { () async throws(AccountError) in .identity(try await codex.signIn(id: storeID)) }
            case .claude: isolatedLogin = nil
            }
            defer {
                switch provider {
                case .openAI where !accounts.contains(where: { $0.credential.id == storeID }):
                    do throws(AccountError) { try locations.accountDirectory(storeID).remove() } catch {
                        logger.error("temporary sign-in removal failed", error: error, metadata: provider.metadata(id))
                    }
                default: break
                }
            }
            let connected = await withTurn(provider) { turn -> AccountModel? in
                await readPollingActiveLocked(turn)
                defer { await readPollingActiveLocked(turn, cancellation: .shield) }
                let target = existing.map { model in SignInTarget.account(model.credential, isActive: model.isActive) } ?? .newAccount(id)
                do throws(AccountError) {
                    let login: ProviderDriver.Login =
                        switch isolatedLogin {
                        case let result?: try result.get()
                        case nil: .identity(try await claude.signIn(target))
                        }
                    let connected: AccountModel? =
                        switch login {
                        case _ where Task.isCancelled: throw AccountError(.cancelled)
                        case .identity(let identity): try await connectLocked(identity, id: storeID, existing: existing, turn: turn)
                        case .antigravity(let login): try await connectAntigravityLocked(login, id: id, existing: existing, turn: turn)
                        }
                    switch connected {
                    case let model?:
                        authentication = existing == nil ? AuthenticationPresentation(id: model.id, provider: provider, phase: .connected) : nil
                        switch login {
                        case .antigravity: await refreshAntigravityLocked(turn)
                        case .identity: break
                        }
                        return model
                    case nil: return nil
                    }
                } catch {
                    let release: Result<Void, AccountError> =
                        switch (existing, turn.driver.usage) {
                        case (nil, .polling) where provider == .claude:
                            await withTaskCancellationShield { await Result { () async throws(AccountError) in try await deletePrivateStoreLocked(id, turn: turn) } }
                        default: .success(())
                        }
                    let failure = error.releasing(release)
                    switch release {
                    case .success where error.isCancellation || Task.isCancelled:
                        logger.notice("sign-in canceled", metadata: provider.metadata(id))
                        authentication = nil
                        return nil
                    default: break
                    }
                    switch existing {
                    case let model?: record(failure, of: .signIn, for: model)
                    case nil: logger.error("sign-in failed for new account", error: failure, metadata: provider.metadata(id))
                    }
                    let refusal: AuthenticationRefusal =
                        switch (existing, release) {
                        case (let model?, .success) where failure.signIn == .otherAccount: .differentAccount(expected: model.account.identifyingName)
                        default: .failure(failure)
                        }
                    authentication?.phase = .refused(refusal)
                    switch provider {
                    case .antigravity where error.cause.reason.is(\.activeAccountChanged): await refreshAntigravityLocked(turn)
                    default: break
                    }
                    return nil
                }
            }
            switch (connected.flatMap(\.self), lifecycle, existing) {
            case (let model?, .ready, nil) where provider != .antigravity && !Task.isCancelled: launchUsage(model)
            case (let model?, .ready, .some) where provider != .antigravity && !Task.isCancelled: await readUsage(model, for: .signIn, token: token)
            default: break
            }
        }
        authenticationTask = (provider, task)
    }

    private func connectLocked(_ identity: AccountIdentity, id: UUID, existing: AccountModel?, turn: ProviderTurn) async throws(AccountError) -> AccountModel? {
        let connected: AccountModel
        switch (existing, matching(identity, provider: turn.provider)) {
        case (let target?, _) where !target.identity.isSameAccount(as: identity):
            let actual = Account(id: id, provider: turn.provider, identity: identity)
            authentication?.phase = .refused(.differentAccount(expected: target.account.identifyingName, signedInAs: actual.identifyingName))
            return nil
        case (let target?, _):
            switch turn.provider {
            case .openAI: try await codex.renew(target.credential, isActive: target.isActive, from: id)
            case .claude, .antigravity: break
            }
            try target.update(identity)
            target.usage = target.usage.afterSignIn
            mark(target, signIn: nil)
            try await save().get()
            connected = target
        case (nil, let duplicate?) where duplicate.isConnected || duplicate.isBusy:
            try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStoreLocked(id, turn: turn) }
            authentication?.phase = .refused(.alreadyConnected(account: duplicate.account.identifyingName))
            logger.notice("sign-in refused, another account holds identity", metadata: turn.provider.metadata(id, ["holder": "\(duplicate.id, privacy: .public)"]))
            return nil
        case (nil, let prior):
            connected = AccountModel(
                account: Account(id: prior?.id ?? id, provider: turn.provider, identity: identity), usage: prior?.usage.afterSignIn ?? .unavailable, credentialID: prior.map { _ in id })
            connected.isActive = prior?.isActive ?? false
            try await save(installing: connected).get()
            switch prior {
            case let old?:
                old.running?.task.cancel()
                do throws(AccountError) { try await withTaskCancellationShield { () async throws(AccountError) in try await deletePrivateStoreLocked(old.credential.id, turn: turn) } } catch {
                    logger.error("replaced private store delete failed", error: error, metadata: old.account.metadata())
                }
            case nil: break
            }
        }
        logger.notice("signed in account", metadata: connected.account.metadata())
        return connected
    }

    // --- [ACTIVE_ACCOUNTS]

    private func readPollingActiveLocked(_ turn: ProviderTurn, cancellation: CancellationPolicy = .propagate) async {
        switch (turn.driver.usage, cancellation) {
        case (.polling, .propagate): await readActiveLocked(turn)
        case (.polling, .shield): await withTaskCancellationShield { await readActiveLocked(turn) }
        case (.statusLine, _): break
        }
    }

    private func readActiveAccounts() async {
        await withDiscardingTaskGroup { group in
            Provider.allCases.filter { $0 != .antigravity }.forEach { provider in
                group.addTask(name: "\(provider.name) active account") { await self.withTurn(provider) { turn in await self.readActiveLocked(turn) } }
            }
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
            let identity = try await turn.driver.activeIdentity(previous?.credential)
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
            switch lifecycle {
            case .ready where previous !== selected: [previous, selected].compactMap(\.self).forEach(launchUsage)
            case .ready: refresh([selected].compactMap(\.self))
            case .starting, .stopping: break
            }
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
            launch(.refresh, id: model.id, provider: model.provider, model: model) { [self] token in await readUsage(model, for: .refresh, token: token) }
        default: break
        }
    }

    private func readUsage(_ model: AccountModel, for operation: AccountOperation, token: UUID) async {
        let provider = model.provider
        let pending = await withTurn(provider) { turn -> (account: Account, active: Bool, request: @Sendable () async throws(AccountError) -> (AccountIdentity, AccountUsage))? in
            switch turn.driver.usage {
            case .polling(let prepare) where model.running?.token == token && accounts[id: model.id] === model:
                let account = model.credential
                let active = model.isActive
                do throws(AccountError) {
                    switch try await prepare(account, active) {
                    case .reading(let usage): await applyUsage(.success((account.identity, usage)), to: model, operation: operation, token: token, turn: turn)
                    case .request(let read): return (account, active, read)
                    }
                } catch { await applyUsage(.failure(error), to: model, operation: operation, token: token, turn: turn) }
                return nil
            default: return nil
            }
        }
        switch pending.flatMap(\.self) {
        case let request? where !Task.isCancelled:
            let result = await Result { () async throws(AccountError) in try await request.request() }
            await withTurn(provider) { turn in
                switch model.isActive {
                case request.active where model.identity.isSameAccount(as: request.account.identity): await applyUsage(result, to: model, operation: operation, token: token, turn: turn)
                default: break
                }
            }
        default: break
        }
    }

    private func applyUsage(_ result: Result<(AccountIdentity, AccountUsage), AccountError>, to model: AccountModel, operation: AccountOperation, token: UUID, turn: ProviderTurn) async {
        switch (model.running?.token, result) {
        case (.some(token), .success((let identity, let usage))) where accounts[id: model.id] === model && !Task.isCancelled:
            do throws(AccountError) { try model.update(identity) } catch {
                record(error, of: operation, for: model)
                return
            }
            model.recordUsage(usage)
            mark(model, signIn: nil)
            clearFailure(for: model)
            logger.log(level: operation.level, "account operation succeeded", metadata: model.account.metadata(["operation": "\(operation.name, privacy: .public)"]))
            saves.continuation.yield()
            refreshWake?.yield()
        case (.some(token), .failure(let error)) where accounts[id: model.id] === model:
            record(error, of: operation, for: model)
            switch error.cause.reason {
            case .cancelled: break
            case .signInRequired, .activeAccountChanged:
                model.usage = model.usage.stale
                switch active(turn.provider) {
                case let selected? where selected === model: await readActiveLocked(turn)
                default: break
                }
            default: model.usage = model.usage.stale
            }
        default: break
        }
    }

    // --- [ANTIGRAVITY]

    private func selectAntigravity(_ id: UUID?) {
        switch id {
        case antigravitySelection: break
        default:
            antigravitySelection = id
            saves.continuation.yield()
        }
    }

    private func confirmAntigravity(_ identity: AccountIdentity, turn: ProviderTurn) async -> AccountModel {
        switch matching(identity, provider: turn.provider) {
        case let model?:
            select(model, provider: turn.provider)
            mark(model, signIn: nil)
            return model
        case nil:
            let model = register(identity, provider: turn.provider)
            select(model, provider: turn.provider)
            await trackAntigravity(identity)
            return model
        }
    }

    private func trackAntigravity(_ identity: AccountIdentity) async {
        do throws(AccountError) { try await observations.track(identity) } catch {
            antigravityNotice = error
            logger.error("Antigravity status line setup failed", error: error)
        }
    }

    private func connectAntigravityLocked(_ login: AntigravityLogin, id: UUID, existing: AccountModel?, turn: ProviderTurn) async throws(AccountError) -> AccountModel? {
        switch existing?.account {
        case let expected? where !expected.identity.isSameAccount(as: login.identity):
            authentication?.phase = .refused(.differentAccount(expected: expected.identifyingName, signedInAs: login.identity.email))
            return nil
        default: break
        }
        let tracked = matching(login.identity, provider: turn.provider)
        try await antigravity.save(login, for: tracked?.credential.id ?? id)
        let model = tracked ?? register(login.identity, provider: turn.provider, id: id)
        mark(model, signIn: nil)
        await save()
        try await antigravity.activate(login) { [self] identity in await confirmAntigravity(identity, turn: turn).credential.id }
        selectAntigravity(model.id)
        _ = await confirmAntigravity(login.identity, turn: turn)
        await trackAntigravity(login.identity)
        await save()
        return model
    }

    private func preserveAntigravityLocked(_ turn: ProviderTurn) async {
        switch antigravitySelection.flatMap({ accounts[id: $0] }) {
        case let selected? where selected.provider == turn.provider:
            do throws(AccountError) {
                switch try await antigravity.preserveSelection(selected.credential) {
                case let identity? where selected.identity.isSameAccount(as: identity): _ = await confirmAntigravity(identity, turn: turn)
                case let identity?:
                    selectAntigravity(nil)
                    _ = await confirmAntigravity(identity, turn: turn)
                case nil:
                    selectAntigravity(nil)
                    selected.isActive = false
                }
            } catch {
                switch error.cause.reason {
                case .cancelled, .activeAccountChanged: break
                default: logger.error("Antigravity selection could not be restored", error: error, metadata: selected.account.metadata())
                }
            }
        default: break
        }
    }

    private func refreshAntigravityIfDue() {
        switch lifecycle {
        case .ready where !isManagingAntigravity && accounts.contains(where: { $0.provider == .antigravity }):
            let elapsed = lastAntigravityCheck?.duration(to: .now)
            let current = active(.antigravity).flatMap { model in model.usage.is(\.current) ? model.usageReadAfter : nil }
            switch (elapsed, current) {
            case (let age?, _) where age < AccountModel.usageReadSpacing.active: break
            case (let age?, let due?) where age < AccountModel.usageReadSpacing.inactive && due > .now: break
            default:
                antigravityRead = Task(name: "Read current Antigravity account") { [self] in
                    defer { antigravityRead = nil }
                    await withTurn(.antigravity) { turn in await refreshAntigravityLocked(turn) }
                }
            }
        default: break
        }
    }

    private func refreshAntigravityLocked(_ turn: ProviderTurn) async {
        await preserveAntigravityLocked(turn)
        let previous = active(.antigravity)
        let startedAt = Date.now
        lastAntigravityCheck = .now
        antigravityNotice = nil
        do throws(AccountError) {
            let reading = try await antigravity.reading()
            switch antigravitySelection {
            case _ where Task.isCancelled: return
            case .some:
                switch try await turn.driver.activeIdentity(previous?.credential) {
                case let identity?: _ = await confirmAntigravity(identity, turn: turn)
                case nil: select(nil, provider: turn.provider)
                }
                switch matching(reading.identity, provider: .antigravity) {
                case let model?: accept(reading, for: model)
                case nil: break
                }
            case nil: accept(reading, for: await confirmAntigravity(reading.identity, turn: turn))
            }
        } catch {
            switch error.cause.reason {
            case .cancelled: break
            case _ where Task.isCancelled: break
            default:
                antigravityNotice = error
                let affected: AccountModel?
                switch error.signIn {
                case .some:
                    previous?.isActive = false
                    let tracked = models(.antigravity)
                    affected = previous ?? (tracked.count == 1 ? tracked.first : nil)
                case nil: affected = previous
                }
                switch affected {
                case let model? where model.usage.usage.map({ $0.observedAt >= startedAt }) != true: recoverAntigravityReading(for: model, failedWith: error, startedAt: startedAt)
                case .some: break
                case nil: logger.error("Antigravity account read failed", error: error)
                }
            }
        }
    }

    private func recoverAntigravityReading(for model: AccountModel, failedWith error: AccountError, startedAt: Date) {
        do throws(AccountError) {
            switch try observations.reading(for: model.identity) {
            case let passive?:
                accept(passive, for: model)
                let observedAt = passive.usage.observedAt
                let age = Duration.seconds(Date.now.timeIntervalSince(observedAt))
                switch observedAt {
                case startedAt...: return
                case _ where error.signIn == nil && age < AccountModel.usageReadSpacing.active: return
                default: break
                }
            case nil: break
            }
        } catch { logger.error("Antigravity snapshot read failed", error: error) }
        model.usage = model.usage.stale
        record(error, of: .refresh, for: model)
    }

    private func accept(_ reading: AntigravityReading, for model: AccountModel) {
        let previous = model.usage
        switch previous.usage?.observedAt {
        case let date? where date >= reading.usage.observedAt: return
        default: break
        }
        let identity = model.identity
        switch previous {
        case .current: break
        case .stale, .unavailable: antigravityNotice = nil
        }
        do throws(AccountError) { try model.update(reading.identity) } catch {
            logger.error("Antigravity reading belongs to another account", error: error, metadata: model.account.metadata())
            return
        }
        model.usage = .current(reading.usage)
        mark(model, signIn: nil)
        clearFailure(for: model)
        switch previous.usage {
        case let usage? where identity == reading.identity && usage.windows == reading.usage.windows: break
        default: saves.continuation.yield()
        }
    }

    // --- [OBSERVATION]

    private func observe(file: URL, provider: Provider) async {
        let fields: Logging.Logger.Metadata = ["provider": "\(provider.name, privacy: .public)", "file": "\(file.lastPathComponent, privacy: .public)"]
        do {
            try await FileEvent.events(of: [file]).map { batch in
                _ = try batch.get()
                return try file.contents()
            }.removeDuplicates().debounce(for: .milliseconds(300)).forEach { _ in
                await withTurn(provider) { turn in
                    await readActiveLocked(turn)
                    switch provider {
                    case .openAI: await readCodexPreconditionLocked()
                    case .claude, .antigravity: break
                    }
                }
            }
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

    private func observeAntigravitySelection() async {
        do throws(AccountError) {
            await FileEvent.events(of: try await KeychainItem.userKeychains()).forEach { delivery in
                switch delivery {
                case .success: await withTurn(.antigravity) { turn in await preserveAntigravityLocked(turn) }
                case .failure(let error): logger.error("Antigravity Keychain watch failed", error: error)
                }
            }
        } catch { logger.error("Antigravity Keychain watch failed", error: error) }
    }

    private func observeAntigravity() async {
        let directories = Observations { self.accounts.contains { $0.provider == .antigravity } ? [self.observations.directory] : [] }
        await directories.removeDuplicates().flatMapLatest { [logger] active in
            active.async.compactMap { directory -> FileEvent.Watcher? in
                do throws(AccountError) {
                    try directory.createDirectory()
                    return FileEvent.events(of: [directory], latency: .milliseconds(300))
                } catch {
                    logger.error("Antigravity observations directory unavailable", error: error)
                    return nil
                }
            }.joined()
        }.forEach { delivery in
            do throws(AccountError) {
                let files: Set<URL> =
                    switch try AccountError.catching(as: AccountError.Reason.file, delivery.get) {
                    case .fresh, .resumed: try Set(observations.snapshotFiles())
                    case .events(let events, _) where events.contains(where: \.mustScanSubDirs): try Set(observations.snapshotFiles())
                    case .events(let events, _): Set(events.map(\.url))
                    }
                await files.async.forEach { file in
                    do throws(AccountError) {
                        switch try observations.reading(at: file) {
                        case let reading?:
                            await withTurn(.antigravity) { _ in
                                switch matching(reading.identity, provider: .antigravity) {
                                case let model?: accept(reading, for: model)
                                case nil: break
                                }
                            }
                        case nil: break
                        }
                    } catch { logger.error("Antigravity snapshot read failed", error: error) }
                }
            } catch { logger.error("Antigravity observations read failed", error: error) }
        }
    }

    // --- [SCHEDULING]

    func setMenuBarExtraVisible(_ visible: Bool) {
        switch lifecycle {
        case .starting where visible != menuVisibility.isVisible, .ready where visible != menuVisibility.isVisible: break
        default: return
        }
        switch authentication?.phase {
        case .connected where !visible: dismissAuthentication()
        default: break
        }
        menuVisibility = visible ? .visible(since: .now) : .hidden(lastOpened: menuVisibility.lastOpened)
        refreshWake?.yield()
        let previous = menuRead
        previous?.cancel()
        switch (menuVisibility, lifecycle) {
        case (.visible, .ready):
            refreshAntigravityIfDue()
            menuRead = Task(name: "Menu bar extra opened") { [self] in
                await previous?.value
                switch lifecycle {
                case .ready where !Task.isCancelled:
                    await readActiveAccounts()
                    refresh(pollingAccounts)
                default: break
                }
            }
        default: break
        }
    }

    private func schedule() async {
        await AsyncStream(unfolding: { await self.nextRefresh() }).filter { $0 == .due }.forEach { _ in
            await readActiveAccounts()
            refresh(pollingAccounts)
        }
    }

    private func nextRefresh() async -> RefreshTick? {
        let scheduled = pollingAccounts
        switch scheduled.first {
        case nil: return await Observations({ !self.pollingAccounts.isEmpty }).contains(true) ? .rescheduled : nil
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
        refresh(pollingAccounts)
        switch menuVisibility {
        case .visible: refreshAntigravityIfDue()
        case .hidden: break
        }
        await withDiscardingTaskGroup { group in
            group.addTask(name: "Save") { await self.saves.stream.forEach { _ in await self.save() } }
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

    func stop() async {
        switch lifecycle {
        case .starting, .ready: lifecycle = .stopping
        case .stopping: return
        }
        logger.notice("stopping account work")
        let tasks = [root, menuRead, authenticationTask?.task, antigravityRead].compactMap(\.self) + accounts.compactMap(\.running?.task)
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
            let reconciled = await claude.reconcileStores(models(.claude).map(\.credential), movedFrom: previous)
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
        await withTurn(.openAI) { _ in await readCodexPreconditionLocked() }
        do throws(AccountError) {
            let directory = locations.accountsDirectory
            let entries =
                try AccountError.catching(as: AccountError.Reason.file) { () throws(FileError) in
                    try FileError.ifPresent(directory) { try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: []) }
                } ?? []
            let orphans = Set(entries.compactMap { UUID(uuidString: $0.lastPathComponent) }).subtracting(accounts.map(\.credential.id))
            try await orphans.async.forEach { id async throws(AccountError) in
                let deleted = await Provider.allCases.concurrentMap { provider in
                    await self.withTurn(provider) { turn in
                        do throws(AccountError) {
                            try await turn.driver.deletePrivateStore(id)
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
            refresh(pollingAccounts)
        }
    }

    private func observeWake() async { await NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).forEach { _ in await readActiveAccounts() } }

    private func readCodexPreconditionLocked() async {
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

    @discardableResult private func save(installing account: AccountModel? = nil) async -> Result<Void, AccountError> {
        let file = locations.accountsFile
        switch storageState {
        case .loading, .unavailable: return .failure(AccountError(.cancelled))
        case .available:
            return await withTaskCancellationShield {
                do throws(AccountError) {
                    try await writes.perform(for: file, cancelled: AccountError(.cancelled)) { () async throws(AccountError) in
                        let snapshot = account.map(inserting) ?? accounts
                        let records = Records(records: snapshot, directory: recordedDirectory, antigravitySelection: antigravitySelection)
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

    private func deletePrivateStoreLocked(_ id: UUID, turn: ProviderTurn) async throws(AccountError) {
        try await turn.driver.deletePrivateStore(id)
        try locations.accountDirectory(id).remove()
        logger.info("deleted private store", metadata: turn.provider.metadata(id))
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
