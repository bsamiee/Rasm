import AppKit
import Applications
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import Encoding
import Errors
import Files
import Foundation
import Logging
import Network
import Observation
import Subprocess
import SwiftUI
import System
import Telemetry
import Tracing
import os

// --- [TYPES] ---------------------------------------------------------------------------

private nonisolated enum CredentialStore: Hashable, Sendable {
    case active(Provider)
    case privateAccount(UUID)
}

enum StorageState: Sendable {
    case loading
    case available
    case unavailable
}

// --- [SERVICES] ------------------------------------------------------------------------

@Observable
final class AccountStore {
    private struct Records: Codable {
        let records: [AccountModel]
        let directory: URL?
        let antigravitySelection: UUID?
    }

    // --- [STATE]

    private(set) var accounts: [AccountModel] = []
    private(set) var authentication: AuthenticationPresentation?
    private(set) var storageState: StorageState = .loading
    private(set) var antigravityNotice: String?
    private var antigravityRead: Task<Void, Never>?
    private var isStopping: Bool = false
    private var reservedStores: Set<CredentialStore> = []
    @ObservationIgnored private var lastAntigravityCheck: ContinuousClock.Instant?
    @ObservationIgnored private var antigravitySelection: UUID?
    @ObservationIgnored private var isMenuBarExtraVisible: Bool = false
    @ObservationIgnored private var lastMenuBarExtraOpen: ContinuousClock.Instant?
    @ObservationIgnored private var failures: [UUID: (operation: AccountOperation, cause: String, repeats: Int)] = [:]
    @ObservationIgnored private var root: Task<Void, Never>?
    @ObservationIgnored private var authenticationTask: Task<Void, Never>?
    @ObservationIgnored private var refreshWake: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var written: Task<Void, Never>?
    @ObservationIgnored private var recordedDirectory: URL?

    private let locations: FileLocations
    private let claude: ClaudeClient
    private let codex: CodexClient
    private let antigravity: AntigravitySession
    private let observations: AntigravityObservation
    private let logger = Logging.Logger(label: String(reflecting: AccountStore.self))
    private let signposter = OSSignposter(subsystem: AppIdentity.current.identifier, category: String(reflecting: AccountStore.self))
    private let saves: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let coding: (decoder: JSONDecoder, encoder: JSONEncoder) = {
        let (decoder, encoder) = (JSONDecoder(), JSONEncoder())
        decoder.dateDecodingStrategy = .custom { decoder in
            let field = try decoder.singleValueContainer()
            if let legacy = try field.decodeIfMatching(String.self) { return try Date(legacy, strategy: .iso8601) }
            return try Date(from: decoder)
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (decoder, encoder)
    }()

    init(environment: [Subprocess.Environment.Key: String]) {
        locations = FileLocations(environment: environment)
        claude = ClaudeClient(locations: locations, environment: environment)
        codex = CodexClient(locations: locations, environment: environment)
        antigravity = AntigravitySession(locations: locations, environment: environment)
        observations = AntigravityObservation(locations: locations)
    }

    var signingIn: Provider? { authentication.flatMap { pending in pending.phase.is(\.refused) ? nil : pending.provider } }
    var isManagingAntigravity: Bool {
        antigravityRead != nil || signingIn == .antigravity
            || accounts.contains { model in
                model.account.provider == .antigravity && [.activate, .remove].contains(model.running?.kind)
            }
    }
    var canAddAccount: Bool { storageState == .available && !isStopping && signingIn == nil && !isManagingAntigravity }

    func canActivate(_ model: AccountModel) -> Bool {
        model.canActivate && (model.account.provider != .antigravity || canAddAccount)
    }

    func canSignIn(_ model: AccountModel) -> Bool {
        !model.isBusy && canAddAccount
    }

    func canRemove(_ model: AccountModel) -> Bool {
        !model.isBusy && (model.account.provider != .antigravity || !isManagingAntigravity)
    }

    private func model(_ id: UUID) -> AccountModel? {
        accounts.first { model in model.account.id == id }
    }

    private func client(for provider: Provider) -> (any ProviderClient)? {
        switch provider {
            case .claude: claude
            case .openAI: codex
            case .antigravity: nil
        }
    }

    // --- [CREDENTIAL_OWNERSHIP]

    @discardableResult
    private func withStores<Value>(
        _ requested: @autoclosure () -> Set<CredentialStore>,
        owning: Set<CredentialStore> = [],
        _ work: (Set<CredentialStore>) async -> Value,
    ) async -> Value? {
        for await _ in Observations({ self.reservedStores }) {
            let needed = requested().subtracting(owning)
            guard needed.isDisjoint(with: reservedStores) else { continue }
            guard !Task.isCancelled else { return nil }
            reservedStores.formUnion(needed)
            defer { reservedStores.subtract(needed) }
            return await work(owning.union(needed))
        }
        return nil
    }

    private func stores(of model: AccountModel) -> Set<CredentialStore> {
        let account = model.account
        let shared = model.isActive || account.id == antigravitySelection
        return Set([.privateAccount(account.id)] + (shared ? [.active(account.provider)] : []))
    }

    private func perform(_ operation: AccountOperation, on model: AccountModel, _ work: @escaping @MainActor () async -> Void) {
        guard !isStopping else { return }
        model.run(operation) { [self] in
            let account = model.account
            let interval = signposter.beginInterval(operation.name, id: signposter.makeSignpostID(), "\(account.id, privacy: .public)")
            logger.log(level: operation.level, "account operation started", metadata: account.metadata(["operation": "\(operation.name, privacy: .public)"]))
            await withSpan(operation.name.description) { span in
                span.attributes["account.id"] = account.id.uuidString
                await work()
            }
            signposter.endInterval(operation.name, interval)
        }
    }

    private func run(_ model: AccountModel, _ operation: AccountOperation, _ work: @escaping (Set<CredentialStore>) async -> Void) {
        perform(operation, on: model) { [self] in _ = await withStores(stores(of: model), work) }
    }

    // --- [LIFECYCLE]

    func start() {
        guard root == nil else { return }
        root = Task(name: "Accounts") { [self] in
            await withDiscardingTaskGroup { group in
                load()
                guard storageState == .available, !isStopping else { return }
                await settle()
                await reconcile()
                await readActiveAccounts()
                group.addTask(name: "Save") { for await _ in self.saves.stream { await self.save() } }
                group.addTask(name: "Network") { await observeNetwork() }
                group.addTask(name: "Wake") { await observeWake() }
                group.addTask(name: "Claude active store") { await observe(file: self.claude.active.configFile, provider: .claude) }
                group.addTask(name: "Claude credential writes") { await observeCredentialWrites() }
                group.addTask(name: "Codex active store") { await observe(file: self.codex.activeAuthFile, provider: .openAI) }
                group.addTask(name: "Codex configuration") { await observe(file: self.codex.activeHome.appending(path: "config.toml"), provider: .openAI) }
                group.addTask(name: "Antigravity selection") { await self.observeAntigravitySelection() }
                group.addTask(name: "Antigravity observations") { await self.observeAntigravity() }
                group.addTask(name: "Refresh schedule") { await schedule() }
            }
        }
        func readCodexPrecondition() async {
            guard accounts.contains(where: { model in model.account.provider == .openAI }) else { return }
            await withStores([.active(.openAI)]) { _ in
                do throws(AccountError) {
                    try await codex.preconditions()
                    logger.debug("Codex switch preconditions hold")
                } catch {
                    logger.error("Codex switch check failed", error: error)
                }
            }
        }
        func reconcile() async {
            await withStores([.active(.claude)]) { active in
                do throws(AccountError) {
                    guard let pending = try claude.pendingSwitch() else { return }
                    logger.notice("completing pending Claude switch", metadata: ["copies": "\(pending.copies, privacy: .public)"])
                    await withStores(Set(pending.copies.map(CredentialStore.privateAccount)), owning: active) { _ in
                        do throws(AccountError) {
                            try await claude.completePendingSwitch(pending)
                            logger.notice("completed Claude switch", metadata: Provider.claude.metadata(pending.incoming))
                        } catch {
                            logger.error("Claude switch failed", error: error, metadata: Provider.claude.metadata(pending.incoming))
                        }
                    }
                } catch {
                    logger.error("pending Claude switch read failed", error: error)
                }
            }
            guard !accounts.isEmpty else { return }
            await readCodexPrecondition()
            let known = Set(accounts.map(\.account.id) + [authentication?.id].compactMap(\.self))
            let entries: [URL]
            do {
                entries = try locations.accountsDirectory.ifPresent { try FileManager.default.contentsOfDirectory(at: locations.accountsDirectory, includingPropertiesForKeys: []) } ?? []
            } catch {
                logger.error("accounts directory listing failed", error: error)
                return
            }
            let orphans = entries.compactMap { entry in UUID(uuidString: entry.lastPathComponent) }.filter { id in !known.contains(id) }
            guard !orphans.isEmpty else { return }
            logger.notice("deleting orphan account directories", metadata: ["accounts": "\(orphans, privacy: .public)"])
            await withDiscardingTaskGroup { group in
                for id in orphans {
                    for provider in Provider.allCases {
                        guard let client = client(for: provider) else { continue }
                        group.addTask(name: "\(provider.name) orphan deletion") { [logger] in
                            do throws(AccountError) {
                                try await client.deletePrivateStore(id: id)
                            } catch {
                                logger.error("orphan private store delete failed", error: error, metadata: provider.metadata(id))
                            }
                        }
                    }
                }
            }
            for id in orphans { removeAccountDirectory(id) }
        }
        func settle() async {
            let stores: [Account] = accounts.map(\.account).filter { (account: Account) -> Bool in account.provider == .claude }
            let current = locations.accountsDirectory
            let unchanged = recordedDirectory.map { recorded in recorded.path(percentEncoded: false) == current.path(percentEncoded: false) } ?? false
            let previous = unchanged ? nil : recordedDirectory
            if let previous {
                logger.notice(
                    "accounts directory moved",
                    metadata: ["from": "\(previous.path(percentEncoded: false), privacy: .private)", "to": "\(current.path(percentEncoded: false), privacy: .private)"],
                )
            }
            await withStores(Set(stores.map { account in .privateAccount(account.id) } + [.active(.claude)])) { _ in
                guard await claude.settle(stores, movedFrom: previous), !unchanged else { return }
                recordedDirectory = current
                saves.continuation.yield()
            }
        }
        func observe(file: URL, provider: Provider) async {
            let fields: Logging.Logger.Metadata = ["provider": "\(provider.name, privacy: .public)", "file": "\(file.lastPathComponent, privacy: .public)"]
            do {
                for try await _ in FileEvent.events(of: [file]).map({ batch in
                    _ = try batch.get()
                    return try file.ifPresent { try Data(contentsOf: file) }
                }).removeDuplicates().dropFirst().debounce(for: .milliseconds(300)) {
                    logger.debug("active store changed", metadata: fields)
                    let before = Dictionary(uniqueKeysWithValues: accounts.map { model in (model.account.id, model.isActive) })
                    await readActiveAccount(provider)
                    if provider == .openAI { await readCodexPrecondition() }
                    refresh(accounts.filter { model in before[model.account.id] != model.isActive })
                }
            } catch {
                logger.error("active store watch failed", error: error, metadata: fields)
            }
        }
        func observeNetwork() async {
            for await status in NWPathMonitor().map(\.status).removeDuplicates() where status == .satisfied && !isStopping {
                logger.debug("network path satisfied")
                await readActiveAccounts()
                refresh(accounts)
            }
        }
        func observeWake() async {
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                logger.debug("woke from sleep")
                await readActiveAccounts()
            }
        }
        func observeCredentialWrites() async {
            do {
                let lock = ClaudeCredentialStore.storageWriteLockfile(in: claude.active.directory)
                for try await present in FileEvent.presence(of: lock).map({ present in try present.get() }).removeDuplicates().dropFirst() where !present {
                    logger.debug("Claude storage write lock released")
                    await readActiveAccount(.claude)
                }
            } catch {
                logger.error("Claude storage write lock watch failed", error: error)
            }
        }
        func schedule() async {
            while !Task.isCancelled {
                let scheduled = accounts.filter { model in client(for: model.account.provider) != nil }
                if scheduled.isEmpty {
                    for await ready in Observations({ self.accounts.contains { model in self.client(for: model.account.provider) != nil } }) where ready { break }
                    continue
                }
                let now = Date()
                let base: Duration =
                    switch (isMenuBarExtraVisible, lastMenuBarExtraOpen?.duration(to: .now)) {
                        case (true, _): AccountModel.usageReadSpacing.active
                        case (false, .some(..<Duration.seconds(15 * 60))): .seconds(5 * 60)
                        case (false, .some(..<Duration.seconds(60 * 60))): .seconds(15 * 60)
                        case (false, _): AccountModel.usageReadSpacing.inactive
                    }
                let boundary = scheduled.compactMap(\.usage.usage?.nextReset).filter { date in date > now }.min().map { date in Duration.seconds(date.timeIntervalSince(now) + 1) }
                let delay = min(base, boundary ?? base)
                logger.debug("scheduled next refresh", metadata: ["delay": "\(delay, privacy: .public)"])
                let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                refreshWake = wake
                let slept = await Result {
                    try await Task.race {
                        try await Task.sleep(for: delay)
                        return true
                    } against: {
                        await wakes.first { _ in true }.map { false } ?? false
                    }
                }
                guard !Task.isCancelled else { return }
                if case .success(true) = slept { refresh(accounts) }
            }
        }
    }

    func stop() async {
        logger.notice("stopping account work")
        isStopping = true
        root?.cancel()
        authenticationTask?.cancel()
        antigravityRead?.cancel()
        for model in accounts { model.running?.task.cancel() }
        do throws(Errno) {
            try await Task.withTimeout(.seconds(5), expired: .timedOut) { @MainActor [self] () async throws(Errno) in
                await root?.value
                await authenticationTask?.value
                await antigravityRead?.value
                for model in accounts { await model.running?.task.value }
                await codex.shutdown()
            }
            logger.notice("stopped account work")
        } catch {
            logger.error("account work stop failed", error: error)
        }
        await save()
    }

    // --- [INTERFACE]

    func setMenuBarExtraVisible(_ visible: Bool) {
        guard visible != isMenuBarExtraVisible else { return }
        isMenuBarExtraVisible = visible
        refreshWake?.yield()
        guard visible else { return }
        lastMenuBarExtraOpen = .now
        logger.debug("menu bar extra opened")
        refreshAntigravityIfDue()
        Task(name: "Menu bar extra opened") { [self] in
            await readActiveAccounts()
            refresh(accounts)
        }
    }

    func moveAccounts(from offsets: IndexSet, to destination: Int) {
        accounts.move(fromOffsets: offsets, toOffset: destination)
        saves.continuation.yield()
    }

    func moveAccount(_ model: AccountModel, toward edge: VerticalEdge) {
        guard let index = accounts.firstIndex(where: { stored in stored === model }) else { return }
        switch edge {
            case .top where index > accounts.startIndex: moveAccounts(from: [index], to: index - 1)
            case .bottom where index < accounts.endIndex - 1: moveAccounts(from: [index], to: index + 2)
            case .top, .bottom: return
        }
    }

    // --- [ACTIVE_ACCOUNT]

    private func readActiveAccounts() async {
        guard storageState == .available, !isStopping else { return }
        await withDiscardingTaskGroup { group in
            for provider in Provider.allCases where client(for: provider) != nil {
                group.addTask(name: "\(provider.name) active account") { await self.readActiveAccount(provider) }
            }
        }
    }

    private func readActiveAccount(_ provider: Provider, owning: Set<CredentialStore> = []) async {
        guard let client = client(for: provider) else { return }
        await withStores([.active(provider)], owning: owning) { active in
            let activeAccount = accounts.first { model in model.account.provider == provider && model.isActive }?.account
            await withStores(Set([activeAccount.map { account in CredentialStore.privateAccount(account.id) }].compactMap(\.self)), owning: active) { stores in
                do throws(AccountError) {
                    let identity = try await client.activeIdentity(active: activeAccount)
                    let matching = accounts.filter { model in
                        model.account.provider == provider && (model.isActive || identity.map(model.account.identity.isSameAccount(as:)) == true)
                    }
                    await withStores(Set(matching.map { model in .privateAccount(model.account.id) }), owning: stores) { _ in
                        if let identity { register(identity) } else { apply(active: nil) }
                    }
                } catch {
                    guard !error.isCancellation else { return }
                    logger.error("active account read failed", error: error, metadata: ["provider": "\(provider.name, privacy: .public)"])
                }
            }
        }
        func register(_ identity: AccountIdentity) {
            if let existing = accounts.first(where: { model in model.account.provider == provider && model.account.identity.isSameAccount(as: identity) }) {
                apply(active: existing.account.id)
                return
            }
            let model = AccountModel(account: Account(id: UUID(), provider: provider, identity: identity), usage: .unavailable)
            accounts.append(model)
            logger.notice("registered account from active store", metadata: model.account.metadata())
            apply(active: model.account.id)
            saves.continuation.yield()
            refresh([model])
        }
        func apply(active id: UUID?) {
            let previous = accounts.first { model in model.account.provider == provider && model.isActive }
            switch accounts.first(where: { model in model.account.provider == provider && model.account.id == id }) {
                case .some(let active) where active !== previous: logger.notice("active account moved", metadata: active.account.metadata())
                case .none where previous != nil: logger.notice("active account cleared, store holds no connected account", metadata: ["provider": "\(provider.name, privacy: .public)"])
                case .some, .none: logger.debug("active account unchanged", metadata: ["provider": "\(provider.name, privacy: .public)"])
            }
            for model in accounts where model.account.provider == provider {
                model.isActive = model.account.id == id
                if model.isActive, !model.isConnected { refresh([model]) }
            }
        }
    }

    // --- [SWITCHES]

    func activate(_ id: UUID) {
        guard let model = model(id), canActivate(model) else { return }
        let account = model.account
        guard let client = client(for: account.provider) else {
            activateAntigravity(model)
            return
        }
        perform(.activate, on: model) { [self] in
            _ = await withStores([.active(account.provider)]) { active in
                await readActiveAccount(account.provider, owning: active)
                guard !model.isActive else {
                    logger.notice("account already active in store", metadata: account.metadata())
                    return
                }
                let outgoing = accounts.first { other in other.account.provider == account.provider && other.isActive && other.account.id != id }
                await withStores(Set([id, outgoing?.account.id].compactMap(\.self).map(CredentialStore.privateAccount)), owning: active) { stores in
                    do throws(AccountError) {
                        model.account.identity = try await client.activate(account, outgoing: outgoing?.account)
                        saves.continuation.yield()
                        logger.notice("switched account", metadata: model.account.metadata(["outgoing": "\([outgoing?.account.id].compactMap(\.self), privacy: .public)"]))
                    } catch {
                        record(error, of: .activate, for: model)
                    }
                    await withTaskCancellationShield { await readActiveAccount(account.provider, owning: stores) }
                }
            }
        }
    }

    // --- [SIGN_IN]

    func addAccount(_ provider: Provider) {
        guard canAddAccount else { return }
        authenticate(UUID(), provider: provider)
    }

    func signIn(_ id: UUID) {
        guard let model = model(id), canSignIn(model) else { return }
        authenticate(id, provider: model.account.provider)
    }

    func cancelAuthentication() {
        guard let pending = authentication else { return }
        switch pending.phase {
            case .pending:
                logger.notice("sign-in cancel requested", metadata: pending.provider.metadata(pending.id))
                authentication?.phase = .cancelling
                authenticationTask?.cancel()
            case .refused, .cancelling: return
        }
    }

    func dismissAuthentication() {
        guard (authentication?.phase).is(\.refused) else { return }
        authentication = nil
    }

    func remove(_ id: UUID) {
        guard let model = model(id) else { return }
        let account = model.account
        guard account.provider != .antigravity || !isManagingAntigravity else { return }
        run(model, .remove) { [self] stores in
            do throws(AccountError) {
                if let client = client(for: account.provider) {
                    do throws(AccountError) {
                        try await client.signOut(account, isActive: model.isActive)
                    } catch {
                        guard error.signIn != nil else { throw error }
                    }
                    try await client.deletePrivateStore(id: id)
                } else {
                    try await observations.forget(account.identity)
                    if antigravitySelection == id { selectAntigravity(nil) }
                }
                accounts.removeAll { other in other.account.id == id }
                removeAccountDirectory(id)
                saves.continuation.yield()
                failures[account.id] = nil
                logger.notice("removed account", metadata: account.metadata())
            } catch {
                if account.provider == .antigravity { antigravityNotice = error.localizedDescription }
                record(error, of: .remove, for: model)
            }
            if stores.contains(.active(account.provider)) { await withTaskCancellationShield { await readActiveAccount(account.provider, owning: stores) } }
        }
    }

    private func authenticate(_ id: UUID, provider: Provider) {
        let existing = model(id)
        let fields = provider.metadata(id)
        authentication = AuthenticationPresentation(id: id, provider: provider, phase: .pending)
        let task = Task(name: "Sign in \(provider.name)") { [self] in
            let interval = signposter.beginInterval(AccountOperation.signIn.name, id: signposter.makeSignpostID(), "\(id, privacy: .public)")
            defer { signposter.endInterval(AccountOperation.signIn.name, interval) }
            logger.notice("sign-in started", metadata: provider.metadata(id, ["new": .stringConvertible(existing == nil)]))
            guard let client = client(for: provider) else {
                await signInAntigravity(id, expected: existing?.account.identity)
                return
            }
            await withStores(existing.map(stores(of:)) ?? [.privateAccount(id)]) { stores in
                let target: SignInTarget = existing.map { model in .account(model.account, isActive: model.isActive) } ?? .newAccount(id)
                switch await Result(catching: { () async throws(AccountError) in try await client.signIn(target) }) {
                    case .success(let identity) where !Task.isCancelled: await connect(identity, owning: stores)
                    case .failure(let error) where !error.isCancellation && !Task.isCancelled:
                        if let existing {
                            record(error, of: .signIn, for: existing)
                        } else {
                            logger.error("sign-in failed for new account", error: error, metadata: fields)
                        }
                        authentication?.phase = .refused(existing.flatMap { model in error.signIn == .otherAccount ? .differentAccount(email: model.account.identity.email) : nil } ?? .failure(error))
                    case .success, .failure:
                        logger.notice("sign-in canceled", metadata: fields)
                        if existing == nil { await withTaskCancellationShield { await deletePrivateStore(id, provider: provider, owning: stores) } }
                        authentication = nil
                }
                if stores.contains(.active(provider)) { await withTaskCancellationShield { await readActiveAccount(provider, owning: stores) } }
            }
            if Task.isCancelled, authentication?.id == id { authentication = nil }
            await readActiveAccount(provider)
        }
        authenticationTask = task
        existing?.run(.signIn) { await task.value }
        func connect(_ identity: AccountIdentity, owning stores: Set<CredentialStore>) async {
            let matchingAccount: () -> AccountModel? = { [self] in
                accounts.first { model in model.account.id != id && model.account.provider == provider && model.account.identity.isSameAccount(as: identity) }
            }
            await withStores(matchingAccount().map(stores(of:)) ?? [], owning: stores) { stores in
                let duplicate = matchingAccount()
                if let duplicate, duplicate.isConnected || duplicate.isBusy {
                    logger.notice(
                        "sign-in refused, another account holds identity",
                        metadata: provider.metadata(id, ["holder": "\(duplicate.account.id, privacy: .public)", "email": "\(identity.email, privacy: .private)"]),
                    )
                    if existing == nil { await deletePrivateStore(id, provider: provider, owning: stores) }
                    authentication?.phase = .refused(.alreadyConnected(email: identity.email))
                    return
                }
                let replaced = existing == nil ? duplicate : nil
                let model = existing ?? AccountModel(account: Account(id: id, provider: provider, identity: identity), usage: replaced?.usage ?? .unavailable)
                if let replaced, let index = accounts.firstIndex(where: { stored in stored === replaced }) {
                    accounts[index] = model
                    logger.notice("account replaced signed-out account with same identity", metadata: provider.metadata(id, ["replaced": "\(replaced.account.id, privacy: .public)"]))
                    await deletePrivateStore(replaced.account.id, provider: provider, owning: stores)
                } else if existing == nil {
                    accounts.append(model)
                }
                model.account.identity = identity
                mark(model, signIn: nil)
                logger.notice("signed in account", metadata: model.account.metadata())
                await save()
                if stores.contains(.active(provider)) { await readActiveAccount(provider, owning: stores) }
                authentication = nil
                switch existing {
                    case .some: await readUsage(model, for: .signIn, owning: stores)
                    case .none: run(model, .refresh) { [self] stores in await readUsage(model, for: .refresh, owning: stores) }
                }
            }
        }
    }

    private func deletePrivateStore(_ id: UUID, provider: Provider, owning: Set<CredentialStore>) async {
        guard let client = client(for: provider) else { return }
        await withStores([.privateAccount(id)], owning: owning) { _ in
            do throws(AccountError) {
                try await client.deletePrivateStore(id: id)
                logger.info("deleted private store", metadata: provider.metadata(id))
            } catch {
                logger.error("private store delete failed", error: error, metadata: provider.metadata(id))
            }
            removeAccountDirectory(id)
        }
    }

    // --- [ANTIGRAVITY]

    private var activeAntigravity: AccountModel? {
        accounts.first { model in model.account.provider == .antigravity && model.isActive }
    }

    private func refreshAntigravityIfDue() {
        guard accounts.contains(where: { model in model.account.provider == .antigravity }) else { return }
        if let lastAntigravityCheck {
            let elapsed = lastAntigravityCheck.duration(to: .now)
            guard elapsed >= AccountModel.usageReadSpacing.active else { return }
            if elapsed < AccountModel.usageReadSpacing.inactive, let active = activeAntigravity, active.usage.is(\.current), let due = active.usageReadAfter, due > .now { return }
        }
        readAntigravityAccount()
    }

    private func readAntigravityAccount() {
        guard storageState == .available, !isStopping, !isManagingAntigravity else { return }
        antigravityRead = Task(name: "Read current Antigravity account") { [self] in
            defer { antigravityRead = nil }
            await refreshActiveAntigravity()
        }
    }

    private func refreshActiveAntigravity() async {
        await preserveAntigravitySelection()
        let verifiesSelection = antigravitySelection != nil
        let previous = activeAntigravity
        let startedAt = Date.now
        lastAntigravityCheck = .now
        antigravityNotice = nil
        do throws(AccountError) {
            let reading = try await antigravity.reading()
            guard !Task.isCancelled else { return }
            if verifiesSelection {
                let active = try await antigravity.activeIdentity()
                guard !Task.isCancelled else { return }
                if let active { _ = await confirmAntigravity(active) }
                if let model = antigravityAccount(reading.identity) { accept(reading, for: model) }
            } else {
                let model = await confirmAntigravity(reading.identity)
                accept(reading, for: model)
            }
        } catch {
            guard !error.isCancellation, !Task.isCancelled else { return }
            antigravityNotice = error.localizedDescription
            let tracked = accounts.filter { model in model.account.provider == .antigravity }
            let affected = previous ?? (error.signIn != nil && tracked.count == 1 ? tracked.first : nil)
            if error.signIn != nil { previous?.isActive = false }
            guard let affected else {
                logger.error("Antigravity account read failed", error: error)
                return
            }
            if let existing = affected.usage.usage, existing.observedAt >= startedAt { return }
            switch Result(catching: { () throws(AccountError) in try observations.reading(for: affected.account.identity) }) {
                case .success(let passive?):
                    accept(passive, for: affected)
                    let age = Date.now.timeIntervalSince(passive.usage.observedAt)
                    if passive.usage.observedAt >= startedAt || error.signIn == nil && Duration.seconds(age) < AccountModel.usageReadSpacing.active { return }
                case .success(nil):
                    break
                case .failure(let readError):
                    logger.error("Antigravity snapshot read failed", error: readError)
            }
            affected.usage = affected.usage.usage.map(UsageState.stale) ?? .unavailable
            record(error, of: .refresh, for: affected)
        }
    }

    private func activateAntigravity(_ model: AccountModel) {
        perform(.activate, on: model) { [self] in
            antigravityNotice = nil
            let shouldRefresh =
                await withStores([.active(.antigravity)]) { _ -> Bool in
                    switch await Result(catching: { () async throws(AccountError) in
                        try await antigravity.activate(model.account, outgoing: outgoingAntigravity)
                    }) {
                        case .success:
                            selectAntigravity(model.account.id)
                            _ = await confirmAntigravity(model.account.identity)
                            return true
                        case .failure(let error) where error.isCancellation:
                            return false
                        case .failure(let error):
                            record(error, of: .activate, for: model)
                            let changed = error.reason.is(\.activeAccountChanged)
                            if !changed { antigravityNotice = error.localizedDescription }
                            return changed
                    }
                } ?? false
            if shouldRefresh { await refreshActiveAntigravity() }
        }
    }

    private func signInAntigravity(_ id: UUID, expected: AccountIdentity?) async {
        antigravityNotice = nil
        do throws(AccountError) {
            let login = try await antigravity.signIn()
            guard !Task.isCancelled else { throw AccountError(.antigravity, .cancelled) }
            if let expected, !expected.isSameAccount(as: login.identity) {
                authentication?.phase = .refused(.differentAccount(email: expected.email, signedInAs: login.identity.email))
                return
            }
            await withStores([.active(.antigravity)]) { _ in
                do throws(AccountError) {
                    let tracked = antigravityAccount(login.identity)
                    let account = tracked?.account ?? Account(id: id, provider: .antigravity, identity: login.identity)
                    try await antigravity.save(login, for: account.id)
                    mark(tracked ?? registerAntigravity(account), signIn: nil)
                    try await antigravity.activate(login, outgoing: outgoingAntigravity)
                    selectAntigravity(account.id)
                    _ = await confirmAntigravity(login.identity)
                    await trackAntigravity(login.identity)
                    authentication = nil
                    readAntigravityAccount()
                } catch { failAntigravitySignIn(error) }
            }
            if Task.isCancelled, authentication?.id == id { authentication = nil }
        } catch {
            failAntigravitySignIn(error)
        }
    }

    private func failAntigravitySignIn(_ error: AccountError) {
        guard !error.isCancellation, !Task.isCancelled else {
            authentication = nil
            return
        }
        authentication?.phase = .refused(.failure(error))
        logger.error("Antigravity sign-in failed", error: error)
        if error.reason.is(\.activeAccountChanged) { readAntigravityAccount() }
    }

    private func selectAntigravity(_ id: UUID?) {
        guard antigravitySelection != id else { return }
        antigravitySelection = id
        saves.continuation.yield()
    }

    private func preserveAntigravitySelection() async {
        guard antigravitySelection != nil else { return }
        await withStores([.active(.antigravity)]) { _ in
            guard !isStopping, let id = antigravitySelection, let selected = model(id), selected.account.provider == .antigravity else { return }
            do throws(AccountError) {
                let active = try await antigravity.preserveSelection(selected.account)
                if active.map(selected.account.identity.isSameAccount(as:)) != true { selectAntigravity(nil) }
                if let active {
                    if !selected.isActive || !selected.isConnected || antigravitySelection == nil { _ = await confirmAntigravity(active) }
                } else {
                    selected.isActive = false
                }
            } catch {
                guard !error.isCancellation, !error.reason.is(\.activeAccountChanged) else { return }
                logger.error("Antigravity selection could not be restored", error: error, metadata: selected.account.metadata())
            }
        }
    }

    private func observeAntigravitySelection() async {
        do {
            let keychains = try await KeychainItem.userKeychains()
            for await delivery in FileEvent.events(of: keychains) {
                switch delivery {
                    case .success: await preserveAntigravitySelection()
                    case .failure(let error): logger.error("Antigravity Keychain watch failed", error: error)
                }
            }
        } catch {
            logger.error("Antigravity Keychain watch failed", error: error)
        }
    }

    private func outgoingAntigravity(_ identity: AccountIdentity) async -> UUID { await confirmAntigravity(identity).account.id }

    private func confirmAntigravity(_ identity: AccountIdentity) async -> AccountModel {
        let tracked = antigravityAccount(identity)
        let model = tracked ?? registerAntigravity(Account(id: UUID(), provider: .antigravity, identity: identity))
        for other in accounts where other.account.provider == .antigravity { other.isActive = other === model }
        mark(model, signIn: nil)
        if tracked == nil { await trackAntigravity(identity) }
        return model
    }

    private func trackAntigravity(_ identity: AccountIdentity) async {
        do throws(AccountError) { try await observations.track(identity) } catch {
            antigravityNotice = error.localizedDescription
            logger.error("Antigravity status line setup failed", error: error)
        }
    }

    private func registerAntigravity(_ account: Account) -> AccountModel {
        let model = AccountModel(account: account, usage: .unavailable)
        accounts.append(model)
        logger.notice("registered Antigravity account", metadata: account.metadata())
        saves.continuation.yield()
        return model
    }

    private func antigravityAccount(_ identity: AccountIdentity) -> AccountModel? {
        accounts.first { model in model.account.provider == .antigravity && model.account.identity.isSameAccount(as: identity) }
    }

    private func accept(_ reading: AntigravityReading, for model: AccountModel) {
        guard model.usage.usage.map({ previous in previous.observedAt < reading.usage.observedAt }) ?? true else { return }
        let changed = model.account.identity != reading.identity || model.usage.usage?.windows != reading.usage.windows
        if !model.usage.is(\.current) { antigravityNotice = nil }
        model.account.identity = reading.identity
        model.usage = .current(reading.usage)
        mark(model, signIn: nil)
        failures[model.account.id] = nil
        if changed { saves.continuation.yield() }
    }

    private func observeAntigravity() async {
        for await enabled in Observations({ self.accounts.contains { model in model.account.provider == .antigravity } }) where enabled { break }
        guard !Task.isCancelled else { return }
        do throws(AccountError) { try observations.directory.createDirectory() } catch {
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
                    do throws(AccountError) {
                        if let reading = try observations.reading(at: file), let tracked = antigravityAccount(reading.identity) {
                            accept(reading, for: tracked)
                        }
                    } catch { logger.error("Antigravity snapshot read failed", error: error) }
                }
            } catch { logger.error("Antigravity observations read failed", error: error) }
        }
    }

    // --- [USAGE]

    private func refresh(_ candidates: [AccountModel]) {
        guard storageState == .available, !isStopping else { return }
        let now = Date()
        for model in candidates where client(for: model.account.provider) != nil && !model.isBusy && (!model.isConnected || model.usageReadAfter.map { date in date <= now } ?? true) {
            run(model, .refresh) { [self] stores in await readUsage(model, for: .refresh, owning: stores) }
        }
    }

    private func readUsage(_ model: AccountModel, for operation: AccountOperation, owning: Set<CredentialStore>) async {
        guard let client = client(for: model.account.provider) else { return }
        do throws(AccountError) {
            model.usage = .current(try await client.usage(for: model.account, isActive: model.isActive))
            mark(model, signIn: nil)
            if let cleared = failures.removeValue(forKey: model.account.id) {
                logger.notice("account failure cleared", metadata: model.account.metadata(["repeats": .stringConvertible(cleared.repeats)]))
            }
            logger.log(level: operation.level, "account operation succeeded", metadata: model.account.metadata(["operation": "\(operation.name, privacy: .public)"]))
            saves.continuation.yield()
            refreshWake?.yield()
        } catch {
            guard !error.isCancellation else { return }
            model.usage = model.usage.usage.map(UsageState.stale) ?? .unavailable
            record(error, of: operation, for: model)
            guard error.signIn != nil || error.cause.reason.is(\.activeAccountChanged), owning.contains(.active(model.account.provider)) else { return }
            await readActiveAccount(model.account.provider, owning: owning)
        }
    }

    // --- [FAILURES]

    private func record(_ error: AccountError, of operation: AccountOperation, for model: AccountModel) {
        guard !error.isCancellation else { return }
        let cause = String(describing: error)
        let last = failures[model.account.id]
        let repeats = last.map { last in last.operation == operation && last.cause == cause ? last.repeats + 1 : 0 } ?? 0
        failures[model.account.id] = (operation, cause, repeats)
        if repeats == 0 {
            logger.error(
                "account operation failed",
                error: error,
                metadata: model.account.metadata(["operation": "\(operation.name, privacy: .public)"]),
            )
        }
        guard let cause = error.signIn, mark(model, signIn: cause) else { return }
        model.usage = model.usage.usage.map(UsageState.stale) ?? .unavailable
    }

    @discardableResult
    private func mark(_ model: AccountModel, signIn cause: SignInCause?) -> Bool {
        guard model.signIn != cause else { return false }
        let states: [String: Logging.Logger.MetadataValue?] = [
            "from": model.signIn.map { (previous: SignInCause) -> Logging.Logger.MetadataValue in "\(previous, privacy: .public)" },
            "to": cause.map { (cause: SignInCause) -> Logging.Logger.MetadataValue in "\(cause, privacy: .public)" },
            "loginEnds": model.usage.usage?.signInExpiresAt.map { (end: Date) -> Logging.Logger.MetadataValue in "\(end.formatted(.iso8601), privacy: .public)" },
        ]
        logger.notice(cause == nil ? "account connected" : "account marked for sign-in", metadata: model.account.metadata(states.compactMapValues(\.self)))
        model.signIn = cause
        saves.continuation.yield()
        return true
    }

    // --- [PERSISTENCE]

    private func load() {
        let file = locations.accountsFile
        do throws(AccountError) {
            let stored = try file.contents().map { data throws(AccountError) in try coding.decoder.decode(Records.self, from: data, subject: file.lastPathComponent) }
            (accounts, recordedDirectory) = (stored?.records ?? [], stored?.directory)
            antigravitySelection = stored?.antigravitySelection
            storageState = .available
            let fields: Logging.Logger.Metadata = [
                "file": "\(file.lastPathComponent, privacy: .public)", "count": .stringConvertible(accounts.count),
                "directory": "\(locations.stateDirectory.path(percentEncoded: false), privacy: .private)",
            ]
            logger.notice("loaded accounts", metadata: fields)
        } catch {
            storageState = .unavailable
            logger.error("accounts load failed", error: error, metadata: ["file": "\(file.lastPathComponent, privacy: .public)"])
        }
    }

    private func save() async {
        guard storageState == .available else { return }
        let file = locations.accountsFile
        let previous = written
        let write = Task { [self] in
            await previous?.value
            let fields: Logging.Logger.Metadata = ["file": "\(file.lastPathComponent, privacy: .public)", "count": .stringConvertible(accounts.count)]
            do throws(AccountError) {
                let records = Records(records: accounts, directory: recordedDirectory, antigravitySelection: antigravitySelection)
                try await coding.encoder.encode(records, subject: file.lastPathComponent).write(to: file)
                logger.debug("saved accounts", metadata: fields)
            } catch {
                logger.error("accounts save failed", error: error, metadata: fields)
            }
        }
        written = write
        await write.value
    }

    private func removeAccountDirectory(_ id: UUID) {
        do throws(AccountError) {
            try locations.accountDirectory(id).remove()
        } catch {
            logger.error("account directory remove failed", error: error, metadata: ["account": "\(id, privacy: .public)"])
        }
    }
}
