internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Configuration
internal import DequeModule
internal import Encoding
internal import Files
internal import Foundation
internal import Host
internal import Hosting
internal import Interface
internal import Logging
internal import Network
internal import Observation
internal import Processes
internal import RelayWidget
internal import ServiceLifecycle
internal import ServiceManagement
internal import Subprocess
internal import SwiftUI
internal import UserNotifications

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor @Observable final class MenuBar: Service {
    static let loginItemKey: ConfigKey = "login.open"
    static let selectionKey = "provider"

    let store: AccountStore
    private(set) var loginStatus = SMAppService.Status.notRegistered
    private let loginChanges = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private let limitAlert: Double
    private let notifications: NotificationDelivery?
    private var latestOpening: (id: UUID, date: Date)?
    @ObservationIgnored private var openings: [AccountNotice.Scope: Deque<Date>] = [:]
    private let widgets: UsageFile?
    private let shows: AsyncStream<Void>
    private let logger = Logger(label: String(reflecting: MenuBar.self))

    init(store: AccountStore, limitAlert: Double? = nil, notifications: NotificationDelivery? = nil, widgets: UsageFile? = nil, shows: AsyncStream<Void> = .init { $0.finish() }) {
        (self.store, self.limitAlert, self.notifications, self.widgets, self.shows) = (store, limitAlert ?? 0.95, notifications, widgets, shows)
    }

    var status: (needsAttention: Bool, reading: LocalizedStringResource?) {
        switch store.phase {
        case .unavailable: (true, "Relay could not start")
        case _ where store.signIn?.phase.is(\.refused) == true || store.accounts.contains(where: { !$0.isConnected(at: store.signInsCheckedAt) }): (true, "Sign-in required")
        default: highestUse.map { account, fraction in (fraction >= limitAlert, LocalizedStringResource("\(account.provider.name) \(fraction.formattedUse(in: .current)) used")) } ?? (false, nil)
        }
    }

    private var isRunning: Bool { !store.phase.is(\.stopping) && !Task.isCancelled && !Task.isShuttingDownGracefully }

    private var highestUse: (account: AccountModel, fraction: Double)? {
        let now = store.signInsCheckedAt
        let readings = store.accounts.lazy.filter(\.isActive).compactMap { model in model.currentUsage(at: now)?.usedFraction(at: now).map { (account: model, fraction: $0) } }
        return readings.max { first, second in first.fraction < second.fraction }
    }

    // --- [LIFECYCLE]

    func run() async {
        let panel = SurfacePanel(profile: .menuBar, transitionConfiguration: .instant) { MenuBarExtraContent(menuBar: self).theme { $0.apply(.compact) } }
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier, opening: .panel(panel), contextMenu: NSHostingMenu(rootView: RelayMenuItems(menuBar: self)),
            describing: { [self] in
                let reading = status.reading
                return StatusItemDescription(name: "Relay", value: reading, help: reading)
            }, label: { [self] in StatusItemGlyph(hasStatusDot: status.needsAttention) { Image(.mark).resizable().scaledToFit() } })
        panel.onPresented = menuOpened
        panel.onDismiss = { [store, loginChanges] _ in
            store.menuClosed()
            loginChanges.continuation.yield()
        }
        NSApplication.shared.unhideWithoutActivation()
        session.install()
        defer { session.tearDownSession() }
        let present = { @MainActor (provider: Provider?) in
            UserDefaults.standard.setValuesForKeys([Self.selectionKey: provider?.rawValue].compactMapValues(\.self))
            session.isPresented = true
        }
        let tracking = Observations { session.isMenuTracking }.map { @Sendable _ in () }
        let statuses = LaunchdService.mainApp.statuses(refreshingOn: merge(tracking, loginChanges.stream))
        let usage = Observations { [store] in store.phase.is(\.ready) && !store.isRefreshing ? UsageEntry.changes(of: store.accounts) : nil }
        let names = Observations { [store] in store.accounts.map(\.account.identifyingName) }.removeDuplicates()
        await withDiscardingTaskGroup { group in
            let clockChanges = NotificationCenter.default.signals(of: Date.self, for: .systemClockDidChange)
            group.addTask(name: "Clock changes") { await clockChanges.forEach { _ in await self.store.reschedule() } }
            group.addTask(name: "Show usage") { [shows] in await shows.filter { _ in await self.isRunning }.forEach { _ in await present(nil) } }
            group.addTask(name: "Login status") { @MainActor in await statuses.forEach { status in self.loginStatus = status } }
            group.addTask(name: "Widgets") { [widgets, logger] in await widgets?.publish(usage, logger: logger) }
            group.addTask(name: "Shortcut parameters") { await names.forEach { _ in RelayShortcuts.updateAppShortcutParameters() } }
            group.addTask(name: "Notices") { await self.deliverNotices() }
            group.addTask(name: "Notification responses") { [notifications] in await self.answer(notifications?.responses ?? .init { $0.finish() }, present: present) }
            group.addTask(name: "Accounts") { @MainActor in await self.store.run(clients: Self.clients, conditions: RefreshSchedule.Conditions.changes()) }
            try? await gracefulShutdown()
            (panel.onPresented, panel.onDismiss) = (nil, nil)
            group.cancelAll()
        }
    }

    private static func clients() async throws(AccountError) -> [any ProviderClient] {
        let environment = try await AccountError.catching { try await Subprocess.Environment.loginShell(within: .seconds(5)) }
        let locations = FileLocations(state: AppIdentity.current.state, environment: environment)
        return [
            ClaudeClient(locations: locations, environment: environment), CodexClient(locations: locations, environment: environment),
            AntigravityClient(locations: locations, environment: environment), ColabClient(locations: locations, environment: environment)
        ]
    }

    // --- [NOTIFICATIONS]

    func menuOpened() {
        let date = store.menuOpened()
        switch notifications {
        case .some:
            AccountNotice.Scope.allCases.forEach { openings[$0, default: []].append(date) }
            latestOpening = (UUID(), date)
        case nil: break
        }
        loginChanges.continuation.yield()
    }

    func deliverNotices() async {
        switch notifications {
        case let center?:
            async let resets: Void = observeNotices(.reset, through: center) { [store] in store.resetNotices }
            async let signIn: Void = observeNotices(.signIn, through: center) { [store] in store.signInNotices }
            _ = await (resets, signIn)
        case nil: break
        }
    }

    private func observeNotices(_ scope: AccountNotice.Scope, through center: NotificationDelivery, _ read: @escaping @MainActor @Sendable () -> [AccountNotice]?) async {
        var delivered: [AccountNotice]?
        func acknowledge() async throws(HostingError) {
            try await openings[scope]?.async.forEach { date async throws(HostingError) in
                switch scope {
                case .reset: try await center.removeDelivered(in: scope.rawValue, through: date)
                case .signIn:
                    delivered = nil
                    try await center.schedule([], in: scope.rawValue)
                    delivered = []
                }
                _ = openings[scope]?.popFirst()
            }
        }
        let changes = Observations { [self] in (latestOpening?.id, read(), store.signInsCheckedAt) }
        await changes.cancelOnGracefulShutdown().forEach { _ in
            do throws(HostingError) {
                try await acknowledge()
                let now = store.now()
                switch read()?.filter({ notice in notice.deliversAt.map { $0 > now } ?? true }) {
                case let notices? where isRunning && openings[scope]?.isEmpty != false && delivered != notices:
                    let keep: (@Sendable (String, Date) -> Bool)? =
                        switch scope {
                        case .reset: { [openedAt = latestOpening?.date] _, date in openedAt.map { date > $0 } ?? true }
                        case .signIn: nil
                        }
                    delivered = nil
                    delivered = try await center.schedule(notices.map(\.request), in: scope.rawValue, keepingDelivered: keep) ? notices : nil
                case .some, nil: break
                }
            } catch { logger.log(level: error.errors.allSatisfy { $0.is(\.cancelled) } ? .debug : .error, "notices not delivered", error: error) }
        }
        await withTaskCancellationShield { do throws(HostingError) { try await acknowledge() } catch { logger.error("notice acknowledgement failed", error: error) } }
    }

    func answer(_ responses: AsyncStream<NotificationDelivery.Response>, present: @MainActor (Provider?) -> Void) async {
        await responses.cancelOnGracefulShutdown().filter { response in await self.opensMenu(after: response) }.forEach { response in
            present(response.information["provider"].flatMap(Provider.init(rawValue:)))
        }
    }

    private func opensMenu(after response: NotificationDelivery.Response) async -> Bool {
        switch (response.action, response.information["account"].flatMap(UUID.init(uuidString:))) {
        case (.chosen(AccountNotice.switchAction), let id?) where response.category == AccountNotice.switchAction:
            do throws(AccountError) {
                try await store.switchAccount(to: id)
                return false
            } catch { return !error.isCancellation && isRunning }
        case (.opened, _): return isRunning
        case (.chosen, _), (.answered, _), (.dismissed, _): return false
        }
    }

    // --- [LOGIN_ITEM]

    func openAtLogin(_ isWanted: Bool) async {
        defer { loginChanges.continuation.yield() }
        do throws(HostingError) {
            let change: @MainActor () async throws(HostingError) -> Void = isWanted ? requestLogin : LaunchdService.mainApp.unregister
            try await change()
            try AppIdentity.current.store(isWanted, forKey: Self.loginItemKey)
        } catch { logger.error("login item change refused", error: error) }
    }

    private func requestLogin() async throws(HostingError) {
        switch try await LaunchdService.mainApp.register() {
        case .awaitingApproval, .requestedApproval: LaunchdService.openSettings()
        case .unchanged, .registered: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UsageFile {
    @concurrent fileprivate nonisolated func publish(_ usage: some AsyncSequence<[UsageEntry]?, Never> & Sendable, logger: Logger) async {
        var published: [UsageEntry]?
        await usage.forEach { update in
            switch update {
            case let entries? where entries != published:
                do {
                    try publish(entries)
                    published = entries
                } catch { logger.error("widget usage not written", error: error) }
            case .some, nil: break
            }
        }
    }
}

extension UsageEntry {
    static func changes(of accounts: some Sequence<AccountModel>) -> [Self] {
        let shown = accounts.filter(\.isActive)
        let read: Date = shown.compactMap(\.usage?.observedAt).max() ?? .distantPast
        let resets = shown.lazy.flatMap { model in model.currentUsage(at: read)?.reportedWindows.compactMap(\.resetsAt) ?? [] }
        let changes = Set(resets).union(shown.lazy.compactMap(\.knownSignInExpiry)).filter { $0 > read }.sorted()
        return ([read] + changes).map { date in Self(date: date, accounts: shown.map { model in Account(model, at: date) }) }
    }
}

extension UsageEntry.Account {
    fileprivate init(_ model: AccountModel, at date: Date) {
        self.init(
            id: model.id, service: model.provider.name, plan: model.account.identity.plan, needsSignIn: !model.isConnected(at: date),
            balance: model.currentUsage(at: date)?.balance?.formattedRemaining(in: .current),
            meters: model.meters(at: date).map { window, fresh in
                UsageEntry.Meter(id: window.kind.identifier, name: window.name, fraction: window.fraction, resetsAt: fresh ? window.resetsAt : nil, isCurrent: fresh && !window.hasReset(at: date))
            })
    }
}

extension RefreshSchedule.Conditions {
    static func changes(under power: PowerMonitor = .shared) -> some AsyncSequence<Self, Never> & Sendable {
        let workspace = NSWorkspace.shared
        let displays = merge(
            workspace.notificationCenter.messages(of: workspace, for: .screensDidSleep).map { _ in false }, workspace.notificationCenter.messages(of: workspace, for: .screensDidWake).map { _ in true }
        )
        let strain = Observations { power.isLowPowerModeEnabled || [.serious, .critical].contains(power.thermalState) }
        return combineLatest(chain([()].async.map { _ in CGDisplayIsAsleep(CGMainDisplayID()) == 0 }, displays), NWPathMonitor(), strain).map { isAwake, path, isStrained in
            Self(displayIsAwake: isAwake, networkIsReachable: path.status != .unsatisfied, savesEnergy: path.isConstrained || path.isExpensive || isStrained)
        }.removeDuplicates()
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public func runRelay() -> Never {
    let settings = AppIdentity.current.settings
    let ready = Deferred<AccountStore, Never>()
    let (shows, show) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    unsafe AppDependencyManager.shared.add(dependency: { @Sendable () async throws(any Error) -> AccountStore in try await ready.value() })
    unsafe AppDependencyManager.shared.add(dependency: UsagePresenter { show.yield() })
    let notifications = NotificationDelivery(.init(presenting: [.banner, .list], asking: [.alert, .badge, .provisional], bufferingPolicy: .unbounded), categories: [AccountNotice.category])
    var app = AppLifecycle(scopes: [MenuBar.self], observability: .process(logging: .init(file: .init(age: .seconds(45 * 86_400))))) {
        let store = AccountStore(state: AppIdentity.current.state)
        ready.resolve(store)
        return [MenuBar(store: store, limitAlert: settings.double(forKey: "usage.alert"), notifications: notifications, widgets: .shared, shows: shows)]
    }
    app.loginItems = { _ in settings.bool(forKey: MenuBar.loginItemKey, default: true) ? [.mainApp] : [] }
    app.reopen = { _, _ in
        show.yield()
        return false
    }
    app.main()
}
