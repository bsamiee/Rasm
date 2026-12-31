internal import AppIntents
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Configuration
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
    private let limitAlert: Double
    private let notifications: NotificationDelivery?
    private let widgets: UsageFile?
    private let shows: AsyncStream<Void>
    private let logger = Logger(label: String(reflecting: MenuBar.self))

    init(store: AccountStore, limitAlert: Double? = nil, notifications: NotificationDelivery? = nil, widgets: UsageFile? = nil, shows: AsyncStream<Void> = .init { $0.finish() }) {
        (self.store, self.limitAlert, self.notifications, self.widgets, self.shows) = (store, limitAlert ?? 0.95, notifications, widgets, shows)
    }

    private var highestUse: (account: AccountModel, fraction: Double)? {
        let now = store.signInsCheckedAt
        let readings = store.accounts.lazy.filter(\.isActive).compactMap { model in model.currentUsage(at: now)?.usedFraction(at: now).map { (account: model, fraction: $0) } }
        return readings.max { first, second in first.fraction < second.fraction }
    }

    var status: (needsAttention: Bool, reading: LocalizedStringResource?) {
        let needsSignIn = store.accounts.contains { model in !model.isConnected(at: store.signInsCheckedAt) }
        return switch (store.phase, highestUse) {
        case (.unavailable, _): (true, "Relay could not start")
        case _ where needsSignIn || store.signIn?.phase.is(\.refused) == true: (true, "Sign-in required")
        case (_, let (account, fraction)?): (fraction >= limitAlert, "\(account.provider.name) \(fraction.formattedUse(in: .current)) used")
        case (_, nil): (false, nil)
        }
    }

    // --- [LIFECYCLE]

    func run() async {
        let panel = SurfacePanel(profile: .menuBar, transitionConfiguration: .instant) { MenuBarExtraContent(menuBar: self) }
        let session = StatusItemSession(
            autosaveName: AppIdentity.current.identifier, opening: .panel(panel), contextMenu: NSHostingMenu(rootView: RelayMenuItems(menuBar: self)),
            describing: { [self] in StatusItemDescription(name: "Relay", value: status.reading, help: status.reading) },
            label: { [self] in StatusItemGlyph(hasStatusDot: status.needsAttention) { Image(.mark).resizable().scaledToFit() } })
        panel.onPresented = store.menuOpened
        panel.onDismiss = { [store] _ in store.menuClosed() }
        NSApplication.shared.unhideWithoutActivation()
        session.install()
        defer { session.tearDownSession() }
        let present = { @MainActor (provider: Provider?) in
            UserDefaults.standard.setValuesForKeys([Self.selectionKey: provider?.rawValue].compactMapValues(\.self))
            session.isPresented = true
        }
        let revealed = Observations { (panel.isPresented, session.isMenuTracking) }.map { @Sendable _ in () }
        let statuses = LaunchdService.mainApp.statuses(refreshingOn: revealed)
        let usage = Observations { [store] in store.phase.is(\.ready) && !store.isRefreshing ? UsageEntry.changes(of: store.accounts) : nil }
        let names = Observations { [store] in store.accounts.map(\.account.identifyingName) }.removeDuplicates()
        await withDiscardingTaskGroup { group in
            let clockChanges = NotificationCenter.default.signals(of: Date.self, for: .systemClockDidChange)
            group.addTask(name: "Clock changes") { await clockChanges.cancelOnGracefulShutdown().forEach { _ in await self.store.reschedule() } }
            group.addTask(name: "Show usage") { [shows] in await shows.cancelOnGracefulShutdown().filter { _ in await self.isRunning }.forEach { _ in await present(nil) } }
            group.addTask(name: "Login status") { @MainActor in await statuses.cancelOnGracefulShutdown().forEach { status in self.loginStatus = status } }
            group.addTask(name: "Widgets") { await usage.compactMap { @Sendable entries in entries }.removeDuplicates().cancelOnGracefulShutdown().forEach { entries in await self.publish(entries) } }
            group.addTask(name: "Shortcut parameters") { await names.cancelOnGracefulShutdown().forEach { _ in RelayShortcuts.updateAppShortcutParameters() } }
            group.addTask(name: "Notices") { await self.deliverNotices() }
            group.addTask(name: "Notification responses") { [notifications] in await self.answer(notifications?.responses ?? .init { $0.finish() }, present: present) }
            let accounts = Task(name: "Accounts") { await store.run(clients: Self.clients, conditions: RefreshSchedule.Conditions.changes()) }
            try? await gracefulShutdown()
            (panel.onPresented, panel.onDismiss) = (nil, nil)
            group.cancelAll()
            accounts.cancel()
            await accounts.value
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

    func deliverNotices() async {
        var delivered: AccountNotice.Demand?
        await Observations { [store] in (store.notices, store.signInsCheckedAt) }.cancelOnGracefulShutdown().forEach { demand, _ in
            let isCurrent = demand == delivered ? true : await deliver(demand)
            delivered = isCurrent ? demand : nil
        }
        _ = await withTaskCancellationShield { await deliver(.init(notices: nil, openedAt: store.notices.openedAt)) }
    }

    private func deliver(_ demand: AccountNotice.Demand) async -> Bool {
        let (scope, openedAt) = ("accounts", demand.openedAt)
        do throws(HostingError) {
            switch demand.notices {
            case let notices?: return try await notifications?.schedule(notices.map(\.request), in: scope) { _, date in date > openedAt } ?? true
            case nil:
                try await notifications?.removeDelivered(in: scope, through: openedAt)
                return true
            }
        } catch {
            logger.log(level: error.errors.allSatisfy { $0.is(\.cancelled) } ? .debug : .error, "notices not delivered", error: error)
            return false
        }
    }

    private var isRunning: Bool { !store.phase.is(\.stopping) && !Task.isCancelled && !Task.isShuttingDownGracefully }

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

    // --- [WIDGETS]

    private func publish(_ entries: [UsageEntry]) { do { try widgets?.publish(entries) } catch { logger.error("widget usage not written", error: error) } }

    // --- [LOGIN_ITEM]

    func openAtLogin(_ isWanted: Bool) async {
        do throws(HostingError) {
            let change: @MainActor () async throws(HostingError) -> Void = isWanted ? requestLogin : LaunchdService.mainApp.unregister
            try await change()
            try AppIdentity.current.store(isWanted, forKey: Self.loginItemKey)
        } catch { logger.error("login item change refused", error: error) }
        loginStatus = LaunchdService.mainApp.status
    }

    private func requestLogin() async throws(HostingError) {
        switch try await LaunchdService.mainApp.register() {
        case .awaitingApproval, .requestedApproval: LaunchdService.openSettings()
        case .unchanged, .registered: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UsageEntry {
    static func changes(of accounts: some Sequence<AccountModel>) -> [Self] {
        let shown = accounts.filter(\.isActive)
        let read: Date = shown.compactMap(\.usage?.observedAt).max() ?? .distantPast
        let resets: [Date] = shown.flatMap { model in model.currentUsage(at: read).map { usage in usage.windows.filter(usage.isCurrent).compactMap(\.resetsAt) } ?? [] }
        let changes: [Date] = Set(resets).union(shown.compactMap(\.knownSignInExpiry)).filter { change in change > read }.sorted()
        let dates: [Date] = [read] + changes
        return dates.map { date in Self(date: date, accounts: shown.map { model in Account(model, at: date) }) }
    }
}

extension UsageEntry.Account {
    fileprivate init(_ model: AccountModel, at date: Date) {
        let usage = model.usage
        let current = model.currentUsage(at: date)
        let windows = usage?.displayedWindows(at: model.usageIsStale ? usage?.observedAt ?? date : date) ?? []
        self.init(
            id: model.id, service: model.provider.name, plan: model.account.identity.plan, needsSignIn: !model.isConnected(at: date), balance: current?.balance?.formattedRemaining(in: .current),
            meters: windows.map { window in
                let fresh = current?.isCurrent(window) == true
                return UsageEntry.Meter(
                    id: window.kind.identifier, name: window.name, fraction: window.fraction, resetsAt: fresh ? window.resetsAt : nil, isCurrent: current?.isCurrent(window, at: date) == true)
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
    let notifications = NotificationDelivery(
        .init(presenting: [.banner, .list], asking: [.alert, .badge, .provisional], bufferingPolicy: .unbounded), categories: [AccountNotice.category])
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
